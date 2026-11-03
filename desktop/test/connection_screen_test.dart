import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zoom_accounting/connection_api.dart';
import 'package:zoom_accounting/connection_screen.dart';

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
