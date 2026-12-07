import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zoom_accounting/import_api.dart';
import 'package:zoom_accounting/import_screen.dart';
import 'package:zoom_accounting/job_workspace.dart';
import 'package:zoom_accounting/jobs_api.dart';
import 'package:zoom_accounting/ledger_api.dart';
import 'package:zoom_accounting/local_files.dart';
import 'package:zoom_accounting/project_allocation_import.dart';
import 'package:zoom_accounting/record_api.dart';
import 'package:zoom_accounting/sales_api.dart';
import 'package:zoom_accounting/zoom_design.dart';

const _company = '263d069f-ae65-4186-83b4-c64db9be9239';
const _jobId = 'db8b441a-09b8-4e39-ae0d-2e047a9bcdcc';

Map<String, dynamic> _source({
  String reference = '',
  String number = '',
  String date = '2026-11-10',
  String currency = 'BHD',
  String amount = '100.000',
  String? projectAllocation,
  String payee = '',
  String customer = 'MIT',
  String? kind,
  int row = 2,
}) => {
  'reference': reference,
  'number': number,
  'date': date,
  'currency': currency,
  'amount': amount,
  'amount_role': null,
  'project_allocation': projectAllocation,
  'payee': payee,
  'customer': customer,
  'document_kind': kind,
  'locator': {'sheet': 'Sheet1', 'row': row, 'page': null},
};

Map<String, dynamic> _candidate({
  required String id,
  required String kind,
  required String number,
  required String date,
  required String total,
  String payee = '',
  String? payeeId,
  String? customer,
  String? customerId,
  List<Map<String, dynamic>> lines = const [],
}) => {
  'document_kind': kind,
  'document_id': id,
  'document_number': number,
  'original_reference': number,
  'date': date,
  'currency': 'BHD',
  'payee_organization_id': payeeId,
  'payee_name': payee,
  'customer_organization_id': customerId,
  'customer_name': customer,
  'document_total': total,
  'state': 'posted',
  'counts_in_profit': true,
  'lines': lines,
};

Map<String, dynamic> _line({
  required String id,
  String kind = 'bill_line',
  String base = '500.000',
  String? proposedPercent,
  String? proposedAmount,
  List<Map<String, dynamic>> allocations = const [],
  String remaining = '500.000',
  int number = 1,
  String description = 'Line',
}) => {
  'source_kind': kind,
  'source_line_id': id,
  'line_number': number,
  'description': description,
  'base_amount': base,
  'gross': base,
  'current_allocations': allocations,
  'remaining_percent': '100',
  'remaining_amount': remaining,
  'proposed_percent': proposedPercent,
  'proposed_amount': proposedAmount,
};

Map<String, dynamic> _link({
  required String id,
  required String status,
  String? reason,
  required Map<String, dynamic> source,
  Map<String, dynamic>? candidate,
}) => {
  'client_row_id': id,
  'status': status,
  'label': allocationStatusLabel(status),
  'reason': reason,
  'source': source,
  'candidate': candidate,
  'alternatives': const [],
};

Map<String, dynamic> _preview(List<Map<String, dynamic>> links) => {
  'job_id': _jobId,
  'customer_organization_id': 'org-mit',
  'exclude_drafts': true,
  'writes': false,
  'links': links,
};

Map<String, dynamic> _jobBody() => {
  'job': {
    'id': _jobId,
    'code': 'MIT-001',
    'name': 'MIT Event',
    'stage': 'in_progress',
    'organization_id': 'org-mit',
    'customer_name': 'MIT',
    'vertical_code': 'EVN',
    'version': 1,
  },
  'costs_visible': true,
  'profit': {
    'revenue': '3000.000',
    'cost': '1230.000',
    'margin': '1770.000',
    'margin_percent': '59.00',
    'documents': 6,
  },
  'cash': {'as_of': '2026-11-22', 'basis': 'Attributed (proportional)'},
};

class _Api {
  _Api({
    required this.preview,
    this.hits = const [],
    this.holdConfirm,
    this.stage = 'in_progress',
  });

  Map<String, dynamic> Function(http.Request request) preview;
  List<Map<String, dynamic>> hits;
  final String stage;
  final requests = <http.Request>[];
  var confirms = 0;
  Future<void>? holdConfirm;

  late final client = MockClient((request) async {
    requests.add(request);
    final path = request.url.path;
    if (path.endsWith('/allocation-import/preview')) {
      return _json(preview(request));
    }
    if (path.endsWith('/allocation-import/confirm')) {
      confirms += 1;
      final hold = holdConfirm;
      if (hold != null) {
        await hold;
      }
      return _json({'results': const []});
    }
    if (path.endsWith('/allocation-import/existing')) {
      return _json({'hits': hits, 'documents': hits});
    }
    if (path.endsWith('/jobs/$_jobId/documents/link')) {
      return _json({'linked': true});
    }
    if (request.method == 'GET' && path.endsWith('/jobs/$_jobId')) {
      final body = _jobBody();
      (body['job'] as Map<String, dynamic>)['stage'] = stage;
      return _json(body);
    }
    if (path.endsWith('/jobs/$_jobId/lines')) {
      return _json({'lines': const []});
    }
    if (path.endsWith('/jobs/$_jobId/documents')) {
      return _json({'documents': const []});
    }
    if (path.endsWith('/jobs/$_jobId/suggestions')) {
      return _json({'suggestions': const [], 'note': ''});
    }
    if (path.endsWith('/jobs')) {
      return _json({
        'jobs': [
          {
            'id': _jobId,
            'code': 'MIT-001',
            'name': 'MIT Event',
            'organization_id': 'org-mit',
            'customer_name': 'MIT',
          },
        ],
      });
    }
    if (path.endsWith('/imports/capabilities')) {
      return _json({
        'types': [
          {'id': 'customers', 'label': 'Customers'},
        ],
      });
    }
    if (path.endsWith('/imports')) {
      return _json({'sessions': const []});
    }
    return _json(const {});
  });

  JobsApi get jobs => JobsApi(
    SalesApi(client: client, baseUri: Uri.parse('http://127.0.0.1:8080')),
  );

  http.Request? get confirmRequest => requests
      .where(
        (request) => request.url.path.endsWith('/allocation-import/confirm'),
      )
      .lastOrNull;
}

http.Response _json(Object body) => http.Response(
  jsonEncode(body),
  200,
  headers: {'content-type': 'application/json'},
);

Map<String, dynamic>? _posted(http.Request request) {
  final type = request.headers['content-type'] ?? '';
  if (!type.contains('json') || request.body.isEmpty) {
    return null;
  }
  final decoded = jsonDecode(request.body);
  return decoded is Map<String, dynamic> ? decoded : null;
}

Future<void> _surface(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1440, 2400);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Future<void> _pumpReview(
  WidgetTester tester,
  _Api api, {
  bool fromProject = true,
}) async {
  await _surface(tester);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: ProjectAllocationImport(
            jobs: api.jobs,
            token: 'token',
            companyId: _company,
            companyName: 'Zoom Project Summary Test',
            jobId: fromProject ? _jobId : null,
            jobCode: fromProject ? 'MIT-001' : null,
            jobName: fromProject ? 'MIT Event' : null,
            customerId: fromProject ? 'org-mit' : null,
            customerName: fromProject ? 'MIT' : null,
            pickFiles: () async => [
              PickedLocalFile(name: 'rows.csv', bytes: Uint8List.fromList([1])),
            ],
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _chooseFile(WidgetTester tester) async {
  await tester.ensureVisible(find.byKey(const Key('allocation-choose-file')));
  await tester.tap(find.byKey(const Key('allocation-choose-file')));
  await tester.pumpAndSettle();
}

String _field(WidgetTester tester, String key) => tester
    .widgetList<Text>(
      find.descendant(of: find.byKey(Key(key)), matching: find.byType(Text)),
    )
    .map((text) => text.data ?? '')
    .join(' ');

VoidCallback? _confirmPressed(WidgetTester tester) => tester
    .widget<ZoomPrimaryButton>(find.byKey(const Key('allocation-confirm')))
    .onPressed;

void main() {
  testWidgets('opening from a project shows that project and no picker', (
    tester,
  ) async {
    final api = _Api(preview: (_) => _preview(const []));
    await _surface(tester);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: JobWorkspace(
              jobs: api.jobs,
              records: RecordApi(api.jobs.sales),
              ledger: LedgerApi(
                client: api.client,
                baseUri: Uri.parse('http://127.0.0.1:8080'),
              ),
              token: 'token',
              companyId: _company,
              companyName: 'Zoom Project Summary Test',
              role: 'accountant',
              jobId: _jobId,
              onBack: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('tab-Related documents')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('job-import-allocations')));
    await tester.tap(find.byKey(const Key('job-import-allocations')));
    await tester.pumpAndSettle();

    expect(find.byType(ProjectAllocationImport), findsOneWidget);
    expect(find.text('Import allocations'), findsOneWidget);
    expect(
      _field(tester, 'allocation-company'),
      contains('Zoom Project Summary Test'),
    );
    expect(_field(tester, 'allocation-project'), contains('MIT-001'));
    expect(_field(tester, 'allocation-project'), contains('MIT Event'));
    expect(_field(tester, 'allocation-customer'), contains('MIT'));
    expect(find.byKey(const Key('allocation-project-picker')), findsNothing);
  });

  testWidgets('Import Hub opens the same review after a project is chosen', (
    tester,
  ) async {
    final api = _Api(preview: (_) => _preview(const []));
    await _surface(tester);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ImportScreen(
              api: ImportApi(
                client: api.client,
                baseUri: Uri.parse('http://127.0.0.1:8080'),
              ),
              jobs: api.jobs,
              token: 'token',
              companyId: _company,
              companyName: 'Zoom Project Summary Test',
              canWrite: true,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byType(DropdownButtonFormField<String>));
    await tester.pumpAndSettle();
    expect(find.text('Project allocations'), findsWidgets);
    await tester.tap(find.text('Project allocations').last);
    await tester.pumpAndSettle();

    expect(find.byType(ProjectAllocationImport), findsOneWidget);
    expect(find.byKey(const Key('allocation-project-picker')), findsOneWidget);
    await tester.tap(find.byKey(const Key('allocation-project-picker')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('MIT-001 · MIT Event').last);
    await tester.pumpAndSettle();

    expect(find.byType(ProjectAllocationImport), findsOneWidget);
    expect(
      _field(tester, 'allocation-company'),
      contains('Zoom Project Summary Test'),
    );
    expect(_field(tester, 'allocation-customer'), contains('MIT'));
    expect(find.byKey(const Key('allocation-choose-file')), findsOneWidget);
  });

  testWidgets('preview shows all four statuses with the file beside Zoom', (
    tester,
  ) async {
    final api = _Api(
      preview: (_) => _preview([
        _link(
          id: 'ready',
          status: 'ready_to_link',
          source: _source(reference: 'mit-invoice-one', amount: '1500.000'),
          candidate: _candidate(
            id: 'inv-1',
            kind: 'sales_invoice',
            number: 'ZGC-EVN-INV-2026-000001',
            date: '2026-11-10',
            total: '1500.000',
            customer: 'MIT',
            customerId: 'org-mit',
          ),
        ),
        _link(
          id: 'review',
          status: 'needs_review',
          reason: 'amount_role_required',
          source: _source(reference: 'ADW-2026-118', amount: '500.000', row: 3),
          candidate: _candidate(
            id: 'bill-500',
            kind: 'supplier_bill',
            number: 'ZGC-EVN-BIL-2026-000002',
            date: '2026-11-13',
            total: '500.000',
            payee: 'AdWorks Media',
            customer: 'MIT',
            customerId: 'org-mit',
          ),
        ),
        _link(
          id: 'linked',
          status: 'already_linked',
          source: _source(
            reference: 'GVH-0912',
            amount: '100.000',
            projectAllocation: '60.000',
            row: 4,
          ),
          candidate: _candidate(
            id: 'bill-gvh',
            kind: 'supplier_bill',
            number: 'ZGC-EVN-BIL-2026-000003',
            date: '2026-11-14',
            total: '100.000',
            payee: 'Gulf Venue Hire',
            lines: [
              _line(
                id: 'gvh-line',
                base: '100.000',
                remaining: '0.000',
                allocations: [
                  {
                    'job_id': 'job-2',
                    'job_code': 'MIT-002',
                    'percent': '60',
                    'amount': '60.000',
                  },
                ],
              ),
            ],
          ),
        ),
        _link(
          id: 'none',
          status: 'no_match',
          source: _source(
            reference: '00042',
            amount: '10.000',
            customer: '',
            row: 5,
          ),
        ),
      ]),
    );
    await _pumpReview(tester, api);
    await _chooseFile(tester);

    expect(find.text('Ready to link'), findsOneWidget);
    expect(find.text('Needs review'), findsOneWidget);
    expect(find.text('Already linked'), findsOneWidget);
    expect(find.text('No match'), findsOneWidget);
    expect(find.text('mit-invoice-one'), findsWidgets);
    expect(find.text('ZGC-EVN-INV-2026-000001'), findsOneWidget);
    expect(find.text('Sheet1 · Row 2'), findsOneWidget);
    expect(find.text('00042'), findsWidgets);
    expect(find.text('MIT-002 · 60% · 60.000'), findsOneWidget);
    expect(_field(tester, 'allocation-candidate-linked'), contains('0.000'));
    expect(
      find.text('Already linked. This is not a new change.'),
      findsOneWidget,
    );
    expect(find.textContaining('66.67'), findsNothing);
    expect(api.confirms, 0);
  });

  testWidgets('a reference conflict shows both values and is not confirmed', (
    tester,
  ) async {
    final api = _Api(
      preview: (_) => _preview([
        _link(
          id: 'conflict',
          status: 'needs_review',
          reason: 'reference_conflict',
          source: _source(
            reference: 'mit-invoice-one',
            date: '2026-11-12',
            amount: '1600.000',
          ),
          candidate: _candidate(
            id: 'inv-1',
            kind: 'sales_invoice',
            number: 'ZGC-EVN-INV-2026-000001',
            date: '2026-11-10',
            total: '1500.000',
            customer: 'MIT',
            customerId: 'org-mit',
          ),
        ),
      ]),
    );
    await _pumpReview(tester, api);
    await _chooseFile(tester);

    expect(
      _field(tester, 'allocation-file-date-conflict'),
      contains('2026-11-12'),
    );
    expect(
      _field(tester, 'allocation-file-amount-conflict'),
      contains('1,600.000'),
    );
    expect(
      _field(tester, 'allocation-zoom-date-conflict'),
      contains('2026-11-10'),
    );
    expect(_field(tester, 'allocation-total-conflict'), contains('1,500.000'));
    expect(
      find.textContaining('will not switch to a different document'),
      findsOneWidget,
    );
    expect(_confirmPressed(tester), isNull);
    await tester.tap(find.byKey(const Key('allocation-confirm')));
    await tester.pump();
    expect(api.confirms, 0);
    expect(find.text('mit-invoice-two'), findsNothing);
  });

  testWidgets('amount role blocks confirm until the user chooses', (
    tester,
  ) async {
    final originals = [
      _link(
        id: 'total',
        status: 'needs_review',
        reason: 'amount_role_required',
        source: _source(reference: 'ADW-2026-118', amount: '500.000'),
        candidate: _candidate(
          id: 'bill-500',
          kind: 'supplier_bill',
          number: 'BILL-500',
          date: '2026-11-13',
          total: '500.000',
          payee: 'AdWorks Media',
          customer: 'MIT',
          customerId: 'org-mit',
          lines: [
            _line(
              id: 'line-total',
              proposedPercent: '100',
              proposedAmount: '500.000',
            ),
          ],
        ),
      ),
      _link(
        id: 'share',
        status: 'needs_review',
        reason: 'amount_role_required',
        source: _source(
          reference: 'ADW-2026-118',
          amount: '500.000',
          projectAllocation: '200.000',
          row: 3,
        ),
        candidate: _candidate(
          id: 'bill-share',
          kind: 'supplier_bill',
          number: 'BILL-SHARE',
          date: '2026-11-13',
          total: '500.000',
          payee: 'AdWorks Media',
          customer: 'MIT',
          customerId: 'org-mit',
          lines: [
            _line(
              id: 'line-share',
              proposedPercent: '40',
              proposedAmount: '200.000',
            ),
          ],
        ),
      ),
      _link(
        id: 'whole',
        status: 'needs_review',
        reason: 'amount_role_required',
        source: _source(reference: 'LENS-4471', amount: '300.000', row: 4),
        candidate: _candidate(
          id: 'bill-lens',
          kind: 'supplier_bill',
          number: 'BILL-LENS',
          date: '2026-11-11',
          total: '300.000',
          payee: 'Lens Studio',
          customer: 'MIT',
          customerId: 'org-mit',
          lines: [_line(id: 'line-lens', base: '300.000')],
        ),
      ),
    ];
    final api = _Api(
      preview: (request) {
        final posted = _posted(request);
        if (posted == null) {
          return _preview(originals);
        }
        final rows = (posted['rows'] as List).cast<Map>();
        final roles = {
          for (final row in rows) '${row['client_row_id']}': row['amount_role'],
        };
        return _preview([
          for (final link in originals)
            {
              ...link,
              'source': {
                ...(link['source'] as Map),
                'amount_role': roles[link['client_row_id']],
              },
            },
        ]);
      },
    );
    await _pumpReview(tester, api);
    await _chooseFile(tester);
    expect(_confirmPressed(tester), isNull);

    await tester.ensureVisible(
      find.byKey(const Key('allocation-role-total-total')),
    );
    await tester.tap(find.byKey(const Key('allocation-role-total-total')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(
      find.byKey(const Key('allocation-role-share-share')),
    );
    await tester.tap(find.byKey(const Key('allocation-role-share-share')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(
      find.byKey(const Key('allocation-role-whole-whole')),
    );
    await tester.tap(find.byKey(const Key('allocation-role-whole-whole')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('allocation-confirm')));
    await tester.tap(find.byKey(const Key('allocation-confirm')));
    await tester.pumpAndSettle();

    final body = jsonDecode(api.confirmRequest!.body) as Map<String, dynamic>;
    final links = {
      for (final link in (body['links'] as List).cast<Map>())
        '${link['client_row_id']}': link,
    };
    expect(links['total']!['mode'], 'lines');
    expect(links['total']!['amount_role'], 'document_total');
    expect(links['share']!['mode'], 'lines');
    expect(links['share']!['amount_role'], 'project_allocation');
    expect(links['share']!['lines'][0]['percent'], '40');
    expect(links['whole']!['mode'], 'whole_document');
    expect(links['whole']!['amount_role'], 'whole_document');
    expect(links['whole']!['lines'], isEmpty);
    expect(api.confirms, 1);
  });

  testWidgets('a partial proposal shows 200 against a 500 document total', (
    tester,
  ) async {
    final api = _Api(
      preview: (_) => _preview([
        _link(
          id: 'partial',
          status: 'needs_review',
          source: _source(
            reference: 'ADW-2026-118',
            amount: '500.000',
            projectAllocation: '200.000',
            payee: 'AdWorks Media',
          ),
          candidate: _candidate(
            id: 'bill-500',
            kind: 'supplier_bill',
            number: 'ZGC-EVN-BIL-2026-000002',
            date: '2026-11-13',
            total: '500.000',
            payee: 'AdWorks Media',
            customer: 'MIT',
            customerId: 'org-mit',
            lines: [
              _line(
                id: 'adw-line',
                proposedPercent: '40',
                proposedAmount: '200.000',
                allocations: [
                  {
                    'job_id': _jobId,
                    'job_code': 'MIT-001',
                    'percent': '100',
                    'amount': '500.000',
                  },
                ],
              ),
            ],
          ),
        ),
      ]),
    );
    await _pumpReview(tester, api);
    await _chooseFile(tester);

    expect(_field(tester, 'allocation-share-partial'), contains('200.000'));
    expect(
      _field(tester, 'allocation-share-partial'),
      isNot(contains('500.000')),
    );
    expect(_field(tester, 'allocation-total-partial'), contains('500.000'));
    expect(find.textContaining('200.000 of 500.000'), findsOneWidget);
    expect(_confirmPressed(tester), isNull);
  });

  testWidgets('a line split stays out until one line is chosen', (
    tester,
  ) async {
    final api = _Api(
      preview: (_) => _preview([
        _link(
          id: 'split',
          status: 'needs_review',
          reason: 'line_split_required',
          source: _source(
            reference: 'ADW-2026-118',
            amount: '500.000',
            projectAllocation: '200.000',
          ),
          candidate: _candidate(
            id: 'bill-500',
            kind: 'supplier_bill',
            number: 'BILL-500',
            date: '2026-11-13',
            total: '500.000',
            payee: 'AdWorks Media',
            customer: 'MIT',
            customerId: 'org-mit',
            lines: [
              _line(id: 'line-a', base: '500.000', description: 'Advertising'),
              _line(
                id: 'line-b',
                base: '250.000',
                number: 2,
                description: 'Print',
              ),
            ],
          ),
        ),
      ]),
    );
    await _pumpReview(tester, api);
    await _chooseFile(tester);
    expect(_confirmPressed(tester), isNull);

    await tester.tap(find.byKey(const Key('allocation-line-split-line-a')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('allocation-confirm')));
    await tester.pumpAndSettle();

    final body = jsonDecode(api.confirmRequest!.body) as Map<String, dynamic>;
    final link = (body['links'] as List).single as Map;
    expect(link['document_id'], 'bill-500');
    expect(link['lines'], [
      {'source_kind': 'bill_line', 'source_line_id': 'line-a', 'percent': '40'},
    ]);
    expect(api.confirms, 1);
  });

  testWidgets('find existing cost is required before an unattributed row', (
    tester,
  ) async {
    const expenseId = '9cc55e42-ab76-4af0-b58b-0347a49c3f83';
    final api = _Api(
      hits: [
        _candidate(
          id: expenseId,
          kind: 'direct_expense',
          number: 'ZGC-EVN-EXP-2026-000003',
          date: '2026-11-21',
          total: '25.000',
          payee: 'AdWorks Media',
          payeeId: 'payee-adw',
          lines: [_line(id: 'exp-line', kind: 'expense_line', base: '25.000')],
        ),
      ],
      preview: (_) => _preview([
        _link(
          id: 'blank',
          status: 'needs_review',
          reason: 'no_customer_attribution',
          source: _source(
            number: 'ZGC-EVN-EXP-2026-000003',
            amount: '25.000',
            payee: 'AdWorks Media',
            customer: '',
            kind: 'direct_expense',
          ),
        ),
      ]),
    );
    await _pumpReview(tester, api);
    await _chooseFile(tester);
    expect(_confirmPressed(tester), isNull);
    expect(
      find.textContaining('does not save the project customer'),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const Key('allocation-find-blank')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('allocation-find-query')),
      'EXP-000003',
    );
    await tester.tap(find.byKey(const Key('allocation-find-search')));
    await tester.pumpAndSettle();

    final search = api.requests.singleWhere(
      (request) => request.url.path.endsWith('/allocation-import/existing'),
    );
    expect(search.method, 'GET');
    expect(search.url.queryParameters['q'], 'EXP-000003');
    expect(search.url.queryParameters['kind'], 'direct_expense');
    expect(find.textContaining('Payee AdWorks Media'), findsOneWidget);
    expect(find.textContaining('Customer Blank'), findsOneWidget);
    expect(api.confirms, 0);

    await tester.tap(find.byKey(Key('allocation-hit-$expenseId')));
    await tester.pumpAndSettle();
    expect(
      _field(tester, 'allocation-candidate-customer-blank'),
      contains('Blank'),
    );
    expect(
      _field(tester, 'allocation-candidate-customer-blank'),
      isNot(contains('MIT')),
    );
    await tester.tap(find.byKey(const Key('allocation-confirm')));
    await tester.pumpAndSettle();

    final body = jsonDecode(api.confirmRequest!.body) as Map<String, dynamic>;
    final link = (body['links'] as List).single as Map;
    expect(link['document_id'], expenseId);
    expect(link['document_kind'], 'direct_expense');
    expect(api.confirms, 1);
  });

  testWidgets('confirm sends only ready rows and reloads the job figures', (
    tester,
  ) async {
    final api = _Api(
      preview: (_) => _preview([
        _link(
          id: 'ready',
          status: 'ready_to_link',
          source: _source(reference: 'mit-invoice-one', amount: '1500.000'),
          candidate: _candidate(
            id: 'inv-1',
            kind: 'sales_invoice',
            number: 'INV-READY',
            date: '2026-11-10',
            total: '1500.000',
            customer: 'MIT',
            customerId: 'org-mit',
          ),
        ),
        _link(
          id: 'review',
          status: 'needs_review',
          reason: 'amount_role_required',
          source: _source(reference: 'ADW-2026-118', amount: '500.000', row: 3),
          candidate: _candidate(
            id: 'bill-500',
            kind: 'supplier_bill',
            number: 'BILL-REVIEW',
            date: '2026-11-13',
            total: '500.000',
            customer: 'MIT',
            customerId: 'org-mit',
          ),
        ),
        _link(
          id: 'linked',
          status: 'already_linked',
          source: _source(reference: 'souvenirs', amount: '200.000', row: 4),
          candidate: _candidate(
            id: 'exp-1',
            kind: 'direct_expense',
            number: 'EXP-LINKED',
            date: '2026-11-12',
            total: '200.000',
          ),
        ),
        _link(
          id: 'none',
          status: 'no_match',
          source: _source(
            reference: '00042',
            amount: '9.000',
            customer: '',
            row: 5,
          ),
        ),
      ]),
    );
    await _pumpReview(tester, api);
    await _chooseFile(tester);
    await tester.ensureVisible(find.byKey(const Key('allocation-confirm')));
    await tester.tap(find.byKey(const Key('allocation-confirm')));
    await tester.pumpAndSettle();

    final body = jsonDecode(api.confirmRequest!.body) as Map<String, dynamic>;
    final links = (body['links'] as List).cast<Map>();
    expect(body['exclude_drafts'], isTrue);
    expect(links, hasLength(1));
    expect(links.single['client_row_id'], 'ready');
    expect(links.single['document_id'], 'inv-1');
    expect(find.text('Ready to link'), findsNothing);
    expect(find.text('Needs review'), findsOneWidget);
    expect(find.text('Already linked'), findsOneWidget);
    expect(find.text('No match'), findsOneWidget);
    expect(find.text('00042'), findsWidgets);
    expect(find.text('BHD 1,770.000'), findsOneWidget);
    expect(find.textContaining('66.67'), findsNothing);
    expect(
      api.requests.where(
        (request) =>
            request.method == 'GET' &&
            request.url.path.endsWith('/jobs/$_jobId'),
      ),
      isNotEmpty,
    );
    expect(api.confirms, 1);
  });

  testWidgets('a second tap while confirm is in flight does not send again', (
    tester,
  ) async {
    final gate = Completer<void>();
    final api = _Api(
      holdConfirm: gate.future,
      preview: (_) => _preview([
        _link(
          id: 'ready',
          status: 'ready_to_link',
          source: _source(reference: 'mit-invoice-one', amount: '1500.000'),
          candidate: _candidate(
            id: 'inv-1',
            kind: 'sales_invoice',
            number: 'INV-READY',
            date: '2026-11-10',
            total: '1500.000',
            customer: 'MIT',
            customerId: 'org-mit',
          ),
        ),
      ]),
    );
    await _pumpReview(tester, api);
    await _chooseFile(tester);
    await tester.tap(find.byKey(const Key('allocation-confirm')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('allocation-confirm')));
    await tester.pump();
    expect(api.confirms, 1);
    gate.complete();
    await tester.pumpAndSettle();
    expect(api.confirms, 1);
  });

  testWidgets('a typed old number, date and amount is matched and confirmed', (
    tester,
  ) async {
    final api = _Api(
      preview: (request) {
        final rows = (_posted(request)?['rows'] as List?) ?? const [];
        return _preview([
          for (final row in rows.cast<Map<String, dynamic>>())
            _link(
              id: '${row['client_row_id']}',
              status: 'ready_to_link',
              source: {
                ..._source(
                  reference: '${row['source_reference']}',
                  date: '${row['source_date']}',
                  amount: '${row['source_amount']}',
                ),
                'amount_role': row['amount_role'],
              },
              candidate: _candidate(
                id: 'inv-old',
                kind: 'sales_invoice',
                number: 'INV-0042',
                date: '2026-11-10',
                total: '1500.000',
                customer: 'MIT',
                customerId: 'org-mit',
              ),
            ),
        ]);
      },
    );
    await _pumpReview(tester, api);

    await tester.ensureVisible(find.byKey(const Key('allocation-typed-find')));
    await tester.tap(find.byKey(const Key('allocation-typed-find')));
    await tester.pumpAndSettle();
    expect(
      find.text('Enter the old number, the date, and the amount.'),
      findsOneWidget,
    );
    expect(api.requests.where((r) => r.url.path.endsWith('/preview')), isEmpty);

    await tester.enterText(
      find.byKey(const Key('allocation-typed-number')),
      'OLD-77',
    );
    await tester.enterText(
      find.descendant(
        of: find.byKey(const Key('allocation-typed-date')),
        matching: find.byType(TextField),
      ),
      '10/11/2026',
    );
    await tester.enterText(
      find.byKey(const Key('allocation-typed-amount')),
      '1500.000',
    );
    await tester.tap(find.byKey(const Key('allocation-typed-find')));
    await tester.pumpAndSettle();

    final sent = _posted(
      api.requests.lastWhere((r) => r.url.path.endsWith('/preview')),
    )!;
    final row = (sent['rows'] as List).single as Map<String, dynamic>;
    expect(row['document_kind'], 'sales_invoice');
    expect(row['source_reference'], 'OLD-77');
    expect(row['source_date'], '2026-11-10');
    expect(row['source_amount'], '1500.000');
    expect(row['amount_role'], 'whole_document');
    expect(find.byKey(const Key('allocation-row-typed-1')), findsOneWidget);
    expect(
      tester
          .widget<TextField>(find.byKey(const Key('allocation-typed-number')))
          .controller!
          .text,
      isEmpty,
    );

    await tester.tap(find.byKey(const Key('allocation-confirm')));
    await tester.pumpAndSettle();
    final link =
        (_posted(api.confirmRequest!)!['links'] as List).single
            as Map<String, dynamic>;
    expect(link['document_id'], 'inv-old');
    expect(link['document_kind'], 'sales_invoice');
    expect(link['mode'], 'whole_document');
  });

  testWidgets(
    'select existing invoice lists the customer invoices and links one',
    (tester) async {
      final api = _Api(
        preview: (_) => _preview(const []),
        hits: [
          _candidate(
            id: 'inv-free',
            kind: 'sales_invoice',
            number: 'INV-0042',
            date: '2026-11-10',
            total: '1500.000',
            customer: 'MIT',
            customerId: 'org-mit',
            lines: [_line(id: 'l1', kind: 'sales_line')],
          ),
          _candidate(
            id: 'inv-here',
            kind: 'sales_invoice',
            number: 'INV-0043',
            date: '2026-11-11',
            total: '900.000',
            customer: 'MIT',
            customerId: 'org-mit',
            lines: [
              _line(
                id: 'l2',
                kind: 'sales_line',
                allocations: [
                  {
                    'job_id': _jobId,
                    'job_code': 'MIT-001',
                    'percent': '100',
                    'amount': '900.000',
                  },
                ],
              ),
            ],
          ),
        ],
      );
      await _pumpWorkspace(tester, api);
      await tester.tap(find.byKey(const Key('tab-Related documents')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('job-select-invoice')));
      await tester.tap(find.byKey(const Key('job-select-invoice')));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('project-existing-sales_invoice')),
        findsOneWidget,
      );
      expect(
        find.text('Only invoices issued to MIT are listed.'),
        findsOneWidget,
      );
      final search = api.requests.lastWhere(
        (r) => r.url.path.endsWith('/allocation-import/existing'),
      );
      expect(search.url.queryParameters['kind'], 'sales_invoice');
      expect(
        tester
            .widget<ListTile>(
              find.byKey(const Key('project-existing-sales_invoice-inv-here')),
            )
            .enabled,
        isFalse,
      );
      expect(find.textContaining('Already on this project'), findsOneWidget);

      await tester.enterText(
        find.byKey(const Key('project-existing-search-sales_invoice')),
        'MIT',
      );
      await tester.pumpAndSettle();
      expect(
        api.requests
            .lastWhere(
              (r) => r.url.path.endsWith('/allocation-import/existing'),
            )
            .url
            .queryParameters['q'],
        'MIT',
      );

      await tester.tap(
        find.byKey(const Key('project-existing-sales_invoice-inv-free')),
      );
      await tester.pumpAndSettle();
      final link = api.requests.lastWhere(
        (r) => r.url.path.endsWith('/documents/link'),
      );
      expect(_posted(link), {
        'document_kind': 'sales_invoice',
        'document_id': 'inv-free',
      });
      expect(
        find.text('Customer invoice INV-0042 linked to this project.'),
        findsOneWidget,
      );
    },
  );

  testWidgets('select existing bill and expense use the same picker flow', (
    tester,
  ) async {
    final api = _Api(
      preview: (_) => _preview(const []),
      hits: [
        _candidate(
          id: 'bill-1',
          kind: 'supplier_bill',
          number: 'BIL-0007',
          date: '2026-11-12',
          total: '220.000',
          payee: 'Catering Co',
          payeeId: 'org-sup',
          customer: 'MIT',
          customerId: 'org-mit',
          lines: [_line(id: 'bl1', kind: 'bill_line')],
        ),
        _candidate(
          id: 'exp-1',
          kind: 'direct_expense',
          number: 'EXP-0011',
          date: '2026-11-13',
          total: '45.000',
          payee: 'Petty cash',
          payeeId: 'org-cash',
          lines: [_line(id: 'el1', kind: 'expense_line')],
        ),
      ],
    );
    await _pumpWorkspace(tester, api);
    await tester.tap(find.byKey(const Key('tab-Related documents')));
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.byKey(const Key('job-select-bill')));
    await tester.tap(find.byKey(const Key('job-select-bill')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('project-existing-supplier_bill')),
      findsOneWidget,
    );
    expect(
      find.textContaining('Posted supplier bills for MIT'),
      findsOneWidget,
    );
    expect(
      api.requests
          .lastWhere((r) => r.url.path.endsWith('/allocation-import/existing'))
          .url
          .queryParameters['kind'],
      'supplier_bill',
    );
    await tester.tap(
      find.byKey(const Key('project-existing-supplier_bill-bill-1')),
    );
    await tester.pumpAndSettle();
    expect(
      _posted(
        api.requests.lastWhere((r) => r.url.path.endsWith('/documents/link')),
      ),
      {'document_kind': 'supplier_bill', 'document_id': 'bill-1'},
    );
    expect(
      find.text('Supplier bill BIL-0007 linked to this project.'),
      findsOneWidget,
    );

    await tester.ensureVisible(find.byKey(const Key('job-select-expense')));
    await tester.tap(find.byKey(const Key('job-select-expense')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('project-existing-direct_expense')),
      findsOneWidget,
    );
    expect(
      api.requests
          .lastWhere((r) => r.url.path.endsWith('/allocation-import/existing'))
          .url
          .queryParameters['kind'],
      'direct_expense',
    );
    await tester.tap(
      find.byKey(const Key('project-existing-direct_expense-exp-1')),
    );
    await tester.pumpAndSettle();
    expect(
      _posted(
        api.requests.lastWhere((r) => r.url.path.endsWith('/documents/link')),
      ),
      {'document_kind': 'direct_expense', 'document_id': 'exp-1'},
    );
    expect(
      find.text('Expense EXP-0011 linked to this project.'),
      findsOneWidget,
    );
  });

  testWidgets('the Costs tab can link a bill or an expense', (tester) async {
    final api = _Api(
      preview: (_) => _preview(const []),
      hits: [
        _candidate(
          id: 'exp-9',
          kind: 'direct_expense',
          number: 'EXP-0009',
          date: '2026-11-14',
          total: '80.000',
          payee: 'Print shop',
          lines: [_line(id: 'el9', kind: 'expense_line')],
        ),
      ],
    );
    await _pumpWorkspace(tester, api);
    await tester.tap(find.byKey(const Key('tab-Costs')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('job-select-bill')), findsOneWidget);
    expect(find.byKey(const Key('job-select-expense')), findsOneWidget);
    expect(find.byKey(const Key('job-select-invoice')), findsNothing);
    await tester.tap(find.byKey(const Key('job-select-expense')));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const Key('project-existing-direct_expense-exp-9')),
    );
    await tester.pumpAndSettle();
    expect(
      _posted(
        api.requests.lastWhere((r) => r.url.path.endsWith('/documents/link')),
      ),
      {'document_kind': 'direct_expense', 'document_id': 'exp-9'},
    );
  });

  testWidgets('a cancelled job says to reopen before linking', (tester) async {
    final api = _Api(preview: (_) => _preview(const []), stage: 'cancelled');
    await _pumpWorkspace(tester, api);
    await tester.tap(find.byKey(const Key('tab-Costs')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('job-link-cancelled')), findsOneWidget);
    expect(find.byKey(const Key('job-select-expense')), findsNothing);
    await tester.tap(find.byKey(const Key('tab-Revenue')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('job-link-cancelled')), findsOneWidget);
    expect(find.byKey(const Key('job-select-invoice')), findsNothing);
  });
}

Future<void> _pumpWorkspace(WidgetTester tester, _Api api) async {
  await _surface(tester);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: JobWorkspace(
            jobs: api.jobs,
            records: RecordApi(api.jobs.sales),
            ledger: LedgerApi(
              client: api.client,
              baseUri: Uri.parse('http://127.0.0.1:8080'),
            ),
            token: 'token',
            companyId: _company,
            role: 'accountant',
            jobId: _jobId,
            onBack: () {},
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}
