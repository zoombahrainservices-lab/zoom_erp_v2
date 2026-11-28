import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zoom_accounting/ledger_api.dart';
import 'package:zoom_accounting/parties_screen.dart';

void main() {
  testWidgets('search stays in place when returning from a party', (
    tester,
  ) async {
    final requests = <String>[];
    final client = MockClient((request) async {
      requests.add('${request.method} ${request.url}');
      final path = request.url.path;
      if (path.endsWith('/organization-balances')) {
        return http.Response(
          jsonEncode({
            'as_of': '2026-11-07',
            'basis': 'Posted documents.',
            'scope': {
              'kind': 'vertical',
              'complete': false,
              'note': 'This vertical only.',
            },
            'balances': [
              {
                'organization_id': 'party-1',
                'customer_receivable': '10.000',
                'customer_advances': '0.000',
                'customer_credits': '2.000',
                'supplier_payable': '0.000',
                'supplier_advances': '0.000',
                'supplier_credits': '0.000',
              },
            ],
          }),
          200,
        );
      }
      if (path.endsWith('/party-1/contacts')) {
        return http.Response(jsonEncode({'contacts': <Object>[]}), 200);
      }
      if (path.endsWith('/party-1')) {
        return http.Response(jsonEncode(_party()), 200);
      }
      final query = request.url.queryParameters['q'] ?? '';
      final parties = query.isEmpty || query.toLowerCase() == 'harbor'
          ? [_party()]
          : <Object>[];
      return http.Response(
        jsonEncode({'organizations': parties, 'next_cursor': null}),
        200,
      );
    });
    await tester.binding.setSurfaceSize(const Size(1100, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: PartiesScreen(
              api: LedgerApi(
                client: client,
                baseUri: Uri.parse('http://127.0.0.1:8080'),
              ),
              token: 'token',
              companyId: 'company',
              companyName: 'Zoom Group',
              role: 'viewer',
              onOpenSale: (_, _, {required editor}) {},
              onOpenPurchase: (_, _) {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Party ID'), findsOneWidget);
    expect(find.text('ZGC-ORG-000001'), findsOneWidget);
    expect(find.byKey(const Key('pager-label')), findsOneWidget);
    expect(find.byKey(const Key('search-input')), findsOneWidget);
    expect(find.text('—'), findsWidgets);
    expect(find.textContaining('Receivable 10.000'), findsOneWidget);
    expect(find.text('Edit party'), findsNothing);

    await tester.enterText(find.byKey(const Key('search-input')), 'Harbor');
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    expect(requests.any((request) => request.contains('q=Harbor')), isTrue);

    await tester.tap(find.textContaining('Harbor Trading'));
    await tester.pumpAndSettle();
    expect(find.text('No separate shipping address.'), findsOneWidget);
    expect(find.text('No credit limit.'), findsOneWidget);
    expect(find.text('Available posted credit'), findsOneWidget);
    expect(find.text('2.000 BHD'), findsOneWidget);
    expect(find.text('Edit party'), findsNothing);

    await tester.tap(find.byKey(const Key('party-back')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    final search = tester.widget<TextField>(
      find.byKey(const Key('search-input')),
    );
    expect(search.controller?.text, 'Harbor');
  });

  testWidgets('a narrow party list keeps email and balance readable', (
    tester,
  ) async {
    final client = MockClient((request) async {
      if (request.url.path.endsWith('/organization-balances')) {
        return http.Response(
          jsonEncode({
            'as_of': '2026-11-07',
            'scope': {
              'kind': 'company',
              'complete': true,
              'note': 'Complete company books.',
            },
            'balances': [
              {
                'organization_id': 'party-1',
                'customer_receivable': '10.000',
                'customer_advances': '0.000',
                'customer_credits': '0.000',
                'supplier_payable': '4.000',
                'supplier_advances': '0.000',
                'supplier_credits': '0.000',
              },
            ],
          }),
          200,
        );
      }
      return http.Response(
        jsonEncode({
          'organizations': [_party(both: true)],
        }),
        200,
      );
    });
    tester.view.physicalSize = const Size(390, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: PartiesScreen(
              api: LedgerApi(
                client: client,
                baseUri: Uri.parse('http://127.0.0.1:8080'),
              ),
              token: 'token',
              companyId: 'company',
              companyName: 'Zoom Group',
              role: 'company_administrator',
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('row-party-1')), findsOneWidget);
    expect(find.text('Email'), findsOneWidget);
    expect(find.textContaining('Receivable 10.000'), findsOneWidget);
    expect(find.textContaining('Payable 4.000'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('add party opens in a dialog', (tester) async {
    final client = MockClient((request) async {
      if (request.url.path.endsWith('/organization-balances')) {
        return http.Response(
          jsonEncode({
            'as_of': '2026-11-07',
            'scope': {'kind': 'company', 'complete': true, 'note': ''},
            'balances': <Object>[],
          }),
          200,
        );
      }
      return http.Response(
        jsonEncode({
          'organizations': [_party()],
        }),
        200,
      );
    });
    await tester.binding.setSurfaceSize(const Size(1100, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: PartiesScreen(
              api: LedgerApi(
                client: client,
                baseUri: Uri.parse('http://127.0.0.1:8080'),
              ),
              token: 'token',
              companyId: 'company',
              companyName: 'Zoom Group',
              role: 'company_administrator',
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('New party'), findsNothing);

    await tester.tap(find.byKey(const Key('party-add')));
    await tester.pumpAndSettle();
    expect(find.text('New party'), findsOneWidget);
    expect(find.text('Organization name'), findsOneWidget);
    expect(find.byKey(const Key('party-table')), findsOneWidget);

    await tester.ensureVisible(find.text('Close'));
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(find.text('New party'), findsNothing);
    expect(find.byKey(const Key('party-table')), findsOneWidget);
  });

  testWidgets('duplicate check shows the match and removes one party', (
    tester,
  ) async {
    final requests = <String>[];
    final client = MockClient((request) async {
      requests.add('${request.method} ${request.url.path}');
      final path = request.url.path;
      if (path.endsWith('/organization-balances')) {
        return http.Response(
          jsonEncode({
            'as_of': '2026-11-08',
            'scope': {'kind': 'company', 'complete': true, 'note': ''},
            'balances': <Object>[],
          }),
          200,
        );
      }
      if (path.endsWith('/organization-duplicates')) {
        return http.Response(
          jsonEncode({
            'duplicates': [
              {
                'reasons': 'name, phone',
                'left': _matchParty('party-1', 'Harbor Trading', '17999000'),
                'right': _matchParty('party-2', 'Harbor Trading', '17999000'),
              },
            ],
          }),
          200,
        );
      }
      if (request.method == 'POST' &&
          path.endsWith('/organizations/party-2/deactivate')) {
        return http.Response(
          jsonEncode({..._party(), 'id': 'party-2', 'active': false}),
          200,
        );
      }
      return http.Response(
        jsonEncode({
          'organizations': [_party()],
          'next_cursor': null,
        }),
        200,
      );
    });
    await tester.binding.setSurfaceSize(const Size(1100, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: PartiesScreen(
              api: LedgerApi(
                client: client,
                baseUri: Uri.parse('http://127.0.0.1:8080'),
              ),
              token: 'token',
              companyId: 'company',
              companyName: 'Zoom Group',
              role: 'accountant',
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('party-add')), findsNothing);
    await tester.tap(find.byKey(const Key('control-actions')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('party-duplicate-review')));
    await tester.pumpAndSettle();
    expect(find.text('Same name and phone.'), findsOneWidget);
    expect(find.text('Phone: 17999000'), findsNWidgets(2));

    await tester.tap(find.byKey(const Key('party-remove-party-2')));
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.text('Remove'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Same name and phone.'), findsNothing);
    expect(
      requests.any(
        (request) =>
            request ==
            'POST /companies/company/organizations/party-2/deactivate',
      ),
      isTrue,
    );
  });
}

Map<String, Object> _matchParty(String id, String name, String phone) {
  return {
    'id': id,
    'party_id': id == 'party-1' ? 'ZGC-ORG-000001' : 'ZGC-ORG-000002',
    'name': name,
    'is_customer': true,
    'is_supplier': false,
    'phone': phone,
    'email': '',
    'active': true,
  };
}

Map<String, Object> _party({bool both = false}) {
  return {
    'id': 'party-1',
    'name': 'Harbor Trading',
    'is_customer': true,
    'is_supplier': both,
    'billing_address': 'Road 4',
    'billing': {
      'building': '',
      'street': '',
      'block': '',
      'city': '',
      'country': '',
      'postal_code': '',
    },
    'shipping_same_as_billing': false,
    'shipping': {
      'building': '',
      'street': '',
      'block': '',
      'city': '',
      'country': '',
      'postal_code': '',
    },
    'tax_identifier': '',
    'phone': '17999000',
    'email': '',
    'active': true,
    'references': ['ZGC-ORG-000001'],
  };
}
