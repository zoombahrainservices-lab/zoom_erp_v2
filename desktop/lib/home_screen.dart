import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'admin_api.dart';
import 'api_base.dart';
import 'client_shell.dart';
import 'demonstration_banner.dart';
import 'admin_screen.dart';
import 'auth_api.dart';
import 'connection_api.dart';
import 'connection_screen.dart';
import 'local_files.dart';
import 'mfa_screen.dart';
import 'server_store.dart';
import 'ledger_api.dart';
import 'session_store.dart';
import 'work_context.dart';
import 'workspace.dart';
import 'zoom_design.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({
    required this.connectionApi,
    required this.authApi,
    this.preferences,
    this.sessions,
    this.onServerSaved,
    super.key,
  });

  final ConnectionApi connectionApi;
  final AuthApi authApi;
  final ContextPreferences? preferences;
  final SessionStore? sessions;
  final void Function(String address)? onServerSaved;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  final _username = TextEditingController();
  final _password = TextEditingController();
  final _confirm = TextEditingController();
  final _mfaCode = TextEditingController();
  bool _setup = false;
  bool _needsServer = false;
  bool _offerDesktop = false;
  String? _mfaChallenge;
  late final ContextPreferences _preferences =
      widget.preferences ?? MemoryContextPreferences();
  late final SessionStore _sessions = widget.sessions ?? localSessionStore();
  String? _token;
  bool _restoring = false;
  String _serverIdentity = '';
  String? _usernameValue;
  List<CompanyAccess> _companies = const [];
  CompanyAccess? _selected;
  VerticalAccess? _access;
  WorkScope? _scope;
  ContextChoice? _remembered;
  bool _administers = false;
  bool _busy = false;
  bool _demonstration = false;
  String? _error;
  final _unsaved = UnsavedWork();

  /// Increases whenever the session or company changes, so a response that
  /// arrives for an earlier context is dropped.
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _restoring = _sessions.read() != null;
    _prepare();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _username.dispose();
    _password.dispose();
    _confirm.dispose();
    _mfaCode.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _confirmSession();
    }
  }

  Future<void> _confirmSession() async {
    final token = _token;
    if (token == null || _busy) {
      return;
    }
    try {
      await widget.authApi.companies(token);
    } on AuthException catch (error) {
      if (!mounted) {
        return;
      }
      if (error.failure == AuthFailure.unauthenticated) {
        _clearSession('Sign in again. The session is no longer accepted.');
      }
    }
  }

  Future<void> _prepare() async {
    if (clientIsPhone() && widget.authApi.baseUri.host.isEmpty) {
      if (mounted) {
        setState(() => _needsServer = true);
      }
      return;
    }
    if (kIsWeb) {
      final shell = await widget.connectionApi.shell();
      if (!mounted) {
        return;
      }
      if (shell == null) {
        setState(() => _offerDesktop = true);
      } else if (!shell.configured) {
        setState(() => _needsServer = true);
        return;
      }
    }
    await _restoreSession();
    if (!mounted || _token != null) {
      return;
    }
    await _lookForSetup();
  }

  Future<void> _saveServer(String address) async {
    final phone = clientIsPhone();
    final rejected = validateServerAddress(address, allowLoopback: !phone);
    if (rejected != null) {
      setState(() => _error = rejected);
      return;
    }
    if (phone) {
      setState(() {
        _busy = true;
        _error = null;
      });
      try {
        final trimmed = address.trim();
        await writeSavedServerAddress(trimmed);
        _sessions.clear();
        widget.onServerSaved?.call(trimmed);
      } on ServerAddressException catch (error) {
        if (!mounted) {
          return;
        }
        setState(() {
          _busy = false;
          _error = error.message;
        });
      }
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.connectionApi.saveServer(address);
      if (!mounted) {
        return;
      }
      setState(() {
        _needsServer = false;
        _busy = false;
      });
      await _restoreSession();
      if (!mounted || _token != null) {
        return;
      }
      await _lookForSetup();
    } on ServerAddressException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = error.message;
      });
    }
  }

  Future<void> _lookForSetup() async {
    final results = await Future.wait<bool>([
      widget.authApi.setupNeeded(),
      widget.connectionApi.isDemonstration(),
    ]);
    if (!mounted || _token != null) {
      return;
    }
    setState(() {
      _setup = results[0];
      _demonstration = results[1];
    });
  }

  AdminApi get _adminApi =>
      AdminApi(client: widget.authApi.client, baseUri: widget.authApi.baseUri);

  Future<void> _rememberServer() async {
    try {
      final shell = await widget.connectionApi.shell();
      final server = shell?.server;
      if (shell != null &&
          shell.configured &&
          server != null &&
          server.isNotEmpty) {
        _serverIdentity = server;
        return;
      }
    } catch (_) {}
    _serverIdentity = widget.connectionApi.baseUri.origin;
  }

  void _keepSession(String token, String username) {
    if (_serverIdentity.isEmpty || token.isEmpty || username.isEmpty) {
      return;
    }
    _sessions.write(
      BrowserSession(server: _serverIdentity, username: username, token: token),
    );
  }

  Future<void> _restoreSession() async {
    final saved = _sessions.read();
    if (saved == null) {
      if (_restoring && mounted) {
        setState(() => _restoring = false);
      }
      return;
    }
    await _rememberServer();
    if (!mounted) {
      return;
    }
    if (saved.server != _serverIdentity) {
      _sessions.clear();
      setState(() => _restoring = false);
      return;
    }
    try {
      final companies = await widget.authApi.companies(saved.token);
      final remembered = await _preferences.read(saved.username);
      final administers = await _canAdminister(saved.token);
      if (!mounted) {
        return;
      }
      setState(() {
        _token = saved.token;
        _usernameValue = saved.username;
        _companies = companies;
        _remembered = remembered;
        _administers = administers;
        _selected = null;
        _restoring = false;
        _busy = false;
        _error = null;
      });
      if (companies.length == 1) {
        await _openCompany(companies.single);
      }
    } on AuthException catch (error) {
      if (!mounted) {
        return;
      }
      if (error.failure == AuthFailure.unauthenticated) {
        _clearSession(null);
        return;
      }
      setState(() {
        _restoring = false;
        _busy = false;
        _error = error.message;
      });
    }
  }

  void _clearSession(String? message) {
    _password.clear();
    _unsaved.clear();
    _sessions.clear();
    setState(() {
      _generation += 1;
      _restoring = false;
      _mfaChallenge = null;
      _token = null;
      _serverIdentity = '';
      _usernameValue = null;
      _companies = const [];
      _selected = null;
      _access = null;
      _scope = null;
      _remembered = null;
      _administers = false;
      _busy = false;
      _error = message;
    });
  }

  Future<void> _createAdministrator() async {
    if (_busy) {
      return;
    }
    final username = _username.text.trim();
    final password = _password.text;
    if (password != _confirm.text) {
      setState(() => _error = 'The passwords did not match.');
      return;
    }
    if (password.length < 12 || password.length > 128) {
      setState(() => _error = 'Passwords must be 12 to 128 characters.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.authApi.createAdministrator(username, password);
      if (!mounted) {
        return;
      }
      _confirm.clear();
      setState(() {
        _setup = false;
        _busy = false;
      });
      await _login();
    } on AuthException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = error.message;
        if (error.message.contains('Sign in instead')) {
          _setup = false;
        }
      });
    }
  }

  Future<void> _login() async {
    if (_busy) {
      return;
    }
    final generation = ++_generation;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final result = await widget.authApi.login(
        _username.text.trim(),
        _password.text,
      );
      if (result is LoginNeedsMfa) {
        _password.clear();
        if (!mounted || generation != _generation) {
          return;
        }
        setState(() {
          _mfaChallenge = result.challenge;
          _busy = false;
        });
        return;
      }
      final user = (result as LoginCompleted).user;
      _password.clear();
      await _rememberServer();
      final companies = await widget.authApi.companies(user.token);
      final remembered = await _preferences.read(user.username);
      final administers = await _canAdminister(user.token);
      if (!mounted || generation != _generation) {
        return;
      }
      setState(() {
        _token = user.token;
        _usernameValue = user.username;
        _companies = companies;
        _remembered = remembered;
        _administers = user.platformAdministrator || administers;
        _selected = null;
        _busy = false;
      });
      _keepSession(user.token, user.username);
      if (companies.length == 1) {
        await _openCompany(companies.single);
      }
    } on AuthException catch (error) {
      if (!mounted || generation != _generation) {
        return;
      }
      if (error.failure == AuthFailure.unauthenticated) {
        _clearSession(error.message);
        return;
      }
      setState(() {
        _busy = false;
        _error = error.message;
      });
    }
  }

  Future<bool> _canAdminister(String token) async {
    try {
      final context = await _adminApi.context(token);
      return context['platform_administrator'] == true ||
          (context['groups'] as List<dynamic>? ?? const []).isNotEmpty ||
          (context['companies'] as List<dynamic>? ?? const []).isNotEmpty;
    } on LedgerException {
      return false;
    }
  }

  Future<void> _openCompany(CompanyAccess company) async {
    final token = _token;
    if (_busy || token == null) {
      return;
    }
    final generation = ++_generation;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final confirmed = await widget.authApi.company(token, company.id);
      final access = await widget.authApi.verticals(token, company.id);
      if (!mounted || generation != _generation) {
        return;
      }
      final remembered = _remembered;
      final scope = pickScope(
        scopeOptions(access),
        remembered?.companyId == company.id ? remembered!.scopeKey : null,
      );
      if (scope == null) {
        setState(() {
          _busy = false;
          _error =
              'No business vertical in ${confirmed.name} is assigned to you. '
              'Ask a company administrator to grant one.';
        });
        return;
      }
      setState(() {
        _selected = confirmed;
        _access = access;
        _scope = scope;
        _busy = false;
      });
      _remember(company.id, scope);
    } on AuthException catch (error) {
      if (!mounted || generation != _generation) {
        return;
      }
      if (error.failure == AuthFailure.unauthenticated) {
        _clearSession(error.message);
        return;
      }
      setState(() {
        _busy = false;
        _error = error.message;
      });
    }
  }

  /// Switches company from inside the workspace. The new company's access is
  /// confirmed by the server before anything from it is shown.
  Future<void> _switchCompany(CompanyAccess company) async {
    if (company.id == _selected?.id) {
      return;
    }
    if (!await confirmLeaveUnsaved(context, _unsaved) || !mounted) {
      return;
    }
    final before = _selected;
    await _openCompany(company);
    if (!mounted || _selected?.id != before?.id || _error == null) {
      return;
    }
    final message = _error!;
    setState(() => _error = null);
    ScaffoldMessenger.maybeOf(context)
        ?.showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _changeScope(WorkScope scope) async {
    final company = _selected;
    if (company == null) {
      return;
    }
    if (!await confirmLeaveUnsaved(context, _unsaved) || !mounted) {
      return;
    }
    setState(() {
      _generation += 1;
      _scope = scope;
    });
    _remember(company.id, scope);
  }

  void _remember(String companyId, WorkScope scope) {
    final username = _usernameValue;
    if (username == null) {
      return;
    }
    final choice = ContextChoice(companyId: companyId, scopeKey: scope.key);
    _remembered = choice;
    _preferences.write(username, choice);
  }

  Future<void> _backToCompanies() async {
    if (!await confirmLeaveUnsaved(context, _unsaved) || !mounted) {
      return;
    }
    setState(() {
      _generation += 1;
      _selected = null;
      _access = null;
      _scope = null;
    });
  }

  Future<void> _signOut() async {
    final token = _token;
    if (_busy) {
      return;
    }
    if (!await confirmLeaveUnsaved(context, _unsaved) || !mounted) {
      return;
    }
    setState(() => _busy = true);
    if (token != null) {
      try {
        await widget.authApi.logout(token);
      } on AuthException {
        // Local sign-out still clears the in-memory session.
      }
    }
    if (!mounted) {
      return;
    }
    _clearSession(null);
  }

  void _expired() {
    Navigator.of(context).popUntil((route) => route.isFirst);
    _clearSession('Sign in again.');
  }

  void _openOverview() {
    final token = _token;
    if (token == null) {
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => GroupOverviewScreen(
          api: _adminApi,
          token: token,
          onSignedOut: _expired,
        ),
      ),
    );
  }

  void _openAdministration() {
    final token = _token;
    if (token == null) {
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) =>
            AdminScreen(api: _adminApi, token: token, onSignedOut: _expired),
      ),
    );
  }

  LedgerApi _ledgerApi() {
    return LedgerApi(
      client: widget.authApi.client,
      baseUri: widget.authApi.baseUri,
    );
  }

  Future<void> _submitMfa() async {
    final challenge = _mfaChallenge;
    if (_busy || challenge == null) {
      return;
    }
    final generation = ++_generation;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final user = await widget.authApi.completeMfa(
        challenge,
        _mfaCode.text.trim(),
      );
      _mfaCode.clear();
      await _rememberServer();
      final companies = await widget.authApi.companies(user.token);
      final remembered = await _preferences.read(user.username);
      final administers = await _canAdminister(user.token);
      if (!mounted || generation != _generation) {
        return;
      }
      setState(() {
        _mfaChallenge = null;
        _token = user.token;
        _usernameValue = user.username;
        _companies = companies;
        _remembered = remembered;
        _administers = user.platformAdministrator || administers;
        _selected = null;
        _busy = false;
      });
      _keepSession(user.token, user.username);
      if (companies.length == 1) {
        await _openCompany(companies.single);
      }
    } on AuthException catch (error) {
      if (!mounted || generation != _generation) {
        return;
      }
      setState(() {
        _busy = false;
        _error = error.message;
      });
    }
  }

  void _openMfa() {
    final token = _token;
    if (token == null) {
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => MfaScreen(api: widget.authApi, token: token),
      ),
    );
  }

  void _connectionStatus() {
    _openConnection();
  }

  Future<void> _openConnection() async {
    final phone = clientIsPhone();
    final changed = await Navigator.of(context).push<Object>(
      MaterialPageRoute<Object>(
        builder: (_) => ConnectionScreen(
          api: widget.connectionApi,
          token: _token,
          manageServer: kIsWeb || phone,
          onServerChanged: () => Navigator.of(context).pop(true),
          onSaveAddress: phone
              ? (address) => writeSavedServerAddress(address)
              : null,
        ),
      ),
    );
    if (!mounted) {
      return;
    }
    if (changed is String) {
      _sessions.clear();
      widget.onServerSaved?.call(changed);
      return;
    }
    if (changed != true) {
      return;
    }
    _clearSession('The server address changed. Sign in again.');
  }

  @override
  Widget build(BuildContext context) {
    final selected = _selected;
    final access = _access;
    final scope = _scope;
    final token = _token;
    final Widget page;
    if (selected != null && access != null && scope != null && token != null) {
      page = UnsavedWorkScope(
        work: _unsaved,
        child: AccountingWorkspace(
          company: selected,
          username: _usernameValue ?? '',
          api: _ledgerApi(),
          token: token,
          access: access,
          scope: scope,
          onScope: _changeScope,
          onCompanies: _backToCompanies,
          onSignOut: _signOut,
          onConnection: _connectionStatus,
          onOverview: _companies.length > 1 ? _openOverview : null,
          onAdministration: _administers ? _openAdministration : null,
          onAuthenticator: _openMfa,
          companies: _companies,
          onSwitchCompany: _switchCompany,
          serverIdentity: _serverIdentity,
        ),
      );
    } else if (token != null) {
      page = _CompanyListPage(
        username: _usernameValue ?? '',
        companies: _companies,
        lastCompanyId: _remembered?.companyId,
        busy: _busy,
        error: _error,
        onOpen: _openCompany,
        onSignOut: _signOut,
        onConnection: _connectionStatus,
        onOverview: _companies.isEmpty ? null : _openOverview,
        onAdministration: _administers ? _openAdministration : null,
        onAuthenticator: _openMfa,
      );
    } else if (_restoring) {
      page = const Center(child: CircularProgressIndicator());
    } else if (_needsServer) {
      page = ServerAddressPage(
        busy: _busy,
        error: _error,
        allowLoopback: !clientIsPhone(),
        onSave: _saveServer,
        onConnection: _connectionStatus,
      );
    } else if (_setup) {
      page = _SetupPage(
        username: _username,
        password: _password,
        confirm: _confirm,
        busy: _busy,
        error: _error,
        onSubmit: _createAdministrator,
        onConnection: _connectionStatus,
      );
    } else {
      page = _LoginPage(
        username: _username,
        password: _password,
        busy: _busy,
        error: _error,
        mfaChallenge: _mfaChallenge,
        mfaCode: _mfaCode,
        onSubmit: _mfaChallenge == null ? _login : _submitMfa,
        onCancelMfa: _mfaChallenge == null
            ? null
            : () => setState(() {
                _mfaChallenge = null;
                _error = null;
              }),
        onConnection: _connectionStatus,
        offerDesktop: _offerDesktop,
      );
    }
    return DemonstrationFrame(enabled: _demonstration, child: page);
  }
}

class _SetupPage extends StatelessWidget {
  const _SetupPage({
    required this.username,
    required this.password,
    required this.confirm,
    required this.busy,
    required this.error,
    required this.onSubmit,
    required this.onConnection,
  });

  final TextEditingController username;
  final TextEditingController password;
  final TextEditingController confirm;
  final bool busy;
  final String? error;
  final VoidCallback onSubmit;
  final VoidCallback onConnection;

  @override
  Widget build(BuildContext context) {
    return _Page(
      children: [
        const _Title('Create the administrator'),
        const SizedBox(height: 8),
        const Text(
          'This copy already includes Zoom Group of Companies, its businesses, and their logos. The books are empty. You will sign in with this username and password.',
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 28),
        TextField(
          key: const Key('setup-username'),
          controller: username,
          enabled: !busy,
          autocorrect: false,
          decoration: const InputDecoration(labelText: 'Username'),
          textInputAction: TextInputAction.next,
        ),
        const SizedBox(height: 12),
        TextField(
          key: const Key('setup-password'),
          controller: password,
          enabled: !busy,
          obscureText: true,
          decoration: const InputDecoration(labelText: 'Password'),
          textInputAction: TextInputAction.next,
        ),
        const SizedBox(height: 12),
        TextField(
          key: const Key('setup-confirm'),
          controller: confirm,
          enabled: !busy,
          obscureText: true,
          decoration: const InputDecoration(labelText: 'Confirm password'),
          onSubmitted: (_) => onSubmit(),
        ),
        if (error != null) ...[
          const SizedBox(height: 16),
          Text(
            error!,
            key: const Key('setup-error'),
            style: const TextStyle(color: Color(0xFF8A2B2B)),
          ),
        ],
        const SizedBox(height: 24),
        FilledButton(
          key: const Key('setup-submit'),
          onPressed: busy ? null : onSubmit,
          style: zoomPrimaryButtonStyle(),
          child: Text(busy ? 'Creating...' : 'Create administrator'),
        ),
        const SizedBox(height: 8),
        TextButton(
          onPressed: busy ? null : onConnection,
          child: const Text('About and connection'),
        ),
      ],
    );
  }
}

class _LoginPage extends StatelessWidget {
  const _LoginPage({
    required this.username,
    required this.password,
    required this.busy,
    required this.error,
    required this.onSubmit,
    required this.onConnection,
    required this.offerDesktop,
    this.mfaChallenge,
    this.mfaCode,
    this.onCancelMfa,
  });

  final TextEditingController username;
  final TextEditingController password;
  final bool busy;
  final String? error;
  final String? mfaChallenge;
  final TextEditingController? mfaCode;
  final VoidCallback onSubmit;
  final VoidCallback? onCancelMfa;
  final VoidCallback onConnection;
  final bool offerDesktop;

  @override
  Widget build(BuildContext context) {
    return _Page(
      showDownloads: offerDesktop,
      children: [
        Text(
          mfaChallenge == null ? 'Sign in' : 'Authenticator code',
          textAlign: TextAlign.center,
          style: const TextStyle(
            color: Color(0xFF065274),
            fontSize: 22,
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(height: 8),
        Text(
          mfaChallenge == null ? 'Use the account created for this computer.' : 'Enter the code from the authenticator app, or a recovery code.',
          textAlign: TextAlign.center,
        ),
        if (kIsWeb && mfaChallenge == null) ...[
          const SizedBox(height: 8),
          const Text(
            'A browser can install this page for easier opening. That install is not an app-store release, and it does not save accounting work offline.',
            textAlign: TextAlign.center,
          ),
        ],
        const SizedBox(height: 28),
        if (mfaChallenge == null) ...[
          TextField(
            key: const Key('login-username'),
            controller: username,
            enabled: !busy,
            autocorrect: false,
            decoration: const InputDecoration(labelText: 'Username'),
            textInputAction: TextInputAction.next,
          ),
          const SizedBox(height: 12),
          TextField(
            key: const Key('login-password'),
            controller: password,
            enabled: !busy,
            obscureText: true,
            decoration: const InputDecoration(labelText: 'Password'),
            onSubmitted: (_) => onSubmit(),
          ),
        ] else
          TextField(
            key: const Key('login-mfa'),
            controller: mfaCode,
            enabled: !busy,
            decoration: const InputDecoration(labelText: 'Code'),
            onSubmitted: (_) => onSubmit(),
          ),
        if (error != null) ...[
          const SizedBox(height: 16),
          Text(
            error!,
            key: const Key('login-error'),
            style: const TextStyle(color: Color(0xFF8A2B2B)),
          ),
        ],
        const SizedBox(height: 24),
        FilledButton(
          key: const Key('login-submit'),
          onPressed: busy ? null : onSubmit,
          style: zoomPrimaryButtonStyle(),
          child: Text(
            busy
                ? 'Signing in...'
                : mfaChallenge == null
                ? 'Sign in'
                : 'Continue',
          ),
        ),
        if (onCancelMfa != null)
          TextButton(
            onPressed: busy ? null : onCancelMfa,
            child: const Text('Use password again'),
          ),
        const SizedBox(height: 8),
        TextButton(
          key: const Key('connection-status'),
          onPressed: busy ? null : onConnection,
          child: const Text('About and connection'),
        ),
      ],
    );
  }
}

class _CompanyListPage extends StatelessWidget {
  const _CompanyListPage({
    required this.username,
    required this.companies,
    required this.lastCompanyId,
    required this.busy,
    required this.error,
    required this.onOpen,
    required this.onSignOut,
    required this.onConnection,
    required this.onOverview,
    required this.onAdministration,
    this.onAuthenticator,
  });

  final String username;
  final List<CompanyAccess> companies;
  final String? lastCompanyId;
  final bool busy;
  final String? error;
  final ValueChanged<CompanyAccess> onOpen;
  final VoidCallback onSignOut;
  final VoidCallback onConnection;
  final VoidCallback? onOverview;
  final VoidCallback? onAdministration;
  final VoidCallback? onAuthenticator;

  @override
  Widget build(BuildContext context) {
    return _Page(
      children: [
        const _Title('Companies'),
        const SizedBox(height: 8),
        Text(username, textAlign: TextAlign.center),
        const SizedBox(height: 24),
        if (companies.isEmpty)
          const Text(
            'No companies are assigned to this account.',
            key: Key('no-companies'),
            textAlign: TextAlign.center,
          )
        else
          for (final company in companies) ...[
            OutlinedButton(
              key: Key('company-${company.id}'),
              onPressed: busy ? null : () => onOpen(company),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        company.name,
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                      Text(
                        [
                          ?company.businessGroupName,
                          company.roleLabel,
                          company.accessLabel,
                          if (company.id == lastCompanyId) 'Last used',
                        ].join(' · '),
                        style: const TextStyle(fontSize: 12),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(height: 8),
          ],
        if (error != null) ...[
          const SizedBox(height: 12),
          Text(
            error!,
            key: const Key('company-error'),
            style: const TextStyle(color: Color(0xFF8A2B2B)),
          ),
        ],
        if (onOverview != null || onAdministration != null) ...[
          const SizedBox(height: 8),
          Wrap(
            alignment: WrapAlignment.center,
            spacing: 8,
            children: [
              if (onOverview != null)
                TextButton(
                  key: const Key('group-overview'),
                  onPressed: busy ? null : onOverview,
                  child: const Text('Group overview'),
                ),
              if (onAdministration != null)
                TextButton(
                  key: const Key('administration'),
                  onPressed: busy ? null : onAdministration,
                  child: const Text('Administration'),
                ),
              if (onAuthenticator != null)
                TextButton(
                  key: const Key('authenticator'),
                  onPressed: busy ? null : onAuthenticator,
                  child: const Text('Authenticator'),
                ),
            ],
          ),
        ],
        const SizedBox(height: 16),
        FilledButton(
          key: const Key('sign-out'),
          onPressed: busy ? null : onSignOut,
          style: zoomPrimaryButtonStyle(),
          child: const Text('Sign out'),
        ),
        TextButton(
          onPressed: busy ? null : onConnection,
          child: const Text('About and connection'),
        ),
      ],
    );
  }
}

class _Page extends StatelessWidget {
  const _Page({required this.children, this.showDownloads = false});

  final List<Widget> children;
  final bool showDownloads;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Stack(
        children: [
          SafeArea(
            child: Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(32, 56, 32, 40),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 560),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const Text(
                        'Zoom Accounting',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: zoomDarkBlue,
                          fontSize: 32,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 28),
                      ...children,
                    ],
                  ),
                ),
              ),
            ),
          ),
          if (showDownloads)
            const Positioned(
              top: 0,
              right: 0,
              child: SafeArea(
                child: Padding(
                  padding: EdgeInsets.only(top: 8, right: 12),
                  child: _DownloadButton(),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _DownloadButton extends StatefulWidget {
  const _DownloadButton();

  @override
  State<_DownloadButton> createState() => _DownloadButtonState();
}

class _DownloadButtonState extends State<_DownloadButton> {
  Set<String> _ready = {};

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final ready = await readyDesktopDownloads();
    if (!mounted) {
      return;
    }
    setState(() => _ready = ready);
  }

  @override
  Widget build(BuildContext context) {
    return PopupMenuButton<String>(
      key: const Key('desktop-download'),
      tooltip: 'Download',
      position: PopupMenuPosition.under,
      onSelected: openDesktopDownload,
      itemBuilder: (context) => [
        for (final item in desktopDownloads)
          PopupMenuItem<String>(
            value: item.readyFile(_ready),
            enabled: item.readyFile(_ready) != null,
            child: Text(
              item.readyFile(_ready) == null
                  ? '${item.label} — not built on this computer'
                  : item.label,
            ),
          ),
      ],
      child: const DecoratedBox(
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.all(Radius.circular(8)),
          border: Border.fromBorderSide(BorderSide(color: ZoomColors.line)),
        ),
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.download, size: 18, color: zoomDarkBlue),
              SizedBox(width: 6),
              Text(
                'Download',
                style: TextStyle(
                  color: zoomDarkBlue,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Title extends StatelessWidget {
  const _Title(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      textAlign: TextAlign.center,
      style: const TextStyle(color: zoomLightBlue, fontSize: 20),
    );
  }
}
