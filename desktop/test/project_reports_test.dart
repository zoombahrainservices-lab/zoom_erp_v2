import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zoom_accounting/job_workspace.dart';
import 'package:zoom_accounting/jobs_api.dart';
import 'package:zoom_accounting/ledger_api.dart';
import 'package:zoom_accounting/project_portfolio_panel.dart';
import 'package:zoom_accounting/project_reports_export.dart';
import 'package:zoom_accounting/project_reports_panel.dart';
import 'package:zoom_accounting/record_api.dart';
import 'package:zoom_accounting/sales_api.dart';

const _company = '263d069f-ae65-4186-83b4-c64db9be9239';
const _jobId = 'db8b441a-09b8-4e39-ae0d-2e047a9bcdcc';

Map<String, dynamic> _expense(int index) => {
  'accounting_date': '2026-03-09',
  'document_kind': 'supplier_bill',
  'document_number': 'BIL-${index.toString().padLeft(3, '0')}',
  'description': 'Line $index',
  'party_name': 'Gulf Supplies',
  'category': 'Venue',
  'amount': '1.000',
};

Map<String, dynamic> _internal({
  String basis = 'custom',
  String? from = '2026-03-01',
  bool export = false,
}) => {
  'report': 'internal_project_financial',
  'title': 'Internal Project Financial Report',
  'company': {'id': _company, 'name': 'Zoom Test Company'},
  'project': {'id': _jobId, 'code': 'TCP', 'name': 'Test Client Project'},
  'period': {
    'basis': basis,
    'from': from,
    'to': '2026-03-31',
    'label': from == null
        ? 'Full project to 2026-03-31'
        : '$from to 2026-03-31',
  },
  'scope': 'Company',
  'basis': 'Posted accounting dates.',
  'project_note': 'Rounding remainders stay at company level.',
  'currency': 'BHD',
  'summary': {
    'posted_income': '3000.000',
    'operating_expenses': '1000.000',
    'operating_profit': '2000.000',
    'margin': '66.67',
    'capital_purchases': '500.000',
    'cash_received': '1580.000',
    'cash_paid': '220.000',
    'net_cash': '1360.000',
    'receivables_outstanding': '1180.000',
    'payables_outstanding': '788.000',
    'receivables_at_start': '0.000',
    'payables_at_start': '0.000',
    'outstanding_as_of': '2026-03-31',
    'start_balances_as_of': from == null ? null : '2026-02-28',
  },
  'expense_categories': [
    {'category': 'Venue', 'amount': '1000.000', 'lines': 30},
  ],
  'sections': {
    'income': {
      'rows': [
        {
          'accounting_date': '2026-03-05',
          'document_kind': 'sales_invoice',
          'document_number': 'INV-001',
          'description': 'Event services',
          'party_name': 'Jobs Customer',
          'category': '',
          'amount': '3000.000',
        },
      ],
      'total_rows': 1,
    },
    'expenses': {
      'rows': [
        for (var index = 1; index <= (export ? 30 : 25); index += 1)
          _expense(index),
      ],
      'total_rows': 30,
    },
    'capital': {'rows': const [], 'total_rows': 0},
    'cash': {
      'rows': [
        {
          'direction': 'paid',
          'document_kind': 'direct_expense',
          'document_number': 'EXP-001',
          'accounting_date': '2026-03-20',
          'party_name': 'Gulf Supplies',
          'amount': '-40.000',
          'source_amount': '-40.000',
        },
      ],
      'total_rows': 1,
    },
    'outstanding': {'rows': const [], 'total_rows': 0},
  },
};

Map<String, dynamic> _statement(String client) => {
  'document': 'client_project_statement',
  'title': 'Client Project Statement',
  'issuer': {'legal_name': 'Zoom Test Company W.L.L.'},
  'client': {'name': client},
  'project': {'code': 'TCP', 'name': 'Test Client Project'},
  'period': {
    'basis': 'custom',
    'from': '2026-03-01',
    'to': '2026-03-31',
    'label': '2026-03-01 to 2026-03-31',
  },
  'currency': 'BHD',
  'opening_balance': '1000.000',
  'lines': [
    {
      'date': '2026-03-15',
      'reference': 'RCT-001',
      'description': 'Payment received, applied to INV-B',
      'charge': '',
      'credit': '400.000',
      'balance': '600.000',
      'original_currency': null,
      'original_amount': null,
    },
  ],
  'total_charges': '0.000',
  'total_credits': '400.000',
  'closing_balance': '600.000',
  'closing_status': 'amount_due',
  'closing_label': 'Closing amount due',
  'closing_amount': '600.000',
  'other_currencies': const [],
  'footnotes': const ['This statement covers this project only.'],
};

class _Server {
  _Server({required this.clients, this.failSummary = false});

  final bool failSummary;

  final List<Map<String, dynamic>> clients;
  final requests = <http.Request>[];

  Iterable<http.Request> get reports =>
      requests.where((request) => request.url.path.contains('/reports/'));

  late final client = MockClient((request) async {
    requests.add(request);
    final path = request.url.path;
    final query = request.url.queryParameters;
    if (path.endsWith('/reports/summary')) {
      if (failSummary) {
        return http.Response(
          jsonEncode({
            'error': 'unavailable',
            'message': 'The March summary could not be loaded.',
          }),
          422,
          headers: {'content-type': 'application/json'},
        );
      }
      return _json({
        'company': {'name': 'Zoom Test Company'},
        'period': {
          'basis': query['from'] == null ? 'full' : 'custom',
          'from': query['from'],
          'to': query['to'],
          'label': query['from'] == null
              ? 'Full project to ${query['to']}'
              : '${query['from']} to ${query['to']}',
        },
        'projects': [
          {
            'id': _jobId,
            'code': 'TCP',
            'name': 'Test Client Project',
            'status': 'In progress',
            'posted_income': '3000.000',
            'operating_expenses': '1000.000',
            'operating_profit': '2000.000',
            'margin': '66.67',
            'capital_purchases': '0.000',
            'cash_received': '0.000',
            'cash_paid': '0.000',
            'receivables_outstanding': '0.000',
            'payables_outstanding': '0.000',
          },
        ],
        'totals': {
          'project_count': 2,
          'posted_income': '3000.000',
          'operating_expenses': '1000.000',
          'operating_profit': '2000.000',
          'margin': '66.67',
          'capital_purchases': '0.000',
          'cash_received': '0.000',
          'cash_paid': '0.000',
          'receivables_outstanding': '0.000',
          'payables_outstanding': '0.000',
        },
        'paging': {'total_rows': 2},
      });
    }
    if (path.endsWith('/reports/complete')) {
      return _json(
        _internal(
          from: query['from'],
          basis: query['from'] == null ? 'full' : 'custom',
          export: query['export'] == 'true',
        ),
      );
    }
    if (path.endsWith('/reports/internal')) {
      if (query['section'] == 'expenses') {
        return _json({
          'section': 'expenses',
          'rows': [
            for (var index = 26; index <= 30; index += 1) _expense(index),
          ],
          'total_rows': 30,
        });
      }
      return _json(
        _internal(
          from: query['from'],
          basis: query['from'] == null ? 'full' : 'custom',
          export: query['export'] == 'true',
        ),
      );
    }
    if (path.endsWith('/reports/clients')) {
      return _json({
        'clients': clients,
        'default_organization_id': clients.length == 1
            ? clients.single['organization_id']
            : null,
      });
    }
    if (path.endsWith('/reports/client-statement')) {
      final chosen = clients.firstWhere(
        (row) => row['organization_id'] == query['organization_id'],
      );
      return _json(_statement('${chosen['name']}'));
    }
    if (request.method == 'GET' && path.endsWith('/jobs/$_jobId')) {
      return _json({
        'job': {
          'id': _jobId,
          'code': 'TCP',
          'name': 'Test Client Project',
          'stage': 'in_progress',
          'version': 1,
        },
        'costs_visible': true,
        'profit': {
          'revenue': '3000.000',
          'cost': '1000.000',
          'margin': '2000.000',
          'documents': 4,
        },
        'cash': {'as_of': '2026-03-31', 'basis': 'Attributed (proportional)'},
      });
    }
    if (path.endsWith('/lines')) {
      return _json({'lines': const []});
    }
    if (path.endsWith('/documents')) {
      return _json({'documents': const []});
    }
    if (path.endsWith('/suggestions')) {
      return _json({'suggestions': const [], 'note': ''});
    }
    return _json(const {});
  });

  JobsApi get jobs => JobsApi(
    SalesApi(client: client, baseUri: Uri.parse('http://127.0.0.1:8080')),
  );
}

http.Response _json(Object body) => http.Response(
  jsonEncode(body),
  200,
  headers: {'content-type': 'application/json'},
);

Future<void> _surface(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1440, 3000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Future<Map<String, List<int>>> _pumpPanel(
  WidgetTester tester,
  _Server server, {
  bool costsVisible = true,
}) async {
  final saved = <String, List<int>>{};
  await _surface(tester);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: ProjectReportsPanel(
            jobs: server.jobs,
            ledger: null,
            token: 'token',
            companyId: _company,
            jobId: _jobId,
            costsVisible: costsVisible,
            saveFile: (name, bytes) async {
              saved[name] = bytes;
              return 'Saved $name';
            },
            pdfView: (bytes, {sourceName = ''}) =>
                Text('pdf $sourceName ${bytes.length}'),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return saved;
}

Future<Map<String, List<int>>> _pumpPortfolio(
  WidgetTester tester,
  _Server server,
) async {
  final saved = <String, List<int>>{};
  await _surface(tester);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: ProjectPortfolioPanel(
          jobs: server.jobs,
          ledger: null,
          token: 'token',
          companyId: _company,
          onBack: () {},
          onOpenProject: (_, _, _) {},
          saveFile: (name, bytes) async {
            saved[name] = bytes;
            return 'Saved $name';
          },
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return saved;
}

Future<void> _typeDate(WidgetTester tester, String key, String value) async {
  await tester.enterText(
    find.descendant(of: find.byKey(Key(key)), matching: find.byType(TextField)),
    value,
  );
  await tester.pump();
}

http.Response _summaryResponse(String marker) {
  Map<String, String> money(String value) => {
    'posted_income': '0.000',
    'operating_expenses': value,
    'operating_profit': '0.000',
    'margin': '',
    'capital_purchases': '0.000',
    'cash_received': '0.000',
    'cash_paid': '0.000',
    'receivables_outstanding': '0.000',
    'payables_outstanding': '0.000',
  };
  return http.Response(
    jsonEncode({
      'company': {'name': 'Zoom Test Company'},
      'period': {
        'basis': 'custom',
        'from': '2026-03-01',
        'to': '2026-03-15',
        'label': marker,
      },
      'projects': [
        {
          'id': _jobId,
          'code': 'CAP',
          'name': 'CAP project',
          'status': 'Planned',
          ...money(marker),
        },
      ],
      'totals': {'project_count': 1, ...money(marker)},
      'paging': {'total_rows': 1},
    }),
    200,
    headers: {'content-type': 'application/json'},
  );
}

Future<void> _tap(WidgetTester tester, String key) async {
  await tester.ensureVisible(find.byKey(Key(key)));
  await tester.tap(find.byKey(Key(key)));
  await tester.pumpAndSettle();
}

/// PDF downloads load assets and encode the file on the real clock.
Future<void> _download(
  WidgetTester tester,
  String key,
  Map<String, List<int>> saved,
) async {
  final before = saved.length;
  await tester.ensureVisible(find.byKey(Key(key)));
  await tester.tap(find.byKey(Key(key)));
  for (var attempt = 0; attempt < 100 && saved.length == before; attempt += 1) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump();
  }
  await tester.pumpAndSettle();
}

const _twoClients = [
  {
    'organization_id': 'org-a',
    'name': 'Jobs Customer',
    'project_customer': false,
    'review': [],
  },
  {
    'organization_id': 'org-b',
    'name': 'Second Client',
    'project_customer': false,
    'review': [],
  },
];

void main() {
  test('file names carry the project, the client and the period', () {
    expect(
      projectReportPeriodTag(_internal()['period'] as Map<String, dynamic>),
      '2026-03',
    );
    expect(
      projectReportPeriodTag({
        'basis': 'custom',
        'from': '2026-03-01',
        'to': '2026-03-15',
      }),
      '2026-03-01_to_2026-03-15',
    );
    expect(
      projectReportPeriodTag({
        'basis': 'full',
        'from': null,
        'to': '2026-03-31',
      }),
      'Full_to_2026-03-31',
    );
    expect(
      internalReportFilename(_internal(), 'pdf'),
      'Zoom_Test_Company_Project_TCP_Internal_Financial_Report_2026-03.pdf',
    );
    expect(
      internalReportFilename(_internal(), 'xlsx'),
      'Zoom_Test_Company_Project_TCP_Internal_Financial_Report_2026-03.xlsx',
    );
    expect(
      completeReportFilename(_internal()),
      'Zoom_Test_Company_Project_TCP_Complete_Report_2026-03.pdf',
    );
    expect(
      clientStatementFilename(_statement('Jobs Customer')),
      'Zoom_Test_Company_W.L.L._Project_TCP_Client_Statement_Jobs_Customer_2026-03.pdf',
    );
  });

  test('the workbook has a summary and filterable detail sheets with numeric amounts', () {
    final text = utf8.decode(
      buildInternalReportXlsx(_internal(export: true)),
      allowMalformed: true,
    );
    for (final sheet in [
      'Summary',
      'Income',
      'Operating expenses',
      'Capital purchases',
      'Cash',
      'Outstanding',
    ]) {
      expect(text, contains('name="$sheet"'));
    }
    expect(text, contains('<v>3000.000</v>'));
    expect(text, contains('<v>2000.000</v>'));
    expect(text, contains('<v>66.67</v>'));
    expect(text, contains('<v>-40.000</v>'));
    expect(RegExp('<v>1.000</v>').allMatches(text).length, 30);
    expect(text, contains('<autoFilter'));
    expect(text, contains('BIL-030'));
  });

  test(
    'both PDFs build, and the client one carries no internal figures',
    () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final internal = await buildInternalReportPdf(_internal(export: true));
      expect(latin1.decode(internal.sublist(0, 5)), '%PDF-');
      final statement = await buildClientStatementPdf(
        _statement('Jobs Customer'),
      );
      expect(latin1.decode(statement.sublist(0, 5)), '%PDF-');
      final portfolio = await buildPortfolioPdf({
        'company': {'name': 'Zoom Test Company'},
        'period': {
          'basis': 'custom',
          'from': '2026-01-01',
          'to': '2026-03-31',
          'label': '2026-01-01 to 2026-03-31',
        },
        'scope': 'Company',
        'projects': [
          {
            'code': 'MIT',
            'name': 'MIT project',
            'status': 'In progress',
            'posted_income': '3000.000',
            'operating_expenses': '1000.000',
            'operating_profit': '2000.000',
            'margin': '66.67',
            'capital_purchases': '0.000',
            'cash_received': '0.000',
            'cash_paid': '0.000',
            'receivables_outstanding': '0.000',
            'payables_outstanding': '0.000',
          },
        ],
        'totals': {
          'project_count': 1,
          'posted_income': '3000.000',
          'operating_expenses': '1000.000',
          'operating_profit': '2000.000',
          'margin': '66.67',
          'capital_purchases': '0.000',
          'cash_received': '0.000',
          'cash_paid': '0.000',
          'receivables_outstanding': '0.000',
          'payables_outstanding': '0.000',
        },
      });
      expect(latin1.decode(portfolio.sublist(0, 5)), '%PDF-');
      final workbook = buildPortfolioXlsx({
        'company': {'name': 'Zoom Test Company'},
        'period': {
          'basis': 'full',
          'to': '2026-03-31',
          'label': 'Full project to 2026-03-31',
        },
        'projects': [
          {
            'code': 'MIT',
            'name': 'MIT project',
            'status': 'In progress',
            'posted_income': '3000.000',
            'operating_expenses': '1000.000',
            'operating_profit': '2000.000',
            'margin': '66.67',
            'capital_purchases': '0.000',
            'cash_received': '0.000',
            'cash_paid': '0.000',
            'receivables_outstanding': '0.000',
            'payables_outstanding': '0.000',
          },
        ],
        'totals': {
          'project_count': 1,
          'posted_income': '3000.000',
          'operating_expenses': '1000.000',
          'operating_profit': '2000.000',
          'margin': '66.67',
          'capital_purchases': '0.000',
          'cash_received': '0.000',
          'cash_paid': '0.000',
          'receivables_outstanding': '0.000',
          'payables_outstanding': '0.000',
        },
      });
      final sheet = latin1.decode(workbook, allowInvalid: true);
      expect(sheet, contains('<v>3000.000</v>'));
      expect(sheet, isNot(contains('<is><t>3000.000</t></is>')));
      final complete = await buildCompleteReportPdf(_internal(export: true));
      expect(latin1.decode(complete.sublist(0, 5)), '%PDF-');
    },
  );

  testWidgets('opening a project and its Reports tab sends no report request', (
    tester,
  ) async {
    final server = _Server(clients: _twoClients);
    await _surface(tester);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: JobWorkspace(
              jobs: server.jobs,
              records: RecordApi(server.jobs.sales),
              ledger: LedgerApi(
                client: server.client,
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
    expect(server.reports, isEmpty);
    await _tap(tester, 'tab-Reports');
    expect(find.byType(ProjectReportsPanel), findsOneWidget);
    expect(server.reports, isEmpty);
  });

  testWidgets('View loads the summary once and pages the detail', (
    tester,
  ) async {
    final server = _Server(clients: _twoClients);
    await _pumpPanel(tester, server);
    await _tap(tester, 'project-internal-view');
    expect(server.reports.length, 1);
    expect(
      server.reports.single.url.queryParameters.containsKey('export'),
      isFalse,
    );
    expect(find.text('2,000.000'), findsOneWidget);
    await _tap(tester, 'project-internal-section-expenses');
    expect(find.text('Showing 25 of 30'), findsOneWidget);
    await _tap(tester, 'project-internal-more-expenses');
    final page = server.reports.last.url.queryParameters;
    expect(page['section'], 'expenses');
    expect(page['offset'], '25');
    expect(find.text('BIL-030'), findsOneWidget);
    expect(find.text('Showing 25 of 30'), findsNothing);
  });

  testWidgets(
    'downloads ask for the full report and save with the report name',
    (tester) async {
      final server = _Server(clients: _twoClients);
      final saved = await _pumpPanel(tester, server);
      await _tap(tester, 'project-internal-excel');
      expect(server.reports.single.url.queryParameters['export'], 'true');
      final name = saved.keys.single;
      expect(
        name,
        startsWith(
          'Zoom_Test_Company_Project_TCP_Internal_Financial_Report_Full_to_',
        ),
      );
      expect(name, endsWith('.xlsx'));
      await _download(tester, 'project-internal-pdf', saved);
      expect(saved.keys.where((key) => key.endsWith('.pdf')), hasLength(1));
    },
  );

  testWidgets('Preview PDF shows the report and saves only on Download', (
    tester,
  ) async {
    final server = _Server(clients: [_twoClients.first]);
    final saved = await _pumpPanel(tester, server);
    final preview = find.byKey(const Key('project-report-pdf-preview'));
    await tester.ensureVisible(
      find.byKey(const Key('project-internal-preview-pdf')),
    );
    await tester.tap(find.byKey(const Key('project-internal-preview-pdf')));
    for (
      var attempt = 0;
      attempt < 100 && preview.evaluate().isEmpty;
      attempt += 1
    ) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(preview, findsOneWidget);
    expect(
      find.textContaining(
        'pdf Zoom_Test_Company_Project_TCP_Internal_Financial_Report_',
      ),
      findsOneWidget,
    );
    expect(server.reports.single.url.queryParameters['export'], 'true');
    expect(saved, isEmpty);
    await tester.tap(find.byKey(const Key('project-report-pdf-download')));
    await tester.pumpAndSettle();
    expect(preview, findsNothing);
    expect(saved.keys.single, endsWith('.pdf'));
  });

  testWidgets('two clients need a choice before the statement is asked for', (
    tester,
  ) async {
    final server = _Server(clients: _twoClients);
    final saved = await _pumpPanel(tester, server);
    await _tap(tester, 'project-statement-view');
    expect(
      find.text('Choose the client for this statement first.'),
      findsOneWidget,
    );
    expect(
      server.reports.where((r) => r.url.path.endsWith('/client-statement')),
      isEmpty,
    );
    await _tap(tester, 'project-statement-client');
    await tester.tap(find.text('Second Client').last);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('project-report-error')), findsNothing);
    await _download(tester, 'project-statement-pdf', saved);
    final asked = server.reports.lastWhere(
      (r) => r.url.path.endsWith('/client-statement'),
    );
    expect(asked.url.queryParameters['organization_id'], 'org-b');
    expect(
      saved.keys.single,
      startsWith(
        'Zoom_Test_Company_W.L.L._Project_TCP_Client_Statement_Second_Client_',
      ),
    );
  });

  testWidgets('one client is chosen automatically', (tester) async {
    final server = _Server(clients: [_twoClients.first]);
    await _pumpPanel(tester, server, costsVisible: false);
    expect(find.byKey(const Key('project-internal-view')), findsNothing);
    await _tap(tester, 'project-statement-view');
    final asked = server.reports.lastWhere(
      (r) => r.url.path.endsWith('/client-statement'),
    );
    expect(asked.url.queryParameters['organization_id'], 'org-a');
    expect(find.byKey(const Key('project-statement-preview')), findsOneWidget);
    expect(find.text('Closing amount due'), findsOneWidget);
  });

  testWidgets('the portfolio summary waits until View or Download', (
    tester,
  ) async {
    final server = _Server(clients: _twoClients);
    final saved = <String, List<int>>{};
    await _surface(tester);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ProjectPortfolioPanel(
              jobs: server.jobs,
              ledger: null,
              token: 'token',
              companyId: _company,
              onBack: () {},
              onOpenProject: (_, _, _) {},
              saveFile: (name, bytes) async {
                saved[name] = bytes;
                return 'Saved $name';
              },
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(server.reports, isEmpty);
    await _tap(tester, 'projects-summary-view');
    expect(server.reports, hasLength(1));
    expect(server.reports.single.url.queryParameters['export'], isNull);
    expect(find.text('3,000.000'), findsWidgets);
    expect(find.text('Total'), findsOneWidget);
    await _download(tester, 'projects-summary-excel', saved);
    expect(server.reports.last.url.queryParameters['export'], 'true');
    expect(
      saved.keys.single,
      startsWith('Zoom_Test_Company_Portfolio_All_Projects_Summary_'),
    );
    expect(saved.keys.single, endsWith('.xlsx'));
  });

  testWidgets('a client whose share needs review cannot be issued', (
    tester,
  ) async {
    final server = _Server(
      clients: [
        {
          'organization_id': 'org-a',
          'name': 'Jobs Customer',
          'project_customer': true,
          'review': [
            {
              'document_number': 'INV-009',
              'reason':
                  'The project share of this invoice cannot be worked out.',
            },
          ],
        },
      ],
    );
    final saved = await _pumpPanel(tester, server);
    await _tap(tester, 'project-statement-pdf');
    expect(find.byKey(const Key('project-statement-review')), findsOneWidget);
    expect(
      server.reports.where((r) => r.url.path.endsWith('/client-statement')),
      isEmpty,
    );
    expect(saved, isEmpty);
  });

  testWidgets('summary period typed dates are sent and shown', (tester) async {
    final server = _Server(clients: _twoClients);
    await _pumpPortfolio(tester, server);
    await tester.tap(find.text('Custom period'));
    await tester.pumpAndSettle();
    await _typeDate(tester, 'projects-summary-from', '01/03/2026');
    await _typeDate(tester, 'projects-summary-to', '15/03/2026');
    await tester.tap(find.byKey(const Key('projects-summary-view')));
    await tester.pumpAndSettle();
    final asked = server.reports.lastWhere(
      (request) => request.url.path.endsWith('/reports/summary'),
    );
    expect(asked.url.queryParameters['from'], '2026-03-01');
    expect(asked.url.queryParameters['to'], '2026-03-15');
    expect(find.textContaining('2026-03-01 to 2026-03-15'), findsOneWidget);
    expect(find.text('Enter a start date and an end date.'), findsNothing);
  });

  testWidgets('summary period invalid range is not exported', (tester) async {
    final server = _Server(clients: _twoClients);
    final saved = await _pumpPortfolio(tester, server);
    await tester.tap(find.text('Custom period'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('projects-summary-pdf')));
    await tester.pumpAndSettle();
    expect(find.text('Enter a start date and an end date.'), findsWidgets);
    expect(server.reports, isEmpty);
    expect(saved, isEmpty);
    await _typeDate(tester, 'projects-summary-from', '31/03/2026');
    await _typeDate(tester, 'projects-summary-to', '01/03/2026');
    await tester.tap(find.byKey(const Key('projects-summary-excel')));
    await tester.pumpAndSettle();
    expect(
      find.text('The start date cannot be after the end date.'),
      findsWidgets,
    );
    expect(server.reports, isEmpty);
    expect(saved, isEmpty);
  });

  testWidgets(
    'summary period late response does not replace the current result',
    (tester) async {
      final pending = <Completer<http.Response>>[];
      final client = MockClient((request) async {
        final gate = Completer<http.Response>();
        pending.add(gate);
        return gate.future;
      });
      final jobs = JobsApi(
        SalesApi(client: client, baseUri: Uri.parse('http://127.0.0.1:8080')),
      );
      await _surface(tester);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ProjectPortfolioPanel(
              jobs: jobs,
              ledger: null,
              token: 'token',
              companyId: _company,
              onBack: () {},
              onOpenProject: (_, _, _) {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Custom period'));
      await tester.pumpAndSettle();
      await _typeDate(tester, 'projects-summary-from', '01/03/2026');
      await _typeDate(tester, 'projects-summary-to', '15/03/2026');
      await tester.tap(find.byKey(const Key('projects-summary-view')));
      await tester.pump();
      expect(pending, hasLength(1));
      await _typeDate(tester, 'projects-summary-from', '16/03/2026');
      await _typeDate(tester, 'projects-summary-to', '31/03/2026');
      await tester.tap(find.byKey(const Key('projects-summary-view')));
      await tester.pump();
      expect(pending, hasLength(2));
      pending[0].complete(_summaryResponse('EARLIER-RANGE'));
      await tester.pump();
      expect(find.textContaining('EARLIER-RANGE'), findsNothing);
      pending[1].complete(_summaryResponse('CURRENT-RANGE'));
      await tester.pumpAndSettle();
      expect(find.textContaining('CURRENT-RANGE'), findsWidgets);
      expect(find.textContaining('EARLIER-RANGE'), findsNothing);
    },
  );

  testWidgets('summary status filter keeps dates and ignores a late page', (
    tester,
  ) async {
    final pending = <Completer<http.Response>>[];
    final asked = <Uri>[];
    final client = MockClient((request) async {
      asked.add(request.url);
      final gate = Completer<http.Response>();
      pending.add(gate);
      return gate.future;
    });
    final jobs = JobsApi(
      SalesApi(client: client, baseUri: Uri.parse('http://127.0.0.1:8080')),
    );
    await _surface(tester);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ProjectPortfolioPanel(
            jobs: jobs,
            ledger: null,
            token: 'token',
            companyId: _company,
            onBack: () {},
            onOpenProject: (_, _, _) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('All statuses'), findsOneWidget);
    expect(find.text('Pending'), findsNothing);
    await tester.tap(find.byKey(const Key('projects-summary-stage')));
    await tester.pumpAndSettle();
    for (final label in [
      'All statuses',
      'Pending',
      'Planned',
      'In progress',
      'Completed',
      'Cancelled',
    ]) {
      expect(find.text(label), findsWidgets);
    }
    await tester.tap(find.text('Pending').last);
    await tester.pump();
    expect(pending, hasLength(1));
    expect(asked.single.queryParameters['stage'], 'pending');
    expect(asked.single.queryParameters['from'], isNull);
    final keptTo = asked.single.queryParameters['to'];
    expect(keptTo, isNotNull);
    await tester.tap(find.byKey(const Key('projects-summary-stage')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Planned').last);
    await tester.pump();
    expect(pending, hasLength(2));
    expect(asked[1].queryParameters['stage'], 'planned');
    expect(asked[1].queryParameters['to'], keptTo);
    expect(asked[1].queryParameters['offset'], '0');
    pending[0].complete(_summaryResponse('PENDING-PAGE'));
    await tester.pump();
    expect(find.textContaining('PENDING-PAGE'), findsNothing);
    pending[1].complete(_summaryResponse('PLANNED-PAGE'));
    await tester.pumpAndSettle();
    expect(find.textContaining('PLANNED-PAGE'), findsWidgets);
    expect(find.textContaining('PENDING-PAGE'), findsNothing);
    expect(find.text('No projects match.'), findsNothing);
    await tester.tap(find.byKey(const Key('projects-summary-stage')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancelled').last);
    await tester.pump();
    expect(asked.last.queryParameters['stage'], 'cancelled');
    expect(asked.last.queryParameters['to'], keptTo);
    pending.last.complete(
      http.Response(
        jsonEncode({
          'period': {
            'label': 'Full project to $keptTo',
            'to': keptTo,
            'basis': 'full',
          },
          'projects': <Object>[],
          'totals': {
            'project_count': 0,
            'posted_income': '0.000',
            'operating_expenses': '0.000',
            'operating_profit': '0.000',
          },
          'paging': {'total_rows': 0},
        }),
        200,
        headers: {'content-type': 'application/json'},
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('No projects match.'), findsOneWidget);
    expect(find.textContaining('PLANNED-PAGE'), findsNothing);
    await tester.tap(find.byKey(const Key('projects-summary-stage')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('All statuses').last);
    await tester.pump();
    expect(asked.last.queryParameters['stage'], isNull);
    expect(asked.last.queryParameters['to'], keptTo);
    pending.last.complete(_summaryResponse('ALL-STATUSES'));
    await tester.pumpAndSettle();
    expect(find.textContaining('ALL-STATUSES'), findsWidgets);
    expect(find.text('No projects match.'), findsNothing);
  });

  testWidgets('summary period failed load is not exported', (tester) async {
    final server = _Server(clients: _twoClients, failSummary: true);
    final saved = await _pumpPortfolio(tester, server);
    await tester.tap(find.text('Custom period'));
    await tester.pumpAndSettle();
    await _typeDate(tester, 'projects-summary-from', '01/03/2026');
    await _typeDate(tester, 'projects-summary-to', '15/03/2026');
    await tester.tap(find.byKey(const Key('projects-summary-view')));
    await tester.pumpAndSettle();
    expect(find.text('The March summary could not be loaded.'), findsOneWidget);
    await tester.tap(find.byKey(const Key('projects-summary-excel')));
    await tester.pumpAndSettle();
    expect(saved, isEmpty);
    expect(find.textContaining('Portfolio_All_Projects_Summary'), findsNothing);
  });
}
