import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zoom_accounting/rental_share_panel.dart';
import 'package:zoom_accounting/sales_api.dart';

void main() {
  test('rental status comes from the activity, not its name', () {
    expect(
      isRentalActivity({
        'id': 'edama',
        'name': 'Landlord',
        'rental_category_id': 'office-rent',
      }),
      isTrue,
    );
    expect(
      isRentalActivity({
        'id': 'office',
        'name': 'Something else',
        'code': 'OFFICE_RENT',
      }),
      isTrue,
    );
    expect(
      isRentalActivity({
        'id': 'ad',
        'name': 'Edama Offices',
        'code': 'ADVERTISING',
      }),
      isFalse,
    );
  });

  test('one rental activity uses the cost already on the record', () {
    final plan = planRentalSave(
      rental: true,
      split: false,
      month: '2026-12-15',
      documentDate: '2026-12-02',
      activityId: 'edama',
      sourceAmount: '500.000',
      singleRole: 'landlord_rent',
      rows: const [],
    );
    expect(plan.error, isNull);
    expect(plan.shares, [
      {
        'property_activity_id': 'edama',
        'period': '2026-12-01',
        'role': 'landlord_rent',
        'amount': '500.000',
      },
    ]);
  });

  test('a split must add up to the eligible cost', () {
    final rows = [
      RentalShareDraft(propertyId: 'warehouse-a', period: '2026-12-01', amount: '200.000'),
      RentalShareDraft(propertyId: 'warehouse-b', period: '2026-12-01', amount: '200.000'),
    ];
    addTearDown(() {
      for (final row in rows) {
        row.dispose();
      }
    });
    final plan = planRentalSave(
      rental: true,
      split: true,
      month: '',
      documentDate: '2026-12-02',
      activityId: 'warehouse-a',
      sourceAmount: '500.000',
      singleRole: 'landlord_rent',
      rows: rows,
    );
    expect(plan.shares, isEmpty);
    expect(plan.error, contains('500.000'));
  });

  test('a non-rental activity clears the rental assignment', () {
    final plan = planRentalSave(
      rental: false,
      split: true,
      month: '2026-12-01',
      documentDate: '2026-12-02',
      activityId: 'advertising',
      sourceAmount: '500.000',
      singleRole: 'landlord_rent',
      rows: const [],
    );
    expect(plan.error, isNull);
    expect(plan.shares, isEmpty);
  });

  test('saving and retrying a rental bill posts one assignment each time', () async {
    final posts = <Map<String, dynamic>>[];
    final client = MockClient((request) async {
      if (request.method == 'GET') {
        return http.Response(
          jsonEncode({
            'source_amount': '500.000',
            'source_state': 'draft',
            'shares': const [],
          }),
          200,
        );
      }
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      posts.add(body);
      return http.Response(
        jsonEncode({
          'source_amount': '500.000',
          'source_state': 'draft',
          'shares': body['shares'],
        }),
        200,
      );
    });
    final sales = SalesApi(
      client: client,
      baseUri: Uri.parse('http://127.0.0.1:8080'),
    );
    final state = RentalCostState()..month.text = '2026-12-01';
    addTearDown(state.dispose);
    final activities = [
      {
        'id': 'edama',
        'name': 'Edama Offices',
        'rental_category_id': 'office-rent',
      },
    ];
    for (var attempt = 0; attempt < 2; attempt += 1) {
      final error = await saveRentalCost(
        sales: sales,
        token: 'token',
        companyId: 'company',
        sourceKind: 'supplier_bill',
        sourceId: 'bill-1',
        activityId: 'edama',
        activities: activities,
        documentDate: '2026-12-02',
        state: state,
      );
      expect(error, isNull);
    }
    expect(posts, hasLength(2));
    expect(posts.first['shares'], posts.last['shares']);
    expect(posts.first['shares'], [
      {
        'property_activity_id': 'edama',
        'period': '2026-12-01',
        'role': 'landlord_rent',
        'amount': '500.000',
      },
    ]);
  });

  test('a saved split is kept, and a wrong total is not saved over it', () async {
    final posts = <List<dynamic>>[];
    final savedShares = [
      {
        'property_id': 'warehouse-a',
        'period': '2026-12-01',
        'role': 'landlord_rent',
        'amount': '300.000',
      },
      {
        'property_id': 'warehouse-b',
        'period': '2026-12-01',
        'role': 'landlord_rent',
        'amount': '200.000',
      },
    ];
    final client = MockClient((request) async {
      if (request.method == 'POST') {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        posts.add(body['shares'] as List<dynamic>);
      }
      return http.Response(
        jsonEncode({
          'source_amount': '500.000',
          'source_state': 'draft',
          'shares': savedShares,
        }),
        200,
      );
    });
    final sales = SalesApi(
      client: client,
      baseUri: Uri.parse('http://127.0.0.1:8080'),
    );
    final state = RentalCostState();
    addTearDown(state.dispose);
    final error = await saveRentalCost(
      sales: sales,
      token: 'token',
      companyId: 'company',
      sourceKind: 'supplier_bill',
      sourceId: 'bill-1',
      activityId: 'warehouse-a',
      activities: [
        {
          'id': 'warehouse-a',
          'name': 'Warehouse A',
          'rental_category_id': 'warehouse-rent',
        },
      ],
      documentDate: '2026-12-02',
      state: state,
    );
    state.rows.first.amount.text = '100.000';
    final again = await saveRentalCost(
      sales: sales,
      token: 'token',
      companyId: 'company',
      sourceKind: 'supplier_bill',
      sourceId: 'bill-1',
      activityId: 'warehouse-a',
      activities: [
        {
          'id': 'warehouse-a',
          'name': 'Warehouse A',
          'rental_category_id': 'warehouse-rent',
        },
      ],
      documentDate: '2026-12-02',
      state: state,
    );
    expect(error, isNull);
    expect(again, contains('500.000'));
    expect(posts, hasLength(1));
    expect(posts.single, [
      {
        'property_activity_id': 'warehouse-a',
        'period': '2026-12-01',
        'role': 'landlord_rent',
        'amount': '300.000',
      },
      {
        'property_activity_id': 'warehouse-b',
        'period': '2026-12-01',
        'role': 'landlord_rent',
        'amount': '200.000',
      },
    ]);
    expect(state.rows, hasLength(2));
    expect(state.rows.last.amount.text, '200.000');
  });

  testWidgets('a rental activity shows the month and not a second save', (
    tester,
  ) async {
    final client = MockClient((request) async {
      return http.Response(jsonEncode({'shares': const []}), 200);
    });
    final state = RentalCostState();
    addTearDown(state.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: RentalCostFields(
            state: state,
            sales: SalesApi(
              client: client,
              baseUri: Uri.parse('http://127.0.0.1:8080'),
            ),
            token: 'token',
            companyId: 'company',
            sourceKind: 'direct_expense',
            activities: const [
              {
                'id': 'edama',
                'name': 'Edama Offices',
                'rental_category_id': 'office-rent',
              },
            ],
            activityId: 'edama',
            documentDate: '2026-12-02',
            canWrite: true,
            enabled: true,
          ),
        ),
      ),
    );
    expect(find.byKey(const Key('rental-month')), findsOneWidget);
    expect(find.text('Split cost'), findsOneWidget);
    expect(find.text('Save rental shares'), findsNothing);
    expect(state.month.text, '2026-12-01');
  });

  testWidgets('an ordinary activity hides the rental fields', (tester) async {
    final state = RentalCostState();
    addTearDown(state.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: RentalCostFields(
            state: state,
            sales: SalesApi(
              client: MockClient(
                (request) async => http.Response('{}', 200),
              ),
              baseUri: Uri.parse('http://127.0.0.1:8080'),
            ),
            token: 'token',
            companyId: 'company',
            sourceKind: 'direct_expense',
            activities: const [
              {'id': 'ad', 'name': 'Edama Offices', 'code': 'ADVERTISING'},
            ],
            activityId: 'ad',
            documentDate: '2026-12-02',
            canWrite: true,
          ),
        ),
      ),
    );
    expect(find.byKey(const Key('rental-month')), findsNothing);
    expect(find.text('Split cost'), findsNothing);
  });
}
