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

  testWidgets('saving and editing an adjustment keep the dirty state', (
    tester,
  ) async {
    var saves = 0;
    final client = MockClient((request) async {
      if ((request.method == 'POST' || request.method == 'PUT') &&
          request.url.path.contains('/journals')) {
        saves += 1;
        if (saves > 1) {
          return http.Response(
            jsonEncode({'message': 'The journal is incomplete.'}),
            422,
          );
        }
        return http.Response(jsonEncode(_draftJson('Rent accrual')), 200);
      }
      if (request.url.path.endsWith('/journals')) {
        return http.Response(jsonEncode({'journals': []}), 200);
      }
      if (request.url.path.endsWith('/accounts')) {
        return http.Response(jsonEncode({'accounts': []}), 200);
      }
      return http.Response(jsonEncode({'periods': []}), 200);
    });
    final work = UnsavedWork();
    await tester.pumpWidget(
      MaterialApp(
        home: UnsavedWorkScope(
          work: work,
          child: JournalsScreen(
            api: LedgerApi(
              client: client,
              baseUri: Uri.parse('http://127.0.0.1:8080'),
            ),
            token: 'memory-token',
            companyId: 'company-a',
            companyName: 'Test Company A',
            role: 'accountant',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('New adjustment'));
    await tester.pumpAndSettle();
    expect(work.any, isTrue);

    await tester.enterText(
      find.widgetWithText(TextField, 'Description').first,
      'Rent accrual',
    );
    await tester.pump();
    expect(work.any, isTrue);

    await tester.ensureVisible(find.text('Save draft'));
    await tester.tap(find.text('Save draft'));
    await tester.pumpAndSettle();
    expect(saves, 1);
    expect(work.any, isFalse);
    expect(find.text('Rent accrual'), findsWidgets);

    await tester.enterText(
      find.widgetWithText(TextField, 'Description').first,
      'Rent accrual extra',
    );
    await tester.pump();
    expect(work.any, isTrue);

    await tester.ensureVisible(find.text('Save draft'));
    await tester.tap(find.text('Save draft'));
    await tester.pumpAndSettle();
    expect(find.text('The journal is incomplete.'), findsOneWidget);
    expect(find.text('Rent accrual extra'), findsWidgets);
    expect(work.any, isTrue);

    await tester.ensureVisible(find.text('Back to list'));
    await tester.tap(find.text('Back to list'));
    await tester.pumpAndSettle();
    expect(find.text('Unsaved adjustment'), findsOneWidget);
    await tester.tap(find.byKey(const Key('keep-unsaved-work')));
    await tester.pumpAndSettle();
    expect(find.text('Save draft'), findsOneWidget);
    expect(find.text('Rent accrual extra'), findsWidgets);
    expect(work.any, isTrue);

    await tester.ensureVisible(find.text('Back to list'));
    await tester.tap(find.text('Back to list'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('discard-unsaved-work')));
    await tester.pumpAndSettle();
    expect(find.text('New adjustment'), findsOneWidget);
    expect(work.any, isFalse);
  });

  testWidgets('an opened draft stays clean until it is edited', (tester) async {
    final client = MockClient((request) async {
      if (request.url.path.endsWith('/journals/journal-1')) {
        return http.Response(jsonEncode(_draftJson('Opening accrual')), 200);
      }
      if (request.url.path.endsWith('/journals')) {
        return http.Response(
          jsonEncode({
            'journals': [
              {
                'id': 'journal-1',
                'accounting_date': '2026-11-01',
                'description': 'Opening accrual',
                'state': 'draft',
                'posted_number': null,
              },
            ],
          }),
          200,
        );
      }
      if (request.url.path.endsWith('/accounts')) {
        return http.Response(jsonEncode({'accounts': []}), 200);
      }
      return http.Response(jsonEncode({'periods': []}), 200);
    });
    final work = UnsavedWork();
    await tester.pumpWidget(
      MaterialApp(
        home: UnsavedWorkScope(
          work: work,
          child: JournalsScreen(
            api: LedgerApi(
              client: client,
              baseUri: Uri.parse('http://127.0.0.1:8080'),
            ),
            token: 'memory-token',
            companyId: 'company-a',
            companyName: 'Test Company A',
            role: 'accountant',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Opening accrual'));
    await tester.pumpAndSettle();
    expect(find.text('Save draft'), findsOneWidget);
    expect(work.any, isFalse);

    await tester.enterText(
      find.widgetWithText(TextField, 'Description').first,
      'Opening accrual revised',
    );
    await tester.pump();
    expect(work.any, isTrue);
  });

  testWidgets('a date preset loads that range without Apply filters', (
    tester,
  ) async {
    final queries = <String>[];
    final client = MockClient((request) async {
      if (request.url.path.endsWith('/journals')) {
        queries.add(request.url.query);
        return http.Response(jsonEncode({'journals': []}), 200);
      }
      return http.Response(jsonEncode({'periods': []}), 200);
    });
    await tester.pumpWidget(
      MaterialApp(
        home: JournalsScreen(
          api: LedgerApi(
            client: client,
            baseUri: Uri.parse('http://127.0.0.1:8080'),
          ),
          token: 'memory-token',
          companyId: 'company-a',
          companyName: 'Test Company A',
          role: 'accountant',
        ),
      ),
    );
    await tester.pumpAndSettle();
    final loaded = queries.length;

    await tester.tap(find.text('Yesterday'));
    await tester.pumpAndSettle();

    final today = DateTime.now();
    final day = DateTime(today.year, today.month, today.day);
    final yesterday = dateToApi(day.subtract(const Duration(days: 1)));
    expect(queries.length, loaded + 1);
    expect(queries.last, contains('from=$yesterday'));
    expect(queries.last, contains('to=$yesterday'));

    await tester.enterText(find.widgetWithText(TextField, 'End Date'), '01/11/2026');
    await tester.pumpAndSettle();
    expect(queries.length, loaded + 1);

    await tester.tap(find.text('Apply filters'));
    await tester.pumpAndSettle();
    expect(queries.length, loaded + 2);
    expect(queries.last, contains('from=$yesterday'));
    expect(queries.last, contains('to=2026-11-01'));
  });
}

Map<String, Object?> _draftJson(String description) {
  return {
    'id': 'journal-1',
    'accounting_date': '2026-11-01',
    'description': description,
    'reference': null,
    'state': 'draft',
    'version': 1,
    'posted_number': null,
    'reversal_of_journal_id': null,
    'reversed_by_journal_id': null,
    'reversal_reason': null,
    'debit_total': '0.000',
    'credit_total': '0.000',
    'lines': [
      {
        'account_id': 'account-1',
        'account_code': '1000',
        'account_name': 'Cash',
        'description': '',
        'debit': '0.000',
        'credit': '0.000',
        'account_active': true,
      },
      {
        'account_id': 'account-2',
        'account_code': '4000',
        'account_name': 'Sales',
        'description': '',
        'debit': '0.000',
        'credit': '0.000',
        'account_active': true,
      },
    ],
  };
}
