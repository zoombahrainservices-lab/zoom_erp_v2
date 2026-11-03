import 'package:flutter/material.dart';

import 'auth_api.dart';
import 'connection_api.dart';
import 'connection_screen.dart';
import 'ledger_api.dart';
import 'workspace.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({
    required this.connectionApi,
    required this.authApi,
    super.key,
  });

  final ConnectionApi connectionApi;
  final AuthApi authApi;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  final _username = TextEditingController();
  final _password = TextEditingController();
  String? _token;
  String? _usernameValue;
  List<CompanyAccess> _companies = const [];
  CompanyAccess? _selected;
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _username.dispose();
    _password.dispose();
    super.dispose();
  }

  void _clearSession(String? message) {
    _password.clear();
    setState(() {
      _token = null;
      _usernameValue = null;
      _companies = const [];
      _selected = null;
      _busy = false;
      _error = message;
    });
  }

  Future<void> _login() async {
    if (_busy) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final user = await widget.authApi.login(
        _username.text.trim(),
        _password.text,
      );
      _password.clear();
      final companies = await widget.authApi.companies(user.token);
      if (!mounted) {
        return;
      }
      setState(() {
        _token = user.token;
        _usernameValue = user.username;
        _companies = companies;
        _selected = null;
        _busy = false;
      });
    } on AuthException catch (error) {
      if (!mounted) {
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

  Future<void> _openCompany(CompanyAccess company) async {
    final token = _token;
    if (_busy || token == null) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final confirmed = await widget.authApi.company(token, company.id);
      if (!mounted) {
        return;
      }
      setState(() {
        _selected = confirmed;
        _busy = false;
      });
    } on AuthException catch (error) {
      if (!mounted) {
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

  Future<void> _signOut() async {
    final token = _token;
    if (_busy) {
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

  LedgerApi _ledgerApi() {
    return LedgerApi(
      client: widget.authApi.client,
      baseUri: widget.authApi.baseUri,
    );
  }

  void _connectionStatus() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => ConnectionScreen(api: widget.connectionApi),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final selected = _selected;
    final token = _token;
    final Widget page;
    if (selected != null && token != null) {
      page = AccountingWorkspace(
        company: selected,
        username: _usernameValue ?? '',
        api: _ledgerApi(),
        token: token,
        onCompanies: () => setState(() => _selected = null),
        onSignOut: _signOut,
        onConnection: _connectionStatus,
      );
    } else if (token != null) {
      page = _CompanyListPage(
        username: _usernameValue ?? '',
        companies: _companies,
        busy: _busy,
        error: _error,
        onOpen: _openCompany,
        onSignOut: _signOut,
        onConnection: _connectionStatus,
      );
    } else {
      page = _LoginPage(
        username: _username,
        password: _password,
        busy: _busy,
        error: _error,
        onSubmit: _login,
        onConnection: _connectionStatus,
      );
    }
    return page;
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
  });

  final TextEditingController username;
  final TextEditingController password;
  final bool busy;
  final String? error;
  final VoidCallback onSubmit;
  final VoidCallback onConnection;

  @override
  Widget build(BuildContext context) {
    return _Page(
      children: [
        const _Title('Sign in'),
        const SizedBox(height: 8),
        const Text(
          'Use the account created for this computer.',
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 28),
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
          style: _buttonStyle(),
          child: Text(busy ? 'Signing in...' : 'Sign in'),
        ),
        const SizedBox(height: 8),
        TextButton(
          key: const Key('connection-status'),
          onPressed: busy ? null : onConnection,
          child: const Text('Connection status'),
        ),
      ],
    );
  }
}

class _CompanyListPage extends StatelessWidget {
  const _CompanyListPage({
    required this.username,
    required this.companies,
    required this.busy,
    required this.error,
    required this.onOpen,
    required this.onSignOut,
    required this.onConnection,
  });

  final String username;
  final List<CompanyAccess> companies;
  final bool busy;
  final String? error;
  final ValueChanged<CompanyAccess> onOpen;
  final VoidCallback onSignOut;
  final VoidCallback onConnection;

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
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(company.name),
              ),
            ),
            const SizedBox(height: 8),
          ],
        if (error != null) ...[
          const SizedBox(height: 12),
          Text(error!, style: const TextStyle(color: Color(0xFF8A2B2B))),
        ],
        const SizedBox(height: 16),
        FilledButton(
          key: const Key('sign-out'),
          onPressed: busy ? null : onSignOut,
          style: _buttonStyle(),
          child: const Text('Sign out'),
        ),
        TextButton(
          onPressed: busy ? null : onConnection,
          child: const Text('Connection status'),
        ),
      ],
    );
  }
}

class _Page extends StatelessWidget {
  const _Page({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 40),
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

ButtonStyle _buttonStyle() {
  return FilledButton.styleFrom(
    backgroundColor: zoomLightBlue,
    foregroundColor: Colors.white,
    disabledBackgroundColor: zoomLightBlue.withValues(alpha: 0.55),
    padding: const EdgeInsets.symmetric(vertical: 16),
  );
}
