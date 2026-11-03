import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zoom_accounting/books_screen.dart';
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
    await tester.ensureVisible(find.byKey(const Key('books-run')));
    await tester.tap(find.byKey(const Key('books-run')));
    await tester.pumpAndSettle();
    expect(find.text('The information could not be loaded.'), findsOneWidget);
    expect(find.byKey(const Key('books-totals')), findsNothing);

    await tester.ensureVisible(find.byKey(const Key('books-retry')));
    await tester.tap(find.byKey(const Key('books-retry')));
    await tester.pumpAndSettle();
    expect(find.text('100.000'), findsWidgets);
    expect(find.byKey(const Key('books-totals')), findsOneWidget);
    expect(find.byKey(const Key('books-excel')), findsOneWidget);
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
    expect(String.fromCharCodes(bytes.take(2)), 'PK');
  });
}
