import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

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
