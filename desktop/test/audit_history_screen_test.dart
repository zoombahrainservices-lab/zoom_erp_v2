import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zoom_accounting/audit_history_screen.dart';
import 'package:zoom_accounting/auth_api.dart';
import 'package:zoom_accounting/date_fields.dart';
import 'package:zoom_accounting/ledger_api.dart';

Map<String, dynamic> _reversal() => {
  'id': 'e1',
  'occurred_at': '2026-11-05T10:02:03.123456Z',
  'event_type': 'journal_reversed',
  'category': 'journals',
  'outcome': 'success',
  'actor': 'audit.owner',
  'target_user': null,
  'detail': 'journal reversed',
  'reason': 'Funding entered twice',
  'vertical': {'id': 'v1', 'code': 'NORTH', 'name': 'North'},
  'document': null,
  'journal': {
    'id': 'j2',
    'posted_number': 2,
    'number': 'JV-2',
    'reference': 'Reversal of JV-1',
  },
  'original': {'kind': 'journal', 'id': 'j1', 'number': 'JV-1'},
  'reversed_by': null,
};

Map<String, dynamic> _draft() => {
  'id': 'e2',
  'occurred_at': '2026-11-05T09:00:00.000001Z',
  'event_type': 'sales_invoice_saved',
  'category': 'sales',
  'outcome': 'success',
  'actor': 'audit.accountant',
  'target_user': null,
  'detail': 'draft version 2 saved; total 30.000 -> 45.000 BHD',
  'reason': null,
  'vertical': null,
  'document': {'kind': 'sales_invoice', 'id': 'i1', 'number': null},
  'journal': null,
  'original': null,
  'reversed_by': null,
};

void main() {
  test('only administrators and accountants with every vertical see it', () {
    CompanyAccess member(String role, bool all) =>
        CompanyAccess(id: 'c', name: 'C', role: role, allVerticals: all);
    expect(canViewAuditHistory(member('company_administrator', true)), isTrue);
    expect(canViewAuditHistory(member('accountant', true)), isTrue);
    expect(canViewAuditHistory(member('accountant', false)), isFalse);
    expect(canViewAuditHistory(member('viewer', true)), isFalse);
  });

  test('instants show local time with the UTC offset', () {
    const value = '2026-11-05T10:02:03.123456Z';
    final local = DateTime.parse(value).toLocal();
    final offset = local.timeZoneOffset;
    final minutes = offset.inMinutes.abs();
    String two(int number) => number.toString().padLeft(2, '0');
    expect(
      instantToDisplay(value),
      '${dateToDisplay(local)} ${two(local.hour)}:${two(local.minute)}:03 '
      'UTC${offset.isNegative ? '-' : '+'}${two(minutes ~/ 60)}:${two(minutes % 60)}',
    );
    expect(auditDayStart(DateTime(2026, 11, 5)), endsWith('Z'));
  });

  testWidgets('lists linked events, pages with the same filter, and exports', (
    tester,
  ) async {
    final requests = <Uri>[];
    final client = MockClient((request) async {
      requests.add(request.url);
      expect(request.headers['authorization'], 'Bearer memory-token');
      if (request.url.path.endsWith('/audit-events.csv')) {
        return http.Response('occurred_at_utc,category\n', 200);
      }
      if (request.url.queryParameters['cursor'] == null) {
        return http.Response(
          jsonEncode({
            'events': [_reversal()],
            'next_cursor': 'page-2',
          }),
          200,
        );
      }
      return http.Response(
        jsonEncode({
          'events': [_draft()],
          'next_cursor': null,
        }),
        200,
      );
    });
    final saved = <String, List<int>>{};
    tester.view.physicalSize = const Size(1600, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: AuditHistoryScreen(
              api: LedgerApi(
                client: client,
                baseUri: Uri.parse('http://127.0.0.1:8080'),
              ),
              token: 'memory-token',
              companyId: 'company-a',
              verticals: const [
                BusinessVertical(id: 'v1', code: 'NORTH', name: 'North'),
              ],
              save: (name, bytes) async {
                saved[name] = bytes;
                return 'Saved $name';
              },
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(requests.single.path, '/companies/company-a/audit-events');
    expect(requests.single.queryParameters, isEmpty);
    expect(find.text('Journal reversed'), findsOneWidget);
    expect(find.text('audit.owner'), findsOneWidget);
    expect(find.text('Journal JV-2'), findsOneWidget);
    expect(find.text('NORTH North'), findsOneWidget);
    expect(find.text('Funding entered twice'), findsOneWidget);
    expect(find.text('Corrects Journal JV-1'), findsOneWidget);
    expect(
      find.text(instantToDisplay('2026-11-05T10:02:03.123456Z')),
      findsOneWidget,
    );

    await tester.tap(find.text('Today'));
    await tester.tap(find.byKey(const Key('audit-category')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Journals and periods').last);
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('audit-search')), 'JV-1');
    await tester.tap(find.byKey(const Key('audit-show')));
    await tester.pumpAndSettle();

    final today = DateTime.now();
    final filtered = requests.last.queryParameters;
    expect(filtered['category'], 'journals');
    expect(filtered['search'], 'JV-1');
    expect(filtered['from'], auditDayStart(today));
    expect(
      filtered['to'],
      auditDayStart(DateTime(today.year, today.month, today.day + 1)),
    );

    await tester.tap(find.byKey(const Key('audit-more')));
    await tester.pumpAndSettle();
    final more = requests.last.queryParameters;
    expect(more['cursor'], 'page-2');
    expect(more['category'], 'journals');
    expect(more['from'], filtered['from']);
    expect(find.text('Journal reversed'), findsOneWidget);
    expect(find.text('Sales invoice saved'), findsOneWidget);
    expect(find.text('Sales invoice (draft)'), findsOneWidget);
    expect(find.byKey(const Key('audit-more')), findsNothing);

    await tester.tap(find.byKey(const Key('audit-export')));
    await tester.pumpAndSettle();
    expect(requests.last.path, '/companies/company-a/audit-events.csv');
    expect(requests.last.queryParameters['category'], 'journals');
    expect(requests.last.queryParameters.containsKey('cursor'), isFalse);
    expect(utf8.decode(saved['audit-history.csv']!), startsWith('occurred_at'));
    expect(find.text('Saved audit-history.csv'), findsOneWidget);
  });

  testWidgets('a refused request shows the service message', (tester) async {
    final client = MockClient(
      (request) async => http.Response(
        jsonEncode({
          'error': 'company_wide_required',
          'message': 'Audit history covers every vertical, so it needs access to all verticals.',
        }),
        403,
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: AuditHistoryScreen(
              api: LedgerApi(
                client: client,
                baseUri: Uri.parse('http://127.0.0.1:8080'),
              ),
              token: 'memory-token',
              companyId: 'company-a',
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.text(
        'Audit history covers every vertical, so it needs access to all verticals.',
      ),
      findsOneWidget,
    );
    expect(find.byKey(const Key('audit-table')), findsNothing);
  });

  testWidgets('a service without the route is named as older', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: AuditHistoryScreen(
              api: LedgerApi(
                client: MockClient((request) async => http.Response('', 404)),
                baseUri: Uri.parse('http://127.0.0.1:8080'),
              ),
              token: 'memory-token',
              companyId: 'company-a',
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.text(
        'The running service is older than this application and has no audit history yet.',
      ),
      findsOneWidget,
    );
  });
}
