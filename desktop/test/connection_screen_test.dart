import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zoom_accounting/connection_api.dart';
import 'package:zoom_accounting/connection_screen.dart';
import 'package:zoom_accounting/date_fields.dart';

void main() {
  testWidgets('shows successful connection results from the API', (
    tester,
  ) async {
    final api = ConnectionApi(
      client: MockClient(
        (request) async => http.Response('{"status":"ok"}', 200),
      ),
      baseUri: Uri.parse('http://127.0.0.1:8080'),
    );

    await tester.pumpWidget(MaterialApp(home: ConnectionScreen(api: api)));
    expect(find.text('Zoom Accounting'), findsOneWidget);
    expect(find.text('Not checked'), findsNWidgets(2));
    expect(find.text('Last check: Not yet'), findsOneWidget);

    await tester.tap(find.byKey(const Key('check-connection')));
    await tester.pumpAndSettle();

    expect(find.text('Connected'), findsNWidgets(2));
    expect(find.textContaining('Last check: 20'), findsOneWidget);
    expect(find.text('Check connection'), findsOneWidget);
  });

  testWidgets('shows failure and does not start a second check', (
    tester,
  ) async {
    var calls = 0;
    final gate = Completer<http.Response>();
    final api = ConnectionApi(
      client: MockClient((request) {
        calls += 1;
        return gate.future;
      }),
      baseUri: Uri.parse('http://127.0.0.1:8080'),
      timeout: const Duration(milliseconds: 40),
    );

    await tester.pumpWidget(MaterialApp(home: ConnectionScreen(api: api)));
    await tester.tap(find.byKey(const Key('check-connection')));
    await tester.pump();

    final button = tester.widget<FilledButton>(
      find.byKey(const Key('check-connection')),
    );
    expect(button.onPressed, isNull);
    expect(calls, 2);

    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('Timed out'), findsNWidgets(2));

    gate.complete(http.Response('{"status":"ok"}', 200));
    await tester.pump();
  });

  testWidgets('signed in, About shows the service build and schema', (
    tester,
  ) async {
    final paths = <String>[];
    final api = ConnectionApi(
      client: MockClient((request) async {
        paths.add(request.url.path);
        if (request.url.path == '/diagnostics') {
          expect(request.headers['authorization'], 'Bearer memory-token');
          return http.Response(
            jsonEncode({
              'api': {
                'build': '0.1.0+abc1234567-0123456789ab',
                'built_at': '2026-11-05T09:00:00Z',
                'version': '0.1.0',
                'uptime_seconds': 7380,
              },
              'environment': 'business',
              'database': {
                'status': 'ok',
                'name': 'zoom_accounting',
                'schema': {
                  'status': 'api_older',
                  'applied_version': 27,
                  'expected_version': 26,
                  'unknown': [27],
                },
              },
              'access': {
                'listening': 'loopback',
                'via_cloudflare': true,
                'forwarded': true,
              },
            }),
            200,
          );
        }
        return http.Response('{"status":"ok"}', 200);
      }),
      baseUri: Uri.parse('https://books.example.test'),
    );
    tester.view.physicalSize = const Size(900, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: ConnectionScreen(
          api: api,
          token: 'memory-token',
          web: true,
          page: Uri.parse('https://books.example.test/'),
        ),
      ),
    );
    expect(
      find.textContaining('Sign in and check the connection'),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const Key('check-connection')));
    await tester.pumpAndSettle();

    expect(paths, containsAll(['/health', '/db-health', '/diagnostics']));
    expect(
      find.textContaining('0.1.0+abc1234567-0123456789ab, built'),
      findsOneWidget,
    );
    expect(find.text('zoom_accounting, reachable'), findsOneWidget);
    expect(
      find.textContaining('The service is older than the database'),
      findsOneWidget,
    );
    expect(
      find.text(
        'External. The page was opened from books.example.test and reached the service through Cloudflare.',
      ),
      findsOneWidget,
    );
    expect(find.text('This computer only'), findsOneWidget);
    expect(find.textContaining('(2 h 3 min)'), findsOneWidget);
  });

  test('About rows without a session name what is missing', () {
    final rows = aboutRows(
      baseUri: Uri.parse('http://127.0.0.1:8080'),
      web: false,
      page: Uri.parse('file:///'),
      build: '',
    );
    expect(
      rows,
      contains(('Application build', 'Development run without a build id')),
    );
    expect(
      rows,
      contains((
        'Access',
        'This computer. The application calls the service directly.',
      )),
    );
    expect(rows.map((row) => row.$1), isNot(contains('Service build')));

    final stamped = aboutRows(
      baseUri: Uri.parse('http://127.0.0.1:8080'),
      web: true,
      page: Uri.parse('http://127.0.0.1:8090/'),
      report: const DiagnosticsReport(
        message: 'Sign in again to see the service details.',
      ),
      build: '1.0.0+1+abc-def',
      builtAt: '2026-11-05T09:00:00Z',
    );
    expect(
      stamped.first.$2,
      '1.0.0+1+abc-def, built ${instantToDisplay('2026-11-05T09:00:00Z')}',
    );
    expect(
      stamped,
      contains((
        'Access',
        'This computer. The page was opened from 127.0.0.1.',
      )),
    );
    expect(stamped.last, (
      'Service details',
      'Sign in again to see the service details.',
    ));
  });

  test('schema summaries say which side is out of date', () {
    expect(
      schemaSummary({
        'status': 'current',
        'applied_version': 26,
        'expected_version': 26,
      }),
      'Migration 26. Matches this service.',
    );
    expect(
      schemaSummary({
        'status': 'pending',
        'applied_version': 24,
        'expected_version': 26,
        'pending': [25, 26],
      }),
      contains('not yet applied: 25, 26'),
    );
    expect(
      schemaSummary({'status': 'unreadable'}),
      contains('could not be read'),
    );
  });

  testWidgets('does not update the screen after it is removed', (tester) async {
    final gate = Completer<http.Response>();
    final api = ConnectionApi(
      client: MockClient((request) => gate.future),
      baseUri: Uri.parse('http://127.0.0.1:8080'),
      timeout: const Duration(milliseconds: 30),
    );

    await tester.pumpWidget(MaterialApp(home: ConnectionScreen(api: api)));
    await tester.tap(find.byKey(const Key('check-connection')));
    await tester.pump();
    await tester.pumpWidget(const SizedBox.shrink());
    gate.complete(http.Response('{"status":"ok"}', 200));
    await tester.pump(const Duration(milliseconds: 50));

    expect(tester.takeException(), isNull);
  });
}
