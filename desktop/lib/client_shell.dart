import 'package:flutter/material.dart';

const _ink = Color(0xFF065274);

/// Checks a server address before it is saved. An empty result is valid.
/// http is accepted only for the loopback address of the accounting server
/// computer. A remote address must be https. Port 5432 is never an API.
/// A phone passes [allowLoopback] false because its own localhost is not
/// the company server.
String? validateServerAddress(String value, {bool allowLoopback = true}) {
  final trimmed = value.trim();
  if (trimmed.isEmpty || trimmed.length > 200) {
    return 'Enter the server address.';
  }
  final uri = Uri.tryParse(trimmed);
  if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
    return 'The server address is not a valid URL.';
  }
  if (uri.userInfo.isNotEmpty) {
    return 'The server address must not include a username or password.';
  }
  if (uri.hasQuery ||
      uri.hasFragment ||
      (uri.path.isNotEmpty && uri.path != '/')) {
    return 'The server address must not include a path, query, or fragment.';
  }
  if (uri.hasPort && uri.port == 5432) {
    return 'Port 5432 is the database port and is not the accounting server.';
  }
  final loopback =
      uri.host == 'localhost' || uri.host == '127.0.0.1' || uri.host == '::1';
  if (loopback && !allowLoopback) {
    return 'A phone cannot use its own localhost. Enter the company server\'s https address.';
  }
  if (uri.scheme == 'http' && !loopback) {
    return 'A remote server must use https. http is only for the accounting server computer.';
  }
  if (uri.scheme != 'http' && uri.scheme != 'https') {
    return 'The server address must start with https://.';
  }
  return null;
}

class ClientShell {
  const ClientShell({
    required this.configured,
    this.server,
    this.mode,
    this.reachable,
    this.message,
  });

  final bool configured;
  final String? server;
  final String? mode;
  final bool? reachable;
  final String? message;

  bool get remote => mode == 'remote';
}

class ServerAddressException implements Exception {
  const ServerAddressException(this.message);

  final String message;
}

class ServerAddressPage extends StatefulWidget {
  const ServerAddressPage({
    required this.busy,
    required this.onSave,
    required this.onConnection,
    this.error,
    this.allowLoopback = true,
    super.key,
  });

  final bool busy;
  final String? error;

  /// Phones pass false. Their own localhost is not the company server.
  final bool allowLoopback;
  final Future<void> Function(String address) onSave;
  final VoidCallback onConnection;

  @override
  State<ServerAddressPage> createState() => _ServerAddressPageState();
}

class _ServerAddressPageState extends State<ServerAddressPage> {
  final _address = TextEditingController();
  String? _localError;

  @override
  void dispose() {
    _address.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final error = validateServerAddress(
      _address.text,
      allowLoopback: widget.allowLoopback,
    );
    if (error != null) {
      setState(() => _localError = error);
      return;
    }
    setState(() => _localError = null);
    await widget.onSave(_address.text.trim());
  }

  @override
  Widget build(BuildContext context) {
    final error = _localError ?? widget.error;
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
                      color: _ink,
                      fontSize: 32,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 28),
                  const Text(
                    'Accounting server',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: _ink,
                      fontSize: 22,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    widget.allowLoopback
                        ? 'Enter the accounting server\'s HTTPS address. '
                              'Use http://127.0.0.1 only on the computer that runs the server. '
                              'Another computer\'s localhost is not the company server.'
                        : 'Enter the company server\'s https address. '
                              'A phone cannot use its own localhost.',
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 28),
                  if (error != null) ...[
                    Text(
                      error,
                      key: const Key('server-error'),
                      style: const TextStyle(color: Color(0xFF8A2B2B)),
                    ),
                    const SizedBox(height: 8),
                  ],
                  TextField(
                    key: const Key('server-address'),
                    controller: _address,
                    enabled: !widget.busy,
                    autocorrect: false,
                    decoration: const InputDecoration(
                      labelText: 'Server address',
                      hintText: 'https://',
                    ),
                    onSubmitted: (_) => _save(),
                  ),
                  const SizedBox(height: 24),
                  FilledButton(
                    key: const Key('server-save'),
                    onPressed: widget.busy ? null : _save,
                    child: Text(widget.busy ? 'Saving...' : 'Use this server'),
                  ),
                  const SizedBox(height: 8),
                  TextButton(
                    onPressed: widget.busy ? null : widget.onConnection,
                    child: const Text('About and connection'),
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
