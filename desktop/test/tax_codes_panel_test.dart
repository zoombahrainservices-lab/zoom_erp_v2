import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zoom_accounting/ledger_api.dart';
import 'package:zoom_accounting/sales_api.dart';
import 'package:zoom_accounting/tax_codes_panel.dart';

void main() {
  testWidgets('VAT codes use the shared list and add form', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final client = MockClient((request) async {
      if (request.url.path.endsWith('/tax-codes') && request.method == 'POST') {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        return http.Response(
          jsonEncode({
            'id': 'new',
            'code': body['code'],
            'name': body['name'],
            'treatment': body['treatment'],
            'rate': body['rate'],
          }),
          201,
        );
      }
      if (request.url.path.endsWith('/tax-codes')) {
        return http.Response(
          jsonEncode({
            'tax_codes': [
              {
                'id': 'exempt',
                'code': 'EXEMPT',
                'name': 'Exempt',
                'treatment': 'exempt',
                'rate': '0.000',
              },
              {
                'id': 'vat10',
                'code': 'VAT10',
                'name': 'VAT 10%',
                'treatment': 'standard',
                'rate': '10.000',
                'input_account_id': 'vat-in',
              },
            ],
          }),
          200,
        );
      }
      return http.Response(
        jsonEncode({
          'accounts': [
            {
              'id': 'vat-out',
              'code': '2100',
              'name': 'Output VAT',
              'account_type': 'liability',
              'reporting_category': 'liability',
              'active': true,
            },
          ],
        }),
        200,
      );
    });
    final api = LedgerApi(
      client: client,
      baseUri: Uri.parse('http://127.0.0.1:8080'),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TaxCodesPanel(
            ledger: api,
            sales: SalesApi(client: client, baseUri: api.baseUri),
            token: 'memory-token',
            companyId: 'company-a',
            canManage: true,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('tax-list')), findsOneWidget);
    expect(find.text('EXEMPT'), findsOneWidget);
    expect(find.text('VAT 10%'), findsOneWidget);
    expect(find.text('Tax codes'), findsNothing);
    expect(find.byKey(const Key('tax-add')), findsOneWidget);

    await tester.tap(find.byKey(const Key('tax-add')));
    await tester.pumpAndSettle();
    expect(find.text('New tax code'), findsOneWidget);
    expect(find.byKey(const Key('tax-code')), findsOneWidget);
    expect(find.byKey(const Key('tax-save')), findsOneWidget);
    expect(find.textContaining('has no input VAT account'), findsNothing);
  });

  testWidgets('a 10% code without input VAT account can be repaired once', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    Map<String, dynamic>? patched;
    final client = MockClient((request) async {
      if (request.method == 'PATCH') {
        patched = jsonDecode(request.body) as Map<String, dynamic>;
        return http.Response(jsonEncode({'id': 'vat10'}), 200);
      }
      if (request.url.path.endsWith('/tax-codes')) {
        return http.Response(
          jsonEncode({
            'tax_codes': [
              {
                'id': 'vat10',
                'code': 'VAT10',
                'name': 'VAT 10%',
                'treatment': 'standard',
                'rate': '10.000',
                'active': true,
                'input_account_id': patched == null ? null : 'vat-in',
              },
            ],
          }),
          200,
        );
      }
      return http.Response(
        jsonEncode({
          'accounts': [
            {
              'id': 'vat-in',
              'code': '1300',
              'name': 'Input VAT',
              'account_type': 'asset',
              'reporting_category': 'asset',
              'active': true,
            },
          ],
        }),
        200,
      );
    });
    final api = LedgerApi(
      client: client,
      baseUri: Uri.parse('http://127.0.0.1:8080'),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: TaxCodesPanel(
              ledger: api,
              sales: SalesApi(client: client, baseUri: api.baseUri),
              token: 'memory-token',
              companyId: 'company-a',
              canManage: true,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('VAT10 has no input VAT account'), findsOneWidget);

    await tester.tap(find.byType(DropdownButtonFormField<String>).first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Input VAT').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('tax-input-save-vat10')));
    await tester.pumpAndSettle();

    expect(patched, {
      'name': 'VAT 10%',
      'active': true,
      'input_account_id': 'vat-in',
    });
    expect(find.text('VAT10 has no input VAT account'), findsNothing);
  });
}
