import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'build_info.dart';
import 'client_shell.dart';

enum EndpointKind { connected, unavailable, timedOut, invalid }

class EndpointStatus {
  const EndpointStatus({required this.kind, required this.message});

  final EndpointKind kind;
  final String message;

  static const connected = EndpointStatus(
    kind: EndpointKind.connected,
    message: 'Connected',
  );

  static const unavailable = EndpointStatus(
    kind: EndpointKind.unavailable,
    message: 'Unavailable',
  );

  static const timedOut = EndpointStatus(
    kind: EndpointKind.timedOut,
    message: 'Timed out',
  );

  static const invalid = EndpointStatus(
    kind: EndpointKind.invalid,
    message: 'Unexpected response',
  );
}

class ConnectionReport {
  const ConnectionReport({required this.backend, required this.database});

  final EndpointStatus backend;
  final EndpointStatus database;
}

/// The service's own report, or the reason it could not be read.
class DiagnosticsReport {
  const DiagnosticsReport({this.data, this.message});

  final Map<String, dynamic>? data;
  final String? message;
}

class ConnectionApi {
  ConnectionApi({
    required this.client,
    required this.baseUri,
    this.timeout = const Duration(seconds: 3),
  });

  final http.Client client;
  final Uri baseUri;
  final Duration timeout;

  Future<bool> isDemonstration() async {
    try {
      final response = await client
          .get(baseUri.resolve('/health'))
          .timeout(timeout);
      if (response.statusCode != 200) {
        return false;
      }
      final decoded = jsonDecode(response.body);
      return decoded is Map<String, dynamic> &&
          decoded['environment'] == 'demonstration';
    } catch (_) {
      return false;
    }
  }

  Future<ConnectionReport> check() async {
    final results = await Future.wait([
      _check(baseUri.resolve('/health')),
      _check(baseUri.resolve('/db-health')),
    ]);
    return ConnectionReport(backend: results[0], database: results[1]);
  }

  /// The desktop client's saved server, or null when this page is not the client.
  Future<ClientShell?> shell() async {
    final http.Response response;
    try {
      response = await client
          .get(baseUri.resolve('/client/settings'))
          .timeout(timeout);
    } catch (_) {
      return null;
    }
    if (response.statusCode != 200) {
      return null;
    }
    return _shell(response.body);
  }

  Future<ClientShell> saveServer(String address) async {
    final error = validateServerAddress(address);
    if (error != null) {
      throw ServerAddressException(error);
    }
    final response = await client
        .post(
          baseUri.resolve('/client/settings'),
          headers: const {'content-type': 'application/json'},
          body: jsonEncode({'server': address.trim()}),
        )
        .timeout(const Duration(seconds: 8));
    final shell = _shell(response.body);
    if (response.statusCode != 200 || shell == null || !shell.configured) {
      throw ServerAddressException(
        shell?.message ?? 'The server address was not saved.',
      );
    }
    return shell;
  }

  Future<ClientShell> reconnectServer() async {
    final response = await client
        .post(baseUri.resolve('/client/reconnect'))
        .timeout(const Duration(seconds: 8));
    final shell = _shell(response.body);
    if (shell == null) {
      throw const ServerAddressException(
        'The connection could not be checked.',
      );
    }
    return shell;
  }

  ClientShell? _shell(String body) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is! Map<String, dynamic> || decoded['configured'] is! bool) {
        return null;
      }
      final reachable = decoded['reachable'];
      final server = decoded['server'];
      final mode = decoded['mode'];
      final message = decoded['message'];
      return ClientShell(
        configured: decoded['configured'] as bool,
        server: server is String ? server : null,
        mode: mode is String ? mode : null,
        reachable: reachable is bool ? reachable : null,
        message: message is String ? message : null,
      );
    } catch (_) {
      return null;
    }
  }

  Future<DiagnosticsReport> diagnostics(String token) async {
    final http.Response response;
    try {
      response = await client
          .get(
            baseUri.resolve('/diagnostics'),
            headers: {
              'authorization': 'Bearer $token',
              if (clientBuild.isNotEmpty) 'x-zoom-client': clientBuild,
            },
          )
          .timeout(timeout);
    } on TimeoutException {
      return const DiagnosticsReport(
        message: 'The service did not answer in time.',
      );
    } on http.ClientException {
      return const DiagnosticsReport(message: 'The service is not running.');
    }
    if (response.statusCode == 401) {
      return const DiagnosticsReport(
        message: 'Sign in again to see the service details.',
      );
    }
    if (response.statusCode == 404) {
      return const DiagnosticsReport(
        message: 'The running service is older than this application and reports no diagnostics.',
      );
    }
    final decoded = response.statusCode == 200 ? _map(response.body) : null;
    if (decoded == null) {
      return const DiagnosticsReport(
        message: 'The service returned an unexpected response.',
      );
    }
    return DiagnosticsReport(data: decoded);
  }

  Map<String, dynamic>? _map(String body) {
    try {
      final decoded = jsonDecode(body);
      return decoded is Map<String, dynamic> ? decoded : null;
    } on FormatException {
      return null;
    }
  }

  Future<EndpointStatus> _check(Uri uri) async {
    final http.Response response;
    try {
      response = await client.get(uri).timeout(timeout);
    } on TimeoutException {
      return EndpointStatus.timedOut;
    } on http.ClientException {
      return EndpointStatus.unavailable;
    }

    if (response.statusCode == 200) {
      return _statusOk(response.body)
          ? EndpointStatus.connected
          : EndpointStatus.invalid;
    }
    if (response.statusCode == 503) {
      return EndpointStatus.unavailable;
    }
    return EndpointStatus.invalid;
  }

  bool _statusOk(String body) {
    try {
      final decoded = jsonDecode(body);
      return decoded is Map<String, dynamic> && decoded['status'] == 'ok';
    } on FormatException {
      return false;
    }
  }
}
