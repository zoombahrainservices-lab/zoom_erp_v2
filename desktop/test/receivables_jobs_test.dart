import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zoom_accounting/jobs_screen.dart';
import 'package:zoom_accounting/ledger_api.dart';
import 'package:zoom_accounting/receivables_screen.dart';
import 'package:zoom_accounting/sales_api.dart';
import 'package:zoom_accounting/transactions_report_screen.dart';
import 'package:zoom_accounting/ui/list_memory.dart';

const _sizes = [Size(1440, 900), Size(390, 844)];

Future<void> _pump(WidgetTester tester, Size size, Widget child) async {
  tester.view.physicalSize = size;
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

(LedgerApi, SalesApi) _apis(MockClient client) {
  final ledger = LedgerApi(
    client: client,
    baseUri: Uri.parse('http://127.0.0.1:8080'),
  );
  return (ledger, SalesApi(client: client, baseUri: ledger.baseUri));
}

Map<String, dynamic> _receivables({String? bucket}) => {
  'as_of': '2026-03-31',
  'rows': [
    {
      'kind': 'sales_invoice',
      'id': 'inv-1',
      'document_number': 'INV-0001',
      'organization_id': 'org-1',
      'customer': 'Gulf Events',
      'document_date': '2026-01-10',
      'due_date': '2026-02-09',
      'total': '110.000',
      'paid': '10.000',
      'outstanding': '100.000',
      'payment_status': 'partly_paid',
      'due_status': 'overdue',
      'days_overdue': 50,
      'bucket': 'days_31_60',
      'reference': '',
      'responsible': null,
      'job_code': 'EVT-001',
    },
    if (bucket == null)
      {
        'kind': 'sales_invoice',
        'id': 'inv-2',
        'document_number': 'INV-0002',
        'organization_id': 'org-2',
        'customer': 'Pearl Trading',
        'document_date': '2026-03-20',
        'due_date': null,
        'total': '25.000',
        'paid': '0.000',
        'outstanding': '25.000',
        'payment_status': 'not_paid',
        'due_status': 'no_due_date',
        'days_overdue': 0,
        'bucket': 'no_due_date',
        'reference': '',
        'responsible': null,
        'job_code': null,
      },
  ],
  'offset': 0,
  'total_rows': bucket == null ? 2 : 1,
  'totals': {
    'count': bucket == null ? 2 : 1,
    'total': bucket == null ? '135.000' : '110.000',
    'paid': '10.000',
    'outstanding': bucket == null ? '125.000' : '100.000',
    'overdue': '100.000',
    'overdue_count': 1,
    'not_due': '0.000',
    'no_due_date': bucket == null ? '25.000' : '0.000',
    'no_due_date_count': bucket == null ? 1 : 0,
    'buckets': {
      'current': '0.000',
      'days_1_30': '0.000',
      'days_31_60': '100.000',
      'days_61_90': '0.000',
      'days_over_90': '0.000',
      'no_due_date': bucket == null ? '25.000' : '0.000',
    },
  },
  'reconciliation': null,
  'scope': '',
  'note': 'Additional charges have no due date and are shown under No due date, not as overdue.',
};

void main() {
  testWidgets('jobs hide costs and profit from a role without them', (
    tester,
  ) async {
    final requests = <String>[];
    final job = {
      'id': 'job-1',
      'code': 'MIT-001',
      'name': 'MIT Event',
      'stage': 'in_progress',
      'vertical_id': null,
      'vertical_code': null,
      'organization_id': null,
      'customer_name': 'MIT',
      'responsible_user_id': null,
      'responsible': null,
      'start_date': null,
      'end_date': null,
      'budget_revenue': null,
      'budget_cost': null,
      'notes': '',
      'version': 1,
    };
    final client = MockClient((request) async {
      final path = request.url.path;
      requests.add(path);
      if (path.endsWith('/companies/company-a/jobs')) {
        return http.Response(
          jsonEncode({
            'jobs': [
              {...job, 'revenue': null, 'cost': null, 'margin': null},
            ],
            'total': 1,
            'totals': null,
            'unallocated': null,
            'costs_visible': false,
            'basis': '',
          }),
          200,
        );
      }
      if (path.endsWith('/jobs/job-1')) {
        return http.Response(
          jsonEncode({
            'job': job,
            'costs_visible': false,
            'profit': null,
            'cash': null,
          }),
          200,
        );
      }
      if (path.endsWith('/jobs/job-1/suggestions')) {
        return http.Response(jsonEncode({'suggestions': []}), 200);
      }
      if (path.contains('/records/job/job-1/')) {
        return http.Response(
          jsonEncode({'notes': [], 'activities': [], 'events': []}),
          200,
        );
      }
      return http.Response('{}', 404);
    });
    final (ledger, sales) = _apis(client);
    await _pump(
      tester,
      _sizes.first,
      JobsScreen(
        sales: sales,
        ledger: ledger,
        token: 'token',
        companyId: 'company-a',
        role: 'viewer',
      ),
    );

    expect(find.byKey(const Key('jobs-costs-hidden')), findsOneWidget);
    expect(find.textContaining('BHD'), findsNothing);
    await tester.tap(find.byKey(const Key('view-kanban')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('job-card-job-1')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('job-card-job-1')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('job-workspace')), findsOneWidget);
    expect(find.byKey(const Key('job-costs-hidden')), findsOneWidget);
    expect(find.byKey(const Key('tab-Cash and outstanding')), findsNothing);
    expect(requests.where((path) => path.endsWith('/lines')), isEmpty);
    expect(requests.where((path) => path.endsWith('/documents')), isEmpty);
  });

  for (final size in _sizes) {
    testWidgets(
      'receivables use server totals and filter by age at ${size.width}',
      (tester) async {
        final requests = <Uri>[];
        final client = MockClient((request) async {
          requests.add(request.url);
          if (request.url.path.endsWith('/receivables/register')) {
            return http.Response(
              jsonEncode(
                _receivables(bucket: request.url.queryParameters['bucket']),
              ),
              200,
            );
          }
          return http.Response('{}', 404);
        });
        final (_, sales) = _apis(client);
        await _pump(
          tester,
          size,
          ReceivablesScreen(
            sales: sales,
            token: 'token',
            companyId: 'company-a',
            companyName: 'Test Company',
            role: 'accountant',
          ),
        );

        expect(requests.last.queryParameters['status'], 'open');
        expect(requests.last.queryParameters['as_of'], isNotEmpty);
        expect(find.text('BHD 125.000'), findsWidgets);
        expect(find.text('1 without a due date'), findsOneWidget);
        expect(find.byKey(const Key('receivables-note')), findsOneWidget);
        await tester.tap(find.byKey(const Key('control-actions')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('receivables-export')), findsOneWidget);
        await tester.tapAt(Offset.zero);
        await tester.pumpAndSettle();
        if (size.width > 1000) {
          expect(find.byKey(const Key('list-totals')), findsOneWidget);
          expect(find.text('Overdue'), findsWidgets);
        }

        await tester.ensureVisible(find.byKey(const Key('bucket-days_31_60')));
        await tester.tap(find.byKey(const Key('bucket-days_31_60')));
        await tester.pumpAndSettle();
        expect(requests.last.queryParameters['bucket'], 'days_31_60');
        expect(requests.last.queryParameters['offset'], '0');
        expect(find.text('BHD 100.000'), findsWidgets);
      },
    );

    testWidgets(
      'jobs show server totals, the board, and the job workspace at ${size.width}',
      (tester) async {
        final queries = <String, Map<String, String>>{};
        final client = MockClient((request) async {
          final path = request.url.path;
          queries[path] = request.url.queryParameters;
          final job = {
            'id': 'job-1',
            'code': 'EVT-001',
            'name': 'Gala dinner',
            'stage': 'in_progress',
            'vertical_id': null,
            'vertical_code': null,
            'organization_id': null,
            'customer_name': 'Gulf Events',
            'responsible_user_id': null,
            'responsible': null,
            'start_date': null,
            'end_date': null,
            'budget_revenue': null,
            'budget_cost': null,
            'notes': '',
            'version': 1,
          };
          if (path.endsWith('/companies/company-a/jobs')) {
            return http.Response(
              jsonEncode({
                'jobs': [
                  {
                    ...job,
                    'revenue': '91.000',
                    'cost': '40.000',
                    'margin': '51.000',
                  },
                ],
                'total': 1,
                'totals': {
                  'revenue': '91.000',
                  'cost': '40.000',
                  'margin': '51.000',
                },
                'unallocated': {'revenue': '25.000', 'cost': '0.000'},
                'basis': 'Revenue and cost by journal accounting date, ex VAT.',
              }),
              200,
            );
          }
          if (path.endsWith('/jobs/job-1')) {
            return http.Response(
              jsonEncode({
                'job': job,
                'profit': {
                  'from': null,
                  'to': null,
                  'revenue': '91.000',
                  'cost': '40.000',
                  'margin': '51.000',
                  'margin_percent': '56.04',
                  'documents': 2,
                },
                'cash': {
                  'as_of': '2026-03-31',
                  'basis': 'Attributed (proportional)',
                  'sales': {
                    'total': '100.000',
                    'settled': '70.000',
                    'open': '30.000',
                  },
                  'purchases': {
                    'total': '44.000',
                    'settled': '44.000',
                    'open': '0.000',
                  },
                },
              }),
              200,
            );
          }
          if (path.endsWith('/jobs/job-1/lines')) {
            return http.Response(jsonEncode({'lines': []}), 200);
          }
          if (path.endsWith('/jobs/job-1/documents')) {
            return http.Response(
              jsonEncode({
                'documents': [
                  for (final (id, state) in [
                    ('bill-1', 'posted'),
                    ('bill-2', 'reversed'),
                    ('bill-3', 'draft'),
                  ])
                    {
                      'document_kind': 'supplier_bill',
                      'document_id': id,
                      'document_number': id.toUpperCase(),
                      'document_date': '2026-02-01',
                      'state': state,
                      'party': 'Lens Studio',
                      'via': 'header',
                      'total': '10.000',
                    },
                ],
              }),
              200,
            );
          }
          if (path.endsWith('/jobs/job-1/suggestions')) {
            return http.Response(
              jsonEncode({
                'suggestions': [
                  {
                    'document_kind': 'sales_invoice',
                    'document_id': 'inv-9',
                    'document_number': 'INV-0009',
                    'document_date': '2026-02-01',
                    'state': 'issued',
                    'total': '55.000',
                    'operation_reference': 'EVT-001',
                    'party': 'Gulf Events',
                    'reason': 'operation_reference',
                  },
                ],
                'note': 'Nothing counts toward the job until you confirm it.',
              }),
              200,
            );
          }
          if (path.contains('/records/job/job-1/')) {
            return http.Response(
              jsonEncode({'notes': [], 'activities': [], 'events': []}),
              200,
            );
          }
          return http.Response('{}', 404);
        });
        final (ledger, sales) = _apis(client);
        await _pump(
          tester,
          size,
          JobsScreen(
            sales: sales,
            ledger: ledger,
            token: 'token',
            companyId: 'company-a',
            role: 'accountant',
          ),
        );

        expect(find.byKey(const Key('jobs-coverage')), findsOneWidget);
        expect(find.byKey(const Key('jobs-new')), findsOneWidget);
        if (size.width > 1000) {
          expect(find.byKey(const Key('list-totals')), findsOneWidget);
          expect(find.text('51.000'), findsWidgets);
        }

        await tester.tap(find.byKey(const Key('view-kanban')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('jobs-board')), findsOneWidget);
        expect(find.text('In progress (1)'), findsOneWidget);

        await tester.ensureVisible(find.byKey(const Key('job-card-job-1')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('job-card-job-1')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('job-workspace')), findsOneWidget);
        expect(find.text('Profit'), findsWidgets);
        expect(find.text('BHD 51.000'), findsWidgets);
        expect(find.byKey(const Key('job-margin-percent')), findsOneWidget);
        expect(find.text('56.04%'), findsOneWidget);
        expect(
          find.text(
            '1 linked document is not posted yet, so it does not count toward job profit.',
          ),
          findsOneWidget,
        );
        expect(find.byKey(const Key('job-suggestions-banner')), findsOneWidget);
        expect(
          find.byKey(const Key('suggestion-confirm-inv-9')),
          findsOneWidget,
        );

        await tester.ensureVisible(
          find.byKey(const Key('tab-Cash and outstanding')),
        );
        await tester.tap(find.byKey(const Key('tab-Cash and outstanding')));
        await tester.pumpAndSettle();
        expect(
          find.text('Attributed (proportional), as of 2026-03-31'),
          findsOneWidget,
        );
        expect(find.text('BHD 30.000'), findsOneWidget);

        const detail = '/companies/company-a/jobs/job-1';
        for (final path in [detail, '$detail/lines', '$detail/documents']) {
          expect(queries[path], {'basis': 'lifetime'}, reason: path);
        }
        final period = find.descendant(
          of: find.byKey(const Key('job-window-basis')),
          matching: find.text('Period'),
        );
        await tester.ensureVisible(period);
        await tester.tap(period);
        await tester.pumpAndSettle();
        await tester.enterText(
          find.widgetWithText(TextField, 'From'),
          '01/02/2026',
        );
        await tester.enterText(
          find.widgetWithText(TextField, 'To'),
          '28/02/2026',
        );
        await tester.tap(find.byKey(const Key('job-window-apply')));
        await tester.pumpAndSettle();
        for (final path in [detail, '$detail/lines', '$detail/documents']) {
          expect(queries[path], {
            'basis': 'period',
            'from': '2026-02-01',
            'to': '2026-02-28',
          }, reason: path);
        }
      },
    );

    testWidgets(
      'the transaction register shows server totals and transfers apart at ${size.width}',
      (tester) async {
        final requests = <Uri>[];
        final client = MockClient((request) async {
          requests.add(request.url);
          final path = request.url.path;
          if (path.endsWith('/reports/transactions')) {
            return http.Response(
              jsonEncode({
                'from': '2026-03-01',
                'to': '2026-03-31',
                'rows': [
                  {
                    'kind': 'customer_receipt',
                    'status': 'posted',
                    'journal_id': 'j-1',
                    'document_id': 'r-1',
                    'date': '2026-03-02',
                    'number': 'RCT-0001',
                    'journal_number': 'J-1',
                    'organization_id': 'org-1',
                    'party': 'Gulf Events',
                    'description': 'Receipt',
                    'reference': null,
                    'amount': '70.000',
                    'money_in': '70.000',
                    'money_out': '0.000',
                    'transfer_in': '0.000',
                    'transfer_out': '0.000',
                    'accounts': '1010 Bank',
                    'jobs': null,
                  },
                  {
                    'kind': 'bank_transfer',
                    'status': 'posted',
                    'journal_id': 'j-2',
                    'document_id': 't-1',
                    'date': '2026-03-03',
                    'number': 'TRF-0001',
                    'journal_number': 'J-2',
                    'organization_id': null,
                    'party': null,
                    'description': 'Bank to cash',
                    'reference': null,
                    'amount': '20.000',
                    'money_in': '0.000',
                    'money_out': '0.000',
                    'transfer_in': '20.000',
                    'transfer_out': '20.000',
                    'accounts': '1010 Bank, 1000 Cash',
                    'jobs': null,
                  },
                ],
                'offset': 0,
                'total_rows': 2,
                'truncated': false,
                'totals': {
                  'count': 2,
                  'money_in': '70.000',
                  'money_out': '0.000',
                  'net_money': '70.000',
                  'transfers_in': '20.000',
                  'transfers_out': '20.000',
                  'by_type': [
                    {
                      'kind': 'customer_receipt',
                      'count': 1,
                      'amount': '70.000',
                      'money_in': '70.000',
                      'money_out': '0.000',
                    },
                    {
                      'kind': 'bank_transfer',
                      'count': 1,
                      'amount': '20.000',
                      'money_in': '0.000',
                      'money_out': '0.000',
                    },
                  ],
                },
                'scope': '',
                'note': '',
              }),
              200,
            );
          }
          if (path.endsWith('/accounts')) {
            return http.Response(jsonEncode({'accounts': []}), 200);
          }
          if (path.endsWith('/jobs')) {
            return http.Response(jsonEncode({'jobs': []}), 200);
          }
          if (path.endsWith('/organizations')) {
            return http.Response(jsonEncode({'organizations': []}), 200);
          }
          return http.Response('{}', 404);
        });
        final (ledger, sales) = _apis(client);
        await _pump(
          tester,
          size,
          TransactionsReportScreen(
            sales: sales,
            ledger: ledger,
            token: 'token',
            companyId: 'company-a',
            companyName: 'Test Company',
          ),
        );

        final report = requests.lastWhere(
          (url) => url.path.endsWith('/reports/transactions'),
        );
        expect(report.queryParameters.containsKey('warehouse'), isFalse);
        expect(find.text('BHD 70.000'), findsAtLeastNWidgets(2));
        expect(find.text('BHD 20.000'), findsAtLeastNWidgets(1));
        expect(find.byKey(const Key('report-chart')), findsOneWidget);
        await tester.tap(find.byKey(const Key('control-actions')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('transactions-print')), findsOneWidget);
        expect(find.byKey(const Key('transactions-export')), findsOneWidget);
        await tester.tapAt(Offset.zero);
        await tester.pumpAndSettle();

        await tester.ensureVisible(
          find.byKey(const Key('transactions-type-bank_transfer')),
        );
        await tester.tap(
          find.byKey(const Key('transactions-type-bank_transfer')),
        );
        await tester.pumpAndSettle();
        final filtered = requests.lastWhere(
          (url) => url.path.endsWith('/reports/transactions'),
        );
        expect(filtered.queryParameters['types'], 'bank_transfer');
      },
    );
  }
}
