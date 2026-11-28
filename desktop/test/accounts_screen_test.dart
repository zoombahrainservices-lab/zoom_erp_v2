import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zoom_accounting/accounts_screen.dart';
import 'package:zoom_accounting/ledger_api.dart';

Map<String, Object> _account(String id, String code, String name, bool active) {
  return {
    'id': id,
    'code': code,
    'name': name,
    'account_type': 'asset',
    'reporting_category': 'asset',
    'active': active,
    'is_cash_equivalent': false,
  };
}

void main() {
  testWidgets('the chart of accounts searches, filters and deactivates', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final accounts = [
      _account('cash', '1000', 'Cash', true),
      _account('old', '1900', 'Old deposits', false),
    ];
    final patches = <String>[];
    final client = MockClient((request) async {
      if (request.method == 'PATCH') {
        patches.add(request.url.pathSegments.last);
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        final row = accounts.firstWhere(
          (account) => account['id'] == request.url.pathSegments.last,
        );
        row['active'] = body['active'] as bool;
        return http.Response(jsonEncode(row), 200);
      }
      return http.Response(jsonEncode({'accounts': accounts}), 200);
    });
    final api = LedgerApi(
      client: client,
      baseUri: Uri.parse('http://127.0.0.1:8080'),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AccountsScreen(
            api: api,
            token: 'memory-token',
            companyId: 'company-a',
            companyName: 'Test Company A',
            role: 'company_administrator',
            embedded: true,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('accounts-list')), findsOneWidget);
    expect(find.text('Cash'), findsOneWidget);
    expect(find.text('Old deposits'), findsOneWidget);
    expect(find.byKey(const Key('account-add')), findsOneWidget);

    await tester.enterText(find.byKey(const Key('search-input')), 'deposit');
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(find.text('Cash'), findsNothing);
    expect(find.text('Old deposits'), findsOneWidget);

    await tester.tap(find.byKey(const Key('search-clear')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('filters-menu')));
    await tester.pumpAndSettle();
    await tester.tap(
      find.widgetWithText(CheckedPopupMenuItem<String>, 'Active'),
    );
    await tester.pumpAndSettle();
    expect(find.text('Old deposits'), findsNothing);
    expect(find.text('Cash'), findsOneWidget);

    await tester.tap(find.byKey(const Key('account-deactivate-cash')));
    await tester.pumpAndSettle();
    expect(patches, ['cash']);

    await tester.tap(find.byKey(const Key('account-add')));
    await tester.pumpAndSettle();
    expect(find.text('New account'), findsOneWidget);
    expect(find.byKey(const Key('account-add')), findsNothing);
  });
}
