import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zoom_accounting/books_screen.dart';
import 'package:zoom_accounting/business_results_screen.dart';
import 'package:zoom_accounting/date_fields.dart';
import 'package:zoom_accounting/ledger_api.dart';
import 'package:zoom_accounting/report_excel.dart';

void main() {
  testWidgets('a failed books request does not show an empty total', (
    tester,
  ) async {
    var calls = 0;
    final client = MockClient((request) async {
      calls += 1;
      if (calls == 1) {
        return http.Response(
          jsonEncode({'error': 'database_unavailable'}),
          503,
        );
      }
      return http.Response(
        jsonEncode({
          'from': '2026-01-01',
          'to': '2026-01-31',
          'basis': 'Posted journals only.',
          'debit_total': '100.000',
          'credit_total': '100.000',
          'journals': [
            {
              'accounting_date': '2026-01-15',
              'posted_number': 1,
              'description': 'Opening balance',
              'lines': [
                {
                  'account_code': '1000',
                  'account_name': 'Cash',
                  'debit': '100.000',
                  'credit': '0.000',
                },
              ],
            },
          ],
        }),
        200,
      );
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: BooksScreen(
              api: LedgerApi(
                client: client,
                baseUri: Uri.parse('http://127.0.0.1:8080'),
              ),
              token: 'memory-token',
              companyId: 'company-a',
              companyName: 'Test Company A',
            ),
          ),
        ),
      ),
    );
    await tester.enterText(find.byType(TextField).at(0), '01/01/2026');
    await tester.enterText(find.byType(TextField).at(1), '31/01/2026');
    await tester.ensureVisible(find.byKey(const Key('books-run')));
    await tester.tap(find.byKey(const Key('books-run')));
    await tester.pumpAndSettle();
    expect(find.text('The information could not be loaded.'), findsOneWidget);
    expect(find.byKey(const Key('books-totals')), findsNothing);

    await tester.ensureVisible(find.byKey(const Key('books-retry')));
    await tester.tap(find.byKey(const Key('books-retry')));
    await tester.pumpAndSettle();
    expect(find.text('100.000'), findsWidgets);
    expect(find.byKey(const Key('report-chart')), findsOneWidget);
    expect(find.text('Graph'), findsOneWidget);
    expect(find.byKey(const Key('books-totals')), findsOneWidget);
    expect(find.byKey(const Key('books-excel')), findsOneWidget);
  });

  testWidgets('a reconciliation itemizes differences and opens the journal', (
    tester,
  ) async {
    final requested = <String>[];
    final client = MockClient((request) async {
      requested.add(request.url.toString());
      if (request.url.path.endsWith('/journals/journal-7')) {
        return http.Response(
          jsonEncode({
            'id': 'journal-7',
            'accounting_date': '2026-07-01',
            'description': 'Manual receivable adjustment',
            'state': 'posted',
            'version': 2,
            'posted_number': 7,
            'lines': [
              {
                'account_id': 'ar',
                'account_code': '1100',
                'account_name': 'Receivable',
                'debit': '5.000',
                'credit': '0.000',
              },
              {
                'account_id': 'sales',
                'account_code': '4000',
                'account_name': 'Sales',
                'debit': '0.000',
                'credit': '5.000',
              },
            ],
          }),
          200,
        );
      }
      return http.Response(
        jsonEncode({
          'ledger': 'receivables',
          'as_of': '2026-07-01',
          'control_account_code': '1100',
          'control_account_name': 'Receivable',
          'control_balance': '163.000',
          'subledger_balance': '158.000',
          'difference': '5.000',
          'explained_difference': '5.000',
          'unexplained_difference': '0.000',
          'open_documents': '158.000',
          'available_credits': '0.000',
          'unapplied_payments': '0.000',
          'breakdown_difference': '0.000',
          'components': [
            {
              'kind': 'invoice',
              'label': 'Customer invoices',
              'count': 4,
              'subledger': '370.000',
              'ledger': '370.000',
            },
          ],
          'differences': [
            {
              'category': 'manual_journal',
              'explanation': 'Manual journal on the control account. It names no customer or supplier.',
              'amount': '5.000',
              'journal_id': 'journal-7',
              'journal_number': 7,
              'accounting_date': '2026-07-01',
              'description': 'Manual receivable adjustment',
            },
          ],
          'parties': [
            {
              'organization_id': 'customer-1',
              'name': 'Corrections Customer',
              'open_documents': '158.000',
              'available_credits': '0.000',
              'unapplied_payments': '0.000',
              'net_balance': '158.000',
              'ledger_balance': '158.000',
            },
          ],
          'basis': 'Nothing is posted to remove a difference.',
          'scope': {
            'kind': 'vertical',
            'complete': false,
            'note': 'One vertical only. This is not a complete set of company statements.',
          },
        }),
        200,
      );
    });
    await tester.binding.setSurfaceSize(const Size(1400, 1600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: BooksScreen(
              api: LedgerApi(
                client: client,
                baseUri: Uri.parse('http://127.0.0.1:8080'),
              ),
              token: 'memory-token',
              companyId: 'company-a',
              companyName: 'Test Company A',
              initialReport: 'Receivables reconciliation',
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.enterText(find.byType(TextField).first, '01/07/2026');
    await tester.tap(find.byKey(const Key('books-run')));
    await tester.pumpAndSettle();

    expect(
      requested.single,
      contains('reports/receivables-control?as_of=2026-07-01'),
    );
    expect(find.text('163.000'), findsOneWidget);
    expect(find.byKey(const Key('books-unexplained')), findsOneWidget);
    expect(find.byKey(const Key('books-scope-note')), findsOneWidget);
    expect(
      find.textContaining('Manual journal on the control account'),
      findsOneWidget,
    );
    expect(find.text('Corrections Customer'), findsOneWidget);

    await tester.tap(find.textContaining('Journal 7'));
    await tester.pumpAndSettle();
    expect(requested.last, endsWith('/companies/company-a/journals/journal-7'));
    expect(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.textContaining('1100 Receivable'),
      ),
      findsOneWidget,
    );
  });

  test('a report range rejects a missing or reversed date', () {
    expect(
      validateReportRange('', ''),
      'Enter a start date and an end date.',
    );
    expect(
      validateReportRange('2026-02-02', '2026-02-01'),
      'The start date cannot be after the end date.',
    );
    expect(validateReportRange('2026-02-02', '2026-02-02'), isNull);
    expect(validateReportRange('', '2026-02-02', asOf: true), isNull);
  });

  test('a business results workbook matches the screen totals', () {
    final bytes = businessResultsWorkbook(
      companyName: 'Zoom',
      report: {
        'from': '2026-01-01',
        'to': '2026-01-31',
        'as_of': '2026-01-31',
        'profit_label': 'Attributed profit',
        'basis': 'Posted income and posted costs.',
        'group': {'badge': 'Activity', 'name': 'Office Rent'},
        'summary': {'posted_income': '60.000', 'posted_costs': '72.000'},
        'income': [
          {
            'accounting_date': '2026-01-10',
            'document_number': 'INV-1',
            'party_name': 'Jobs Customer',
            'description': 'Sale',
            'amount': '60.000',
          },
        ],
      },
    );
    final text = String.fromCharCodes(bytes);
    expect(text, contains('Office Rent'));
    expect(text, contains('60.000'));
    expect(text, contains('72.000'));
    expect(text, contains('2026-01-01'));
    expect(text, contains('As of Date'));
  });

  test('a report excel file contains the sales revenue line', () {
    final bytes = buildReportXlsx(
      sheetName: 'Day book',
      headers: const ['Date', 'Journal', 'Account', 'Debit', 'Credit'],
      rows: const [
        [
          '2026-11-03',
          '1  Sales invoice INV-1',
          '4000 Sales Revenue',
          '0.000',
          '1111.000',
        ],
      ],
      amountFrom: 3,
    );
    final text = String.fromCharCodes(bytes);
    expect(text, contains('4000 Sales Revenue'));
    expect(text, contains('1111.000'));
    expect(text, contains('FF065274'));
    expect(String.fromCharCodes(bytes.take(2)), 'PK');
  });

  test('a statement workbook has a title, balances, and an aging sheet', () {
    final bytes = buildPartyStatementXlsx(
      title: 'Supplier statement',
      companyName: 'Zoom Real Estate',
      partyLabel: 'Supplier',
      partyName: 'Gulf Supplies',
      from: '2026-01-01',
      to: '2026-11-04',
      opening: '0.000',
      closing: '110.000',
      lines: const [
        {
          'line_date': '2026-11-03',
          'kind': 'bill',
          'document_number': 'ZGC-REA-BIL-2026-000001',
          'description': 'Materials',
          'debit': '0.000',
          'credit': '110.000',
          'balance': '110.000',
        },
      ],
      balanceKey: 'balance',
      aging: const {
        'as_of': '2026-11-04',
        'current': '110.000',
        'days_1_30': '0.000',
        'days_31_60': '0.000',
        'days_61_90': '0.000',
        'days_over_90': '0.000',
        'outstanding_total': '110.000',
        'unallocated_payments': '0.000',
        'rows': [
          {
            'document_number': 'ZGC-REA-BIL-2026-000001',
            'supplier_name': 'Gulf Supplies',
            'document_date': '2026-11-03',
            'due_date': '2026-12-03',
            'total': '110.000',
            'outstanding': '110.000',
            'bucket': 'current',
          },
        ],
      },
    );
    final text = utf8.decode(bytes, allowMalformed: true);
    expect(text, contains('Supplier statement'));
    expect(text, contains('Gulf Supplies'));
    expect(text, contains('Balance carried forward'));
    expect(text, contains('ZGC-REA-BIL-2026-000001'));
    expect(text, contains('name="Aging"'));
    expect(text, contains('FF065274'));
  });
}
