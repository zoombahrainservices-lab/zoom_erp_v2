import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zoom_accounting/jobs_api.dart';
import 'package:zoom_accounting/project_summary_panel.dart';
import 'package:zoom_accounting/sales_api.dart';
import 'package:zoom_accounting/shell/zoom_nav.dart';
import 'package:zoom_accounting/shell/zoom_navigation.dart';
import 'package:zoom_accounting/ui/list_memory.dart';

const _job = {
  'id': 'job-1',
  'code': 'MIT-001',
  'name': 'MIT Event',
  'stage': 'in_progress',
  'vertical_id': 'v-1',
  'vertical_code': 'EVN',
  'organization_id': 'org-1',
  'customer_name': 'MIT',
  'responsible_user_id': null,
  'responsible': null,
  'start_date': null,
  'end_date': null,
  'budget_revenue': null,
  'budget_cost': null,
  'notes': '',
  'version': 1,
  'cr_number': 'CR-1001',
};

Map<String, dynamic> _summary({
  bool visible = true,
  bool linked = true,
  bool received = true,
}) => {
  'invoice': {
    'id': 'inv-1',
    'number': 'INV-0001',
    'state': 'issued',
    'vertical_id': 'v-1',
    'organization_id': 'org-1',
    'cr_number': 'CR-1001',
  },
  'as_of': '2026-03-31',
  'costs_visible': visible,
  'can_write': visible,
  'link_eligible': !linked,
  'basis': 'Whole project totals.',
  'projects': [
    if (linked)
      {
        'job': _job,
        'link': 'allocated',
        'profit': visible
            ? {
                'revenue': '3000.000',
                'cost': '1000.000',
                'margin': '2000.000',
                'margin_percent': '66.67',
                'documents': 5,
              }
            : null,
        'cash': visible
            ? {
                'as_of': '2026-03-31',
                'basis': 'Attributed (proportional)',
                'sales': {
                  'total': '3000.000',
                  'settled': received ? '1500.000' : '0.000',
                  'open': received ? '1500.000' : '3000.000',
                },
                'purchases': {
                  'total': '1000.000',
                  'settled': '500.000',
                  'open': '500.000',
                },
              }
            : null,
      },
  ],
};

final _lines = [
  for (final (id, number, amount) in [
    ('inv-1', 'INV-0001', '1500.000'),
    ('inv-2', 'INV-0002', '1500.000'),
  ])
    {
      'side': 'revenue',
      'document_kind': 'sales_invoice',
      'document_id': id,
      'document_number': number,
      'accounting_date': '2026-03-01',
      'phase': 1,
      'source_kind': 'invoice_line',
      'source_line_id': '$id-l1',
      'line_number': 1,
      'description': 'MIT fee',
      'via': 'header',
      'allocation_id': null,
      'percent': '100',
      'revenue': amount,
      'cost': '0.000',
      'gross': amount,
    },
  for (final (id, number, amount) in [
    ('bill-1', 'BILL-0001', '300.000'),
    ('bill-2', 'BILL-0002', '500.000'),
    ('exp-1', 'EXP-0001', '200.000'),
  ])
    {
      'side': 'cost',
      'document_kind': id.startsWith('exp')
          ? 'direct_expense'
          : 'supplier_bill',
      'document_id': id,
      'document_number': number,
      'accounting_date': '2026-03-03',
      'phase': 1,
      'source_kind': id.startsWith('exp') ? 'expense_line' : 'bill_line',
      'source_line_id': '$id-l1',
      'line_number': 1,
      'description': number,
      'via': 'header',
      'allocation_id': null,
      'percent': '100',
      'revenue': '0.000',
      'cost': amount,
      'gross': amount,
    },
];

final _documents = [
  {
    'document_kind': 'supplier_bill',
    'document_id': 'bill-2',
    'document_number': 'BILL-0002',
    'document_date': '2026-03-03',
    'state': 'posted',
    'party': 'Ads Co',
    'via': 'header',
    'revenue': '0.000',
    'cost': '500.000',
    'total': '500.000',
    'open': '500.000',
  },
  {
    'document_kind': 'supplier_bill',
    'document_id': 'bill-3',
    'document_number': null,
    'document_date': '2026-03-04',
    'state': 'draft',
    'party': 'Ads Co',
    'via': 'header',
    'revenue': null,
    'cost': null,
    'total': '999.000',
    'open': null,
  },
  {
    'document_kind': 'direct_expense',
    'document_id': 'exp-1',
    'document_number': 'EXP-0001',
    'document_date': '2026-03-05',
    'state': 'posted',
    'party': null,
    'via': 'allocation',
    'revenue': '0.000',
    'cost': '200.000',
    'total': '200.000',
    'open': '0.000',
  },
  {
    'document_kind': 'sales_invoice',
    'document_id': 'inv-1',
    'document_number': 'INV-0001',
    'document_date': '2026-03-01',
    'state': 'posted',
    'party': 'MIT',
    'via': 'header',
    'revenue': '1500.000',
    'cost': '0.000',
    'total': '1500.000',
    'open': '0.000',
  },
];

class _Server {
  _Server({this.visible = true, this.linked = true});

  final bool visible;
  bool linked;
  final requests = <http.Request>[];

  late final client = MockClient((request) async {
    requests.add(request);
    final path = request.url.path;
    if (path.endsWith('/invoices/inv-1/project-summary')) {
      return http.Response(
        jsonEncode(_summary(visible: visible, linked: linked)),
        200,
      );
    }
    if (path.endsWith('/jobs/job-1/lines')) {
      return http.Response(jsonEncode({'lines': _lines}), 200);
    }
    if (path.endsWith('/jobs/job-1/documents')) {
      return http.Response(
        jsonEncode({'as_of': '2026-03-31', 'documents': _documents}),
        200,
      );
    }
    if (path.endsWith('/jobs/job-1/documents/link')) {
      linked = true;
      return http.Response(
        jsonEncode({'linked': true, 'changed': true, 'via': 'allocation'}),
        200,
      );
    }
    if (path.endsWith('/companies/company-a/jobs')) {
      return http.Response(
        jsonEncode({
          'jobs': [_job],
          'total': 1,
        }),
        200,
      );
    }
    return http.Response('{}', 404);
  });
}

Future<List<(String, ZoomOpenArgs)>> _pump(
  WidgetTester tester,
  _Server server, {
  bool canWrite = true,
}) async {
  tester.view.physicalSize = const Size(1440, 1000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final opened = <(String, ZoomOpenArgs)>[];
  final sales = SalesApi(
    client: server.client,
    baseUri: Uri.parse('http://127.0.0.1:8080'),
  );
  await tester.pumpWidget(
    ListMemoryScope(
      memory: ListMemory(),
      child: MaterialApp(
        home: ZoomNav(
          location: locateEntry('invoices')!,
          access: const ZoomAccess(role: 'accountant', allVerticals: true),
          onOpen: (id, args) => opened.add((id, args)),
          child: Scaffold(
            body: SingleChildScrollView(
              child: ProjectSummaryPanel(
                jobs: JobsApi(sales),
                token: 'token',
                companyId: 'company-a',
                invoiceId: 'inv-1',
                canWrite: canWrite,
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return opened;
}

String _value(WidgetTester tester, ProjectFigure figure) =>
    tester.widget<Text>(find.byKey(Key('project-value-${figure.name}'))).data!;

void main() {
  testWidgets('the panel shows the whole project figures and drills down', (
    tester,
  ) async {
    final server = _Server();
    final opened = await _pump(tester, server);

    expect(find.text('Project Summary: MIT-001 · MIT Event'), findsOneWidget);
    expect(
      find.textContaining('Totals cover the whole project'),
      findsOneWidget,
    );
    expect(find.textContaining('not printed on the invoice'), findsOneWidget);
    final values = {
      for (final figure in ProjectFigure.values) figure: _value(tester, figure),
    };
    expect(values, {
      ProjectFigure.invoiced: 'BHD 3,000.000',
      ProjectFigure.costs: 'BHD 1,000.000',
      ProjectFigure.profit: 'BHD 2,000.000',
      ProjectFigure.margin: '66.67%',
      ProjectFigure.received: 'BHD 1,500.000',
      ProjectFigure.paid: 'BHD 500.000',
      ProjectFigure.customerOpen: 'BHD 1,500.000',
      ProjectFigure.supplierOpen: 'BHD 500.000',
    });

    await tester.tap(find.byKey(const Key('project-figure-costs')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('project-source-dialog')), findsOneWidget);
    expect(find.text('Supplier bill BILL-0001 line 1'), findsOneWidget);
    expect(find.text('Expense EXP-0001 line 1'), findsOneWidget);
    expect(find.textContaining('INV-0001'), findsNothing);
    await tester.tap(find.byKey(const Key('project-source-close')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('project-figure-supplierOpen')));
    await tester.pumpAndSettle();
    expect(find.text('BHD 500.000 open of BHD 500.000'), findsOneWidget);
    expect(find.text('Draft, not counted'), findsOneWidget);
    expect(find.text('2026-03-05 · shared'), findsOneWidget);
    expect(find.textContaining('null'), findsNothing);
    expect(find.textContaining('INV-0001'), findsNothing);
    await tester.tap(find.byKey(const Key('project-source-close')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('project-add-bill')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('project-add-expense')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('project-open')));
    await tester.pumpAndSettle();
    expect([for (final (id, _) in opened) id], ['bills', 'expenses', 'jobs']);
    for (final (_, args) in opened.take(2)) {
      expect(args.editor, isTrue);
      expect(args.filters, {'job': 'job-1', 'customer': 'org-1'});
    }
    expect(opened.last.$2.recordId, 'job-1');
    expect(find.byKey(const Key('project-link-cost')), findsOneWidget);
  });

  testWidgets('a role without project costs sees the project but no figures', (
    tester,
  ) async {
    final server = _Server(visible: false);
    await _pump(tester, server, canWrite: false);

    expect(find.text('Project Summary: MIT-001 · MIT Event'), findsOneWidget);
    expect(find.byKey(const Key('project-costs-hidden')), findsOneWidget);
    expect(find.byKey(const Key('project-figure-invoiced')), findsNothing);
    expect(find.byKey(const Key('project-add-bill')), findsNothing);
    expect(find.byKey(const Key('project-link-cost')), findsNothing);
    expect(find.textContaining('BHD'), findsNothing);
    expect(
      server.requests.where((r) => r.url.path.contains('/jobs/job-1/')),
      isEmpty,
    );
  });

  testWidgets('an issued invoice with no project is linked from the panel', (
    tester,
  ) async {
    final server = _Server(linked: false);
    await _pump(tester, server);

    expect(find.byKey(const Key('project-summary-none')), findsOneWidget);
    await tester.tap(find.byKey(const Key('project-link-invoice')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('project-picker-job-1')));
    await tester.pumpAndSettle();

    final link = server.requests.singleWhere(
      (r) => r.url.path.endsWith('/jobs/job-1/documents/link'),
    );
    expect(link.method, 'POST');
    expect(jsonDecode(link.body), {
      'document_kind': 'sales_invoice',
      'document_id': 'inv-1',
    });
    expect(find.textContaining('were not changed'), findsOneWidget);
    expect(_value(tester, ProjectFigure.invoiced), 'BHD 3,000.000');
  });
}
