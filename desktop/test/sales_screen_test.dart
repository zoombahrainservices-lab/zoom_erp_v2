import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zoom_accounting/ledger_api.dart';
import 'package:zoom_accounting/sales_api.dart';
import 'package:zoom_accounting/sales_screen.dart';

void main() {
  testWidgets('a failed sales list is separate from an empty list', (
    tester,
  ) async {
    var invoiceCalls = 0;
    final client = MockClient((request) async {
      if (request.url.path.endsWith('/invoices')) {
        invoiceCalls += 1;
        if (invoiceCalls == 1) {
          return http.Response(
            jsonEncode({'error': 'database_unavailable'}),
            503,
          );
        }
        return http.Response(
          jsonEncode({
            'invoices': [],
            'total_count': 0,
            'total_amount': '0.000',
            'total_outstanding': '0.000',
          }),
          200,
        );
      }
      if (request.url.path.endsWith('/organizations')) {
        return http.Response(jsonEncode({'organizations': []}), 200);
      }
      if (request.url.path.endsWith('/accounts')) {
        return http.Response(jsonEncode({'accounts': []}), 200);
      }
      if (request.url.path.endsWith('/tax-codes')) {
        return http.Response(jsonEncode({'tax_codes': []}), 200);
      }
      if (request.url.path.endsWith('/quotations')) {
        return http.Response(
          jsonEncode({
            'quotations': [],
            'total_count': 0,
            'total_amount': '0.000',
          }),
          200,
        );
      }
      if (request.url.path.endsWith('/receipts')) {
        return http.Response(
          jsonEncode({
            'receipts': [],
            'total_count': 0,
            'total_amount': '0.000',
            'total_unallocated': '0.000',
          }),
          200,
        );
      }
      return http.Response('{}', 404);
    });
    final api = LedgerApi(
      client: client,
      baseUri: Uri.parse('http://127.0.0.1:8080'),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: SalesScreen(
              ledger: api,
              sales: SalesApi(client: client, baseUri: api.baseUri),
              token: 'memory-token',
              companyId: 'company-a',
              companyName: 'Test Company A',
              role: 'accountant',
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('The information could not be loaded.'), findsOneWidget);
    expect(find.byKey(const Key('sales-empty')), findsNothing);

    await tester.tap(find.byKey(const Key('sales-retry')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('sales-empty')), findsOneWidget);
    expect(find.text('The information could not be loaded.'), findsNothing);
  });

  testWidgets('an invoice line can choose VAT', (tester) async {
    var taxReads = 0;
    final client = MockClient((request) async {
      final path = request.url.path;
      if (path.endsWith('/tax-codes') && request.method == 'GET') {
        taxReads += 1;
        if (taxReads == 1) {
          return http.Response(jsonEncode({'tax_codes': []}), 200);
        }
        return http.Response(
          jsonEncode({
            'tax_codes': [
              _tax('notax', 'NOTAX', 'No VAT', 'out_of_scope', '0.000'),
              _tax('vat10', 'VAT10', 'VAT 10%', 'standard', '10.000'),
              _tax('zero', 'ZERO', 'Zero-rated', 'zero_rated', '0.000'),
              _tax('exempt', 'EXEMPT', 'Exempt', 'exempt', '0.000'),
            ],
          }),
          200,
        );
      }
      if (path.endsWith('/tax-codes') && request.method == 'POST') {
        return http.Response(jsonEncode({'id': 'created'}), 200);
      }
      if (path.endsWith('/accounts') && request.method == 'POST') {
        return http.Response(jsonEncode({'id': 'vat-account'}), 200);
      }
      if (path.endsWith('/accounts')) {
        return http.Response(
          jsonEncode({
            'accounts': [
              {
                'id': 'vat-account',
                'code': '2100',
                'name': 'Output VAT',
                'account_type': 'liability',
                'reporting_category': 'liability',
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
      if (path.endsWith('/organizations')) {
        return http.Response(
          jsonEncode({
            'organizations': [
              {'id': 'customer-1', 'name': 'srk', 'is_customer': true},
            ],
          }),
          200,
        );
      }
      if (path.endsWith('/invoices')) {
        return http.Response(
          jsonEncode({
            'invoices': [],
            'total_count': 0,
            'total_amount': '0.000',
            'total_outstanding': '0.000',
          }),
          200,
        );
      }
      if (path.endsWith('/quotations')) {
        return http.Response(
          jsonEncode({
            'quotations': [],
            'total_count': 0,
            'total_amount': '0.000',
          }),
          200,
        );
      }
      if (path.endsWith('/receipts')) {
        return http.Response(
          jsonEncode({
            'receipts': [],
            'total_count': 0,
            'total_amount': '0.000',
            'total_unallocated': '0.000',
          }),
          200,
        );
      }
      return http.Response('{}', 404);
    });
    final api = LedgerApi(
      client: client,
      baseUri: Uri.parse('http://127.0.0.1:8080'),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: SalesScreen(
              ledger: api,
              sales: SalesApi(client: client, baseUri: api.baseUri),
              token: 'memory-token',
              companyId: 'company-a',
              companyName: 'Test Company A',
              role: 'company_administrator',
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('New invoice'));
    await tester.pumpAndSettle();

    final vat = find.text('No VAT');
    await tester.ensureVisible(vat);
    await tester.pumpAndSettle();
    expect(vat, findsOneWidget);
    await tester.tap(vat);
    await tester.pumpAndSettle();
    expect(find.text('VAT 10%'), findsOneWidget);
    expect(find.text('Zero-rated'), findsOneWidget);
    expect(find.text('Exempt'), findsOneWidget);
  });

  testWidgets('a new quotation uses the invoice line layout', (tester) async {
    final client = MockClient((request) async {
      final path = request.url.path;
      if (path.endsWith('/organizations')) {
        return http.Response(
          jsonEncode({
            'organizations': [
              {'id': 'customer-1', 'name': 'srk', 'is_customer': true},
            ],
          }),
          200,
        );
      }
      if (path.endsWith('/accounts')) {
        return http.Response(jsonEncode({'accounts': []}), 200);
      }
      if (path.endsWith('/tax-codes')) {
        return http.Response(jsonEncode({'tax_codes': []}), 200);
      }
      if (path.endsWith('/invoices')) {
        return http.Response(
          jsonEncode({
            'invoices': [],
            'total_count': 0,
            'total_amount': '0.000',
            'total_outstanding': '0.000',
          }),
          200,
        );
      }
      if (path.endsWith('/quotations')) {
        return http.Response(
          jsonEncode({
            'quotations': [],
            'total_count': 0,
            'total_amount': '0.000',
          }),
          200,
        );
      }
      if (path.endsWith('/receipts')) {
        return http.Response(
          jsonEncode({
            'receipts': [],
            'total_count': 0,
            'total_amount': '0.000',
            'total_unallocated': '0.000',
          }),
          200,
        );
      }
      if (path.endsWith('/contacts')) {
        return http.Response(jsonEncode({'contacts': []}), 200);
      }
      return http.Response('{}', 404);
    });
    final api = LedgerApi(
      client: client,
      baseUri: Uri.parse('http://127.0.0.1:8080'),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: SalesScreen(
              ledger: api,
              sales: SalesApi(client: client, baseUri: api.baseUri),
              token: 'memory-token',
              companyId: 'company-a',
              companyName: 'Test Company A',
              role: 'accountant',
              initialArea: 'quotations',
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('New quotation'));
    await tester.pumpAndSettle();

    expect(find.text('Quotation'), findsOneWidget);
    expect(find.text('Company'), findsOneWidget);
    expect(find.text('Quotation scope'), findsOneWidget);
    expect(find.text('Valid until'), findsOneWidget);
    expect(find.text('+ Add line'), findsOneWidget);
    expect(find.text('Issue quotation'), findsOneWidget);
    expect(find.text('Download PDF'), findsOneWidget);
    expect(find.text('Line description'), findsNothing);
  });

  testWidgets('a phone window keeps invoice fields and payment allocation reachable', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final client = MockClient((request) async {
      final path = request.url.path;
      if (path.endsWith('/organizations')) {
        return http.Response(
          jsonEncode({
            'organizations': [
              {'id': 'customer-1', 'name': 'srk', 'is_customer': true},
            ],
          }),
          200,
        );
      }
      if (path.endsWith('/accounts')) {
        return http.Response(
          jsonEncode({
            'accounts': [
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
      if (path.endsWith('/tax-codes')) {
        return http.Response(jsonEncode({'tax_codes': []}), 200);
      }
      if (path.endsWith('/invoices')) {
        return http.Response(
          jsonEncode({
            'invoices': [],
            'total_count': 0,
            'total_amount': '0.000',
            'total_outstanding': '0.000',
          }),
          200,
        );
      }
      if (path.endsWith('/quotations')) {
        return http.Response(
          jsonEncode({
            'quotations': [],
            'total_count': 0,
            'total_amount': '0.000',
          }),
          200,
        );
      }
      if (path.endsWith('/receipts')) {
        return http.Response(
          jsonEncode({
            'receipts': [],
            'total_count': 0,
            'total_amount': '0.000',
            'total_unallocated': '0.000',
          }),
          200,
        );
      }
      return http.Response('{}', 404);
    });
    final api = LedgerApi(
      client: client,
      baseUri: Uri.parse('http://127.0.0.1:8080'),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: SalesScreen(
              ledger: api,
              sales: SalesApi(client: client, baseUri: api.baseUri),
              token: 'memory-token',
              companyId: 'company-a',
              companyName: 'Test Company A',
              role: 'accountant',
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('New invoice'));
    await tester.pumpAndSettle();

    expect(find.text('Issue date'), findsOneWidget);
    expect(find.text('Invoice description'), findsOneWidget);
    expect(find.text('+ Add line'), findsOneWidget);
    expect(tester.takeException(), isNull);

    tester.view.viewInsets = const FakeViewPadding(bottom: 320);
    await tester.pump();
    expect(find.text('Invoice description'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.tap(find.text('Back to invoices'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Payments in'));
    await tester.pumpAndSettle();
    expect(find.text('New payment in'), findsOneWidget);
    expect(find.text('No payments yet.'), findsOneWidget);
  });
}

Map<String, Object> _tax(
  String id,
  String code,
  String name,
  String treatment,
  String rate,
) {
  return {
    'id': id,
    'code': code,
    'name': name,
    'treatment': treatment,
    'rate': rate,
    'active': true,
  };
}
