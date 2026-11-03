import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zoom_accounting/connection_api.dart';

void main() {
  final baseUri = Uri.parse('http://127.0.0.1:8080');

  test(
    'reports backend and database connected on successful responses',
    () async {
      final api = ConnectionApi(
        client: MockClient((request) async {
          return http.Response(
            '{"status":"ok"}',
            200,
            headers: {'content-type': 'application/json'},
          );
        }),
        baseUri: baseUri,
      );

      final report = await api.check();

      expect(report.backend.kind, EndpointKind.connected);
      expect(report.database.kind, EndpointKind.connected);
    },
  );

  test('reports database unavailable when db-health returns 503', () async {
    final api = ConnectionApi(
      client: MockClient((request) async {
        if (request.url.path == '/db-health') {
          return http.Response('{"error":"database_unavailable"}', 503);
        }
        return http.Response('{"status":"ok"}', 200);
      }),
      baseUri: baseUri,
    );

    final report = await api.check();

    expect(report.backend.kind, EndpointKind.connected);
    expect(report.database.kind, EndpointKind.unavailable);
  });

  test('reports unavailable when the connection fails', () async {
    final api = ConnectionApi(
      client: MockClient((request) async {
        throw http.ClientException('connection refused', request.url);
      }),
      baseUri: baseUri,
    );

    final report = await api.check();

    expect(report.backend.kind, EndpointKind.unavailable);
    expect(report.database.kind, EndpointKind.unavailable);
  });

  test('reports timed out when a response is not received in time', () async {
    final gate = Completer<http.Response>();
    final api = ConnectionApi(
      client: MockClient((request) => gate.future),
      baseUri: baseUri,
      timeout: const Duration(milliseconds: 30),
    );

    final report = await api.check();

    expect(report.backend.kind, EndpointKind.timedOut);
    expect(report.database.kind, EndpointKind.timedOut);
    gate.complete(http.Response('{"status":"ok"}', 200));
  });

  test(
    'reports an unexpected response when success JSON is malformed',
    () async {
      final api = ConnectionApi(
        client: MockClient((request) async => http.Response('not-json', 200)),
        baseUri: baseUri,
      );

      final report = await api.check();

      expect(report.backend.kind, EndpointKind.invalid);
      expect(report.database.kind, EndpointKind.invalid);
    },
  );
}
