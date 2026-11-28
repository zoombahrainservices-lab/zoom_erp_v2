import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'build_info.dart';
import 'client_shell.dart';
import 'connection_api.dart';
import 'date_fields.dart';
import 'desktop_print.dart';
import 'zoom_design.dart';

const zoomDarkBlue = Color(0xFF065274);
const zoomLightBlue = Color(0xFF019CDF);

bool _loopback(String host) =>
    host == '127.0.0.1' ||
    host == 'localhost' ||
    host == '::1' ||
    host == '[::1]';

/// Label and value rows for the About section. Nothing here is a secret: the
/// service reports its database name but never its address or credentials.
List<(String, String)> aboutRows({
  required Uri baseUri,
  required bool web,
  required Uri page,
  DiagnosticsReport? report,
  ClientShell? shell,
  String build = clientBuild,
  String builtAt = clientBuiltAt,
  bool mobile = false,
}) {
  final data = report?.data;
  final api = data?['api'];
  final database = data?['database'];
  final access = data?['access'];
  final viaCloudflare = access is Map && access['via_cloudflare'] == true;
  final String reach;
  if (shell != null && shell.configured && shell.server != null) {
    reach = shell.remote
        ? 'Remote server ${shell.server}. The address was saved in this application.'
        : 'This computer. The desktop client is set to ${shell.server}.';
  } else if (shell != null && !shell.configured) {
    reach = 'No accounting server is saved in this application.';
  } else if (web) {
    reach = _loopback(page.host)
        ? 'This computer. The page was opened from ${page.host}.'
        : 'External. The page was opened from ${page.host}'
              '${viaCloudflare ? ' and reached the service through Cloudflare' : ''}.';
  } else {
    reach = _loopback(baseUri.host)
        ? 'This computer. The application calls the service directly.'
        : 'Another computer at ${baseUri.host}.';
  }
  return [
    (
      'Application build',
      build.isEmpty
          ? 'Development run without a build id'
          : builtAt.isEmpty
          ? build
          : '$build, built ${instantToDisplay(builtAt)}',
    ),
    (
      'Application',
      shell != null
          ? 'Desktop client'
          : web
          ? 'Browser'
          : mobile
          ? 'Phone'
          : 'Windows',
    ),
    ('Access', reach),
    if (data == null)
      (
        'Service details',
        report?.message ?? 'Sign in and check the connection to see the service build, database, and schema.',
      )
    else ...[
      if (api is Map) ...[
        (
          'Service build',
          '${api['build']}, built ${instantToDisplay('${api['built_at']}')}',
        ),
        if (api['uptime_seconds'] is int)
          ('Service running since', _since(api['uptime_seconds'] as int)),
      ],
      (
        'Books',
        data['environment'] == 'demonstration' ? 'Demonstration' : 'Business',
      ),
      if (database is Map) ...[
        (
          'Database',
          '${database['name'] == null || '${database['name']}'.isEmpty ? 'Unnamed' : database['name']}, '
              '${database['status'] == 'ok' ? 'reachable' : 'unavailable'}',
        ),
        if (database['schema'] is Map)
          ('Schema', schemaSummary(database['schema'] as Map)),
      ],
      if (access is Map)
        (
          'Service listens on',
          access['listening'] == 'loopback'
              ? 'This computer only'
              : 'Not confirmed',
        ),
    ],
  ];
}

String schemaSummary(Map schema) {
  String list(Object? value) =>
      value is List ? value.map((item) => '$item').join(', ') : '';
  final applied = schema['applied_version'];
  final expected = schema['expected_version'];
  return switch (schema['status']) {
    'current' => 'Migration $applied. Matches this service.',
    'pending' =>
      'Migration $applied. This service includes up to $expected; '
          'not yet applied: ${list(schema['pending'])}.',
    'api_older' =>
      'Migration $applied. The database has ${list(schema['unknown'])}, '
          'which this running service does not include. The service is older '
          'than the database; restart it from the current files.',
    'mismatch' =>
      'Migration ${list(schema['checksum_mismatch'])} differs from the files '
          'this service was built with. Do not post until this is resolved.',
    'failed' =>
      'Migration ${list(schema['failed'])} did not finish. Do not post until '
          'this is resolved.',
    _ =>
      'The schema version could not be read. The database is unavailable, or '
          'migration 26 is not applied yet.',
  };
}

String _since(int seconds) {
  final started = DateTime.now().toUtc().subtract(Duration(seconds: seconds));
  final hours = seconds ~/ 3600;
  final minutes = seconds % 3600 ~/ 60;
  final length = hours > 0 ? '$hours h $minutes min' : '$minutes min';
  return '${instantToDisplay(started.toIso8601String())} ($length)';
}

class ConnectionScreen extends StatefulWidget {
  const ConnectionScreen({
    required this.api,
    this.token,
    this.web,
    this.page,
    this.manageServer = false,
    this.onServerChanged,
    this.onSaveAddress,
    super.key,
  });

  final ConnectionApi api;

  /// The session token, kept in memory. Without it only the public checks run.
  final String? token;
  final bool? web;
  final Uri? page;

  /// Loads the desktop client's saved server. The browser and Windows app leave
  /// this off.
  final bool manageServer;
  final VoidCallback? onServerChanged;

  /// Saves a phone server address. The Electron client uses [ConnectionApi.saveServer].
  final Future<void> Function(String address)? onSaveAddress;

  @override
  State<ConnectionScreen> createState() => _ConnectionScreenState();
}

class _ConnectionScreenState extends State<ConnectionScreen> {
  bool _checking = false;
  EndpointStatus _backend = const EndpointStatus(
    kind: EndpointKind.unavailable,
    message: 'Not checked',
  );
  EndpointStatus _database = const EndpointStatus(
    kind: EndpointKind.unavailable,
    message: 'Not checked',
  );
  DiagnosticsReport? _diagnostics;
  DateTime? _checkedAt;
  ClientShell? _shell;
  final _server = TextEditingController();
  String? _serverError;

  @override
  void initState() {
    super.initState();
    if (widget.onSaveAddress != null && widget.api.baseUri.host.isNotEmpty) {
      _server.text = widget.api.baseUri.origin;
    }
    if (widget.manageServer) {
      _loadShell();
    }
  }

  @override
  void dispose() {
    _server.dispose();
    super.dispose();
  }

  Future<void> _loadShell() async {
    final shell = await widget.api.shell();
    if (!mounted || shell == null) {
      return;
    }
    setState(() {
      _shell = shell;
      if (_server.text.isEmpty && shell.server != null) {
        _server.text = shell.server!;
      }
    });
  }

  Future<void> _saveServer() async {
    final phone = widget.onSaveAddress != null;
    final error = validateServerAddress(_server.text, allowLoopback: !phone);
    if (error != null) {
      setState(() => _serverError = error);
      return;
    }
    setState(() => _serverError = null);
    if (phone) {
      try {
        final address = _server.text.trim();
        await widget.onSaveAddress!(address);
        if (!mounted) {
          return;
        }
        Navigator.of(context).pop(address);
      } on ServerAddressException catch (error) {
        if (!mounted) {
          return;
        }
        setState(() => _serverError = error.message);
      }
      return;
    }
    try {
      final shell = await widget.api.saveServer(_server.text);
      if (!mounted) {
        return;
      }
      setState(() => _shell = shell);
      widget.onServerChanged?.call();
    } on ServerAddressException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() => _serverError = error.message);
    }
  }

  Future<void> _reconnect() async {
    try {
      final shell = await widget.api.reconnectServer();
      if (!mounted) {
        return;
      }
      setState(() {
        _shell = shell;
        _serverError = shell.reachable == false ? shell.message : null;
      });
    } on ServerAddressException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() => _serverError = error.message);
    }
    await _check();
  }

  Future<void> _check() async {
    if (_checking) {
      return;
    }
    setState(() {
      _checking = true;
      _backend = const EndpointStatus(
        kind: EndpointKind.unavailable,
        message: 'Checking...',
      );
      _database = const EndpointStatus(
        kind: EndpointKind.unavailable,
        message: 'Checking...',
      );
    });

    final token = widget.token;
    final results = await Future.wait<Object?>([
      widget.api.check(),
      if (token != null) widget.api.diagnostics(token),
    ]);
    if (!mounted) {
      return;
    }
    final report = results[0] as ConnectionReport;
    setState(() {
      _checking = false;
      _backend = report.backend;
      _database = report.database;
      _diagnostics = results.length > 1
          ? results[1] as DiagnosticsReport
          : null;
      _checkedAt = DateTime.now();
    });
  }

  @override
  Widget build(BuildContext context) {
    final rows = aboutRows(
      baseUri: widget.api.baseUri,
      web: widget.web ?? kIsWeb,
      page: widget.page ?? Uri.base,
      report: _diagnostics,
      shell: _shell,
      mobile: widget.onSaveAddress != null,
    );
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
                  if (Navigator.canPop(context))
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton(
                        onPressed: () => Navigator.of(context).pop(),
                        child: const Text('Back'),
                      ),
                    ),
                  const _Heading(),
                  const SizedBox(height: 32),
                  _StatusCard(label: 'Backend', status: _backend),
                  const SizedBox(height: 16),
                  _StatusCard(label: 'Database', status: _database),
                  if (_shell != null || widget.onSaveAddress != null) ...[
                    const SizedBox(height: 16),
                    if (_serverError != null) ...[
                      Text(
                        _serverError!,
                        style: const TextStyle(color: Color(0xFF8A2B2B)),
                      ),
                      const SizedBox(height: 8),
                    ],
                    TextField(
                      key: const Key('connection-server'),
                      controller: _server,
                      decoration: const InputDecoration(
                        labelText: 'Accounting server',
                      ),
                    ),
                    if (_shell?.message != null) ...[
                      const SizedBox(height: 8),
                      Text(_shell!.message!),
                    ],
                    const SizedBox(height: 12),
                    FilledButton(
                      key: const Key('save-server'),
                      onPressed: _checking ? null : _saveServer,
                      style: zoomPrimaryButtonStyle(),
                      child: const Text('Use this server'),
                    ),
                    if (_shell != null) ...[
                      const SizedBox(height: 8),
                      OutlinedButton(
                        key: const Key('reconnect-server'),
                        onPressed: _checking ? null : _reconnect,
                        child: const Text('Reconnect'),
                      ),
                    ],
                  ],
                  const SizedBox(height: 32),
                  FilledButton(
                    key: const Key('check-connection'),
                    onPressed: _checking ? null : _check,
                    style: zoomPrimaryButtonStyle(),
                    child: Text(_checking ? 'Checking...' : 'Check connection'),
                  ),
                  if (canPrintAccountingPage) ...[
                    const SizedBox(height: 8),
                    OutlinedButton(
                      key: const Key('print-page'),
                      onPressed: printAccountingPage,
                      child: const Text('Print'),
                    ),
                  ],
                  const SizedBox(height: 20),
                  Text(
                    _checkedAt == null
                        ? 'Last check: Not yet'
                        : 'Last check: ${_formatTime(_checkedAt!)}',
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: zoomDarkBlue, fontSize: 15),
                  ),
                  const SizedBox(height: 32),
                  ZoomRecordCard(
                    key: const Key('about'),
                    title: 'About',
                    detail: 'Build identifiers name the exact files each program was built from.',
                    children: [
                      for (final row in rows)
                        Padding(
                          padding: const EdgeInsets.only(top: ZoomSpace.chip),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              SizedBox(
                                width: 170,
                                child: Text(
                                  row.$1,
                                  style: ZoomType.tableHeader,
                                ),
                              ),
                              Expanded(
                                child: SelectableText(
                                  row.$2,
                                  style: ZoomType.body,
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _Heading extends StatelessWidget {
  const _Heading();

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 36),
      decoration: BoxDecoration(
        color: zoomDarkBlue,
        borderRadius: BorderRadius.circular(20),
      ),
      child: const Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Zoom Accounting',
            style: TextStyle(
              color: Colors.white,
              fontSize: 34,
              fontWeight: FontWeight.w700,
              height: 1.2,
            ),
          ),
          SizedBox(height: 12),
          Text(
            'About and connection',
            style: TextStyle(color: Colors.white, fontSize: 16, height: 1.4),
          ),
        ],
      ),
    );
  }
}

class _StatusCard extends StatelessWidget {
  const _StatusCard({required this.label, required this.status});

  final String label;
  final EndpointStatus status;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(24),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: _accent(status).withValues(alpha: 0.35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: const TextStyle(
              color: zoomDarkBlue,
              fontSize: 14,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.4,
            ),
          ),
          const SizedBox(height: 10),
          Text(
            status.message,
            style: TextStyle(
              color: _accent(status),
              fontSize: 22,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }

  Color _accent(EndpointStatus status) {
    return switch (status.kind) {
      EndpointKind.connected => zoomLightBlue,
      EndpointKind.timedOut || EndpointKind.invalid => const Color(0xFF9B3A3A),
      EndpointKind.unavailable =>
        status.message == 'Not checked' || status.message == 'Checking...'
            ? zoomDarkBlue
            : const Color(0xFF9B3A3A),
    };
  }
}

String _formatTime(DateTime value) {
  final local = value.toLocal();
  String two(int number) => number.toString().padLeft(2, '0');
  return '${local.year}-${two(local.month)}-${two(local.day)} '
      '${two(local.hour)}:${two(local.minute)}:${two(local.second)}';
}
