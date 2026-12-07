import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zoom_accounting/import_api.dart';
import 'package:zoom_accounting/import_screen.dart';
import 'package:zoom_accounting/local_files.dart';

void main() {
  testWidgets('validation is a separate step from saving records', (
    tester,
  ) async {
    final calls = <String>[];
    final client = MockClient((request) async {
      calls.add('${request.method} ${request.url.path}');
      if (request.url.path.endsWith('/capabilities')) {
        return http.Response(
          jsonEncode({
            'types': [
              {
                'id': 'customers',
                'label': 'Customers',
                'note': 'Creates or updates a customer. No journal is posted.',
              },
            ],
            'capabilities': [
              {
                'id': 'csv',
                'label': 'CSV',
                'available': true,
                'detail': 'Local.',
              },
            ],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (request.method == 'POST' && request.url.path.endsWith('/imports')) {
        return http.Response(
          jsonEncode({
            'session': {
              'id': 'session-1',
              'label': 'Customers',
              'status': 'open',
              'note': 'No journal is posted.',
              'validated': false,
              'posts_immediately': false,
            },
            'sheets': [],
            'documents': [],
            'issues': [],
            'types': [
              {
                'id': 'customers',
                'label': 'Customers',
                'note': 'No journal is posted.',
              },
            ],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{"message":"not used"}', 404);
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ImportScreen(
              api: ImportApi(
                client: client,
                baseUri: Uri.parse('http://127.0.0.1:8080'),
              ),
              token: 'token',
              companyId: 'company-1',
              canWrite: true,
              initialType: 'customers',
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.textContaining(
        'Add customers from Excel or CSV. A row needs a name and a billing address.',
      ),
      findsOneWidget,
    );
    expect(find.text('Add customers'), findsWidgets);
    await tester.tap(find.byKey(const Key('import-start')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('import-upload')), findsOneWidget);
    expect(find.byKey(const Key('import-validate')), findsNothing);
    expect(
      calls.any(
        (call) => call.contains('/organizations') || call.contains('/invoices'),
      ),
      isFalse,
    );
  });

  testWidgets('pasted Google Sheet rows are imported as a csv file', (
    tester,
  ) async {
    String? uploaded;
    final client = MockClient((request) async {
      if (request.url.path.endsWith('/capabilities')) {
        return http.Response(
          jsonEncode({
            'types': [
              {
                'id': 'customers',
                'label': 'Customers',
                'note': 'No journal is posted.',
              },
            ],
            'google_sheets': {
              'available': false,
              'detail': 'Paste copied rows. Books are not uploaded to Google.',
            },
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (request.method == 'POST' && request.url.path.endsWith('/imports')) {
        return http.Response(
          jsonEncode({
            'session': {
              'id': 'session-1',
              'status': 'open',
              'import_type': 'customers',
            },
            'sheets': [],
            'documents': [],
            'issues': [],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (request.method == 'POST' && request.url.path.endsWith('/file')) {
        uploaded = request.body;
        return http.Response(
          jsonEncode({
            'session': {
              'id': 'session-1',
              'status': 'open',
              'import_type': 'customers',
            },
            'sheets': [],
            'documents': [],
            'issues': [],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (request.url.path.endsWith('/imports')) {
        return http.Response(jsonEncode({'sessions': []}), 200);
      }
      return http.Response(jsonEncode({}), 200);
    });
    await tester.binding.setSurfaceSize(const Size(1200, 1400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ImportScreen(
              api: ImportApi(
                client: client,
                baseUri: Uri.parse('http://127.0.0.1:8080'),
              ),
              token: 'token',
              companyId: 'company-1',
              canWrite: true,
              initialType: 'customers',
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('import-start')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('import-paste')),
      'Name\tAmount\nRent\t10',
    );
    await tester.tap(find.text('Use pasted rows'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Upload and extract'));
    await tester.pumpAndSettle();
    expect(uploaded, isNotNull);
    expect(uploaded, contains('google-sheet.csv'));
    expect(uploaded, contains('Name,Amount'));
    expect(uploaded, contains('Rent,10'));
  });

  testWidgets('purchases opens bills and does not offer another module', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1200, 1400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ImportScreen(
              api: ImportApi(
                client: _catalogueClient(const ['supplier_bills']),
                baseUri: Uri.parse('http://127.0.0.1:8080'),
              ),
              token: 'token',
              companyId: 'company-1',
              canWrite: true,
              initialType: 'supplier_bills',
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.textContaining('Upload one or more supplier bills'),
      findsOneWidget,
    );
    final dropdown = tester.widget<DropdownButtonFormField<String>>(
      find.byType(DropdownButtonFormField<String>),
    );
    expect(dropdown.onChanged, isNull);
    expect(dropdown.initialValue, 'supplier_bills');
  });

  testWidgets('a 0% that matches several tax codes is chosen by staff', (
    tester,
  ) async {
    final analyzed = <String>[];
    Map<String, dynamic> session(bool answered) => {
      'session': {
        'id': 'session-1',
        'status': 'validated',
        'import_type': 'customer_invoices',
        'summary': {
          'analysis': {
            'questions': [
              if (!answered) 'Tax 0% matches more than one tax code: Exempt (EXEMPT), Out of scope (NOTAX), Zero rated (ZERO). Choose the one that applies to this file.',
            ],
            'notes': [
              'This file has payment columns. This import saves invoices only: 1 of 1 invoices show a payment (110.000 received), and those payments are not recorded.',
            ],
            'tax_choices': [
              if (!answered)
                {
                  'percent': '0',
                  'codes': [
                    {'code': 'EXEMPT', 'name': 'Exempt', 'treatment': 'exempt'},
                    {
                      'code': 'NOTAX',
                      'name': 'Out of scope',
                      'treatment': 'out_of_scope',
                    },
                    {
                      'code': 'ZERO',
                      'name': 'Zero rated',
                      'treatment': 'zero_rated',
                    },
                  ],
                },
            ],
          },
        },
      },
      'sheets': [],
      'documents': [],
      'issues': [],
    };
    final client = MockClient((request) async {
      if (request.url.path.endsWith('/capabilities')) {
        return _json({
          'types': [
            {
              'id': 'customer_invoices',
              'label': 'Customer invoices',
              'note': 'Drafts.',
            },
          ],
        });
      }
      if (request.method == 'GET' && request.url.path.endsWith('/imports')) {
        return _json({'sessions': []});
      }
      if (request.method == 'POST' && request.url.path.endsWith('/imports')) {
        return _json({
          'session': {
            'id': 'session-1',
            'status': 'open',
            'import_type': 'customer_invoices',
          },
          'sheets': [],
          'documents': [],
          'issues': [],
        });
      }
      if (request.method == 'POST' && request.url.path.endsWith('/file')) {
        return _json(session(false));
      }
      if (request.method == 'POST' && request.url.path.endsWith('/analyze')) {
        analyzed.add(request.body);
        return _json(session(true));
      }
      return _json({});
    });
    await tester.binding.setSurfaceSize(const Size(1200, 2400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ImportScreen(
              api: ImportApi(
                client: client,
                baseUri: Uri.parse('http://127.0.0.1:8080'),
              ),
              token: 'token',
              companyId: 'company-1',
              canWrite: true,
              initialType: 'customer_invoices',
              pickFiles: () async => [
                PickedLocalFile(
                  name: 'register.csv',
                  bytes: Uint8List.fromList([1]),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('import-start')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('import-upload')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Upload and extract'));
    await tester.pumpAndSettle();
    expect(find.textContaining('payments are not recorded'), findsOneWidget);
    expect(find.byKey(const Key('import-tax-answer-0')), findsOneWidget);
    expect(analyzed, isEmpty, reason: 'no tax code is chosen for staff');
    await tester.tap(find.byKey(const Key('import-tax-answer-0')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Exempt').last);
    await tester.pumpAndSettle();
    expect(analyzed, hasLength(1));
    final body = jsonDecode(analyzed.single) as Map<String, dynamic>;
    expect(body['tax_codes'], [
      {'percent': '0', 'code': 'EXEMPT'},
    ]);
    expect(find.byKey(const Key('import-tax-answer-0')), findsNothing);
  });

  testWidgets('a bad file does not discard the rest of the batch', (
    tester,
  ) async {
    final uploaded = <String>[];
    final started = <String>[];
    var sessions = 0;
    final client = MockClient((request) async {
      if (request.url.path.endsWith('/capabilities')) {
        return _json({
          'types': [
            {
              'id': 'supplier_bills',
              'label': 'Supplier bills',
              'note': 'Drafts.',
            },
          ],
        });
      }
      if (request.method == 'GET' && request.url.path.endsWith('/imports')) {
        return _json({'sessions': []});
      }
      if (request.method == 'POST' && request.url.path.endsWith('/imports')) {
        sessions += 1;
        started.add(request.body);
        return _json({
          'session': {
            'id': 'session-$sessions',
            'status': 'open',
            'import_type': 'supplier_bills',
          },
          'sheets': [],
          'documents': [],
          'issues': [],
        });
      }
      if (request.method == 'POST' && request.url.path.endsWith('/file')) {
        uploaded.add(request.body);
        if (request.body.contains('filename="bad.pdf"')) {
          return http.Response(
            jsonEncode({
              'error': 'encrypted_pdf',
              'message': 'This PDF is encrypted.',
            }),
            422,
            headers: {'content-type': 'application/json'},
          );
        }
        return _json({
          'session': {
            'id': 'session-1',
            'status': 'uploaded',
            'import_type': 'supplier_bills',
          },
          'sheets': [],
          'documents': [],
          'issues': [],
        });
      }
      return _json({});
    });
    await tester.binding.setSurfaceSize(const Size(1200, 1600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ImportScreen(
              api: ImportApi(
                client: client,
                baseUri: Uri.parse('http://127.0.0.1:8080'),
              ),
              token: 'token',
              companyId: 'company-1',
              canWrite: true,
              initialType: 'supplier_bills',
              pickFiles: () async => [
                PickedLocalFile(
                  name: 'good.csv',
                  bytes: Uint8List.fromList([1]),
                ),
                PickedLocalFile(
                  name: 'bad.pdf',
                  bytes: Uint8List.fromList([2]),
                ),
                PickedLocalFile(
                  name: 'later.csv',
                  bytes: Uint8List.fromList([3]),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('import-start')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('import-upload')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Upload and extract'));
    await tester.pumpAndSettle();
    expect(uploaded, hasLength(3));
    expect(uploaded[0], contains('filename="good.csv"'));
    expect(uploaded[1], contains('filename="bad.pdf"'));
    expect(uploaded[2], contains('filename="later.csv"'));
    expect(started, hasLength(3));
    expect(started.every((body) => body.contains('supplier_bills')), isTrue);
    expect(find.textContaining('good.csv: staged for review'), findsOneWidget);
    expect(
      find.textContaining('bad.pdf: This PDF is encrypted.'),
      findsOneWidget,
    );
    expect(find.textContaining('later.csv: staged for review'), findsOneWidget);
    expect(find.textContaining('The other files were kept.'), findsOneWidget);
  });

  testWidgets(
    'auto-detect shows a sales row and a purchase row before saving',
    (tester) async {
      final calls = <String>[];
      final client = MockClient((request) async {
        calls.add('${request.method} ${request.url.path}');
        if (request.url.path.endsWith('/capabilities')) {
          return _json({
            'types': [
              {
                'id': 'detected_documents',
                'label': 'Auto-detect files',
                'note': 'Drafts.',
              },
              {
                'id': 'customer_invoices',
                'label': 'Sales invoices',
                'note': 'Drafts.',
              },
              {
                'id': 'supplier_bills',
                'label': 'Supplier bills',
                'note': 'Drafts.',
              },
            ],
          });
        }
        if (request.method == 'GET' && request.url.path.endsWith('/imports')) {
          return _json({'sessions': []});
        }
        if (request.method == 'POST' && request.url.path.endsWith('/imports')) {
          final id = request.body.contains('detected_documents')
              ? (calls.where((call) => call.endsWith('/imports')).length == 1
                    ? 'session-sale'
                    : 'session-bill')
              : 'session-other';
          return _json({
            'session': {
              'id': id,
              'status': 'open',
              'import_type': 'detected_documents',
              'validated': false,
            },
            'documents': [],
            'issues': [],
          });
        }
        if (request.method == 'POST' && request.url.path.endsWith('/file')) {
          final sale = request.body.contains('filename="sale.pdf"');
          final id = sale ? 'session-sale' : 'session-bill';
          return _json({
            'session': {
              'id': id,
              'status': 'validated',
              'import_type': 'detected_documents',
              'validated': true,
              'summary': {
                'analysis': {
                  'reading': sale ? 'pdf_text' : 'ocr',
                  'ocr_pages': sale ? 0 : 2,
                  'model_calls': 0,
                  'local_ai': 'No local model is running. These fields still need a choice: Booth code.',
                },
              },
            },
            'file': {'original_name': sale ? 'sale.pdf' : 'supplier.pdf'},
            'documents': [
              {
                'id': sale ? 'doc-sale' : 'doc-bill',
                'source_key': sale ? 'SI-PDF-1' : 'BILL-PDF-1',
                'status': 'valid',
                'payload': {
                  'fields': {
                    'party_name': sale ? 'NEX' : 'Gulf Press',
                    'pages': sale ? '1' : '1-2',
                  },
                  'destination_company_name': 'Test Detect Zoom A',
                },
                'calculated': {
                  'destination': sale ? 'customer_invoices' : 'supplier_bills',
                  'destination_company_name': 'Test Detect Zoom A',
                  'party': sale ? 'NEX' : 'Gulf Press',
                  'vertical_evidence': 'The file names Advertising.',
                  'total': sale ? '44.000' : '27.500',
                },
              },
            ],
            'issues': sale
                ? []
                : [
                    {
                      'document_id': 'doc-bill',
                      'code': 'other_company',
                      'severity': 'error',
                      'message': 'Test Detect Zoom B matches this document and you can access it. It was not filed under Test Detect Zoom A.',
                    },
                  ],
          });
        }
        if (request.url.path.endsWith('/validate')) {
          return _json({
            'session': {
              'id': 'session-bill',
              'status': 'validated',
              'import_type': 'detected_documents',
              'validated': true,
            },
            'documents': [],
            'issues': [],
          });
        }
        if (request.url.path.endsWith('/commit')) {
          return _json({
            'session': {
              'id': 'session-sale',
              'status': 'completed',
              'validated': true,
            },
            'documents': [],
            'issues': [],
            'outcomes': [
              {'record_id': 'saved-1', 'undone': false},
            ],
          });
        }
        return _json({});
      });
      await tester.binding.setSurfaceSize(const Size(1400, 2200));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: ImportScreen(
                api: ImportApi(
                  client: client,
                  baseUri: Uri.parse('http://127.0.0.1:8091'),
                ),
                token: 'token',
                companyId: 'company-1',
                canWrite: true,
                pickFiles: () async => [
                  PickedLocalFile(
                    name: 'sale.pdf',
                    bytes: Uint8List.fromList([1]),
                  ),
                  PickedLocalFile(
                    name: 'supplier.pdf',
                    bytes: Uint8List.fromList([2]),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Drop invoices and bills together'),
        findsOneWidget,
      );
      expect(find.text('Choose invoices and bills'), findsWidgets);
      await tester.tap(find.byKey(const Key('import-start')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('import-upload')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Upload and extract'));
      await tester.pumpAndSettle();
      expect(find.text('sale.pdf'), findsWidgets);
      expect(find.text('supplier.pdf'), findsWidgets);
      expect(find.text('Sales'), findsWidgets);
      expect(find.text('Purchases'), findsWidgets);
      expect(find.text('Test Detect Zoom A'), findsWidgets);
      expect(find.text('1-2'), findsWidgets);
      expect(find.textContaining('you can access'), findsOneWidget);
      expect(find.textContaining('Read with pdf_text'), findsOneWidget);
      expect(calls.where((call) => call.endsWith('/commit')), isEmpty);
      expect(
        calls.any(
          (call) => call.contains('/invoices') || call.contains('/bills'),
        ),
        isFalse,
      );
      await tester.ensureVisible(find.text('File in that company'));
      await tester.tap(find.text('File in that company'));
      await tester.pumpAndSettle();
      expect(calls.any((call) => call.contains('/documents/doc-bill')), isTrue);
      await tester.ensureVisible(find.byKey(const Key('import-commit')));
      await tester.tap(find.byKey(const Key('import-commit')));
      await tester.pumpAndSettle();
      expect(calls.where((call) => call.endsWith('/commit')).length, 2);
    },
  );

  testWidgets(
    'expense review lists each item line and keeps the overall description',
    (tester) async {
      final client = MockClient((request) async {
        if (request.url.path.endsWith('/capabilities')) {
          return _json({
            'types': [
              {
                'id': 'expenses',
                'label': 'Expenses',
                'note': 'Saves draft expenses. It does not post them.',
              },
            ],
          });
        }
        if (request.method == 'GET' && request.url.path.endsWith('/imports')) {
          return _json({'sessions': []});
        }
        if (request.method == 'POST' && request.url.path.endsWith('/imports')) {
          return _json({
            'session': {
              'id': 'session-exp',
              'status': 'validated',
              'import_type': 'expenses',
              'validated': true,
              'posts_immediately': false,
            },
            'documents': [
              {
                'id': 'doc-exp',
                'source_key': 'row-149',
                'status': 'valid',
                'payload': {
                  'fields': {
                    'party_name': 'HAYA QUICK SERVE',
                    'document_date': '2026-04-12',
                    'description': 'kallath office work',
                    'file_total': '106.700',
                  },
                  'lines': [
                    {
                      'line_description': 'electric service sitra',
                      'quantity': '1',
                      'unit_price': '30',
                      'tax_percent': '10',
                      'line_amount': '33',
                    },
                    {
                      'line_description': 'painting work with material',
                      'quantity': '1',
                      'unit_price': '30',
                      'tax_percent': '10',
                      'line_amount': '33',
                    },
                    {
                      'line_description': 'plumbing -maintenance',
                      'quantity': '1',
                      'unit_price': '7',
                      'tax_percent': '10',
                      'line_amount': '7.7',
                    },
                    {
                      'line_description': 'carpenter work- cavoard sheet fix,door lock,other fitting',
                      'quantity': '1',
                      'unit_price': '30',
                      'tax_percent': '10',
                      'line_amount': '33',
                    },
                  ],
                },
                'calculated': {'total': '106.700'},
              },
            ],
            'issues': [],
          });
        }
        return _json({});
      });
      await tester.binding.setSurfaceSize(const Size(1400, 2200));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: ImportScreen(
                api: ImportApi(
                  client: client,
                  baseUri: Uri.parse('http://127.0.0.1:8091'),
                ),
                token: 'token',
                companyId: 'company-1',
                canWrite: true,
                initialType: 'expenses',
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('import-start')));
      await tester.pumpAndSettle();
      expect(find.text('Expense description'), findsOneWidget);
      expect(find.text('kallath office work'), findsOneWidget);
      expect(find.text('electric service sitra'), findsOneWidget);
      expect(find.text('painting work with material'), findsOneWidget);
      expect(find.text('plumbing -maintenance'), findsOneWidget);
      expect(
        find.text('carpenter work- cavoard sheet fix,door lock,other fitting'),
        findsOneWidget,
      );
      expect(find.text('1'), findsWidgets);
      expect(find.text('2'), findsOneWidget);
      expect(find.text('3'), findsOneWidget);
      expect(find.text('4'), findsOneWidget);
      expect(find.text('7.7'), findsOneWidget);
      expect(find.text('106.700'), findsWidgets);
    },
  );

  testWidgets('expense review shows payee and project customer separately', (
    tester,
  ) async {
    await _pumpExpenseReview(tester, _payeeCustomerReview());
    expect(find.text('Payee'), findsOneWidget);
    expect(find.text('Customer'), findsOneWidget);
    expect(find.text('Batelco'), findsWidgets);
    expect(find.text('MIT'), findsOneWidget);
    expect(find.text('No customer'), findsOneWidget);
    expect(find.text('kallath office work'), findsOneWidget);
    expect(find.text('electric service sitra'), findsOneWidget);
    expect(find.text('1'), findsWidgets);
    expect(find.text('2'), findsOneWidget);
    expect(find.text('3'), findsOneWidget);
    expect(find.text('4'), findsOneWidget);
    expect(find.textContaining('kallath office work'), findsOneWidget);
  });

  testWidgets('repeated party reviews group with use for all matching rows', (
    tester,
  ) async {
    await _pumpExpenseReview(tester, _batelcoGroupReview());
    expect(find.text('Use for all matching rows'), findsOneWidget);
    expect(find.text('Batelco'), findsWidgets);
    expect(find.text('supplier'), findsWidgets);
    expect(find.text('CR-2127'), findsOneWidget);
    expect(find.text('Manama'), findsOneWidget);
    expect(find.text('SECRET-CR'), findsNothing);
    expect(find.text('Secret Holdings'), findsNothing);
  });

  testWidgets('several party matches can be chosen', (tester) async {
    final calls = <String>[];
    await _pumpExpenseReview(tester, _severalPartyReview(), calls: calls);
    expect(find.text('Batelco Retail'), findsOneWidget);
    expect(find.text('Batelco Wholesale'), findsOneWidget);
    final before = calls.length;
    await tester.tap(find.text('Batelco Wholesale'));
    await tester.pumpAndSettle();
    final later = calls.skip(before).toList();
    expect(
      later.any((call) => call.contains('/session-several/validate')),
      isTrue,
    );
    expect(later.any((call) => call.contains('/upload')), isFalse);
  });

  testWidgets('a missing party is created only after confirm and by field', (
    tester,
  ) async {
    final calls = <({String path, String body})>[];
    await _pumpExpenseReview(tester, _missingPartyReview(), recorded: calls);
    expect(find.text('Create supplier'), findsOneWidget);
    expect(find.text('Create customer'), findsOneWidget);
    expect(find.text('and marketing'), findsWidgets);
    expect(find.text('PALACE ENTERPRISES'), findsWidgets);
    expect(find.text('MIT'), findsWidgets);
    await tester.tap(find.text('Create supplier'));
    await tester.pumpAndSettle();
    expect(find.text('Owning CR'), findsOneWidget);
    expect(find.text('Exhibition Road'), findsOneWidget);
    expect(find.text('supplier'), findsWidgets);
    expect(
      calls.where(
        (call) =>
            call.path.contains('/documents/') ||
            call.path.contains('/validate'),
      ),
      isEmpty,
    );
    await tester.tap(find.byKey(const Key('import-party-confirm')));
    await tester.pumpAndSettle();
    final create = calls.where(
      (call) => call.body.contains('"create_party":true'),
    );
    expect(create, isNotEmpty);
    expect(create.first.body.contains('"party_role":"supplier"'), isTrue);
    expect(
      calls.any((call) => call.path.contains('/session-missing/validate')),
      isTrue,
    );
    expect(calls.any((call) => call.path.contains('/upload')), isFalse);
  });

  testWidgets('a one-fil total stays open and names the line', (tester) async {
    String? commitBody;
    await _pumpExpenseReview(
      tester,
      _oneFilReview(),
      onCommit: (body) => commitBody = body,
    );
    expect(find.text('3.690'), findsWidgets);
    expect(find.text('3.691'), findsWidgets);
    expect(find.text('0.001'), findsWidgets);
    expect(find.text('PANTRY'), findsWidgets);
    await tester.ensureVisible(find.byKey(const Key('import-save')));
    await tester.tap(find.byKey(const Key('import-save')));
    await tester.pumpAndSettle();
    expect(commitBody, isNotNull);
    final sent = jsonDecode(commitBody!) as Map<String, dynamic>;
    expect(sent['reviews_accepted'], isFalse);
    expect(sent['import_valid_only'], isTrue);
    expect(find.text('0.001'), findsWidgets);
    expect(find.text('PANTRY'), findsWidgets);
  });

  testWidgets('expense confirm names drafts, reviews, and duplicates', (
    tester,
  ) async {
    await _pumpExpenseReview(tester, _commitNoticeReview());
    await tester.ensureVisible(find.byKey(const Key('import-save')));
    await tester.tap(find.byKey(const Key('import-save')));
    await tester.pumpAndSettle();
    expect(
      find.text('8 drafts saved · 2 need review · 1 already imported.'),
      findsOneWidget,
    );
    expect(find.textContaining('Imported 8 draft'), findsNothing);
  });

  testWidgets(
    'a possible duplicate shows both records and an imported row is not offered',
    (tester) async {
      final calls = <({String path, String body})>[];
      await _pumpExpenseReview(tester, _duplicateReviewBody(), recorded: calls);
      expect(
        find.text(
          'This row: Supplier Batelco · Date 2026-04-12 · Reference INV 8356 · Category none · Amount 6.000 BHD',
        ),
        findsOneWidget,
      );
      expect(
        find.text(
          'In the books: EXP-0007 (draft) · Supplier Batelco · Date 2026-04-12 · Reference 8356 · Category none · Amount 6.160 BHD · record exp-7',
        ),
        findsOneWidget,
      );
      // The row already imported from this file can be read, not re-imported.
      expect(find.text('Import this row'), findsNothing);
      expect(
        find.textContaining('It is not imported again, even if it is edited.'),
        findsWidgets,
      );
      await tester.ensureVisible(
        find.byKey(const Key('import-corrected-rows')),
      );
      await tester.tap(find.byKey(const Key('import-corrected-rows')));
      await tester.pumpAndSettle();
      expect(
        calls.any((call) => call.path.contains('/documents/doc-saved')),
        isFalse,
      );
      // A genuinely different expense flagged only by date and amount can
      // still be imported.
      await tester.ensureVisible(
        find.byKey(const Key('import-duplicate-different-doc-held')),
      );
      await tester.tap(
        find.byKey(const Key('import-duplicate-different-doc-held')),
      );
      await tester.pumpAndSettle();
      final decided = calls.where(
        (call) => call.path.contains('/documents/doc-held'),
      );
      expect(decided, isNotEmpty);
      expect(
        decided.first.body.contains('"create_despite_match":true'),
        isTrue,
      );
    },
  );

  testWidgets('a blank paid payee can be confirmed as no supplier', (
    tester,
  ) async {
    final calls = <({String path, String body})>[];
    await _pumpExpenseReview(tester, _blankPayeeReview(), recorded: calls);
    expect(
      find.text(
        'Extracted line: 2026-01-04 · FIL-BLANK · Paper · 5.000 · paid',
      ),
      findsWidgets,
    );
    expect(find.text('No supplier applies'), findsOneWidget);
    expect(find.text('Create supplier'), findsNothing);
    await tester.tap(find.text('No supplier applies'));
    await tester.pumpAndSettle();
    final decision = calls.where(
      (call) => call.body.contains('"party_decision":"none"'),
    );
    expect(decision, isNotEmpty);
    expect(decision.first.body.contains('"party_field":"party_name"'), isTrue);
    expect(calls.any((call) => call.path.contains('/upload')), isFalse);
    expect(calls.any((call) => call.path.contains('/validate')), isTrue);
  });

  testWidgets('a wrapped supplier is confirmed once for repeated rows', (
    tester,
  ) async {
    final calls = <({String path, String body})>[];
    await _pumpExpenseReview(tester, _wrappedSupplierReview(), recorded: calls);
    expect(
      find.text(
        'Page 4: Cold Store was joined from wrapped lines. Review this supplier before import.',
      ),
      findsOneWidget,
    );
    expect(find.text('Use for all matching rows'), findsOneWidget);
    await tester.tap(find.text('Use for all matching rows'));
    await tester.pumpAndSettle();
    final updates = calls.where((call) => call.path.contains('/documents/'));
    expect(updates.length, 2);
    expect(
      updates.every((call) => call.body.contains('"party_decision":"use"')),
      isTrue,
    );
    expect(calls.any((call) => call.path.contains('/upload')), isFalse);
  });

  testWidgets('party correction revalidates the same session', (tester) async {
    final calls = <String>[];
    await _pumpExpenseReview(
      tester,
      _batelcoGroupReview(sessionId: 'session-party'),
      calls: calls,
    );
    final before = calls.length;
    await tester.tap(find.text('Use for all matching rows'));
    await tester.pumpAndSettle();
    final later = calls.skip(before).toList();
    expect(
      later.any((call) => call.contains('/session-party/validate')),
      isTrue,
    );
    expect(later.any((call) => call.contains('/upload')), isFalse);
    expect(
      later.any(
        (call) => call.contains('/imports') && !call.contains('/session-party'),
      ),
      isFalse,
    );
  });

  testWidgets(
    'import hub expense type uses the same review as a locked expense import',
    (tester) async {
      await _pumpExpenseReview(
        tester,
        _payeeCustomerReview(),
        initialType: null,
        types: const ['customers', 'expenses'],
      );
      await tester.tap(find.byType(DropdownButtonFormField<String>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Add expenses').last);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('import-start')));
      await tester.pumpAndSettle();
      expect(find.text('Payee'), findsOneWidget);
      expect(find.text('Customer'), findsOneWidget);
      expect(find.text('Batelco'), findsWidgets);
      expect(find.text('MIT'), findsOneWidget);
      expect(find.text('No customer'), findsOneWidget);
    },
  );
}

MockClient _catalogueClient(List<String> types) {
  return MockClient((request) async {
    if (request.url.path.endsWith('/capabilities')) {
      return _json({
        'types': [
          for (final type in types)
            {'id': type, 'label': type, 'note': 'No journal is posted.'},
        ],
      });
    }
    if (request.method == 'GET' && request.url.path.endsWith('/imports')) {
      return _json({'sessions': []});
    }
    return _json({});
  });
}

http.Response _json(Object body) {
  return http.Response(
    jsonEncode(body),
    200,
    headers: {'content-type': 'application/json'},
  );
}

Map<String, dynamic> _line(String description, {String number = ''}) {
  return {
    if (number.isNotEmpty) 'line_number': int.parse(number),
    'line_description': description,
    'quantity': '1',
    'unit_price': '1.000',
    'tax_percent': '0',
    'line_amount': '1.000',
  };
}

Map<String, dynamic> _expenseDocument({
  required String id,
  required String payee,
  String customer = '',
  String description = '',
  String fileTotal = '1.000',
  String calculated = '1.000',
  List<Map<String, dynamic>> lines = const [],
}) {
  return {
    'id': id,
    'source_key': id,
    'status': 'valid',
    'payload': {
      'fields': {
        'party_name': payee,
        'customer_attribution': customer,
        'document_date': '2026-04-12',
        'description': description,
        'file_total': fileTotal,
      },
      'lines': lines,
    },
    'calculated': {'total': calculated},
  };
}

Map<String, dynamic> _payeeCustomerReview() {
  return _reviewBody(
    sessionId: 'session-parties',
    documents: [
      _expenseDocument(
        id: 'doc-batelco',
        payee: 'Batelco',
        customer: 'MIT',
        description: 'kallath office work',
        fileTotal: '106.700',
        calculated: '106.700',
        lines: [
          _line('electric service sitra', number: '1'),
          _line('painting work with material', number: '2'),
          _line('plumbing -maintenance', number: '3'),
          _line(
            'carpenter work- cavoard sheet fix,door lock,other fitting',
            number: '4',
          ),
        ],
      ),
      _expenseDocument(id: 'doc-blank', payee: 'Zoom Supplies'),
    ],
  );
}

Map<String, dynamic> _batelcoGroupReview({
  String sessionId = 'session-batelco',
}) {
  Map<String, dynamic> issue(String id) {
    return {
      'document_id': id,
      'field': 'party_name',
      'original_value': 'Batelco',
      'severity': 'review',
      'code': 'party_link',
      'message': 'This row will use the existing party Batelco (party-batelco). The name alone is not applied until you accept the review.',
      'suggestion': 'Accept the review if it is the same party.',
      'candidates': [
        {
          'id': 'party-batelco',
          'name': 'Batelco',
          'role': 'supplier',
          'cr': 'CR-2127',
          'address': 'Manama',
          'inaccessible': false,
        },
      ],
    };
  }

  return _reviewBody(
    sessionId: sessionId,
    documents: [
      _expenseDocument(id: 'doc-1', payee: 'Batelco'),
      _expenseDocument(id: 'doc-2', payee: 'Batelco'),
    ],
    issues: [
      issue('doc-1'),
      issue('doc-2'),
      {
        'document_id': 'doc-hidden',
        'field': 'party_name',
        'original_value': 'Hidden Supplier',
        'severity': 'error',
        'code': 'owning_cr_conflict',
        'message': 'This client already belongs to another Zoom CR. That record was not opened and a second client was not created.',
        'suggestion': 'Use the existing contact if you can open it.',
        'candidates': [
          {
            'id': 'party-secret',
            'name': 'Secret Holdings',
            'role': 'supplier',
            'cr': 'SECRET-CR',
            'address': 'Secret address',
            'inaccessible': true,
          },
        ],
      },
    ],
  );
}

Map<String, dynamic> _severalPartyReview() {
  return _reviewBody(
    sessionId: 'session-several',
    documents: [_expenseDocument(id: 'doc-several', payee: 'Batelco')],
    issues: [
      {
        'document_id': 'doc-several',
        'field': 'party_name',
        'original_value': 'Batelco',
        'severity': 'error',
        'code': 'party_ambiguous',
        'message':
            'More than one party is named Batelco. The row was not linked.',
        'suggestion': 'Choose the party.',
        'candidates': [
          {
            'id': 'party-retail',
            'name': 'Batelco Retail',
            'role': 'supplier',
            'cr': 'CR-1',
            'address': 'Manama',
          },
          {
            'id': 'party-wholesale',
            'name': 'Batelco Wholesale',
            'role': 'supplier',
            'cr': 'CR-2',
            'address': 'Muharraq',
          },
        ],
      },
    ],
  );
}

Map<String, dynamic> _missingPartyReview() {
  return _reviewBody(
    sessionId: 'session-missing',
    documents: [
      _expenseDocument(id: 'doc-supplier', payee: 'PALACE ENTERPRISES'),
      _expenseDocument(id: 'doc-customer', payee: 'Batelco', customer: 'MIT'),
      _expenseDocument(id: 'doc-fragment', payee: 'and marketing'),
    ],
    issues: [
      {
        'document_id': 'doc-supplier',
        'field': 'party_name',
        'original_value': 'PALACE ENTERPRISES',
        'severity': 'error',
        'code': 'party',
        'message': 'No party named PALACE ENTERPRISES exists. Zoom did not create one and did not guess a similar name.',
        'suggestion': 'Add the party first, or approve creating it and include a billing address.',
        'detail': {
          'name': 'PALACE ENTERPRISES',
          'cr': '9988',
          'address': 'Exhibition Road',
        },
      },
      {
        'document_id': 'doc-customer',
        'field': 'customer_attribution',
        'original_value': 'MIT',
        'severity': 'error',
        'code': 'customer_attribution',
        'message': 'No active customer is named MIT. A party was not created.',
        'suggestion': 'Choose the customer. The supplier stays the payee.',
        'detail': {'name': 'MIT', 'address': 'Seef'},
      },
      {
        'document_id': 'doc-fragment',
        'field': 'party_name',
        'original_value': 'and marketing',
        'severity': 'review',
        'code': 'party_fragment',
        'fragment': true,
        'message': 'This name is only part of a party. It stays in review.',
        'suggestion': 'Keep it in review. A new party was not offered.',
      },
    ],
  );
}

Map<String, dynamic> _oneFilReview() {
  return _reviewBody(
    sessionId: 'session-total',
    analysis: const {},
    documents: [
      _expenseDocument(
        id: 'doc-ready',
        payee: 'Zoom Supplies',
        fileTotal: '1.000',
      ),
      _expenseDocument(
        id: 'doc-fil',
        payee: 'Ramez',
        fileTotal: '3.690',
        calculated: '3.691',
        lines: [_line('PANTRY')],
      ),
    ],
    issues: [
      {
        'document_id': 'doc-fil',
        'field': 'file_total',
        'original_value': '3.690',
        'severity': 'review',
        'code': 'total_difference',
        'message': 'The file total is 3.690 and the calculated total is 3.691.',
        'suggestion':
            'The line amounts are kept. The difference was not discarded.',
        'affected_lines': ['PANTRY'],
      },
    ],
  );
}

Map<String, dynamic> _commitNoticeReview() {
  final body = _reviewBody(
    sessionId: 'session-notice',
    analysis: const {},
    documents: [_expenseDocument(id: 'doc-ready', payee: 'Zoom Supplies')],
  );
  body['message'] = '8 drafts saved · 2 need review · 1 already imported.';
  body['outcomes'] = [
    {
      'document_id': 'doc-ready',
      'undone': false,
      'record_kind': 'direct_expense',
    },
  ];
  return body;
}

Map<String, dynamic> _duplicateReviewBody() {
  final held = _expenseDocument(
    id: 'doc-held',
    payee: 'Batelco',
    fileTotal: '6.000',
    calculated: '6.600',
  );
  (held['payload']['fields'] as Map<String, dynamic>)['document_key'] =
      'INV 8356';
  final saved = _expenseDocument(
    id: 'doc-saved',
    payee: 'Batelco',
    fileTotal: '8.000',
    calculated: '8.800',
  );
  saved['status'] = 'skipped';
  (saved['payload']['fields'] as Map<String, dynamic>)['document_key'] =
      'FIL-ONCE';
  return _reviewBody(
    sessionId: 'session-duplicates',
    analysis: const {},
    documents: [held, saved],
    issues: [
      {
        'document_id': 'doc-held',
        'field': 'document_date',
        'original_value': '2026-04-12',
        'severity': 'review',
        'code': 'possible_duplicate_expense',
        'message': 'This row may already be in the books.',
        'duplicates': [
          {
            'id': 'exp-7',
            'number': 'EXP-0007',
            'state': 'draft',
            'total': '6.160',
            'party': 'Batelco',
            'category': '',
            'date': '2026-04-12',
            'reference': '8356',
          },
        ],
      },
      {
        'document_id': 'doc-saved',
        'field': 'file',
        'original_value': '',
        'severity': 'review',
        'code': 'duplicate_expense',
        'message': 'This source row was already imported as direct_expense exp-1. It is not imported again, even if it is edited.',
        'suggestion': 'Open the existing expense to correct it.',
      },
    ],
  );
}

Map<String, dynamic> _blankPayeeReview() {
  return _reviewBody(
    sessionId: 'session-blank',
    analysis: const {},
    documents: [
      _expenseDocument(
        id: 'doc-blank',
        payee: '',
        description: 'Paper',
        fileTotal: '5.000',
      ),
    ],
    issues: [
      {
        'document_id': 'doc-blank',
        'field': 'party_name',
        'original_value':
            'Extracted line: 2026-01-04 · FIL-BLANK · Paper · 5.000 · paid',
        'severity': 'review',
        'code': 'payee_missing',
        'message': 'This paid expense has no supplier. It was not saved.',
        'source_line':
            'Extracted line: 2026-01-04 · FIL-BLANK · Paper · 5.000 · paid',
      },
    ],
  );
}

Map<String, dynamic> _wrappedSupplierReview() {
  const note =
      'Page 4: Cold Store was joined from wrapped lines. Review this supplier before import.';
  return _reviewBody(
    sessionId: 'session-wrap',
    analysis: const {},
    documents: [
      _expenseDocument(id: 'doc-wrap-1', payee: 'Cold Store'),
      _expenseDocument(id: 'doc-wrap-2', payee: 'Cold Store'),
    ],
    issues: [
      {
        'document_id': 'doc-wrap-1',
        'field': 'party_name',
        'original_value': 'Cold Store',
        'severity': 'review',
        'code': 'wrapped_party',
        'message':
            '$note This row is not saved until you confirm the supplier.',
        'wrap_note': note,
        'candidates': [
          {'id': 'party-cold', 'name': 'Cold Store', 'role': 'supplier'},
        ],
      },
      {
        'document_id': 'doc-wrap-2',
        'field': 'party_name',
        'original_value': 'Cold Store',
        'severity': 'review',
        'code': 'wrapped_party',
        'message':
            '$note This row is not saved until you confirm the supplier.',
        'wrap_note': note,
        'candidates': [
          {'id': 'party-cold', 'name': 'Cold Store', 'role': 'supplier'},
        ],
      },
    ],
  );
}

Map<String, dynamic> _reviewBody({
  required String sessionId,
  required List<Map<String, dynamic>> documents,
  List<Map<String, dynamic>> issues = const [],
  Map<String, dynamic>? analysis,
}) {
  return {
    'session': {
      'id': sessionId,
      'status': 'validated',
      'import_type': 'expenses',
      'validated': true,
      'posts_immediately': false,
      if (analysis != null)
        'summary': {'analysis': analysis, 'documents': documents.length},
    },
    'documents': documents,
    'issues': issues,
  };
}

Future<void> _pumpExpenseReview(
  WidgetTester tester,
  Map<String, dynamic> review, {
  List<String>? calls,
  List<({String path, String body})>? recorded,
  void Function(String body)? onCommit,
  String? initialType = 'expenses',
  List<String> types = const ['expenses'],
}) async {
  final client = MockClient((request) async {
    calls?.add('${request.method} ${request.url.path}');
    recorded?.add((path: request.url.path, body: request.body));
    if (request.url.path.endsWith('/commit')) {
      onCommit?.call(request.body);
      return _json(review);
    }
    if (request.url.path.endsWith('/capabilities')) {
      return _json({
        'types': [
          for (final type in types)
            {
              'id': type,
              'label': type,
              'note': 'Saves draft expenses. It does not post them.',
            },
        ],
      });
    }
    if (request.method == 'GET' && request.url.path.endsWith('/imports')) {
      return _json({'sessions': []});
    }
    if (request.method == 'POST' && request.url.path.endsWith('/imports')) {
      return _json(review);
    }
    if (request.url.path.contains('/validate') ||
        request.url.path.contains('/documents/')) {
      return _json(review);
    }
    return _json({});
  });
  await tester.binding.setSurfaceSize(const Size(1400, 2400));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: ImportScreen(
            api: ImportApi(
              client: client,
              baseUri: Uri.parse('http://127.0.0.1:8091'),
            ),
            token: 'token',
            companyId: 'company-1',
            canWrite: true,
            initialType: initialType,
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  if (initialType != null) {
    await tester.tap(find.byKey(const Key('import-start')));
    await tester.pumpAndSettle();
  }
}
