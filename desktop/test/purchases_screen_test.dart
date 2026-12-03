import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zoom_accounting/date_fields.dart';
import 'package:zoom_accounting/ledger_api.dart';
import 'package:zoom_accounting/purchases_screen.dart';
import 'package:zoom_accounting/sales_api.dart';
import 'package:zoom_accounting/shell/zoom_nav.dart';
import 'package:zoom_accounting/shell/zoom_navigation.dart';

void main() {
  testWidgets('a cost opened from a project starts a draft for that project', (
    tester,
  ) async {
    const job = {
      'id': 'job-1',
      'code': 'MIT-001',
      'name': 'MIT Event',
      'stage': 'in_progress',
      'organization_id': 'org-1',
      'customer_name': 'MIT Client',
      'vertical_code': 'EVN',
    };
    final client = MockClient((request) async {
      final path = request.url.path;
      if (path.endsWith('/jobs/job-1')) {
        return http.Response(jsonEncode({'job': job}), 200);
      }
      if (path.endsWith('/jobs')) {
        return http.Response(
          jsonEncode({
            'jobs': [job],
          }),
          200,
        );
      }
      for (final list in ['accounts', 'organizations', 'tax-codes', 'bills']) {
        if (path.endsWith('/$list')) {
          return http.Response(
            jsonEncode({list.replaceAll('-', '_'): []}),
            200,
          );
        }
      }
      return http.Response(jsonEncode({}), 200);
    });
    final ledger = LedgerApi(
      client: client,
      baseUri: Uri.parse('http://127.0.0.1:8080'),
    );
    final sales = SalesApi(client: client, baseUri: ledger.baseUri);
    await tester.binding.setSurfaceSize(const Size(1100, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    for (final area in ['bills', 'expenses']) {
      await tester.pumpWidget(const SizedBox());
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
                initialArea: area,
                openEditor: true,
                initialJobId: 'job-1',
                initialCustomerId: 'org-1',
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      if (area == 'bills') {
        expect(find.text('Back to bills'), findsOneWidget);
        expect(find.byKey(const Key('bill-project-preset')), findsOneWidget);
        expect(
          find.textContaining('MIT-001 · MIT Event, customer MIT Client'),
          findsOneWidget,
        );
        expect(find.byKey(const Key('bill-company-EVN')), findsOneWidget);
      } else {
        expect(find.text('Back to expenses'), findsOneWidget);
        expect(find.textContaining('MIT-001'), findsWidgets);
        expect(find.textContaining('MIT Client'), findsWidgets);
      }
    }
    expect(tester.takeException(), isNull);
  });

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

    expect(find.text('Account guide'), findsNothing);
    expect(find.text('New bill'), findsOneWidget);
    expect(find.byKey(const Key('bills-list')), findsOneWidget);
    expect(find.text('Supply date'), findsNothing);
    await tester.tap(find.text('New bill'));
    await tester.pumpAndSettle();
    expect(find.text('Bill'), findsOneWidget);
    expect(find.text('Back to bills'), findsOneWidget);
    expect(find.text('Bill date'), findsOneWidget);
    expect(find.text('Due date'), findsOneWidget);
    final issued = DateTime.now();
    expect(
      find.text(
        dateToDisplay(DateTime(issued.year, issued.month, issued.day + 30)),
      ),
      findsOneWidget,
    );
    await tester.enterText(
      find.widgetWithText(TextField, 'Bill date'),
      '01/01/2026',
    );
    await tester.pump();
    expect(find.text('31/01/2026'), findsOneWidget);
    await tester.enterText(
      find.widgetWithText(TextField, 'Due date'),
      '15/02/2026',
    );
    await tester.pump();
    await tester.enterText(
      find.widgetWithText(TextField, 'Bill date'),
      '01/02/2026',
    );
    await tester.pump();
    expect(find.text('15/02/2026'), findsOneWidget);
    expect(find.text('03/03/2026'), findsNothing);
    expect(find.text('Supply date'), findsOneWidget);
    expect(find.text('Save draft'), findsOneWidget);
    expect(find.text('Classification'), findsOneWidget);
    expect(find.text('Add new supplier'), findsWidgets);
    expect(find.byKey(const Key('ledger-error')), findsNothing);
    await tester.ensureVisible(find.text('Save draft'));
    await tester.tap(find.text('Save draft'));
    await tester.pump();
    expect(find.text('Choose a supplier.'), findsOneWidget);
    expect(
      find.text('Enter the supplier’s invoice reference.'),
      findsOneWidget,
    );
    expect(find.byKey(const Key('ledger-error')), findsNothing);
    expect(find.text('BILL-1'), findsNothing);
    await tester.ensureVisible(find.text('Back to bills'));
    await tester.tap(find.text('Back to bills'));
    await tester.pumpAndSettle();
    expect(find.text('BILL-1'), findsOneWidget);
    expect(find.text('Harbour Supplies'), findsWidgets);
    expect(find.text('INV-9'), findsOneWidget);
    expect(find.text('Issued · Unpaid'), findsOneWidget);
    expect(tester.takeException(), isNull);

    for (final (area, action) in const [
      ('expenses', 'New expense'),
      ('payments', 'Post payment'),
      ('statement', 'Show statement and aging'),
    ]) {
      await tester.pumpWidget(const SizedBox());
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
                initialArea: area,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text(action), findsOneWidget);
      if (area == 'expenses') {
        await tester.tap(find.text('New expense'));
        await tester.pumpAndSettle();
        expect(find.text('Issue'), findsOneWidget);
        expect(find.text('Back to expenses'), findsOneWidget);
      }
    }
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

    await tester.tap(find.text('New bill'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('add-party-supplier')));
    await tester.pumpAndSettle();
    expect(find.text('New supplier'), findsOneWidget);

    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.text('Enter the party name.'), findsOneWidget);

    await tester.enterText(find.byKey(const Key('new-party-name')), 'Bic');
    await tester.ensureVisible(find.byKey(const Key('party-billing-city')));
    await tester.enterText(
      find.byKey(const Key('party-billing-city')),
      'Manama',
    );
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    expect(find.text('New supplier'), findsNothing);
    expect(find.text('Bic'), findsNWidgets(2));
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

    await tester.tap(find.text('New bill'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Expense'));
    await tester.tap(find.text('Expense'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Inventory').last);
    await tester.pumpAndSettle();
    await tester.ensureVisible(
      find.byKey(const ValueKey('Inventory account-null-inventory')),
    );
    await tester.tap(
      find.byKey(const ValueKey('Inventory account-null-inventory')),
    );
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
              initialArea: 'payments',
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('NBB — 1000 Cash'), findsOneWidget);
    expect(find.text('1200 Accounts receivable'), findsNothing);
    expect(find.text('Settles'), findsNothing);
    await tester.tap(find.text('No bill — this stays as an advance'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('BILL-6 still owes 1,200.000').last);
    await tester.pumpAndSettle();
    final amount = tester.widget<TextField>(
      find.widgetWithText(TextField, 'Amount'),
    );
    expect(amount.controller?.text, '1200.000');
    expect(tester.takeException(), isNull);
  });

  testWidgets('expense customer search does not select the first match', (
    tester,
  ) async {
    final searches = <String>[];
    final client = MockClient((request) async {
      final path = request.url.path;
      final role = request.url.queryParameters['role'];
      final query = request.url.queryParameters['q'] ?? '';
      if (path.endsWith('/organizations') && role == 'all') {
        searches.add(query);
        final rows =
            [
              {
                'id': 'cust-1',
                'name': 'Acme Logistics',
                'is_customer': true,
                'party_id': 'ZGC-ORG-14',
              },
              {
                'id': 'cust-2',
                'name': 'Beta Trading',
                'is_customer': true,
                'party_id': 'ZGC-ORG-22',
              },
              {
                'id': 'sup-1',
                'name': 'Harbour Supplies',
                'is_supplier': true,
                'party_id': 'ZGC-ORG-30',
              },
            ].where((row) {
              final name = '${row['name']}'.toLowerCase();
              final code = '${row['party_id']}'.toLowerCase();
              final needle = query.toLowerCase();
              return needle.isEmpty ||
                  name.contains(needle) ||
                  code.contains(needle);
            }).toList();
        return http.Response(
          jsonEncode({
            'organizations': rows,
            'total': rows.length,
            'next_cursor': null,
          }),
          200,
        );
      }
      if (path.endsWith('/organizations/cust-1')) {
        return http.Response(
          jsonEncode({
            'id': 'cust-1',
            'name': 'Acme Logistics',
            'is_customer': true,
            'party_id': 'ZGC-ORG-14',
          }),
          200,
        );
      }
      if (path.endsWith('/expense-categories')) {
        return http.Response(
          jsonEncode({
            'categories': [
              {'id': 'cat-1', 'name': 'Allowances', 'active': true},
              {'id': 'cat-2', 'name': 'allowances', 'active': true},
              {'id': 'cat-3', 'name': 'EDAMAH', 'active': true},
              {'id': 'cat-4', 'name': 'EDAMA', 'active': true},
              {'id': 'cat-5', 'name': 'Petrol', 'active': true},
            ],
          }),
          200,
        );
      }
      if (path.endsWith('/accounts') ||
          path.endsWith('/tax-codes') ||
          path.endsWith('/bills')) {
        final key = path.endsWith('/accounts')
            ? 'accounts'
            : path.endsWith('/tax-codes')
            ? 'tax_codes'
            : path.endsWith('/bills')
            ? 'bills'
            : 'categories';
        return http.Response(jsonEncode({key: <Object>[]}), 200);
      }
      return http.Response(jsonEncode({}), 200);
    });
    await tester.binding.setSurfaceSize(const Size(1100, 1600));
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
              role: 'accountant',
              initialArea: 'expenses',
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('expense-groups')), findsOneWidget);
    expect(find.text('Petrol'), findsOneWidget);
    expect(find.text('LMRA'), findsNothing);
    await tester.tap(find.text('New expense'));
    await tester.pumpAndSettle();
    expect(find.text('Issue'), findsOneWidget);
    expect(find.text('Save draft'), findsOneWidget);
    expect(find.byKey(const Key('party-search-customer')), findsOneWidget);

    await tester.tap(find.byKey(const Key('party-search-customer')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('party-option-cust-1')), findsOneWidget);
    expect(find.byKey(const Key('party-option-sup-1')), findsOneWidget);
    expect(find.textContaining('Supplier'), findsOneWidget);
    expect(find.text('Acme Logistics'), findsWidgets);
    final openField = tester.widget<TextField>(
      find.byKey(const Key('party-search-customer')),
    );
    expect(openField.controller?.text, isNot('Acme Logistics'));

    await tester.enterText(
      find.byKey(const Key('party-search-customer')),
      'ORG-22',
    );
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(searches, contains('ORG-22'));
    expect(find.byKey(const Key('party-option-cust-2')), findsOneWidget);
    expect(find.byKey(const Key('party-option-cust-1')), findsNothing);
    expect(openField.controller?.text, 'ORG-22');

    await tester.tap(find.byKey(const Key('party-option-cust-2')));
    await tester.pumpAndSettle();
    expect(find.text('ZGC-ORG-22 — Beta Trading'), findsOneWidget);

    await tester.ensureVisible(
      find.byKey(const Key('expense-category-search')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('expense-category-search')));
    await tester.pumpAndSettle();
    expect(find.text('Allowances'), findsOneWidget);
    expect(find.text('EDAMA'), findsOneWidget);
    expect(find.text('EDAMAH'), findsNothing);
    expect(find.text('Petrol'), findsOneWidget);
    expect(find.text('EDAMA'), findsOneWidget);
    expect(find.text('EDAMAH'), findsNothing);
    expect(find.text('Petrol'), findsOneWidget);
    await tester.tap(find.byKey(const Key('choice-cat-5')));
    await tester.pumpAndSettle();
    final category = tester.widget<TextField>(
      find.byKey(const Key('expense-category-search')),
    );
    expect(category.controller?.text, 'Petrol');

    await tester.tap(find.byKey(const Key('party-search-customer')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('party-search-customer')),
      'Acme',
    );
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('party-option-cust-1')), findsOneWidget);
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    expect(find.text('ZGC-ORG-22 — Beta Trading'), findsOneWidget);
    expect(find.text('Acme Logistics'), findsNothing);
  });

  testWidgets('reopening an expense restores its saved customer', (
    tester,
  ) async {
    final client = MockClient((request) async {
      final path = request.url.path;
      if (path.endsWith('/expenses/exp-1')) {
        return http.Response(
          jsonEncode({
            'id': 'exp-1',
            'state': 'draft',
            'version': 1,
            'settlement': 'paid',
            'expense_date': '2026-11-12',
            'customer_organization_id': 'cust-9',
            'customer_name': 'Harbour Client',
            'organization_id': null,
            'category_id': null,
            'subtotal': '10.000',
            'discount_total': '1.000',
            'tax_total': '0.000',
            'total': '9.000',
            'reference': '',
            'description': 'Site visit',
            'supplier_document_number': 'INV-4',
            'document_number': 'ZGC-EXP-26-0007',
            'lines': [
              {
                'line_number': 4,
                'description': 'Fuel',
                'quantity': '1',
                'unit_price': '10.000',
                'discount_kind': 'amount',
                'discount_value': '1.000',
                'tax_code_id': null,
                'account_id': null,
                'classification': 'expense',
                'recoverable': false,
                'line_total': '9.000',
              },
            ],
          }),
          200,
        );
      }
      if (path.endsWith('/organizations')) {
        return http.Response(
          jsonEncode({'organizations': <Object>[], 'total': 0}),
          200,
        );
      }
      if (path.endsWith('/organizations/cust-9')) {
        return http.Response(
          jsonEncode({
            'id': 'cust-9',
            'name': 'Harbour Client',
            'is_customer': true,
          }),
          200,
        );
      }
      if (path.endsWith('/accounts') ||
          path.endsWith('/tax-codes') ||
          path.endsWith('/bills') ||
          path.endsWith('/expense-categories')) {
        final key = path.endsWith('/accounts')
            ? 'accounts'
            : path.endsWith('/tax-codes')
            ? 'tax_codes'
            : path.endsWith('/bills')
            ? 'bills'
            : 'categories';
        return http.Response(jsonEncode({key: <Object>[]}), 200);
      }
      return http.Response(jsonEncode({}), 200);
    });
    await tester.binding.setSurfaceSize(const Size(900, 1800));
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
              role: 'accountant',
              initialArea: 'expenses',
              initialDocumentId: 'exp-1',
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Harbour Client'), findsOneWidget);
    expect(find.text('ZGC-EXP-26-0007'), findsOneWidget);
    expect(find.text('Attach document'), findsNothing);
    expect(find.text('Fuel'), findsOneWidget);
    expect(find.text('4'), findsOneWidget);
    expect(find.text('9.000'), findsWidgets);
    expect(find.text('Site visit'), findsOneWidget);
    expect(find.text('New expense'), findsNothing);
    expect(find.text('Import records'), findsNothing);
    await tester.tap(find.text('Edit'));
    await tester.pumpAndSettle();
    await tester.binding.setSurfaceSize(const Size(390, 1400));
    await tester.pumpAndSettle();
    expect(find.text('Save draft'), findsOneWidget);
    expect(find.text('Issue'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('an expense with VAT saves without moving the line', (
    tester,
  ) async {
    Map<String, dynamic>? created;
    final posts = <String>[];
    final client = MockClient((request) async {
      final path = request.url.path;
      if (request.method == 'POST') {
        posts.add(path);
      }
      if (request.method == 'POST' && path.endsWith('/expenses')) {
        created = jsonDecode(request.body) as Map<String, dynamic>;
        return http.Response(
          jsonEncode({
            'id': 'exp-9',
            'version': 1,
            'state': 'draft',
            'expense_date': created!['expense_date'],
            'lines': created!['lines'],
            'subtotal': '1000.000',
            'discount_total': '0.000',
            'tax_total': '100.000',
            'total': '1100.000',
          }),
          200,
        );
      }
      if (request.method == 'POST' && path.endsWith('/expenses/exp-9/post')) {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        return http.Response(
          jsonEncode({
            'id': 'exp-9',
            'version': 2,
            'state': 'posted',
            'document_number': 'EXP-1',
            'expense_date': '2026-11-14',
            'lines': body['lines'] ?? created!['lines'],
            'subtotal': '1000.000',
            'discount_total': '0.000',
            'tax_total': '100.000',
            'total': '1100.000',
          }),
          200,
        );
      }
      if (path.endsWith('/accounts')) {
        return http.Response(
          jsonEncode({
            'accounts': [
              {
                'id': 'acc-exp',
                'code': '5000',
                'name': 'Cost of Sales',
                'account_type': 'expense',
                'reporting_category': 'cost_of_sales',
                'active': true,
              },
              {
                'id': 'acc-cash',
                'code': '1000',
                'name': 'Cash',
                'account_type': 'asset',
                'reporting_category': 'asset',
                'active': true,
                'is_cash_equivalent': true,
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
              {
                'id': 'exempt',
                'code': 'EXEMPT',
                'name': 'Exempt',
                'treatment': 'exempt',
                'rate': '0.000',
                'active': true,
              },
              {
                'id': 'vat10',
                'code': 'VAT10',
                'name': 'VAT 10%',
                'treatment': 'standard',
                'rate': '10.000',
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
            'organizations': <Object>[],
            'total': 0,
            'next_cursor': null,
          }),
          200,
        );
      }
      if (path.endsWith('/bills')) {
        return http.Response(
          jsonEncode({'bills': <Object>[], 'total_count': 0}),
          200,
        );
      }
      if (path.endsWith('/control-accounts')) {
        return http.Response(jsonEncode({'control_accounts': <Object>[]}), 200);
      }
      if (path.endsWith('/expense-categories')) {
        return http.Response(jsonEncode({'categories': <Object>[]}), 200);
      }
      if (path.endsWith('/jobs')) {
        return http.Response(jsonEncode({'jobs': <Object>[]}), 200);
      }
      return http.Response(jsonEncode({}), 200);
    });
    await tester.binding.setSurfaceSize(const Size(1200, 1600));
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
              role: 'accountant',
              initialArea: 'expenses',
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('New expense'));
    await tester.pumpAndSettle();

    expect(find.text('Assigned automatically'), findsOneWidget);
    expect(find.text('Attach document'), findsNothing);
    expect(
      find.textContaining('You can save this expense with no file.'),
      findsOneWidget,
    );
    await tester.ensureVisible(find.text('Issue'));
    await tester.tap(find.text('Issue'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final texts = tester
        .widgetList<Text>(find.byType(Text))
        .map((text) => text.data)
        .whereType<String>()
        .where(
          (text) =>
              text.contains('Enter') ||
              text.contains('Fix') ||
              text.contains('could not') ||
              text.contains('account') ||
              text.contains('Save'),
        )
        .join(' || ');
    expect(texts, contains('Enter a description.'));
    final price = tester.getTopLeft(
      find.widgetWithText(TextField, 'Price').first,
    );
    final tax = tester.getTopLeft(
      find.widgetWithText(DropdownButtonFormField<String>, 'Tax').first,
    );
    expect(tax.dx, greaterThan(price.dx));
    expect((tax.dy - price.dy).abs(), lessThan(2));
    await tester.enterText(
      find.widgetWithText(TextField, 'Price').first,
      '100000',
    );
    await tester.pump();
    expect(
      tester
          .widget<TextField>(find.widgetWithText(TextField, 'Price').first)
          .controller!
          .text,
      '100,000',
    );
    await tester.enterText(
      find.widgetWithText(TextField, 'Price').first,
      '100,000.125',
    );
    await tester.pump();
    expect(
      tester
          .widget<TextField>(find.widgetWithText(TextField, 'Price').first)
          .controller!
          .text,
      '100,000.125',
    );
    await tester.enterText(
      find.widgetWithText(TextField, 'Price').first,
      '10,00',
    );
    await tester.pump();
    await tester.ensureVisible(find.text('Issue'));
    await tester.tap(find.text('Issue'));
    await tester.pump();
    expect(find.textContaining('10,000 or 10000'), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the bill header selects every matching bill for export', (
    tester,
  ) async {
    final calls = <String>[];
    final client = MockClient((request) async {
      calls.add('${request.method} ${request.url.path}');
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
      if (path.endsWith('/bill-selection')) {
        return http.Response(
          jsonEncode({
            'total_count': 3,
            'capped': false,
            'bills': [
              for (var number = 1; number <= 3; number += 1)
                {
                  'id': 'bill-$number',
                  'document_number': 'BILL-$number',
                  'supplier_name': 'Harbour Supplies',
                  'supplier_document_number': 'INV-$number',
                  'bill_date': '2026-01-0$number',
                  'total': '10.000',
                  'outstanding': '10.000',
                },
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
                'supplier_document_number': 'INV-1',
                'bill_date': '2026-01-01',
                'total': '10.000',
                'state': 'posted',
                'outstanding': '10.000',
              },
            ],
          }),
          200,
        );
      }
      return http.Response(jsonEncode({}), 200);
    });
    await tester.binding.setSurfaceSize(const Size(1440, 1000));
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
              role: 'accountant',
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('select-all')));
    await tester.pumpAndSettle();
    expect(calls.any((call) => call.contains('/bill-selection')), isTrue);
    expect(
      find.text('Selected 3 bills matching the current filters.'),
      findsOneWidget,
    );
    await tester.ensureVisible(find.text('Excel'));
    await tester.runAsync(() async {
      await tester.tap(find.text('Excel'));
      await Future<void>.delayed(const Duration(milliseconds: 500));
    });
    await tester.pumpAndSettle();
    expect(find.textContaining('Exported 3 selected bills.'), findsOneWidget);
    expect(find.textContaining('left for a later export'), findsNothing);
  });

  test('a project default replaces only an unchosen activity or category', () {
    expect(
      projectSuppliedValue(
        explicit: false,
        current: 'events',
        projectDefault: 'advertising',
      ),
      'advertising',
    );
    expect(
      projectSuppliedValue(
        explicit: false,
        current: 'events',
        projectDefault: null,
      ),
      isNull,
    );
    expect(
      projectSuppliedValue(
        explicit: true,
        current: 'photography',
        projectDefault: 'advertising',
      ),
      'photography',
    );
    expect(
      projectSuppliedValue(
        explicit: true,
        current: null,
        projectDefault: 'advertising',
      ),
      isNull,
    );
    expect(projectValueWasChosen(null, 'events'), isTrue);
    expect(projectValueWasChosen('events', 'events'), isFalse);
    expect(projectValueWasChosen(null, null), isFalse);
    const purchases = LedgerAccount(
      id: 'purchases',
      code: '5000',
      name: 'Purchases',
      accountType: 'expense',
      reportingCategory: 'cost_of_sales',
      active: true,
    );
    const other = LedgerAccount(
      id: 'other',
      code: '7100',
      name: 'Other expenses',
      accountType: 'expense',
      reportingCategory: 'other_expense',
      active: true,
    );
    expect(determinedExpenseAccountId([purchases, other]), 'other');
    expect(determinedExpenseAccountId([purchases, other]), 'other');
    expect(
      determinedExpenseAccountId([
        purchases,
        const LedgerAccount(
          id: 'rent',
          code: '6100',
          name: 'Rent',
          accountType: 'expense',
          reportingCategory: 'operating_expense',
          active: true,
        ),
      ]),
      isNull,
    );
    expect(determinedExpenseAccountId([purchases]), 'purchases');
  });

  testWidgets('a project cost collapses activity and keeps the payee separate', (
    tester,
  ) async {
    const job = {
      'id': 'job-1',
      'code': 'MIT-001',
      'name': 'MIT Event',
      'stage': 'in_progress',
      'organization_id': 'org-1',
      'customer_name': 'MIT Client',
      'vertical_code': 'EVN',
    };
    final client = MockClient((request) async {
      final path = request.url.path;
      if (path.endsWith('/jobs/job-1')) {
        return http.Response(jsonEncode({'job': job}), 200);
      }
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
              {
                'id': 'acct-2',
                'code': '6100',
                'name': 'Rent',
                'account_type': 'expense',
                'reporting_category': 'operating_expense',
                'active': true,
              },
            ],
          }),
          200,
        );
      }
      for (final list in [
        'organizations',
        'tax-codes',
        'bills',
        'expense-categories',
      ]) {
        if (path.endsWith('/$list')) {
          return http.Response(
            jsonEncode({list.replaceAll('-', '_'): []}),
            200,
          );
        }
      }
      if (path.endsWith('/control-accounts')) {
        return http.Response(jsonEncode({'control_accounts': []}), 200);
      }
      return http.Response(jsonEncode({}), 200);
    });
    final ledger = LedgerApi(
      client: client,
      baseUri: Uri.parse('http://127.0.0.1:8080'),
    );
    final sales = SalesApi(client: client, baseUri: ledger.baseUri);
    await tester.binding.setSurfaceSize(const Size(1100, 1200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: PurchasesScreen(
              ledger: ledger,
              sales: sales,
              token: 'token',
              companyId: 'company',
              role: 'accountant',
              initialArea: 'expenses',
              openEditor: true,
              initialJobId: 'job-1',
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('expense-activity-category')), findsOneWidget);
    expect(find.textContaining('No activity · No category'), findsOneWidget);
    expect(find.byKey(const Key('expense-category-search')), findsNothing);
    expect(find.byKey(const Key('party-search-customer')), findsOneWidget);
    expect(find.byKey(const Key('party-search-payee')), findsOneWidget);
    expect(find.text('Expense account'), findsOneWidget);
    await tester.tap(find.byKey(const Key('expense-activity-category')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('expense-category-search')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('purchases expense import opens the shared expense import', (
    tester,
  ) async {
    final opened = <(String, ZoomOpenArgs)>[];
    final client = MockClient((request) async {
      final path = request.url.path;
      if (path.endsWith('/accounts') ||
          path.endsWith('/tax-codes') ||
          path.endsWith('/bills') ||
          path.endsWith('/expense-categories')) {
        final key = path.endsWith('/accounts')
            ? 'accounts'
            : path.endsWith('/tax-codes')
            ? 'tax_codes'
            : path.endsWith('/bills')
            ? 'bills'
            : 'categories';
        return http.Response(jsonEncode({key: <Object>[]}), 200);
      }
      if (path.endsWith('/organizations')) {
        return http.Response(jsonEncode({'organizations': <Object>[]}), 200);
      }
      return http.Response(jsonEncode({}), 200);
    });
    await tester.binding.setSurfaceSize(const Size(1200, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: ZoomNav(
          location: locateEntry('expenses')!,
          access: const ZoomAccess(role: 'accountant', allVerticals: true),
          onOpen: (id, args) => opened.add((id, args)),
          child: Scaffold(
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
                role: 'accountant',
                initialArea: 'expenses',
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('purchases-import-expenses')));
    await tester.pumpAndSettle();
    expect(opened, hasLength(1));
    expect(opened.single.$1, 'import-centre');
    expect(opened.single.$2.filters['type'], 'expenses');
  });

  testWidgets('reopened expense draft shows four source lines and a separate memo', (
    tester,
  ) async {
    const memo = 'kallath office work ware house work sitra';
    final client = MockClient((request) async {
      final path = request.url.path;
      if (path.endsWith('/expenses/exp-4')) {
        return http.Response(
          jsonEncode({
            'id': 'exp-4',
            'state': 'draft',
            'version': 1,
            'settlement': 'paid',
            'expense_date': '2026-04-12',
            'customer_name': 'MIT',
            'customer_organization_id': 'cust-mit',
            'payee_name': 'Batelco',
            'organization_id': 'sup-batelco',
            'description': memo,
            'document_number': 'EXP-4',
            'subtotal': '106.700',
            'discount_total': '0.000',
            'tax_total': '9.700',
            'total': '106.700',
            'lines': [
              {
                'line_number': 1,
                'description': 'electric service sitra',
                'quantity': '1',
                'unit_price': '30.000',
                'discount_kind': 'amount',
                'discount_value': '0.000',
                'classification': 'expense',
                'line_total': '33.000',
              },
              {
                'line_number': 2,
                'description': 'painting work with material',
                'quantity': '1',
                'unit_price': '30.000',
                'discount_kind': 'amount',
                'discount_value': '0.000',
                'classification': 'expense',
                'line_total': '33.000',
              },
              {
                'line_number': 3,
                'description': 'plumbing -maintenance',
                'quantity': '1',
                'unit_price': '7.000',
                'discount_kind': 'amount',
                'discount_value': '0.000',
                'classification': 'expense',
                'line_total': '7.700',
              },
              {
                'line_number': 4,
                'description': 'carpenter work- cavoard sheet fix,door lock,other fitting',
                'quantity': '1',
                'unit_price': '30.000',
                'discount_kind': 'amount',
                'discount_value': '0.000',
                'classification': 'expense',
                'line_total': '33.000',
              },
            ],
          }),
          200,
        );
      }
      if (path.endsWith('/organizations/cust-mit') ||
          path.endsWith('/organizations/sup-batelco')) {
        final id = path.endsWith('cust-mit') ? 'cust-mit' : 'sup-batelco';
        return http.Response(
          jsonEncode({
            'id': id,
            'name': id == 'cust-mit' ? 'MIT' : 'Batelco',
            'is_customer': id == 'cust-mit',
            'is_supplier': id == 'sup-batelco',
          }),
          200,
        );
      }
      if (path.endsWith('/organizations')) {
        return http.Response(jsonEncode({'organizations': <Object>[]}), 200);
      }
      if (path.endsWith('/accounts') ||
          path.endsWith('/tax-codes') ||
          path.endsWith('/bills') ||
          path.endsWith('/expense-categories')) {
        final key = path.endsWith('/accounts')
            ? 'accounts'
            : path.endsWith('/tax-codes')
            ? 'tax_codes'
            : path.endsWith('/bills')
            ? 'bills'
            : 'categories';
        return http.Response(jsonEncode({key: <Object>[]}), 200);
      }
      return http.Response(jsonEncode({}), 200);
    });
    await tester.binding.setSurfaceSize(const Size(1100, 1800));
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
              role: 'accountant',
              initialArea: 'expenses',
              initialDocumentId: 'exp-4',
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text(memo), findsOneWidget);
    expect(find.text('electric service sitra'), findsOneWidget);
    expect(find.text('painting work with material'), findsOneWidget);
    expect(find.text('plumbing -maintenance'), findsOneWidget);
    expect(
      find.text('carpenter work- cavoard sheet fix,door lock,other fitting'),
      findsOneWidget,
    );
    expect(find.text('1'), findsWidgets);
    expect(find.text('2'), findsOneWidget);
    expect(find.text('3'), findsOneWidget);
    expect(find.text('4'), findsOneWidget);
  });
}
