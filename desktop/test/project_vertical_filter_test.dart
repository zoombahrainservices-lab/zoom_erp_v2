import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zoom_accounting/jobs_api.dart';
import 'package:zoom_accounting/jobs_screen.dart';
import 'package:zoom_accounting/ledger_api.dart';
import 'package:zoom_accounting/sales_api.dart';
import 'package:zoom_accounting/ui/list_memory.dart';

void main() {
  test('a custom number follows the stored vertical', () {
    const rows = [
      {
        'id': 'events',
        'code': 'MIT-001',
        'vertical_id': 'events-id',
        'vertical_code': 'EVN',
      },
      {
        'id': 'logistics-open',
        'code': 'MIT-001',
        'vertical_id': 'logistics-id',
        'vertical_code': 'LOG',
      },
      {
        'id': 'logistics-done',
        'code': 'SHIP-7',
        'vertical_id': 'logistics-id',
        'vertical_code': 'LOG',
      },
      {
        'id': 'loose',
        'code': 'EVN-999',
        'vertical_id': null,
        'vertical_code': null,
      },
    ];

    final logistics = projectsMatchingVertical(
      rows,
      verticalId: 'logistics-id',
    );
    expect(logistics.map((row) => row['id']), [
      'logistics-open',
      'logistics-done',
    ]);

    final unassigned = projectsMatchingVertical(rows, unassigned: true);
    expect(unassigned.map((row) => row['id']), ['loose']);
    expect(
      projectsMatchingVertical(rows).map((row) => row['id']),
      ['events', 'logistics-open', 'logistics-done', 'loose'],
    );
  });

  testWidgets('the projects filter keeps one vertical in list and board', (
    tester,
  ) async {
    final requests = <Uri>[];
    final client = MockClient((request) async {
      requests.add(request.url);
      if (request.url.path.endsWith('/verticals')) {
        return http.Response(
          jsonEncode({
            'all_verticals': true,
            'unassigned_visible': true,
            'verticals': [
              {'id': 'events-id', 'code': 'EVN', 'name': 'Zoom Events'},
              {'id': 'logistics-id', 'code': 'LOG', 'name': 'Zoom Logistics'},
            ],
          }),
          200,
        );
      }
      if (request.url.path.endsWith('/jobs')) {
        return http.Response(jsonEncode(_page()), 200);
      }
      return http.Response('{}', 404);
    });
    final sales = SalesApi(
      client: client,
      baseUri: Uri.parse('http://127.0.0.1:8080'),
    );
    await _pump(
      tester,
      JobsScreen(
        sales: sales,
        ledger: LedgerApi(client: client, baseUri: sales.baseUri),
        token: 'token',
        companyId: 'company-a',
        role: 'company_administrator',
      ),
    );

    expect(find.text('MIT-001'), findsOneWidget);
    expect(find.text('CAB-14'), findsOneWidget);
    expect(find.text('SHIP-7'), findsOneWidget);
    expect(find.text('EVN-999'), findsOneWidget);

    await tester.tap(find.byKey(const Key('vertical-menu')));
    await tester.pumpAndSettle();
    expect(find.text('All verticals'), findsOneWidget);
    expect(find.text('LOG · Zoom Logistics'), findsOneWidget);
    expect(find.text('Unassigned'), findsOneWidget);
    expect(_menuItem('Planned'), findsNothing);
    expect(_menuItem('All statuses'), findsNothing);
    await tester.tap(_menuItem('LOG · Zoom Logistics'));
    await tester.pumpAndSettle();

    expect(find.text('MIT-001'), findsNothing);
    expect(find.text('EVN-999'), findsNothing);
    expect(find.text('CAB-14'), findsOneWidget);
    expect(find.text('SHIP-7'), findsOneWidget);
    expect(
      requests.where((uri) => uri.path.endsWith('/jobs')).last.queryParameters['vertical'],
      'logistics-id',
    );

    await tester.tap(find.byKey(const Key('view-kanban')));
    await tester.pumpAndSettle();
    expect(find.text('MIT-001'), findsNothing);
    expect(find.text('CAB-14'), findsOneWidget);
    expect(find.text('SHIP-7'), findsOneWidget);
    expect(find.text('Planned (1)'), findsOneWidget);
    expect(find.text('Completed (1)'), findsOneWidget);
    expect(find.byKey(const Key('board-pending')), findsNothing);
    expect(find.byKey(const Key('board-in_progress')), findsNothing);
    expect(find.byKey(const Key('board-cancelled')), findsNothing);

    await tester.tap(find.byKey(const Key('status-menu')));
    await tester.pumpAndSettle();
    expect(_menuItem('All statuses'), findsOneWidget);
    expect(_menuItem('Planned'), findsOneWidget);
    expect(_menuItem('LOG · Zoom Logistics'), findsNothing);
    await tester.tapAt(const Offset(8, 8));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('vertical-menu')));
    await tester.pumpAndSettle();
    await tester.tap(_menuItem('Unassigned'));
    await tester.pumpAndSettle();
    expect(find.text('EVN-999'), findsOneWidget);
    expect(find.text('CAB-14'), findsNothing);
    expect(find.text('MIT-001'), findsNothing);
    expect(find.text('Planned (1)'), findsOneWidget);
    expect(find.byKey(const Key('board-done')), findsNothing);
    expect(
      requests.where((uri) => uri.path.endsWith('/jobs')).last.queryParameters['vertical'],
      'unassigned',
    );

    await tester.tap(find.byKey(const Key('vertical-menu')));
    await tester.pumpAndSettle();
    await tester.tap(_menuItem('All verticals'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('board-pending')), findsOneWidget);
    expect(find.byKey(const Key('board-planned')), findsOneWidget);
    expect(find.byKey(const Key('board-in_progress')), findsOneWidget);
    expect(find.byKey(const Key('board-done')), findsOneWidget);
    expect(find.byKey(const Key('board-cancelled')), findsOneWidget);

    await tester.tap(find.byKey(const Key('status-menu')));
    await tester.pumpAndSettle();
    await tester.tap(_menuItem('Completed'));
    await tester.pumpAndSettle();
    expect(find.text('Completed (1)'), findsOneWidget);
    expect(find.text('SHIP-7'), findsOneWidget);
    expect(find.byKey(const Key('board-done')), findsOneWidget);
    expect(find.byKey(const Key('board-pending')), findsNothing);
    expect(find.byKey(const Key('board-planned')), findsNothing);
    expect(find.byKey(const Key('board-in_progress')), findsNothing);
    expect(find.byKey(const Key('board-cancelled')), findsNothing);
  });

  testWidgets('a logistics-only workspace hides the other vertical', (
    tester,
  ) async {
    final client = MockClient((request) async {
      if (request.url.path.endsWith('/verticals')) {
        return http.Response(
          jsonEncode({
            'all_verticals': false,
            'unassigned_visible': false,
            'verticals': [
              {'id': 'logistics-id', 'code': 'LOG', 'name': 'Zoom Logistics'},
            ],
          }),
          200,
        );
      }
      if (request.url.path.endsWith('/jobs')) {
        return http.Response(jsonEncode(_page()), 200);
      }
      return http.Response('{}', 404);
    });
    final sales = SalesApi(
      client: client,
      baseUri: Uri.parse('http://127.0.0.1:8080'),
      scope: const ApiScope(query: 'logistics-id', verticalId: 'logistics-id'),
    );
    await _pump(
      tester,
      JobsScreen(
        sales: sales,
        ledger: LedgerApi(
          client: client,
          baseUri: sales.baseUri,
          scope: sales.scope,
        ),
        token: 'token',
        companyId: 'company-a',
        role: 'employee',
      ),
    );

    expect(find.text('MIT-001'), findsNothing);
    expect(find.text('EVN-999'), findsNothing);
    expect(find.text('CAB-14'), findsOneWidget);
    expect(find.text('SHIP-7'), findsOneWidget);

    await tester.tap(find.byKey(const Key('vertical-menu')));
    await tester.pumpAndSettle();
    expect(_menuItem('LOG · Zoom Logistics'), findsOneWidget);
    expect(find.text('EVN · Zoom Events'), findsNothing);
    expect(find.text('All verticals'), findsNothing);
    expect(find.text('Unassigned'), findsNothing);
  });
}

Map<String, dynamic> _page() => {
  'jobs': [
    _job('events', 'MIT-001', 'events-id', 'EVN', 'planned', 'Harbour opening'),
    _job('open', 'CAB-14', 'logistics-id', 'LOG', 'planned', 'Warehouse move'),
    _job('done', 'SHIP-7', 'logistics-id', 'LOG', 'done', 'Delivered cargo'),
    _job('loose', 'EVN-999', null, null, 'planned', 'No vertical'),
  ],
  'total': 4,
  'totals': {'revenue': '0.000', 'cost': '0.000', 'margin': '0.000'},
  'unallocated': {'revenue': '0.000', 'cost': '0.000'},
  'costs_visible': true,
  'basis': '',
};

Map<String, dynamic> _job(
  String id,
  String code,
  String? verticalId,
  String? verticalCode,
  String stage,
  String name,
) => {
  'id': id,
  'code': code,
  'name': name,
  'stage': stage,
  'vertical_id': verticalId,
  'vertical_code': verticalCode,
  'customer_name': '',
  'responsible': '',
  'margin': '0.000',
  'revenue': '0.000',
  'cost': '0.000',
};

Finder _menuItem(String label) {
  return find.ancestor(
    of: find.text(label),
    matching: find.byType(CheckedPopupMenuItem<String>),
  );
}

Future<void> _pump(WidgetTester tester, Widget child) async {
  tester.view.physicalSize = const Size(1440, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    ListMemoryScope(
      memory: ListMemory(),
      child: MaterialApp(
        home: Scaffold(body: SingleChildScrollView(child: child)),
      ),
    ),
  );
  await tester.pumpAndSettle();
}
