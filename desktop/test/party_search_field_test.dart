import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zoom_accounting/ledger_api.dart';
import 'package:zoom_accounting/party_search_field.dart';

void main() {
  testWidgets('search filters by name, selects, and keeps the edit selection', (
    tester,
  ) async {
    final seen = <Uri>[];
    final client = MockClient((request) async {
      seen.add(request.url);
      final query = request.url.queryParameters['q'] ?? '';
      final role = request.url.queryParameters['role'];
      expect(request.url.path, '/companies/company-a/organizations');
      expect(role, 'customer');
      final rows = [
        if (query.isEmpty || 'harbour'.contains(query.toLowerCase()))
          {
            'id': 'cust-1',
            'name': 'Harbour Trading',
            'party_id': 'ZGC-ORG-14',
            'phone': '17111111',
            'tax_identifier': '200000000000002',
            'is_customer': true,
          },
      ];
      return http.Response(
        jsonEncode({
          'organizations': rows,
          'next_cursor': null,
          'total': rows.length,
        }),
        200,
      );
    });
    String? selected = 'cust-1';
    Map<String, dynamic>? selectedParty = {
      'id': 'cust-1',
      'name': 'Harbour Trading',
      'party_id': 'ZGC-ORG-14',
    };
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) {
              return PartySearchField(
                ledger: LedgerApi(
                  client: client,
                  baseUri: Uri.parse('http://127.0.0.1:8080'),
                ),
                token: 'token',
                companyId: 'company-a',
                role: 'customer',
                label: 'Customer',
                selectedId: selected,
                selectedParty: selectedParty,
                onSelected: (party) {
                  setState(() {
                    selected = party?['id'] as String?;
                    selectedParty = party;
                  });
                },
              );
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('ZGC-ORG-14 — Harbour Trading'), findsOneWidget);
    expect(seen, isEmpty);

    await tester.tap(find.byKey(const Key('party-search-customer')));
    await tester.pumpAndSettle();
    expect(find.text('Harbour Trading'), findsWidgets);
    expect(
      find.text('ZGC-ORG-14 · 17111111 · 200000000000002'),
      findsOneWidget,
    );

    await tester.enterText(
      find.byKey(const Key('party-search-customer')),
      'missing',
    );
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    expect(find.text('No matching customer.'), findsOneWidget);

    await tester.tap(find.byKey(const Key('party-search-clear-customer')));
    await tester.pumpAndSettle();
    expect(selected, isNull);
    expect(find.text('Harbour Trading'), findsWidgets);

    await tester.enterText(
      find.byKey(const Key('party-search-customer')),
      'har',
    );
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();

    expect(selected, 'cust-1');
    expect(find.text('ZGC-ORG-14 — Harbour Trading'), findsOneWidget);
    expect(find.text('No matching customer.'), findsNothing);
  });

  testWidgets('an empty supplier catalog says none exist yet', (tester) async {
    final client = MockClient((request) async {
      expect(request.url.queryParameters['role'], 'supplier');
      expect(request.url.path, contains('/companies/company-b/'));
      return http.Response(
        jsonEncode({
          'organizations': <Object>[],
          'next_cursor': null,
          'total': 0,
        }),
        200,
      );
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PartySearchField(
            ledger: LedgerApi(
              client: client,
              baseUri: Uri.parse('http://127.0.0.1:8080'),
            ),
            token: 'token',
            companyId: 'company-b',
            role: 'supplier',
            label: 'Supplier',
            onSelected: (_) {},
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const Key('party-search-supplier')));
    await tester.pumpAndSettle();
    expect(find.text('No suppliers yet.'), findsOneWidget);
    expect(find.text('Searching…'), findsNothing);
  });
}
