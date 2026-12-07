import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zoom_accounting/date_fields.dart';
import 'package:zoom_accounting/ledger_api.dart';
import 'package:zoom_accounting/sales_api.dart';
import 'package:zoom_accounting/sales_screen.dart';

void main() {
  testWidgets('a failed sales list is separate from an empty list', (
    tester,
  ) async {
    var invoiceCalls = 0;
    final client = MockClient((request) async {
      if (request.url.path.endsWith('/invoices')) {
        invoiceCalls += 1;
        if (invoiceCalls == 1) {
          return http.Response(
            jsonEncode({'error': 'database_unavailable'}),
            503,
          );
        }
        return http.Response(
          jsonEncode({
            'invoices': [],
            'total_count': 0,
            'total_amount': '0.000',
            'total_outstanding': '0.000',
          }),
          200,
        );
      }
      if (request.url.path.endsWith('/organizations')) {
        return http.Response(jsonEncode({'organizations': []}), 200);
      }
      if (request.url.path.endsWith('/accounts')) {
        return http.Response(jsonEncode({'accounts': []}), 200);
      }
      if (request.url.path.endsWith('/tax-codes')) {
        return http.Response(jsonEncode({'tax_codes': []}), 200);
      }
      if (request.url.path.endsWith('/quotations')) {
        return http.Response(
          jsonEncode({
            'quotations': [],
            'total_count': 0,
            'total_amount': '0.000',
          }),
          200,
        );
      }
      if (request.url.path.endsWith('/receipts')) {
        return http.Response(
          jsonEncode({
            'receipts': [],
            'total_count': 0,
            'total_amount': '0.000',
            'total_unallocated': '0.000',
          }),
          200,
        );
      }
      return http.Response('{}', 404);
    });
    final api = LedgerApi(
      client: client,
      baseUri: Uri.parse('http://127.0.0.1:8080'),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: SalesScreen(
              ledger: api,
              sales: SalesApi(client: client, baseUri: api.baseUri),
              token: 'memory-token',
              companyId: 'company-a',
              companyName: 'Test Company A',
              role: 'accountant',
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('The information could not be loaded.'), findsOneWidget);
    expect(find.byKey(const Key('sales-empty')), findsNothing);

    await tester.tap(find.byKey(const Key('sales-retry')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('sales-empty')), findsOneWidget);
    expect(find.text('The information could not be loaded.'), findsNothing);
  });

  testWidgets('an invoice line can choose VAT', (tester) async {
    var taxReads = 0;
    final client = MockClient((request) async {
      final path = request.url.path;
      if (path.endsWith('/tax-codes') && request.method == 'GET') {
        taxReads += 1;
        if (taxReads == 1) {
          return http.Response(jsonEncode({'tax_codes': []}), 200);
        }
        return http.Response(
          jsonEncode({
            'tax_codes': [
              _tax('notax', 'NOTAX', 'No VAT', 'out_of_scope', '0.000'),
              _tax('vat10', 'VAT10', 'VAT 10%', 'standard', '10.000'),
              _tax('zero', 'ZERO', 'Zero-rated', 'zero_rated', '0.000'),
              _tax('exempt', 'EXEMPT', 'Exempt', 'exempt', '0.000'),
            ],
          }),
          200,
        );
      }
      if (path.endsWith('/tax-codes') && request.method == 'POST') {
        return http.Response(jsonEncode({'id': 'created'}), 200);
      }
      if (path.endsWith('/accounts') && request.method == 'POST') {
        return http.Response(jsonEncode({'id': 'vat-account'}), 200);
      }
      if (path.endsWith('/accounts')) {
        return http.Response(
          jsonEncode({
            'accounts': [
              {
                'id': 'vat-account',
                'code': '2100',
                'name': 'Output VAT',
                'account_type': 'liability',
                'reporting_category': 'liability',
                'active': true,
              },
              {
                'id': 'sales',
                'code': '4000',
                'name': 'Sales Revenue',
                'account_type': 'income',
                'reporting_category': 'revenue',
                'active': true,
              },
            ],
          }),
          200,
        );
      }
      if (path.endsWith('/organizations')) {
        return http.Response(
          jsonEncode({
            'organizations': [
              {'id': 'customer-1', 'name': 'srk', 'is_customer': true},
            ],
          }),
          200,
        );
      }
      if (path.endsWith('/invoices')) {
        return http.Response(
          jsonEncode({
            'invoices': [],
            'total_count': 0,
            'total_amount': '0.000',
            'total_outstanding': '0.000',
          }),
          200,
        );
      }
      if (path.endsWith('/quotations')) {
        return http.Response(
          jsonEncode({
            'quotations': [],
            'total_count': 0,
            'total_amount': '0.000',
          }),
          200,
        );
      }
      if (path.endsWith('/receipts')) {
        return http.Response(
          jsonEncode({
            'receipts': [],
            'total_count': 0,
            'total_amount': '0.000',
            'total_unallocated': '0.000',
          }),
          200,
        );
      }
      return http.Response('{}', 404);
    });
    final api = LedgerApi(
      client: client,
      baseUri: Uri.parse('http://127.0.0.1:8080'),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: SalesScreen(
              ledger: api,
              sales: SalesApi(client: client, baseUri: api.baseUri),
              token: 'memory-token',
              companyId: 'company-a',
              companyName: 'Test Company A',
              role: 'company_administrator',
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('New invoice'));
    await tester.pumpAndSettle();

    final vat = find.text('No VAT');
    await tester.ensureVisible(vat);
    await tester.pumpAndSettle();
    expect(vat, findsOneWidget);
    await tester.tap(vat);
    await tester.pumpAndSettle();
    expect(find.text('VAT 5%'), findsNothing);
    expect(find.text('VAT 10%'), findsOneWidget);
    expect(find.text('Unit'), findsWidgets);
    expect(find.text('Zero-rated'), findsOneWidget);
    expect(find.text('Exempt'), findsOneWidget);
  });

  testWidgets('a new quotation uses the invoice line layout', (tester) async {
    final client = MockClient((request) async {
      final path = request.url.path;
      if (path.endsWith('/organizations')) {
        return http.Response(
          jsonEncode({
            'organizations': [
              {'id': 'customer-1', 'name': 'srk', 'is_customer': true},
            ],
          }),
          200,
        );
      }
      if (path.endsWith('/accounts')) {
        return http.Response(jsonEncode({'accounts': []}), 200);
      }
      if (path.endsWith('/tax-codes')) {
        return http.Response(jsonEncode({'tax_codes': []}), 200);
      }
      if (path.endsWith('/invoices')) {
        return http.Response(
          jsonEncode({
            'invoices': [],
            'total_count': 0,
            'total_amount': '0.000',
            'total_outstanding': '0.000',
          }),
          200,
        );
      }
      if (path.endsWith('/quotations')) {
        return http.Response(
          jsonEncode({
            'quotations': [],
            'total_count': 0,
            'total_amount': '0.000',
          }),
          200,
        );
      }
      if (path.endsWith('/receipts')) {
        return http.Response(
          jsonEncode({
            'receipts': [],
            'total_count': 0,
            'total_amount': '0.000',
            'total_unallocated': '0.000',
          }),
          200,
        );
      }
      if (path.endsWith('/contacts')) {
        return http.Response(jsonEncode({'contacts': []}), 200);
      }
      return http.Response('{}', 404);
    });
    final api = LedgerApi(
      client: client,
      baseUri: Uri.parse('http://127.0.0.1:8080'),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: SalesScreen(
              ledger: api,
              sales: SalesApi(client: client, baseUri: api.baseUri),
              token: 'memory-token',
              companyId: 'company-a',
              companyName: 'Test Company A',
              role: 'accountant',
              initialArea: 'quotations',
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('New quotation'));
    await tester.pumpAndSettle();

    expect(find.text('Quotation'), findsOneWidget);
    expect(find.text('Company'), findsOneWidget);
    expect(find.text('Quotation scope'), findsOneWidget);
    expect(find.text('Valid until'), findsOneWidget);
    expect(find.byTooltip('Add line'), findsOneWidget);
    expect(find.text('Issue quotation'), findsOneWidget);
    expect(find.text('Download PDF'), findsOneWidget);
    expect(find.text('Line description'), findsNothing);
  });

  testWidgets(
    'a phone window keeps invoice fields and payment allocation reachable',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final client = MockClient((request) async {
        final path = request.url.path;
        if (path.endsWith('/organizations')) {
          return http.Response(
            jsonEncode({
              'organizations': [
                {'id': 'customer-1', 'name': 'srk', 'is_customer': true},
              ],
            }),
            200,
          );
        }
        if (path.endsWith('/accounts')) {
          return http.Response(
            jsonEncode({
              'accounts': [
                {
                  'id': 'sales',
                  'code': '4000',
                  'name': 'Sales Revenue',
                  'account_type': 'income',
                  'reporting_category': 'revenue',
                  'active': true,
                },
              ],
            }),
            200,
          );
        }
        if (path.endsWith('/tax-codes')) {
          return http.Response(jsonEncode({'tax_codes': []}), 200);
        }
        if (path.endsWith('/invoices')) {
          return http.Response(
            jsonEncode({
              'invoices': [],
              'total_count': 0,
              'total_amount': '0.000',
              'total_outstanding': '0.000',
            }),
            200,
          );
        }
        if (path.endsWith('/quotations')) {
          return http.Response(
            jsonEncode({
              'quotations': [],
              'total_count': 0,
              'total_amount': '0.000',
            }),
            200,
          );
        }
        if (path.endsWith('/receipts')) {
          return http.Response(
            jsonEncode({
              'receipts': [],
              'total_count': 0,
              'total_amount': '0.000',
              'total_unallocated': '0.000',
            }),
            200,
          );
        }
        return http.Response('{}', 404);
      });
      final api = LedgerApi(
        client: client,
        baseUri: Uri.parse('http://127.0.0.1:8080'),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: SalesScreen(
                ledger: api,
                sales: SalesApi(client: client, baseUri: api.baseUri),
                token: 'memory-token',
                companyId: 'company-a',
                companyName: 'Test Company A',
                role: 'accountant',
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('New invoice'));
      await tester.pumpAndSettle();

      expect(find.text('Issue date'), findsOneWidget);
      expect(find.text('Project'), findsOneWidget);
      expect(find.text('Add new project'), findsOneWidget);
      final issued = DateTime.now();
      expect(
        find.text(
          dateToDisplay(DateTime(issued.year, issued.month, issued.day + 30)),
        ),
        findsOneWidget,
      );
      await tester.enterText(
        find.widgetWithText(TextField, 'Issue date'),
        '01/01/2026',
      );
      await tester.pump();
      expect(find.text('31/01/2026'), findsOneWidget);
      await tester.enterText(
        find.widgetWithText(TextField, 'Due date'),
        '15/02/2026',
      );
      await tester.pump();
      await tester.enterText(
        find.widgetWithText(TextField, 'Issue date'),
        '01/02/2026',
      );
      await tester.pump();
      expect(find.text('15/02/2026'), findsOneWidget);
      expect(find.text('Invoice description'), findsOneWidget);
      expect(find.byTooltip('Add line'), findsOneWidget);
      expect(tester.takeException(), isNull);

      tester.view.viewInsets = const FakeViewPadding(bottom: 320);
      await tester.pump();
      expect(find.text('Invoice description'), findsOneWidget);
      expect(tester.takeException(), isNull);
      tester.view.viewInsets = FakeViewPadding.zero;
      await tester.pump();

      await tester.ensureVisible(find.text('Back to invoices'));
      await tester.tap(find.text('Back to invoices'));
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: SalesScreen(
                ledger: api,
                sales: SalesApi(client: client, baseUri: api.baseUri),
                token: 'memory-token',
                companyId: 'company-a',
                companyName: 'Test Company A',
                role: 'accountant',
                initialArea: 'receipts',
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Add'), findsOneWidget);
      expect(find.text('No payments yet.'), findsOneWidget);
    },
  );

  testWidgets(
    'the invoice list searches on the server and opens a record form',
    (tester) async {
      final searches = <String?>[];
      final invoice = {
        'id': 'inv-1',
        'invoice_date': '2026-03-01',
        'due_date': '2026-03-31',
        'document_number': 'INV-1001',
        'state': 'issued',
        'settlement': 'unpaid',
        'overdue': false,
        'customer_name': 'Harbour Events',
        'organization_id': 'org-1',
        'total': '110.000',
        'outstanding': '110.000',
        'allocated_receipts': '0.000',
        'applied_credits': '0.000',
        'operation_reference': '',
      };
      final client = MockClient((request) async {
        final path = request.url.path;
        if (path.endsWith('/invoices')) {
          searches.add(request.url.queryParameters['search']);
          final search = request.url.queryParameters['search'];
          final rows =
              search == null ||
                  'INV-1001 Harbour Events'.toLowerCase().contains(
                    search.toLowerCase(),
                  )
              ? [invoice]
              : <Object>[];
          return http.Response(
            jsonEncode({
              'invoices': rows,
              'total_count': rows.length,
              'total_amount': rows.isEmpty ? '0.000' : '110.000',
              'total_outstanding': rows.isEmpty ? '0.000' : '110.000',
            }),
            200,
          );
        }
        if (path.endsWith('/invoices/inv-1')) {
          return http.Response(
            jsonEncode({
              ...invoice,
              'version': 2,
              'reference': 'PO-77',
              'description': 'Stage hire',
              'subtotal': '100.000',
              'discount_total': '0.000',
              'tax_total': '10.000',
              'company_legal_name': 'Test Company A',
              'lines': [
                {
                  'line_number': 1,
                  'description': 'Stage hire',
                  'quantity': '1',
                  'unit': '',
                  'unit_price': '100.000',
                  'tax_name': 'VAT 10%',
                  'tax_treatment': 'standard',
                  'tax_rate': '10',
                  'discount_amount': '0.000',
                  'net_amount': '100.000',
                  'tax_amount': '10.000',
                  'line_total': '110.000',
                },
              ],
              'linked_receipts': [],
              'linked_corrections': [],
            }),
            200,
          );
        }
        if (path.endsWith('/organizations')) {
          return http.Response(jsonEncode({'organizations': []}), 200);
        }
        if (path.endsWith('/accounts')) {
          return http.Response(jsonEncode({'accounts': []}), 200);
        }
        if (path.endsWith('/tax-codes')) {
          return http.Response(jsonEncode({'tax_codes': []}), 200);
        }
        if (path.endsWith('/receipts')) {
          return http.Response(
            jsonEncode({
              'receipts': [],
              'total_count': 0,
              'total_amount': '0.000',
            }),
            200,
          );
        }
        return http.Response('{}', 404);
      });
      final api = LedgerApi(
        client: client,
        baseUri: Uri.parse('http://127.0.0.1:8080'),
      );
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: SalesScreen(
                ledger: api,
                sales: SalesApi(client: client, baseUri: api.baseUri),
                token: 'memory-token',
                companyId: 'company-a',
                companyName: 'Test Company A',
                role: 'accountant',
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('sales-list-invoices')), findsOneWidget);
      expect(find.text('INV-1001'), findsOneWidget);
      expect(find.byKey(const Key('list-totals')), findsOneWidget);

      await tester.enterText(find.byKey(const Key('search-input')), 'nothing');
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      expect(searches.last, 'nothing');
      expect(find.text('INV-1001'), findsNothing);
      expect(find.text('Nothing matches.'), findsOneWidget);

      await tester.enterText(find.byKey(const Key('search-input')), 'harbour');
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      expect(searches.last, 'harbour');

      await tester.tap(find.text('INV-1001'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('record-form')), findsOneWidget);
      expect(find.byKey(const Key('status-issued')), findsOneWidget);
      expect(find.text('Invoice lines (1)'), findsOneWidget);
      expect(find.byKey(const Key('tab-Journal items')), findsOneWidget);
      expect(find.byKey(const Key('tab-Other info')), findsOneWidget);
      expect(find.byKey(const Key('sales-register-payment')), findsOneWidget);
      expect(find.byKey(const Key('sales-receipt-download')), findsNothing);
      expect(find.byKey(const Key('sales-receipt-share')), findsNothing);
      expect(find.text('Reset to draft'), findsNothing);

      await tester.tap(find.byKey(const Key('tab-Other info')));
      await tester.pumpAndSettle();
      expect(find.text('PO-77'), findsOneWidget);
      expect(find.text('Payment reference'), findsOneWidget);
    },
  );

  testWidgets('a paid invoice offers its payment receipt', (tester) async {
    Future<void> open(List<Map<String, Object?>> receipts) async {
      final invoice = {
        'id': 'inv-9',
        'invoice_date': '2025-12-01',
        'due_date': '2025-12-01',
        'document_number': 'INV-9',
        'state': 'issued',
        'settlement': 'paid',
        'overdue': false,
        'customer_name': 'Random Solutions WLL',
        'organization_id': 'org-1',
        'total': '300.000',
        'outstanding': '0.000',
        'allocated_receipts': '300.000',
        'applied_credits': '0.000',
        'operation_reference': '',
      };
      final client = MockClient((request) async {
        final path = request.url.path;
        if (path.endsWith('/invoices')) {
          return http.Response(
            jsonEncode({
              'invoices': [invoice],
              'total_count': 1,
              'total_amount': '300.000',
              'total_outstanding': '0.000',
            }),
            200,
          );
        }
        if (path.endsWith('/invoices/inv-9')) {
          return http.Response(
            jsonEncode({
              ...invoice,
              'version': 2,
              'reference': '',
              'description': 'Rent',
              'subtotal': '300.000',
              'discount_total': '0.000',
              'tax_total': '0.000',
              'company_legal_name': 'Test Company A',
              'lines': const [],
              'linked_receipts': receipts,
              'linked_corrections': const [],
            }),
            200,
          );
        }
        if (path.endsWith('/receipts')) {
          return http.Response(
            jsonEncode({
              'receipts': [],
              'total_count': 0,
              'total_amount': '0.000',
            }),
            200,
          );
        }
        if (path.endsWith('/organizations')) {
          return http.Response(jsonEncode({'organizations': []}), 200);
        }
        if (path.endsWith('/accounts')) {
          return http.Response(jsonEncode({'accounts': []}), 200);
        }
        if (path.endsWith('/tax-codes')) {
          return http.Response(jsonEncode({'tax_codes': []}), 200);
        }
        return http.Response('{}', 404);
      });
      final api = LedgerApi(
        client: client,
        baseUri: Uri.parse('http://127.0.0.1:8080'),
      );
      await tester.pumpWidget(
        MaterialApp(
          key: UniqueKey(),
          home: Scaffold(
            body: SingleChildScrollView(
              child: SalesScreen(
                ledger: api,
                sales: SalesApi(client: client, baseUri: api.baseUri),
                token: 'memory-token',
                companyId: 'company-a',
                companyName: 'Test Company A',
                role: 'accountant',
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('INV-9'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('record-form')), findsOneWidget);
    }

    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await open([
      {
        'id': 'receipt-9',
        'document_type': 'receipt',
        'document_number': 'RCP-9',
        'document_date': '2026-12-07',
        'amount': '300.000',
        'state': 'posted',
      },
    ]);
    expect(find.byKey(const Key('sales-receipt-download')), findsOneWidget);
    expect(find.byKey(const Key('sales-receipt-share')), findsOneWidget);
    expect(find.text('WhatsApp / Share receipt'), findsOneWidget);

    // A reversed receipt no longer pays the invoice, so it is not offered.
    await open([
      {
        'id': 'receipt-8',
        'document_type': 'receipt',
        'document_number': 'RCP-8',
        'document_date': '2026-12-01',
        'amount': '300.000',
        'state': 'reversed',
      },
    ]);
    expect(find.byKey(const Key('sales-receipt-download')), findsNothing);
    expect(find.byKey(const Key('sales-receipt-share')), findsNothing);
  });

  testWidgets('invoice row menu follows the clicked invoice', (tester) async {
    final fetched = <String>[];
    final removals = <Map<String, dynamic>>[];
    Map<String, Object?> row(
      String id,
      String number,
      String state,
      String settlement,
      String outstanding,
    ) {
      return {
        'id': id,
        'invoice_date': '2026-04-01',
        'due_date': '2026-04-30',
        'document_number': number,
        'state': state,
        'settlement': settlement,
        'overdue': false,
        'customer_name': 'Harbour Events',
        'organization_id': 'org-1',
        'total': '110.000',
        'outstanding': outstanding,
        'allocated_receipts': settlement == 'paid' ? '110.000' : '0.000',
        'applied_credits': '0.000',
        'operation_reference': '',
      };
    }

    final rows = [
      row('draft-1', 'Draft', 'draft', 'draft', '0.000'),
      row('unpaid-1', 'INV-200', 'issued', 'unpaid', '110.000'),
      row('paid-1', 'INV-300', 'issued', 'paid', '0.000'),
    ];
    Map<String, Object?> detail(String id) {
      final source = rows.firstWhere((item) => item['id'] == id);
      return {
        ...source,
        'version': 1,
        'reference': '',
        'description': 'Stage hire',
        'subtotal': '100.000',
        'discount_total': '0.000',
        'tax_total': '10.000',
        'company_legal_name': 'Test Company A',
        'customer_address': '',
        'contact_name': '',
        'customer_tax_identifier': '',
        'lines': [
          {
            'line_number': 1,
            'description': id == 'draft-1' ? 'Draft line' : 'Stage hire',
            'quantity': '4',
            'unit': '',
            'unit_price': '25.000',
            'tax_name': 'VAT 10%',
            'tax_treatment': 'standard',
            'tax_rate': '10',
            'discount_amount': '0.000',
            'net_amount': '100.000',
            'tax_amount': '10.000',
            'line_total': '110.000',
          },
        ],
        'linked_receipts': const [],
        'linked_corrections': const [],
        'payment_history': id == 'paid-1'
            ? [
                {
                  'kind': 'receipt',
                  'id': 'receipt-9',
                  'document_number': 'RCP-9',
                  'document_date': '2026-04-02',
                  'amount': '110.000',
                  'state': 'posted',
                  'note': 'Allocated to this invoice',
                },
              ]
            : const <Object>[],
      };
    }

    final client = MockClient((request) async {
      final path = request.url.path;
      if (path.contains('/record-actions')) {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        removals.add(body);
        final id = (body['ids'] as List).first;
        if (path.endsWith('/preview')) {
          final draft = id == 'draft-1';
          return http.Response(
            jsonEncode({
              'eligible': 1,
              'blocked': 0,
              'items': [
                {
                  'id': id,
                  'reference': id,
                  'action': draft ? 'cancel' : 'credit',
                  'label': draft ? 'Delete draft' : 'Credit invoice',
                  'allowed': true,
                  'explanation': draft
                      ? 'Cancel draft draft-1. Lines are kept for the audit trail and the number is not reused.'
                      : 'Credit the full remaining amount of INV-200. The original invoice stays.',
                  'dependencies': '',
                  'requires_reason': !draft,
                  'requires_date': !draft,
                },
              ],
            }),
            200,
          );
        }
        return http.Response(
          jsonEncode({
            'results': [
              {
                'id': id,
                'status': 'done',
                'reference': id,
                'message':
                    'Draft invoice cancelled. Its number will not be reused.',
              },
            ],
          }),
          200,
        );
      }
      if (path.endsWith('/invoices/unpaid-1/project-summary')) {
        return http.Response(
          jsonEncode({
            'invoice': {
              'id': 'unpaid-1',
              'number': 'INV-200',
              'state': 'issued',
              'organization_id': 'org-1',
            },
            'as_of': '2026-04-30',
            'costs_visible': true,
            'can_write': true,
            'link_eligible': false,
            'projects': [
              {
                'job': {
                  'id': 'job-1',
                  'code': 'MIT-001',
                  'name': 'MIT Event',
                  'stage': 'in_progress',
                  'organization_id': 'org-1',
                  'customer_name': 'Harbour Events',
                },
                'link': 'allocated',
                'profit': {
                  'revenue': '3000.000',
                  'cost': '1000.000',
                  'margin': '2000.000',
                  'margin_percent': '66.67',
                },
                'cash': {
                  'sales': {
                    'total': '3000.000',
                    'settled': '1500.000',
                    'open': '1500.000',
                  },
                  'purchases': {
                    'total': '1000.000',
                    'settled': '500.000',
                    'open': '500.000',
                  },
                },
              },
            ],
          }),
          200,
        );
      }
      if (RegExp(r'/invoices/[^/]+$').hasMatch(path)) {
        final id = path.split('/').last;
        fetched.add(id);
        return http.Response(jsonEncode(detail(id)), 200);
      }
      if (path.endsWith('/invoices')) {
        return http.Response(
          jsonEncode({
            'invoices': rows,
            'total_count': rows.length,
            'total_amount': '220.000',
            'total_outstanding': '110.000',
          }),
          200,
        );
      }
      if (path.endsWith('/history')) {
        final id = path.split('/')[path.split('/').length - 2];
        fetched.add('history:$id');
        return http.Response(
          jsonEncode({
            'events': [
              {
                'id': 'event-1',
                'occurred_at': '2026-04-01T08:00:00Z',
                'event_type': 'sales_invoice_saved',
                'outcome': 'success',
                'actor': {'username': 'amina'},
                'detail': 'Draft saved for $id',
              },
            ],
          }),
          200,
        );
      }
      if (path.contains('/organizations')) {
        return http.Response(
          jsonEncode({'organizations': [], 'total_count': 0}),
          200,
        );
      }
      if (path.endsWith('/accounts')) {
        return http.Response(jsonEncode({'accounts': []}), 200);
      }
      if (path.endsWith('/tax-codes')) {
        return http.Response(jsonEncode({'tax_codes': []}), 200);
      }
      if (path.endsWith('/receipts')) {
        return http.Response(
          jsonEncode({
            'receipts': [],
            'total_count': 0,
            'total_amount': '0.000',
          }),
          200,
        );
      }
      if (path.contains('/contacts')) {
        return http.Response(jsonEncode({'contacts': []}), 200);
      }
      return http.Response('{}', 404);
    });
    final api = LedgerApi(
      client: client,
      baseUri: Uri.parse('http://127.0.0.1:8080'),
    );
    tester.view.physicalSize = const Size(1440, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: SalesScreen(
              ledger: api,
              sales: SalesApi(client: client, baseUri: api.baseUri),
              token: 'memory-token',
              companyId: 'company-a',
              companyName: 'Test Company A',
              role: 'accountant',
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('select-all')), findsNothing);

    Future<void> openMenu(String id) async {
      if (find.byType(PopupMenuItem<int>).evaluate().isNotEmpty) {
        await tester.tapAt(const Offset(8, 8));
        await tester.pumpAndSettle();
      }
      final button = find.byKey(Key('row-actions-$id'));
      await tester.ensureVisible(button);
      await tester.tap(button);
      await tester.pumpAndSettle();
    }

    List<String> labels() {
      return tester
          .widgetList<PopupMenuItem<int>>(find.byType(PopupMenuItem<int>))
          .map((item) {
            final column = item.child! as Column;
            return (column.children.first as Text).data!;
          })
          .toList();
    }

    await openMenu('draft-1');
    expect(labels(), [
      'Select',
      'View / Edit',
      'Convert to Return',
      'Create Delivery Note',
      'Payment History',
      'Delete Draft',
      'Duplicate',
      'Open PDF',
      'Preview',
      'Print',
      'View History',
    ]);
    expect(
      tester
          .widget<PopupMenuItem<int>>(
            find.byKey(const Key('invoice-return-draft-1')),
          )
          .enabled,
      isFalse,
    );
    expect(
      find.text('Issue the invoice before converting it to a return.'),
      findsOneWidget,
    );
    expect(
      tester
          .widget<PopupMenuItem<int>>(
            find.byKey(const Key('invoice-delivery-draft-1')),
          )
          .enabled,
      isTrue,
    );
    expect(
      tester
          .widget<PopupMenuItem<int>>(
            find.byKey(const Key('invoice-delete-draft-1')),
          )
          .enabled,
      isTrue,
    );
    await tester.tap(find.byKey(const Key('invoice-select-draft-1')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('select-all')), findsOneWidget);
    await openMenu('draft-1');
    expect(find.text('Deselect'), findsOneWidget);
    await tester.tap(find.byKey(const Key('invoice-select-draft-1')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('select-all')), findsNothing);

    await openMenu('unpaid-1');
    expect(find.byKey(const Key('invoice-delete-unpaid-1')), findsNothing);
    expect(
      tester
          .widget<PopupMenuItem<int>>(
            find.byKey(const Key('invoice-cancel-unpaid-1')),
          )
          .enabled,
      isTrue,
    );

    await openMenu('paid-1');
    expect(
      tester
          .widget<PopupMenuItem<int>>(
            find.byKey(const Key('invoice-cancel-paid-1')),
          )
          .enabled,
      isTrue,
    );
    expect(find.byKey(const Key('invoice-delete-paid-1')), findsNothing);
    await tester.tap(find.byKey(const Key('invoice-payments-paid-1')));
    await tester.pumpAndSettle();
    expect(find.text('No payments yet'), findsNothing);
    expect(find.textContaining('Receipt RCP-9'), findsOneWidget);
    expect(find.textContaining('Remaining balance BHD 0.000'), findsOneWidget);
    expect(fetched, contains('paid-1'));
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();

    await openMenu('draft-1');
    await tester.tap(find.byKey(const Key('invoice-payments-draft-1')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('invoice-payment-empty')), findsOneWidget);
    expect(find.textContaining('This draft is not issued'), findsOneWidget);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();

    await openMenu('draft-1');
    await tester.tap(find.byKey(const Key('invoice-view-draft-1')));
    await tester.pumpAndSettle();
    expect(find.text('Save draft'), findsOneWidget);
    expect(fetched, contains('draft-1'));
    await tester.tap(find.text('Back to invoices'));
    await tester.pumpAndSettle();

    await openMenu('unpaid-1');
    await tester.tap(find.byKey(const Key('invoice-view-unpaid-1')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('record-form')), findsOneWidget);
    expect(find.text('Save draft'), findsNothing);
    expect(find.byKey(const Key('project-summary')), findsNothing);
    await tester.ensureVisible(find.byKey(const Key('tab-Other info')));
    await tester.tap(find.byKey(const Key('tab-Other info')));
    await tester.pumpAndSettle();
    expect(find.text('Project and responsibility'), findsOneWidget);
    expect(find.text('Project Summary: MIT-001 · MIT Event'), findsOneWidget);
    expect(find.byKey(const Key('project-value-costs')), findsOneWidget);
    expect(find.text('BHD 1,000.000'), findsOneWidget);
    expect(find.textContaining('not printed on the invoice'), findsOneWidget);
    await tester.ensureVisible(find.text('Back to the list'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Back to the list'));
    await tester.pumpAndSettle();

    await openMenu('draft-1');
    await tester.tap(find.byKey(const Key('invoice-history-draft-1')));
    await tester.pumpAndSettle();
    expect(find.textContaining('Draft saved for draft-1'), findsOneWidget);
    expect(fetched, contains('history:draft-1'));
    await tester.tap(find.text('Back to the list'));
    await tester.pumpAndSettle();

    await openMenu('draft-1');
    await tester.tap(find.byKey(const Key('invoice-delete-draft-1')));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('Lines are kept for the audit trail'),
      findsOneWidget,
    );
    expect(removals.last['ids'], ['draft-1']);
    await tester.tap(find.byKey(const Key('record-removal-confirm')));
    await tester.pumpAndSettle();
    expect(find.textContaining('Draft invoice cancelled'), findsOneWidget);
    expect(removals.last['action'], 'cancel');
    expect(removals.last['ids'], ['draft-1']);
    await tester.tap(find.byKey(const Key('record-removal-cancel')));
    await tester.pumpAndSettle();

    await openMenu('unpaid-1');
    await tester.tap(find.byKey(const Key('invoice-duplicate-unpaid-1')));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('New draft copied from INV-200'),
      findsOneWidget,
    );
    expect(find.text('Save draft'), findsOneWidget);
    await tester.tap(find.text('Back to invoices'));
    await tester.pumpAndSettle();

    await openMenu('unpaid-1');
    await tester.tap(find.byKey(const Key('invoice-cancel-unpaid-1')));
    await tester.pumpAndSettle();
    expect(find.textContaining('Already credited: BHD 0.000'), findsOneWidget);
    expect(find.textContaining('Payment received: BHD 0.000'), findsOneWidget);
    expect(
      find.textContaining('A credit for the full invoice cancels it'),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const Key('corrections-back')));
    await tester.pumpAndSettle();

    await openMenu('paid-1');
    await tester.tap(find.byKey(const Key('invoice-cancel-paid-1')));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('Payment received: BHD 110.000'),
      findsOneWidget,
    );
    expect(
      find.textContaining(
        'Crediting only the outstanding balance does not cancel',
      ),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const Key('corrections-back')));
    await tester.pumpAndSettle();

    await openMenu('unpaid-1');
    await tester.tap(find.byKey(const Key('invoice-return-unpaid-1')));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('Review them and the amounts shown on each line'),
      findsOneWidget,
    );
    expect(
      tester
          .widgetList<TextField>(find.byType(TextField))
          .any((field) => field.controller?.text == '4'),
      isTrue,
    );
  });
}

Map<String, Object> _tax(
  String id,
  String code,
  String name,
  String treatment,
  String rate,
) {
  return {
    'id': id,
    'code': code,
    'name': name,
    'treatment': treatment,
    'rate': rate,
    'active': true,
  };
}
