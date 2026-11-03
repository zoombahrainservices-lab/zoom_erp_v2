import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zoom_accounting/date_fields.dart';
import 'package:zoom_accounting/journals_screen.dart';
import 'package:zoom_accounting/ledger_api.dart';
import 'package:zoom_accounting/work_context.dart';

void main() {
  test('calendar dates stay on the selected day', () {
    final date = DateTime(2026, 11, 2);
    expect(dateToApi(date), '2026-11-02');
    expect(dateToDisplay(date), '02/11/2026');
    expect(dateFromApi('2026-11-02'), date);
  });

  testWidgets('a failed journal list is separate from an empty list', (
    tester,
  ) async {
    var journalCalls = 0;
    final client = MockClient((request) async {
      if (request.url.path.endsWith('/journals')) {
        journalCalls += 1;
        if (journalCalls == 1) {
          return http.Response(
            jsonEncode({'error': 'database_unavailable'}),
            503,
          );
        }
        return http.Response(jsonEncode({'journals': []}), 200);
      }
      return http.Response(jsonEncode({'periods': []}), 200);
    });
    final api = LedgerApi(
      client: client,
      baseUri: Uri.parse('http://127.0.0.1:8080'),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: JournalsScreen(
          api: api,
          token: 'memory-token',
          companyId: 'company-a',
          companyName: 'Test Company A',
          role: 'accountant',
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('The information could not be loaded.'), findsOneWidget);
    expect(
      find.text('The result is uncertain. Retry the same action.'),
      findsNothing,
    );
    expect(find.byKey(const Key('journals-empty')), findsNothing);

    await tester.tap(find.byKey(const Key('journal-retry')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('journals-empty')), findsOneWidget);
    expect(find.text('The information could not be loaded.'), findsNothing);
  });

  testWidgets('an open adjustment is reported as unsaved work', (tester) async {
    final client = MockClient((request) async {
      if (request.url.path.endsWith('/journals')) {
        return http.Response(jsonEncode({'journals': []}), 200);
      }
      if (request.url.path.endsWith('/accounts')) {
        return http.Response(jsonEncode({'accounts': []}), 200);
      }
      return http.Response(jsonEncode({'periods': []}), 200);
    });
    final api = LedgerApi(
      client: client,
      baseUri: Uri.parse('http://127.0.0.1:8080'),
    );
    final work = UnsavedWork();

    await tester.pumpWidget(
      MaterialApp(
        home: UnsavedWorkScope(
          work: work,
          child: JournalsScreen(
            api: api,
            token: 'memory-token',
            companyId: 'company-a',
            companyName: 'Test Company A',
            role: 'accountant',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(work.any, isFalse);

    await tester.tap(find.text('New adjustment'));
    await tester.pumpAndSettle();
    expect(work.any, isTrue);

    await tester.pumpWidget(const MaterialApp(home: SizedBox()));
    expect(work.any, isFalse);
  });
}
