import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zoom_accounting/banking_screen.dart';
import 'package:zoom_accounting/ledger_api.dart';

void main() {
  testWidgets('missing bank setup does not show a fake zero balance', (
    tester,
  ) async {
    final client = MockClient((request) async {
      if (request.url.path.endsWith('/bank-accounts')) {
        return http.Response(
          jsonEncode({
            'accounts': [],
            'complete': true,
            'note': 'Bank registers for the whole company.',
          }),
          200,
        );
      }
      if (request.url.path.endsWith('/eligible-accounts')) {
        return http.Response(jsonEncode({'accounts': []}), 200);
      }
      return http.Response(jsonEncode({'error': 'not_found'}), 404);
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: BankingScreen(
              ledger: LedgerApi(
                client: client,
                baseUri: Uri.parse('http://127.0.0.1:8080'),
              ),
              token: 'memory-token',
              companyId: 'company-a',
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('banking-empty')), findsOneWidget);
    expect(find.text('0.000'), findsNothing);
    expect(find.text('Save bank account'), findsOneWidget);
  });

  testWidgets(
    'internal transfer is the banking transaction and hides party fields',
    (tester) async {
      final methods = <String>[];
      final client = MockClient((request) async {
        methods.add(request.method);
        if (request.url.path.endsWith('/bank-accounts')) {
          return http.Response(
            jsonEncode({
              'accounts': [
                {
                  'id': 'bank-a',
                  'display_name': 'Operating',
                  'ledger_account_id': 'ledger-a',
                  'ledger_code': '1100',
                  'ledger_name': 'Bank A',
                  'bank_name': 'Bank A',
                  'account_number_masked': '****1',
                  'active': true,
                  'book_balance': '1000.000',
                  'latest_reconciled_statement_balance': null,
                  'unmatched_statement_count': '0',
                  'unmatched_statement_amount': '0.000',
                  'outstanding_deposits': '0.000',
                  'outstanding_payments': '0.000',
                },
              ],
              'complete': true,
              'note': 'Bank registers for the whole company.',
            }),
            200,
          );
        }
        if (request.url.path.endsWith('/eligible-accounts')) {
          return http.Response(
            jsonEncode({
              'accounts': [
                {'id': 'cash', 'code': '1000', 'name': 'Cash'},
              ],
            }),
            200,
          );
        }
        return http.Response(jsonEncode({'error': 'not_found'}), 404);
      });
      tester.view.physicalSize = const Size(1600, 2400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: BankingScreen(
                ledger: LedgerApi(
                  client: client,
                  baseUri: Uri.parse('http://127.0.0.1:8080'),
                ),
                token: 'memory-token',
                companyId: 'company-a',
                initialArea: 'Transactions',
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Add transaction'), findsOneWidget);
      expect(find.text('Internal transfer'), findsWidgets);
      expect(find.text('Source account'), findsOneWidget);
      expect(find.text('Destination account'), findsOneWidget);
      expect(
        find.textContaining('between its own cash and bank accounts'),
        findsOneWidget,
      );
      expect(find.text('Open customer receipts'), findsNothing);
      expect(find.text('Post transfer'), findsOneWidget);
      expect(methods.where((method) => method == 'POST'), isEmpty);

      await tester.tap(find.text('Internal transfer').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Customer receipt').last);
      await tester.pumpAndSettle();
      expect(find.text('Open customer receipts'), findsOneWidget);
      expect(find.text('Source account'), findsNothing);
      expect(find.text('Post transfer'), findsNothing);
      expect(methods.where((method) => method == 'POST'), isEmpty);
    },
  );

  testWidgets('a second bank creates its own ledger account', (tester) async {
    final posts = <String>[];
    final client = MockClient((request) async {
      if (request.method == 'POST') {
        posts.add(request.url.path);
      }
      if (request.method == 'POST' && request.url.path.endsWith('/accounts')) {
        return http.Response(
          jsonEncode({
            'id': 'ledger-1010',
            'code': '1010',
            'name': 'kgf',
            'account_type': 'asset',
            'reporting_category': 'asset',
            'active': true,
            'is_cash_equivalent': false,
          }),
          200,
        );
      }
      if (request.method == 'POST' &&
          request.url.path.endsWith('/bank-accounts')) {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        expect(body['ledger_account_id'], 'ledger-1010');
        return http.Response(jsonEncode({'id': 'bank-b'}), 200);
      }
      if (request.url.path.endsWith('/bank-accounts')) {
        return http.Response(
          jsonEncode({
            'accounts': [
              {
                'id': 'bank-a',
                'display_name': 'Cash',
                'ledger_account_id': 'ledger-1000',
                'ledger_code': '1000',
                'ledger_name': 'Cash',
                'bank_name': 'Cash',
                'account_number_masked': '****1',
                'active': true,
                'book_balance': '0.000',
                'latest_reconciled_statement_balance': null,
                'unmatched_statement_count': '0',
                'unmatched_statement_amount': '0.000',
                'outstanding_deposits': '0.000',
                'outstanding_payments': '0.000',
              },
            ],
            'complete': true,
            'note': 'Bank registers for the whole company.',
          }),
          200,
        );
      }
      if (request.url.path.endsWith('/eligible-accounts') ||
          request.url.path.endsWith('/accounts')) {
        return http.Response(
          jsonEncode({
            'accounts': [
              {
                'id': 'ledger-1000',
                'code': '1000',
                'name': 'Cash',
                'account_type': 'asset',
                'reporting_category': 'asset',
                'active': true,
              },
            ],
          }),
          200,
        );
      }
      return http.Response(jsonEncode({'error': 'not_found'}), 404);
    });
    tester.view.physicalSize = const Size(1600, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: BankingScreen(
              ledger: LedgerApi(
                client: client,
                baseUri: Uri.parse('http://127.0.0.1:8080'),
              ),
              token: 'memory-token',
              companyId: 'company-a',
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Add one under Setup, then map it here.'), findsNothing);
    expect(find.textContaining('Two banks cannot share one'), findsOneWidget);
    final code = tester.widget<TextField>(
      find.widgetWithText(TextField, 'Ledger account code'),
    );
    expect(code.controller?.text, '1010');
    await tester.enterText(
      find.widgetWithText(TextField, 'Display name'),
      'kgf',
    );
    await tester.enterText(find.widgetWithText(TextField, 'Bank name'), 'kgf');
    await tester.enterText(
      find.widgetWithText(TextField, 'Account holder'),
      'kgf',
    );
    await tester.enterText(
      find.widgetWithText(TextField, 'Account number'),
      '3216549783215465',
    );
    await tester.tap(find.text('Save bank account'));
    await tester.pumpAndSettle();
    expect(posts, [
      '/companies/company-a/accounts',
      '/companies/company-a/bank-accounts',
    ]);
  });
}
