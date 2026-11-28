import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zoom_accounting/people_screen.dart';
import 'package:zoom_accounting/sales_api.dart';

void main() {
  testWidgets('a monthly expense reminder is saved and marked done', (
    tester,
  ) async {
    final calls = <String>[];
    String? saved;
    String? completed;
    var listed = 0;
    final client = MockClient((request) async {
      calls.add('${request.method} ${request.url.path}');
      if (request.url.path.endsWith('/obligations') && request.method == 'GET') {
        listed += 1;
        return http.Response(
          jsonEncode({
            'obligations': [
              {
                'id': 'ob-1',
                'kind': 'expense',
                'title': 'Office rent',
                'recurrence': listed == 1 ? 'monthly' : 'monthly',
                'next_due': listed == 1 ? '2026-01-31' : '2026-02-28',
                'status': 'active',
                'source_note': 'Expense category: Rent',
                'version': listed,
                'month_end': true,
                'overdue': false,
              },
            ],
            'note': 'Dates are saved by the company.',
          }),
          200,
        );
      }
      if (request.url.path.endsWith('/staff')) {
        return http.Response(jsonEncode({'staff': []}), 200);
      }
      if (request.url.path.endsWith('/expense-categories')) {
        return http.Response(
          jsonEncode({
            'categories': [
              {'id': 'cat-1', 'name': 'Rent', 'active': true},
            ],
          }),
          200,
        );
      }
      if (request.method == 'POST' &&
          request.url.path.endsWith('/obligations')) {
        saved = request.body;
        return http.Response(jsonEncode({'id': 'ob-2'}), 200);
      }
      if (request.method == 'POST' &&
          request.url.path.endsWith('/obligations/ob-1')) {
        completed = request.body;
        return http.Response(
          jsonEncode({'id': 'ob-1', 'action': 'complete', 'posted': false}),
          200,
        );
      }
      return http.Response(jsonEncode({}), 200);
    });
    await tester.binding.setSurfaceSize(const Size(1600, 1200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: PeopleScreen(
              sales: SalesApi(
                client: client,
                baseUri: Uri.parse('http://127.0.0.1:8080'),
              ),
              token: 'token',
              companyId: 'company-1',
              role: 'accountant',
              section: 'obligations',
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Office rent'), findsOneWidget);
    expect(find.text('Monthly, month end'), findsOneWidget);
    expect(find.text('Expense'), findsWidgets);

    await tester.tap(find.text('Mark done'));
    await tester.pumpAndSettle();
    expect(completed, isNotNull);
    expect(jsonDecode(completed!), containsPair('action', 'complete'));
    expect(jsonDecode(completed!), containsPair('version', 1));
    expect(
      calls.any((call) => call == 'PUT /companies/company-1/obligations/ob-1'),
      isFalse,
    );
    expect(find.textContaining('Marked done'), findsOneWidget);
    expect(find.text('2026-02-28'), findsOneWidget);

    await tester.enterText(find.widgetWithText(TextField, 'Reminder'), 'EWA');
    await tester.tap(find.text('Once'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Yearly').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Add reminder'));
    await tester.pumpAndSettle();
    final body = jsonDecode(saved!) as Map<String, dynamic>;
    expect(body['title'], 'EWA');
    expect(body['recurrence'], 'yearly');
    expect(body['kind'], 'other');
    expect(body['month_end'], false);
  });
}
