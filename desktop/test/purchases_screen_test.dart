import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zoom_accounting/ledger_api.dart';
import 'package:zoom_accounting/purchases_screen.dart';
import 'package:zoom_accounting/sales_api.dart';

void main() {
  testWidgets('the purchase bill form lays out on a desktop window', (
    tester,
  ) async {
    final client = MockClient((request) async {
      final path = request.url.path;
      if (path.endsWith('/accounts')) {
        return http.Response(
          jsonEncode({
            'accounts': [
              {
                'id': 'acct-1',
                'code': '5000',
                'name': 'Purchases',
                'account_type': 'expense',
                'reporting_category': 'cost_of_sales',
                'active': true,
              },
            ],
          }),
          200,
        );
      }
      if (path.endsWith('/organizations')) {
        return http.Response(
          jsonEncode({
            'organizations': [
              {
                'id': 'party-1',
                'name': 'Harbour Supplies',
                'is_supplier': true,
              },
            ],
          }),
          200,
        );
      }
      if (path.endsWith('/tax-codes')) {
        return http.Response(
          jsonEncode({
            'tax_codes': [
              {'id': 'tax-1', 'code': 'S', 'name': 'Standard'},
            ],
          }),
          200,
        );
      }
      if (path.endsWith('/bills')) {
        return http.Response(
          jsonEncode({
            'bills': [
              {
                'id': 'bill-1',
                'document_number': 'BILL-1',
                'supplier_name': 'Harbour Supplies',
                'supplier_document_number': 'INV-9',
                'total': '110.000',
                'state': 'posted',
                'outstanding': '110.000',
              },
            ],
          }),
          200,
        );
      }
      return http.Response(jsonEncode({}), 200);
    });
    final ledger = LedgerApi(
      client: client,
      baseUri: Uri.parse('http://127.0.0.1:8080'),
    );
    final sales = SalesApi(
      client: client,
      baseUri: Uri.parse('http://127.0.0.1:8080'),
    );
    await tester.binding.setSurfaceSize(const Size(1100, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: PurchasesScreen(
              ledger: ledger,
              sales: sales,
              token: 'token',
              companyId: 'company',
              role: 'accountant',
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('New bill'), findsOneWidget);
    expect(find.text('Bill date'), findsOneWidget);
    expect(find.text('Due date'), findsOneWidget);
    expect(find.text('Supply date'), findsOneWidget);
    expect(find.text('Save draft'), findsOneWidget);
    expect(find.text('Classification'), findsOneWidget);
    expect(find.text('Add new supplier'), findsWidgets);
    expect(find.byKey(const Key('ledger-error')), findsNothing);
    await tester.ensureVisible(find.text('Save draft'));
    await tester.tap(find.text('Save draft'));
    await tester.pump();
    expect(find.text('Choose a supplier.'), findsOneWidget);
    expect(find.text('Enter the supplier’s invoice reference.'), findsOneWidget);
    expect(find.byKey(const Key('ledger-error')), findsNothing);
    expect(find.text('BILL-1  Harbour Supplies'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.ensureVisible(find.text('Expenses'));
    await tester.tap(find.text('Expenses'));
    await tester.pumpAndSettle();
    expect(find.text('Post expense'), findsOneWidget);

    await tester.ensureVisible(find.text('Payments'));
    await tester.tap(find.text('Payments'));
    await tester.pumpAndSettle();
    expect(find.text('Post payment'), findsOneWidget);

    await tester.ensureVisible(find.text('Statement'));
    await tester.tap(find.text('Statement'));
    await tester.pumpAndSettle();
    expect(find.text('Show statement and aging'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('an administrator can add a supplier from the bill', (
    tester,
  ) async {
    final client = MockClient((request) async {
      final path = request.url.path;
      if (request.method == 'POST' && path.endsWith('/organizations')) {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        return http.Response(
          jsonEncode({
            'id': 'party-2',
            'name': body['name'],
            'is_customer': body['is_customer'],
            'is_supplier': body['is_supplier'],
            'billing_address': '',
            'tax_identifier': '',
            'phone': '',
            'email': '',
            'active': true,
          }),
          200,
        );
      }
      if (path.endsWith('/organizations')) {
        return http.Response(jsonEncode({'organizations': <Object>[]}), 200);
      }
      if (path.endsWith('/accounts') ||
          path.endsWith('/tax-codes') ||
          path.endsWith('/bills')) {
        final key = path.endsWith('/accounts')
            ? 'accounts'
            : path.endsWith('/tax-codes')
            ? 'tax_codes'
            : 'bills';
        return http.Response(jsonEncode({key: <Object>[]}), 200);
      }
      return http.Response(jsonEncode({}), 200);
    });
    await tester.binding.setSurfaceSize(const Size(1100, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: PurchasesScreen(
              ledger: LedgerApi(
                client: client,
                baseUri: Uri.parse('http://127.0.0.1:8080'),
              ),
              sales: SalesApi(
                client: client,
                baseUri: Uri.parse('http://127.0.0.1:8080'),
              ),
              token: 'token',
              companyId: 'company',
              role: 'company_administrator',
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('add-party-supplier')));
    await tester.pumpAndSettle();
    expect(find.text('New supplier'), findsOneWidget);

    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.text('Enter a name.'), findsOneWidget);

    await tester.enterText(find.byKey(const Key('new-party-name')), 'Bic');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    expect(find.text('New supplier'), findsNothing);
    expect(find.text('Bic'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('inventory choices exclude output VAT and payables', (
    tester,
  ) async {
    final client = MockClient((request) async {
      final path = request.url.path;
      if (path.endsWith('/accounts')) {
        return http.Response(
          jsonEncode({
            'accounts': [
              {
                'id': 'vat',
                'code': '2100',
                'name': 'Output VAT',
                'account_type': 'liability',
                'reporting_category': 'liability',
                'active': true,
              },
              {
                'id': 'ap',
                'code': '2000',
                'name': 'Accounts Payable',
                'account_type': 'liability',
                'reporting_category': 'liability',
                'active': true,
              },
              {
                'id': 'cash',
                'code': '1000',
                'name': 'Cash',
                'account_type': 'asset',
                'reporting_category': 'asset',
                'active': true,
                'is_cash_equivalent': true,
              },
              {
                'id': 'stock',
                'code': '1400',
                'name': 'Inventory',
                'account_type': 'asset',
                'reporting_category': 'inventory',
                'active': true,
              },
              {
                'id': 'equip',
                'code': '1500',
                'name': 'Equipment',
                'account_type': 'asset',
                'reporting_category': 'asset',
                'active': true,
              },
              {
                'id': 'cost',
                'code': '5000',
                'name': 'Cost of Sales',
                'account_type': 'expense',
                'reporting_category': 'cost_of_sales',
                'active': true,
              },
              {
                'id': 'sales',
                'code': '4000',
                'name': 'Sales Revenue',
                'account_type': 'income',
                'reporting_category': 'revenue',
                'active': true,
              },
            ],
          }),
          200,
        );
      }
      if (path.endsWith('/control-accounts')) {
        return http.Response(
          jsonEncode({
            'control_accounts': [
              {'role': 'vat_output', 'account_id': 'vat'},
              {'role': 'accounts_payable', 'account_id': 'ap'},
              {'role': 'default_cash', 'account_id': 'cash'},
            ],
          }),
          200,
        );
      }
      if (path.endsWith('/organizations') ||
          path.endsWith('/tax-codes') ||
          path.endsWith('/bills')) {
        final key = path.endsWith('/organizations')
            ? 'organizations'
            : path.endsWith('/tax-codes')
            ? 'tax_codes'
            : 'bills';
        return http.Response(jsonEncode({key: <Object>[]}), 200);
      }
      return http.Response(jsonEncode({}), 200);
    });
    await tester.binding.setSurfaceSize(const Size(1280, 2400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: PurchasesScreen(
              ledger: LedgerApi(
                client: client,
                baseUri: Uri.parse('http://127.0.0.1:8080'),
              ),
              sales: SalesApi(
                client: client,
                baseUri: Uri.parse('http://127.0.0.1:8080'),
              ),
              token: 'token',
              companyId: 'company',
              role: 'accountant',
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.text('Expense'));
    await tester.tap(find.text('Expense'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Inventory').last);
    await tester.pumpAndSettle();
    await tester.ensureVisible(
      find.byKey(const ValueKey('Inventory account-null-inventory')),
    );
    await tester.tap(find.byKey(const ValueKey('Inventory account-null-inventory')));
    await tester.pumpAndSettle();
    expect(find.text('1400 Inventory'), findsOneWidget);
    expect(find.text('2100 Output VAT'), findsNothing);
    expect(find.text('2000 Accounts Payable'), findsNothing);
    expect(find.text('1000 Cash'), findsNothing);
    expect(find.text('4000 Sales Revenue'), findsNothing);
    await tester.tap(find.text('1400 Inventory'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Inventory'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Fixed asset').last);
    await tester.pumpAndSettle();
    await tester.ensureVisible(
      find.byKey(const ValueKey('Asset account-null-asset')),
    );
    await tester.tap(find.byKey(const ValueKey('Asset account-null-asset')));
    await tester.pumpAndSettle();
    expect(find.text('1500 Equipment'), findsOneWidget);
    expect(find.text('1000 Cash'), findsNothing);
    expect(find.text('1400 Inventory'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a supplier payment offers the bank and not receivables', (
    tester,
  ) async {
    final client = MockClient((request) async {
      final path = request.url.path;
      if (path.endsWith('/accounts')) {
        return http.Response(
          jsonEncode({
            'accounts': [
              {
                'id': 'cash',
                'code': '1000',
                'name': 'Cash',
                'account_type': 'asset',
                'reporting_category': 'asset',
                'active': true,
                'is_cash_equivalent': true,
              },
              {
                'id': 'ar',
                'code': '1200',
                'name': 'Accounts receivable',
                'account_type': 'asset',
                'reporting_category': 'asset',
                'active': true,
                'is_cash_equivalent': false,
              },
            ],
          }),
          200,
        );
      }
      if (path.endsWith('/control-accounts')) {
        return http.Response(
          jsonEncode({
            'control_accounts': [
              {'role': 'default_cash', 'account_id': 'cash'},
              {'role': 'accounts_receivable', 'account_id': 'ar'},
            ],
          }),
          200,
        );
      }
      if (path.endsWith('/bank-accounts')) {
        return http.Response(
          jsonEncode({
            'accounts': [
              {'ledger_account_id': 'cash', 'display_name': 'NBB'},
            ],
          }),
          200,
        );
      }
      if (path.endsWith('/bills')) {
        return http.Response(
          jsonEncode({
            'bills': [
              {
                'id': 'bill-1',
                'document_number': 'BILL-6',
                'state': 'posted',
                'outstanding': '1200.000',
                'organization_id': 'supplier-1',
              },
            ],
          }),
          200,
        );
      }
      if (path.endsWith('/organizations')) {
        return http.Response(
          jsonEncode({
            'organizations': [
              {'id': 'supplier-1', 'name': 'bic', 'is_supplier': true},
            ],
          }),
          200,
        );
      }
      if (path.endsWith('/tax-codes')) {
        return http.Response(jsonEncode({'tax_codes': <Object>[]}), 200);
      }
      return http.Response(jsonEncode({}), 200);
    });
    await tester.binding.setSurfaceSize(const Size(1100, 1400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: PurchasesScreen(
              ledger: LedgerApi(
                client: client,
                baseUri: Uri.parse('http://127.0.0.1:8080'),
              ),
              sales: SalesApi(
                client: client,
                baseUri: Uri.parse('http://127.0.0.1:8080'),
              ),
              token: 'token',
              companyId: 'company',
              role: 'company_administrator',
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Payments'));
    await tester.pumpAndSettle();
    expect(find.text('NBB — 1000 Cash'), findsOneWidget);
    expect(find.text('1200 Accounts receivable'), findsNothing);
    expect(find.text('Settles'), findsNothing);
    await tester.tap(find.text('No bill — this stays as an advance'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('BILL-6 still owes 1200.000').last);
    await tester.pumpAndSettle();
    final amount = tester.widget<TextField>(find.widgetWithText(TextField, 'Amount'));
    expect(amount.controller?.text, '1200.000');
    expect(tester.takeException(), isNull);
  });
}
