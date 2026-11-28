import 'dart:convert';

import 'package:flutter/material.dart';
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
      expect(find.text('BHD 13780.000'), findsWidgets);
      expect(find.text('100.00%'), findsOneWidget);
      expect(find.text('Still to collect'), findsOneWidget);
      expect(find.text('BHD 14525.000'), findsWidgets);
      expect(find.text('BHD 6655.000'), findsWidgets);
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
}
