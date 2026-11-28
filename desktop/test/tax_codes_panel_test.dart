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
  });
}
