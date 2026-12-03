import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zoom_accounting/business_results_screen.dart';
import 'package:zoom_accounting/ledger_api.dart';
import 'package:zoom_accounting/sales_api.dart';
import 'package:zoom_accounting/ui/list_memory.dart';

void main() {
  testWidgets('business results shows filters and an unlinked group', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final client = MockClient((request) async {
      final path = request.url.path;
      if (path.endsWith('/business-calendar')) {
        return http.Response(
          jsonEncode({'timezone': 'Asia/Bahrain', 'today': '2026-03-01'}),
          200,
        );
      }
      if (path.endsWith('/business-results/groups')) {
        return http.Response(
          jsonEncode({
            'groups': [
              {
                'id': 'group-nex',
                'kind': 'external_company',
                'badge': 'External Company',
                'name': 'NEX',
                'organization_id': null,
                'unallocated': false,
              },
            ],
          }),
          200,
        );
      }
      if (path.endsWith('/business-results/activities')) {
        return http.Response(
          jsonEncode({
            'activities': [
              {'id': 'activity-advertising', 'name': 'Advertising'},
            ],
          }),
          200,
        );
      }
      if (path.endsWith('/organizations')) {
        return http.Response(
          jsonEncode({
            'organizations': [
              {'id': 'party-nex', 'name': 'NEX-BAHRAIN', 'is_customer': true},
            ],
          }),
          200,
        );
      }
      if (path.endsWith('/classification-preview')) {
        return http.Response(
          jsonEncode({
            'rule':
                'A proposal is stored only after confirmation, and only when at most one dimension is partial. A vertical reference is not a classification rule and does not assign documents.',
            'proposals': [
              {
                'accounting_date': '2026-03-01',
                'document_number': 'BILL-1',
                'description': 'Printer',
                'revenue': '0.000',
                'cost': '80.000',
                'activity_percent': '100.000',
                'customer_percent': '100.000',
                'project_percent': '0.000',
              },
            ],
            'ambiguous': [
              {
                'accounting_date': '2026-03-02',
                'document_number': 'BILL-2',
                'description': 'Split cost',
                'revenue': '0.000',
                'cost': '100.000',
                'activity_percent': '50.000',
                'customer_percent': '50.000',
                'project_percent': '0.000',
              },
            ],
            'ambiguous_note':
                'These lines keep their separate activity, customer, and project shares. No combined amount is proposed.',
          }),
          200,
        );
      }
      if (path.endsWith('/jobs')) {
        return http.Response(
          jsonEncode({
            'jobs': [
              {'id': 'job-tcp', 'code': 'TCP', 'name': 'TCP'},
            ],
          }),
          200,
        );
      }
      return http.Response(jsonEncode({'error': 'not_found'}), 404);
    });
    final ledger = LedgerApi(
      client: client,
      baseUri: Uri.parse('http://127.0.0.1:8080'),
    );
    await tester.pumpWidget(
      ListMemoryScope(
        memory: ListMemory(),
        child: MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: BusinessResultsScreen(
              sales: SalesApi(client: client, baseUri: ledger.baseUri),
              ledger: ledger,
              token: 'token',
              companyId: 'company',
              companyName: 'Zoom',
              canWrite: true,
            ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Today'), findsOneWidget);
    expect(find.text('This week'), findsOneWidget);
    expect(find.text('Month'), findsOneWidget);
    expect(find.text('3 months'), findsOneWidget);
    expect(find.text('Year'), findsOneWidget);
    expect(find.text('Customer'), findsOneWidget);
    expect(find.text('Project'), findsOneWidget);
    expect(find.textContaining('Unlinked'), findsOneWidget);
    expect(find.text('Edit group'), findsOneWidget);
    expect(find.text('Classification preview'), findsOneWidget);

    await tester.tap(find.text('Classification preview'));
    await tester.pumpAndSettle();

    expect(find.textContaining('BILL-1'), findsOneWidget);
    expect(find.textContaining('Income 0.000   Cost 80.000'), findsOneWidget);
    expect(
      find.textContaining('Evidence: activity 100.000%'),
      findsOneWidget,
    );
    expect(find.textContaining('BILL-2'), findsOneWidget);
    expect(
      find.textContaining('No combined amount is proposed.'),
      findsOneWidget,
    );
    expect(find.text('Confirm proposals'), findsOneWidget);
  });

  testWidgets(
    'the activity summary charts gross profit, net cash, and what is still to collect',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final tabs = <int>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: BusinessResultSummary(
                summary: const {
                  'posted_income': '13780.000',
                  'posted_costs': '0.000',
                  'attributed_profit': '13780.000',
                  'margin': '100.00',
                  'cash_received': '6655.000',
                  'cash_received_source': '6889.760',
                  'cash_received_outside': '34.780',
                  'cash_paid': '0.000',
                  'cash_paid_source': '0.000',
                  'cash_paid_outside': '0.000',
                  'customer_outstanding': '14525.000',
                  'supplier_outstanding': '0.000',
                  'opening_customer_outstanding': '7600.000',
                  'customer_movement': '6925.000',
                  'closing_customer_outstanding': '14525.000',
                  'opening_supplier_outstanding': '0.000',
                  'supplier_movement': '0.000',
                  'closing_supplier_outstanding': '0.000',
                  'capital_excluded': '0.000',
                  'unallocated_income': '1996.087',
                  'unallocated_cost': '49.500',
                },
                profitLabel: 'Profit before unallocated overhead',
                cashLabel: 'Cash is this group\'s share of settlements.',
                onOpenTab: tabs.add,
              ),
            ),
          ),
        ),
      );

      expect(find.text('Gross profit'), findsWidgets);
      expect(find.text('BHD 13,780.000'), findsWidgets);
      expect(find.text('100.00%'), findsOneWidget);
      expect(find.text('Still to collect'), findsOneWidget);
      expect(find.text('BHD 14,525.000'), findsWidgets);
      expect(find.text('BHD 6,655.000'), findsWidgets);
      expect(find.textContaining('not company net profit'), findsOneWidget);
      expect(find.textContaining('Coverage is incomplete'), findsOneWidget);
      expect(find.textContaining('outside this group 34.780'), findsOneWidget);

      await tester.tap(find.byKey(const Key('business-summary-collect')));
      await tester.tap(find.byKey(const Key('business-summary-income')));
      await tester.ensureVisible(find.byKey(const Key('business-summary-cash')));
      await tester.tap(find.byKey(const Key('business-summary-cash')));
      await tester.pump();
      expect(tabs, [4, 1, 3]);
    },
  );

  testWidgets('rental result opens on the property and period from a bill', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final client = MockClient((request) async {
      final path = request.url.path;
      if (path.endsWith('/business-calendar')) {
        return http.Response(
          jsonEncode({'timezone': 'Asia/Bahrain', 'today': '2026-12-31'}),
          200,
        );
      }
      if (path.endsWith('/business-results/groups')) {
        return http.Response(jsonEncode({'groups': []}), 200);
      }
      if (path.endsWith('/business-results/activities')) {
        return http.Response(
          jsonEncode({
            'activities': [
              {
                'id': 'office-rent',
                'code': 'OFFICE_RENT',
                'name': 'Office Rent',
              },
              {
                'id': 'seef',
                'code': 'SEEF',
                'name': 'Seef Offices',
                'rental_category_id': 'office-rent',
              },
            ],
          }),
          200,
        );
      }
      if (path.endsWith('/organizations')) {
        return http.Response(jsonEncode({'organizations': []}), 200);
      }
      if (path.endsWith('/jobs')) {
        return http.Response(jsonEncode({'jobs': []}), 200);
      }
      if (path.endsWith('/rental-result')) {
        expect(request.url.queryParameters['group_id'], 'seef');
        expect(request.url.queryParameters['period'], '2026-12-01');
        expect(request.url.queryParameters['as_of'], '2026-12-31');
        return http.Response(
          jsonEncode({
            'report_kind': 'rental_period',
            'period': '2026-12-01',
            'period_label': 'December 2026',
            'as_of': '2026-12-31',
            'basis': 'Covered rental month.',
            'property': {
              'name': 'Seef Offices',
              'category_name': 'Office Rent',
            },
            'summary': {
              'tenant_rent_earned': '1000.000',
              'landlord_rent_cost': '500.000',
              'rental_margin_before_other_costs': '500.000',
              'other_property_costs': '0.000',
              'margin_after_other_costs': '500.000',
              'tenant_outstanding': '200.000',
              'net_cash': '300.000',
            },
            'tenants': [
              {
                'organization_name': 'Tenant 1',
                'unit_label': 'Unit 1',
                'invoice_number': 'INV-1',
                'earned': '100.000',
                'received': '100.000',
                'outstanding': '0.000',
              },
            ],
          }),
          200,
        );
      }
      return http.Response(jsonEncode({}), 200);
    });
    final ledger = LedgerApi(
      client: client,
      baseUri: Uri.parse('http://127.0.0.1:8080'),
    );
    await tester.pumpWidget(
      ListMemoryScope(
        memory: ListMemory(),
        child: MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: BusinessResultsScreen(
                sales: SalesApi(client: client, baseUri: ledger.baseUri),
                ledger: ledger,
                token: 'token',
                companyId: 'company',
                companyName: 'Zoom',
                canWrite: true,
                initialFilters: const {
                  'property_id': 'seef',
                  'rental_period': '2026-12-01',
                  'as_of': '2026-12-31',
                },
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('Rental margin before other costs BHD 500.000'), findsOneWidget);
    expect(find.textContaining('Outstanding BHD 200.000'), findsOneWidget);
    expect(find.textContaining('Net cash BHD 300.000'), findsOneWidget);
    expect(find.textContaining('as of 2026-12-31'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('Tenant 1'),
      200,
      scrollable: find.byType(Scrollable).last,
    );
    expect(find.text('Tenant 1'), findsOneWidget);
  });

  testWidgets(
    'an Office Rent rental group stays under that category and in the rental group control',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      var added = false;
      Map<String, dynamic>? posted;
      final client = MockClient((request) async {
        final path = request.url.path;
        if (path.endsWith('/business-calendar')) {
          return http.Response(
            jsonEncode({'timezone': 'Asia/Bahrain', 'today': '2026-12-02'}),
            200,
          );
        }
        if (path.endsWith('/organizations')) {
          return http.Response(jsonEncode({'organizations': []}), 200);
        }
        if (path.endsWith('/jobs')) {
          return http.Response(jsonEncode({'jobs': []}), 200);
        }
        if (path.endsWith('/business-results/activities')) {
          if (request.method == 'POST') {
            posted = jsonDecode(request.body) as Map<String, dynamic>;
            added = true;
            return http.Response(
              jsonEncode({
                'id': 'harbour',
                'name': 'Harbour Offices',
                'code': 'HARBOUR',
                'group_id': 'group-harbour',
                'rental_category_id': 'office-rent',
              }),
              200,
            );
          }
          return http.Response(
            jsonEncode({
              'activities': [
                {
                  'id': 'office-rent',
                  'code': 'OFFICE_RENT',
                  'name': 'Office Rent',
                },
                {
                  'id': 'warehouse-rent',
                  'code': 'WAREHOUSE_RENT',
                  'name': 'Warehouse Rent',
                },
                {
                  'id': 'seef',
                  'code': 'SEEF',
                  'name': 'Seef Offices',
                  'rental_category_id': 'office-rent',
                },
                {
                  'id': 'advertising',
                  'code': 'ADVERTISING',
                  'name': 'Advertising',
                },
                if (added)
                  {
                    'id': 'harbour',
                    'code': 'HARBOUR',
                    'name': 'Harbour Offices',
                    'rental_category_id': 'office-rent',
                  },
              ],
            }),
            200,
          );
        }
        if (path.endsWith('/business-results/groups')) {
          return http.Response(
            jsonEncode({
              'groups': [
                {
                  'id': 'group-office',
                  'kind': 'activity',
                  'badge': 'Activity',
                  'name': 'Office Rent',
                  'activity_id': 'office-rent',
                },
                {
                  'id': 'group-warehouse',
                  'kind': 'activity',
                  'badge': 'Activity',
                  'name': 'Warehouse Rent',
                  'activity_id': 'warehouse-rent',
                },
                {
                  'id': 'group-seef',
                  'kind': 'activity',
                  'badge': 'Activity',
                  'name': 'Seef Offices',
                  'activity_id': 'seef',
                },
                {
                  'id': 'group-advertising',
                  'kind': 'activity',
                  'badge': 'Activity',
                  'name': 'Advertising',
                  'activity_id': 'advertising',
                },
                if (added)
                  {
                    'id': 'group-harbour',
                    'kind': 'activity',
                    'badge': 'Activity',
                    'name': 'Harbour Offices',
                    'activity_id': 'harbour',
                  },
              ],
            }),
            200,
          );
        }
        if (path.endsWith('/business-results')) {
          return http.Response(
            jsonEncode({
              'group': {'badge': 'Activity', 'name': 'Office Rent'},
              'from': '2026-12-01',
              'to': '2026-12-31',
              'as_of': '2026-12-02',
              'profit_label': 'Attributed profit',
              'summary': {'attributed_profit': '0.000'},
            }),
            200,
          );
        }
        return http.Response(jsonEncode({'error': 'not_found', 'path': path}), 404);
      });
      final ledger = LedgerApi(
        client: client,
        baseUri: Uri.parse('http://127.0.0.1:8080'),
      );
      await tester.pumpWidget(
        ListMemoryScope(
          memory: ListMemory(),
          child: MaterialApp(
            home: Scaffold(
              body: BusinessResultsScreen(
                sales: SalesApi(client: client, baseUri: ledger.baseUri),
                ledger: ledger,
                token: 'token',
                companyId: 'company',
                companyName: 'Zoom',
                canWrite: true,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final officeTop = tester.getTopLeft(find.byKey(const Key('business-group-group-office'))).dy;
      final seefTop = tester.getTopLeft(find.byKey(const Key('business-group-group-seef'))).dy;
      final warehouseTop = tester
          .getTopLeft(find.byKey(const Key('business-group-group-warehouse')))
          .dy;
      final advertisingTop = tester
          .getTopLeft(find.byKey(const Key('business-group-group-advertising')))
          .dy;
      expect(seefTop, greaterThan(officeTop));
      expect(seefTop, lessThan(warehouseTop));
      expect(advertisingTop, greaterThan(warehouseTop));
      expect(find.text('Activity · Rental group'), findsOneWidget);

      await tester.tap(find.byKey(const Key('business-group-group-office')));
      await tester.pumpAndSettle();

      final category = tester.widget<DropdownButtonFormField<String>>(
        find.byWidgetPredicate((widget) {
          final key = widget.key;
          return key is ValueKey<String> &&
              key.value.startsWith('rental-category-');
        }),
      );
      expect(category.initialValue, 'office');
      await _openRentalGroupMenu(tester);
      expect(find.widgetWithText(DropdownMenuItem<String?>, 'All'), findsWidgets);
      expect(
        find.widgetWithText(DropdownMenuItem<String?>, 'Seef Offices'),
        findsOneWidget,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();

      await tester.tap(find.text('Add activity'));
      await tester.pumpAndSettle();
      await tester.enterText(find.widgetWithText(TextField, 'Name'), 'Harbour Offices');
      await tester.tap(find.text('Not a property'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Office Rent').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Add'));
      await tester.pumpAndSettle();

      expect(posted, {
        'name': 'Harbour Offices',
        'rental_category_id': 'office-rent',
      });
      final harbourTop = tester
          .getTopLeft(find.byKey(const Key('business-group-group-harbour')))
          .dy;
      final warehouseAfter = tester
          .getTopLeft(find.byKey(const Key('business-group-group-warehouse')))
          .dy;
      expect(harbourTop, greaterThan(officeTop));
      expect(harbourTop, lessThan(warehouseAfter));
      expect(find.text('Activity · Rental group'), findsNWidgets(2));
      expect(_rentalGroupDropdown(tester).initialValue, 'harbour');
      await _openRentalGroupMenu(tester);
      expect(
        find.widgetWithText(DropdownMenuItem<String?>, 'Harbour Offices'),
        findsWidgets,
      );
      expect(
        find.widgetWithText(DropdownMenuItem<String?>, 'Seef Offices'),
        findsWidgets,
      );
      expect(find.text('Harbour Offices'), findsWidgets);
      expect(find.text('Rental'), findsWidgets);
      expect(find.text('Office Rental'), findsOneWidget);
    },
  );
}

DropdownButtonFormField<String?> _rentalGroupDropdown(WidgetTester tester) {
  return tester.widget<DropdownButtonFormField<String?>>(
    find.byWidgetPredicate((widget) {
      final key = widget.key;
      return key is ValueKey<String> && key.value.startsWith('rental-property-');
    }),
  );
}

Future<void> _openRentalGroupMenu(WidgetTester tester) async {
  final menu = find.byWidgetPredicate((widget) {
    final key = widget.key;
    return key is ValueKey<String> && key.value.startsWith('rental-property-');
  });
  await tester.ensureVisible(menu);
  await tester.tap(menu);
  await tester.pumpAndSettle();
}
