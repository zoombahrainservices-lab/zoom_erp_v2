import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zoom_accounting/home_dashboard.dart';
import 'package:zoom_accounting/ledger_api.dart';

void main() {
  testWidgets('a year opens its months, and a month opens its days', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final dayBookRanges = <String>[];
    final client = MockClient((request) async {
      final path = request.url.path;
      if (path.endsWith('/business-calendar')) {
        return http.Response(
          jsonEncode({'timezone': 'Asia/Bahrain', 'today': '2026-11-15'}),
          200,
        );
      }
      if (path.endsWith('/reports/day-book')) {
        final from = request.url.queryParameters['from'] ?? '';
        final to = request.url.queryParameters['to'] ?? '';
        dayBookRanges.add('$from..$to');
        final journals = [
          {
            'accounting_date': '2026-01-03',
            'posted_number': 1,
            'party_name': 'Gulf',
            'description': 'January rent',
            'lines': [
              {'debit': '10.000', 'credit': '0.000'},
            ],
          },
          {
            'accounting_date': '2026-03-10',
            'posted_number': 2,
            'party_name': 'NEX',
            'description': 'March rent',
            'lines': [
              {'debit': '20.000', 'credit': '0.000'},
            ],
          },
        ].where((journal) {
          final date = journal['accounting_date']! as String;
          return date.compareTo(from) >= 0 && date.compareTo(to) <= 0;
        }).toList();
        return http.Response(jsonEncode({'journals': journals}), 200);
      }
      if (path.endsWith('/reports/profit-and-loss')) {
        final from = request.url.queryParameters['from'] ?? '';
        final net = switch (from) {
          '2026-01-01' => '10.000',
          '2026-01-04' => '4.000',
          '2026-03-01' => '20.000',
          _ => '30.000',
        };
        return http.Response(
          jsonEncode({
            'revenue': net,
            'other_income': '0.000',
            'cost_of_sales': '0.000',
            'operating_expenses': '0.000',
            'other_expenses': '0.000',
            'finance_costs': '0.000',
            'income_tax': '0.000',
            'net_profit': net,
          }),
          200,
        );
      }
      return http.Response(jsonEncode({'error': 'missing'}), 404);
    });

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: DayBookPanel(
              ledger: LedgerApi(
                client: client,
                baseUri: Uri.parse('http://127.0.0.1:8080'),
              ),
              token: 'token',
              companyId: 'company-a',
              onSignedOut: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('This year').first);
    await tester.pumpAndSettle();

    expect(find.text('2026-01-01  to  2026-12-31'), findsOneWidget);
    expect(find.text('BHD 10.000'), findsWidgets);
    expect(dayBookRanges, isNot(contains('2026-01-01..2026-12-31')));

    await tester.tap(find.text('This month').first);
    await tester.pumpAndSettle();

    expect(
      dayBookRanges.any((range) => range.startsWith('2026-11-01..')),
      isTrue,
    );
  });
}
