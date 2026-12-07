import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zoom_accounting/books_screen.dart';
import 'package:zoom_accounting/business_results_screen.dart';
import 'package:zoom_accounting/date_fields.dart';
import 'package:zoom_accounting/ledger_api.dart';
import 'package:zoom_accounting/list_report_pdf.dart';
import 'package:zoom_accounting/report_excel.dart';

void main() {
  testWidgets('profit report distinguishes unmapped VAT from posted zero', (
    tester,
  ) async {
    String? input;
    final client = MockClient(
      (_) async => http.Response(
        jsonEncode({
          'net_profit': '60.000',
          'vat_summary': {
            'output_vat': '10.000',
            'recoverable_input_vat': input,
            'net_movement': input == null ? null : '10.000',
          },
        }),
        200,
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: BooksScreen(
              api: LedgerApi(
                client: client,
                baseUri: Uri.parse('http://localhost'),
              ),
              token: 'test',
              companyId: 'company-a',
              companyName: 'Test',
              initialReport: 'Profit and loss',
            ),
          ),
        ),
      ),
    );
    await tester.enterText(find.byType(TextField).at(0), '01/01/2026');
    await tester.enterText(find.byType(TextField).at(1), '31/10/2026');
    final run = find.byKey(const Key('books-run'));
    await tester.ensureVisible(run);
    await tester.tap(run);
    await tester.pumpAndSettle();
    expect(
      find.text('VAT for the period (not income or expense)'),
      findsOneWidget,
    );
    expect(find.text('Net VAT movement for the period'), findsOneWidget);
    expect(find.text('10.000'), findsOneWidget);
    expect(find.text('Unavailable'), findsNWidgets(2));
    final warning = find.text('Unavailable — VAT account mapping incomplete');
    expect(warning, findsOneWidget);

    input = '0.000';
    await tester.tap(run);
    await tester.pumpAndSettle();
    expect(warning, findsNothing);
    expect(find.text('0.000'), findsOneWidget);
    expect(find.text('10.000'), findsNWidgets(2));
  });

  testWidgets('profit report shows what makes up each total beside the '
      'previous period, grouping thousands', (tester) async {
    final client = MockClient(
      (_) async => http.Response(
        jsonEncode({
          'from': '2026-01-01',
          'to': '2026-12-31',
          'compare_from': '2025-01-01',
          'compare_to': '2025-12-31',
          'revenue': '176291.600',
          'cost_of_sales': '0.000',
          'gross_profit': '176291.600',
          'gross_margin': null,
          'operating_expenses': '12125.507',
          'operating_profit': '164166.093',
          'other_income': '0.000',
          'other_expenses': '1650.000',
          'finance_costs': '0.000',
          'income_tax': '0.000',
          'net_profit': '162516.093',
          'total_income': '176291.600',
          'total_expenses': '13775.507',
          'net_margin': '92.19',
          'comparative_net_profit': '1900.000',
          'comparative': {
            'revenue': '1900.000',
            'cost_of_sales': '0.000',
            'gross_profit': '1900.000',
            'gross_margin': null,
            'operating_expenses': '0.000',
            'operating_profit': '1900.000',
            'other_income': '0.000',
            'other_expenses': '0.000',
            'finance_costs': '0.000',
            'income_tax': '0.000',
            'net_profit': '1900.000',
            'net_margin': '100.00',
          },
          'breakdown': [
            {
              'section': 'revenue',
              'label': 'Zoom Real Estate',
              'amount': '176291.600',
              'comparative': '1900.000',
            },
            {
              'section': 'operating_expense',
              'label': 'EDAMAH',
              'amount': '10000.000',
              'comparative': '0.000',
            },
            {
              'section': 'operating_expense',
              'label': 'GOSI',
              'amount': '2125.507',
              'comparative': '0.000',
            },
            {
              'section': 'other_expense',
              'label': 'Bank fees',
              'amount': '1650.000',
              'comparative': '0.000',
            },
          ],
          'vat_summary': {
            'output_vat': '17629.160',
            'recoverable_input_vat': '0.000',
            'net_movement': '17629.160',
          },
          'gross_totals': {
            'sales_incl_vat': '196120.760',
            'credit_notes_incl_vat': '2200.000',
            'net_sales_incl_vat': '193920.760',
            'purchases_incl_vat': '13775.507',
            'vat_settled': '925.180',
          },
          'lines': [
            {
              'code': '4000',
              'name': 'Sales Revenue',
              'category': 'revenue',
              'amount': '176291.600',
            },
            {
              'code': '6000',
              'name': 'Operating Expenses',
              'category': 'operating_expense',
              'amount': '12125.507',
            },
            {
              'code': '7100',
              'name': 'Other Expenses',
              'category': 'other_expense',
              'amount': '1650.000',
            },
          ],
          'notices': ['No direct costs are posted in these dates.'],
        }),
        200,
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: BooksScreen(
              api: LedgerApi(
                client: client,
                baseUri: Uri.parse('http://localhost'),
              ),
              token: 'test',
              companyId: 'company-a',
              companyName: 'Test',
              initialReport: 'Profit and loss',
            ),
          ),
        ),
      ),
    );
    await tester.enterText(find.byType(TextField).at(0), '01/01/2026');
    await tester.enterText(find.byType(TextField).at(1), '31/12/2026');
    final run = find.byKey(const Key('books-run'));
    await tester.ensureVisible(run);
    await tester.tap(run);
    await tester.pumpAndSettle();
    // A calendar year is headed by the year, beside the previous one; the
    // table under the statement is headed by the year too.
    expect(find.text('2026'), findsNWidgets(2));
    expect(find.text('2025'), findsOneWidget);
    // It opens with what makes up each total: revenue by business line,
    // expenses by category, each with its total.
    expect(find.text('      Zoom Real Estate'), findsOneWidget);
    expect(find.text('Total revenue'), findsOneWidget);
    // The line, the revenue total and gross profit share one figure.
    expect(find.text('176,291.600'), findsNWidgets(3));
    expect(find.text('      EDAMAH'), findsOneWidget);
    expect(find.text('10,000.000'), findsOneWidget);
    expect(find.text('      GOSI'), findsOneWidget);
    expect(find.text('Total operating expenses'), findsOneWidget);
    expect(find.text('12,125.507'), findsOneWidget);
    expect(find.text('      Bank fees'), findsOneWidget);
    expect(find.text('Total other expenses'), findsOneWidget);
    expect(find.text('1,650.000'), findsNWidgets(2));
    expect(find.text('162,516.093'), findsOneWidget);
    // The previous period's figures sit in their own column.
    expect(find.text('1,900.000'), findsNWidgets(5));
    // Net profit is the statement's last row; margins and VAT follow in a
    // separate table that is not part of profit.
    expect(
      find.text('Totals including VAT and margins (not part of profit)'),
      findsOneWidget,
    );
    expect(
      tester.getTopLeft(find.byKey(const Key('books-totals'))).dy,
      lessThan(tester.getTopLeft(find.text('Sales including VAT')).dy),
    );
    expect(find.text('196,120.760'), findsOneWidget);
    expect(find.text('2,200.000'), findsOneWidget);
    expect(find.text('193,920.760'), findsOneWidget);
    expect(find.text('13,775.507'), findsOneWidget);
    expect(find.text('925.180'), findsOneWidget);
    expect(find.text('92.19%'), findsOneWidget);
    // No gross margin without direct costs; the server's notice says why.
    expect(find.text('—'), findsOneWidget);
    expect(
      find.text('No direct costs are posted in these dates.'),
      findsOneWidget,
    );
    expect(find.text('Direct costs (cost of sales)'), findsOneWidget);
    // Nothing posted in either period: no section.
    expect(find.text('Finance costs'), findsNothing);
    expect(find.text('Income tax'), findsNothing);
    expect(find.text('Other income'), findsNothing);
    expect(find.text('17,629.160'), findsNWidgets(2));
    expect(find.text('176291.600'), findsNothing);
    expect(find.textContaining('6000'), findsNothing);

    // The summary view keeps the totals only.
    final detail = find.byKey(const Key('books-profit-detail'));
    await tester.ensureVisible(detail);
    await tester.tap(detail);
    await tester.pumpAndSettle();
    expect(find.text('      EDAMAH'), findsNothing);
    expect(find.text('Total operating expenses'), findsNothing);
    expect(find.text('12,125.507'), findsOneWidget);
    expect(find.text('Other expenses'), findsOneWidget);
    expect(find.text('176,291.600'), findsNWidgets(2));
  });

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
        matching: find.textContaining('Receivable'),
      ),
      findsOneWidget,
    );
  });

  test('a report range rejects a missing or reversed date', () {
    expect(validateReportRange('', ''), 'Enter a start date and an end date.');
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
          'Sales Revenue',
          '0.000',
          '1111.000',
        ],
      ],
      amountFrom: 3,
    );
    final text = String.fromCharCodes(bytes);
    expect(text, contains('Sales Revenue'));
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

  test('a report pdf prints a further table under the statement', () async {
    final plain = await buildListReportPdf(
      title: 'Profit and loss',
      companyName: 'Test',
      details: const [],
      headers: const ['Item', '2026'],
      rows: const [
        ['Net profit', '1,012.824'],
      ],
      amountFrom: 1,
    );
    final withNotes = await buildListReportPdf(
      title: 'Profit and loss',
      companyName: 'Test',
      details: const [],
      headers: const ['Item', '2026'],
      rows: const [
        ['Net profit', '1,012.824'],
      ],
      amountFrom: 1,
      sections: const [
        ListReportSection(
          title: 'Totals including VAT and margins (not part of profit)',
          headers: ['Item', '2026'],
          rows: [
            ['Net sales including VAT', '284,091.538'],
            ['Unavailable — VAT account mapping incomplete', ''],
          ],
          amountFrom: 1,
          boldRows: {0},
        ),
      ],
    );
    expect(String.fromCharCodes(withNotes.take(5)), '%PDF-');
    expect(withNotes.length, greaterThan(plain.length));
  });
}
