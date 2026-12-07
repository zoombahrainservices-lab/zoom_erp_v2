import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zoom_accounting/assets_screen.dart';
import 'package:zoom_accounting/local_files.dart';
import 'package:zoom_accounting/sales_api.dart';

void main() {
  testWidgets('overview counts stay inside a narrow window', (tester) async {
    tester.view.physicalSize = const Size(360, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final client = MockClient((request) async {
      if (request.url.path.endsWith('asset-dashboard')) {
        return http.Response(
          jsonEncode({
            'counts': {
              'due_today': 1,
              'due_soon': 2,
              'overdue': 3,
              'failed': 1,
              'missing': 4,
            },
            'note': 'Reminders stay inside Zoom.',
          }),
          200,
        );
      }
      return http.Response(jsonEncode({'assets': []}), 200);
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AssetsScreen(
            sales: SalesApi(
              client: client,
              baseUri: Uri.parse('http://127.0.0.1:8080/'),
            ),
            token: 'token',
            companyId: 'company',
            role: 'company_administrator',
            section: 'fleet-overview',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('Due today: 1'), findsOneWidget);
    expect(find.textContaining('Missing: 4'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a long asset name does not overflow the list', (tester) async {
    tester.view.physicalSize = const Size(360, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final name = 'A' * 180;
    final client = MockClient((request) async {
      return http.Response(
        jsonEncode({
          'assets': [
            {
              'id': 'asset-1',
              'reference': 'AST-1',
              'name': name,
              'status': 'available',
              'plate_number': '',
            },
          ],
        }),
        200,
      );
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AssetsScreen(
            sales: SalesApi(
              client: client,
              baseUri: Uri.parse('http://127.0.0.1:8080/'),
            ),
            token: 'token',
            companyId: 'company',
            role: 'viewer',
            section: 'fleet-assets',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('AST-1'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('new vehicle offers registration and insurance files', (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final client = MockClient((request) async {
      if (request.url.path.endsWith('asset-categories')) {
        return http.Response(
          jsonEncode({
            'categories': [
              {'id': 'cat-vehicle', 'name': 'Vehicles', 'kind': 'vehicle'},
            ],
          }),
          200,
        );
      }
      return http.Response(jsonEncode({'assets': []}), 200);
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AssetsScreen(
            sales: SalesApi(
              client: client,
              baseUri: Uri.parse('http://127.0.0.1:8080/'),
            ),
            token: 'token',
            companyId: 'company',
            role: 'company_administrator',
            section: 'fleet-vehicles',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('New vehicle'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('vehicle-upload-documents')), findsOneWidget);
    expect(find.text('Upload vehicle documents'), findsNWidgets(2));
    expect(find.text('Drag and drop files here'), findsOneWidget);
    expect(find.text('Retry connection'), findsOneWidget);
    expect(find.text('Upload registration'), findsNothing);
    expect(find.text('Upload insurance'), findsNothing);
    expect(find.text('Upload another document'), findsNothing);
    expect(find.textContaining('A CV or another file is not accepted'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a stored vehicle file has a download action', (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final client = MockClient((request) async {
      if (request.url.path.endsWith('/attachments')) {
        return http.Response(
          jsonEncode({
            'attachments': [
              {
                'id': 'file-1',
                'file_name': 'registration.pdf',
                'description': 'Registration',
                'content_type': 'application/pdf',
                'byte_size': 12,
                'category': 'supporting',
                'availability': 'available',
              },
            ],
          }),
          200,
        );
      }
      if (request.url.path.endsWith('/assets/asset-1')) {
        return http.Response(
          jsonEncode({
            'id': 'asset-1',
            'reference': 'VH-1',
            'name': 'Hilux',
            'status': 'available',
            'category_kind': 'vehicle',
            'plate_number': '12345',
            'chassis_vin': 'VIN1',
            'registration_category': 'Private',
            'odometer': '10',
            'odometer_unit': 'km',
            'vehicle': {'plate_number': '12345'},
          }),
          200,
        );
      }
      return http.Response(
        jsonEncode({
          'assets': [
            {
              'id': 'asset-1',
              'reference': 'VH-1',
              'name': 'Hilux',
              'status': 'available',
              'plate_number': '12345',
            },
          ],
        }),
        200,
      );
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AssetsScreen(
            sales: SalesApi(
              client: client,
              baseUri: Uri.parse('http://127.0.0.1:8080/'),
            ),
            token: 'token',
            companyId: 'company',
            role: 'company_administrator',
            section: 'fleet-vehicles',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('VH-1'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ChoiceChip, 'Vehicle'));
    await tester.pumpAndSettle();
    expect(find.text('Registration · registration.pdf'), findsOneWidget);
    expect(find.byKey(const Key('vehicle-download-file-1')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });


  testWidgets('a vehicle licence fills the form and a CV is refused', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final queue = <PickedLocalFile>[
      PickedLocalFile(
        name: 'setup.exe',
        bytes: Uint8List.fromList('MZ'.codeUnits),
      ),
      PickedLocalFile(
        name: 'cv.docx',
        bytes: Uint8List.fromList('PK cv'.codeUnits),
      ),
      PickedLocalFile(
        name: 'cv.pdf',
        bytes: Uint8List.fromList('%PDF-cv'.codeUnits),
      ),
      PickedLocalFile(
        name: 'licence.pdf',
        bytes: Uint8List.fromList('%PDF-licence'.codeUnits),
      ),
    ];
    var reads = 0;
    final uploads = <String>[];
    final client = MockClient((request) async {
      final path = request.url.path;
      if (path.endsWith('asset-categories')) {
        return http.Response(
          jsonEncode({
            'categories': [
              {'id': 'cat-vehicle', 'name': 'Vehicles', 'kind': 'vehicle'},
            ],
          }),
          200,
        );
      }
      if (path.endsWith('asset-document-types')) {
        return http.Response(
          jsonEncode({
            'types': [
              {
                'id': 'type-reg',
                'code': 'vehicle_registration',
                'name': 'Vehicle registration',
              },
            ],
          }),
          200,
        );
      }
      if (path.endsWith('suggest-vehicle-files')) {
        reads += 1;
        final body = latin1.decode(request.bodyBytes);
        final documents = <Map<String, Object?>>[];
        final proposals = <Map<String, Object?>>[];
        if (body.contains('filename="cv.pdf"')) {
          documents.add({
            'file_name': 'cv.pdf',
            'kind': 'cv',
            'role': 'rejected',
            'message':
                'This looks like a staff CV. It was left out of the vehicle record.',
            'status': 'PDF text read · AI not needed',
            'accepted': false,
            'pages': [1],
            'fields': [],
            'choices': [],
          });
        }
        if (body.contains('filename="licence.pdf"')) {
          documents.add({
            'file_name': 'licence.pdf',
            'kind': 'vehicle_registration',
            'role': 'contribute',
            'message': '',
            'status': 'PDF text read · AI not needed',
            'accepted': true,
            'pages': [1],
            'fields': [],
            'choices': [],
          });
          for (final row in [
            ['plate_number', '123456'],
            ['registration_number', 'VL-2026-0042'],
            ['chassis_vin', 'JTDBR32E720123456'],
            ['make', 'Toyota'],
            ['model', 'Hilux'],
            ['manufacture_year', '2022'],
            ['registration_category', 'Private'],
            ['registration_issue', '2026-01-15'],
            ['registration_expiry', '2027-01-14'],
            ['registered_owner', 'Zoom Transport'],
          ]) {
            proposals.add({
              'field': row[0],
              'value': row[1],
              'file_name': 'licence.pdf',
              'page': 1,
              'kind': 'vehicle_registration',
            });
          }
        }
        return http.Response(
          jsonEncode({
            'service': {
              'state': 'unavailable',
              'model': '',
              'inference': false,
              'detail':
                  'Local AI unavailable. No model answered a check on this computer.',
            },
            'documents': documents,
            'proposals': proposals,
            'conflicts': [],
          }),
          200,
        );
      }
      if (request.method == 'POST' && path.endsWith('/assets')) {
        return http.Response(
          jsonEncode({'id': 'asset-9', 'version': 1, 'reference': 'VH-9'}),
          200,
        );
      }
      if (request.method == 'POST' && path.endsWith('/asset-documents')) {
        return http.Response(jsonEncode({'id': 'doc-1'}), 200);
      }
      if (request.method == 'POST' && path.endsWith('/attachments')) {
        uploads.add(latin1.decode(request.bodyBytes));
        return http.Response(
          jsonEncode({
            'duplicate': false,
            'attachment': {'id': 'file-1'},
          }),
          200,
        );
      }
      return http.Response(jsonEncode({'assets': []}), 200);
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AssetsScreen(
            sales: SalesApi(
              client: client,
              baseUri: Uri.parse('http://127.0.0.1:8080/'),
            ),
            token: 'token',
            companyId: 'company',
            role: 'company_administrator',
            section: 'fleet-vehicles',
            pickFile: () async => queue.removeAt(0),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('New vehicle'));
    await tester.pumpAndSettle();
    await tester.enterText(_field('Fleet reference'), 'VH-9');
    await _tap(tester, find.byKey(const Key('vehicle-upload-documents')));
    expect(
      find.textContaining('A CV, spreadsheet, or program is not accepted.'),
      findsOneWidget,
    );
    expect(find.text('setup.exe'), findsOneWidget);
    expect(find.text('Unsupported format'), findsWidgets);
    expect(reads, 0);
    await _tap(tester, find.byKey(const Key('vehicle-upload-documents')));
    expect(
      find.textContaining('A CV, spreadsheet, or program is not accepted.'),
      findsWidgets,
    );
    expect(find.text('cv.docx'), findsOneWidget);
    expect(reads, 0);
    await _tap(tester, find.byKey(const Key('vehicle-upload-documents')));
    expect(
      find.text(
        'This looks like a staff CV. It was left out of the vehicle record.',
      ),
      findsOneWidget,
    );
    expect(find.text('123456'), findsNothing);
    expect(reads, 1);
    await _tap(tester, find.byKey(const Key('vehicle-upload-documents')));
    expect(find.text('123456'), findsOneWidget);
    expect(find.text('VL-2026-0042'), findsOneWidget);
    expect(find.text('JTDBR32E720123456'), findsOneWidget);
    expect(find.text('2022'), findsOneWidget);
    expect(find.text('licence.pdf'), findsOneWidget);
    expect(reads, 2);
    await _tap(tester, find.widgetWithText(FilledButton, 'Save'));
    expect(uploads, hasLength(1));
    expect(uploads.single, contains('filename="licence.pdf"'));
    expect(uploads.single, contains('application/pdf'));
    expect(uploads.single, contains('Vehicle licence'));
    expect(uploads.single, isNot(contains('cv.docx')));
    expect(tester.takeException(), isNull);
  });

  testWidgets('a motor insurance certificate fills the policy and a CV is refused', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final queue = <PickedLocalFile>[
      PickedLocalFile(
        name: 'cv.pdf',
        bytes: Uint8List.fromList('%PDF-cv'.codeUnits),
      ),
      PickedLocalFile(
        name: 'policy.pdf',
        bytes: Uint8List.fromList('%PDF-policy'.codeUnits),
      ),
    ];
    var reads = 0;
    final uploads = <String>[];
    final client = MockClient((request) async {
      final path = request.url.path;
      if (path.endsWith('asset-categories')) {
        return http.Response(
          jsonEncode({
            'categories': [
              {'id': 'cat-vehicle', 'name': 'Vehicles', 'kind': 'vehicle'},
            ],
          }),
          200,
        );
      }
      if (path.endsWith('asset-document-types')) {
        return http.Response(
          jsonEncode({
            'types': [
              {
                'id': 'type-ins',
                'code': 'vehicle_insurance',
                'name': 'Motor insurance',
              },
            ],
          }),
          200,
        );
      }
      if (path.endsWith('suggest-vehicle-files')) {
        reads += 1;
        final body = latin1.decode(request.bodyBytes);
        final documents = <Map<String, Object?>>[];
        final proposals = <Map<String, Object?>>[];
        if (body.contains('filename="cv.pdf"')) {
          documents.add({
            'file_name': 'cv.pdf',
            'kind': 'cv',
            'role': 'rejected',
            'message':
                'This looks like a staff CV. It was left out of the vehicle record.',
            'status': 'PDF text read · AI not needed',
            'accepted': false,
            'pages': [1],
            'fields': [],
            'choices': [],
          });
        }
        if (body.contains('filename="policy.pdf"')) {
          documents.add({
            'file_name': 'policy.pdf',
            'kind': 'vehicle_insurance',
            'role': 'contribute',
            'message': '',
            'status': 'PDF text read · AI not needed',
            'accepted': true,
            'pages': [1],
            'fields': [],
            'choices': [],
          });
          for (final row in [
            ['insurer', 'Bahrain National Insurance'],
            ['policy_number', 'MTP-2026-1188'],
            ['insurance_issue', '2026-02-15'],
            ['insurance_expiry', '2027-01-31'],
            ['insured_party', 'Zoom Transport'],
          ]) {
            proposals.add({
              'field': row[0],
              'value': row[1],
              'file_name': 'policy.pdf',
              'page': 1,
              'kind': 'vehicle_insurance',
            });
          }
        }
        return http.Response(
          jsonEncode({
            'service': {
              'state': 'ready',
              'model': 'test-small',
              'inference': true,
              'detail': 'Local AI ready. Model test-small answered a check.',
            },
            'documents': documents,
            'proposals': proposals,
            'conflicts': [],
          }),
          200,
        );
      }
      if (request.method == 'POST' && path.endsWith('/assets')) {
        return http.Response(
          jsonEncode({'id': 'asset-9', 'version': 1}),
          200,
        );
      }
      if (request.method == 'POST' && path.endsWith('/asset-documents')) {
        return http.Response(jsonEncode({'id': 'doc-1'}), 200);
      }
      if (request.method == 'POST' && path.endsWith('/attachments')) {
        uploads.add(latin1.decode(request.bodyBytes));
        return http.Response(
          jsonEncode({
            'duplicate': false,
            'attachment': {'id': 'file-1'},
          }),
          200,
        );
      }
      return http.Response(jsonEncode({'assets': []}), 200);
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AssetsScreen(
            sales: SalesApi(
              client: client,
              baseUri: Uri.parse('http://127.0.0.1:8080/'),
            ),
            token: 'token',
            companyId: 'company',
            role: 'company_administrator',
            section: 'fleet-vehicles',
            pickFile: () async => queue.removeAt(0),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('New vehicle'));
    await tester.pumpAndSettle();
    await _tap(tester, find.byKey(const Key('vehicle-upload-documents')));
    expect(
      find.text(
        'This looks like a staff CV. It was left out of the vehicle record.',
      ),
      findsOneWidget,
    );
    expect(find.text('MTP-2026-1188'), findsNothing);
    expect(reads, 1);
    await _tap(tester, find.byKey(const Key('vehicle-upload-documents')));
    expect(find.text('MTP-2026-1188'), findsOneWidget);
    expect(find.text('Bahrain National Insurance'), findsWidgets);
    expect(find.text('policy.pdf'), findsOneWidget);
    expect(reads, 2);
    // A policy alone does not identify the vehicle; Save needs the essentials.
    await tester.enterText(_field('Fleet reference'), 'VH-9');
    await tester.enterText(_field('Vehicle name'), 'Hilux');
    await tester.enterText(_field('Plate number'), '654321');
    await tester.enterText(_field('Chassis / VIN'), 'JTDBR32E720654321');
    await tester.enterText(_field('Registered owner'), 'Zoom Transport');
    await _tap(tester, find.widgetWithText(FilledButton, 'Save'));
    expect(uploads, hasLength(1));
    expect(uploads.single, contains('filename="policy.pdf"'));
    expect(uploads.single, contains('Insurance'));
    expect(uploads.single, isNot(contains('cv.pdf')));
    expect(tester.takeException(), isNull);
  });

  testWidgets('a typed plate survives a document and a removed file clears only its own value', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final queue = <PickedLocalFile>[
      PickedLocalFile(
        name: 'licence.pdf',
        bytes: Uint8List.fromList('%PDF-licence'.codeUnits),
      ),
      PickedLocalFile(
        name: 'policy.pdf',
        bytes: Uint8List.fromList('%PDF-policy'.codeUnits),
      ),
    ];
    final client = MockClient((request) async {
      final path = request.url.path;
      if (path.endsWith('asset-categories')) {
        return http.Response(
          jsonEncode({
            'categories': [
              {'id': 'cat-vehicle', 'name': 'Vehicles', 'kind': 'vehicle'},
            ],
          }),
          200,
        );
      }
      if (path.endsWith('suggest-vehicle-files')) {
        final body = latin1.decode(request.bodyBytes);
        final proposals = <Map<String, Object?>>[];
        final documents = <Map<String, Object?>>[];
        if (body.contains('filename="licence.pdf"')) {
          documents.add({
            'file_name': 'licence.pdf',
            'kind': 'vehicle_registration',
            'role': 'contribute',
            'message': '',
            'status': 'PDF text read · AI not needed',
            'accepted': true,
            'pages': [1],
            'fields': [],
            'choices': [],
          });
          proposals.add({
            'field': 'plate_number',
            'value': '123456',
            'file_name': 'licence.pdf',
            'page': 1,
          });
          proposals.add({
            'field': 'registration_expiry',
            'value': '2027-01-14',
            'file_name': 'licence.pdf',
            'page': 1,
          });
        }
        if (body.contains('filename="policy.pdf"')) {
          documents.add({
            'file_name': 'policy.pdf',
            'kind': 'vehicle_insurance',
            'role': 'contribute',
            'message': '',
            'status': 'PDF text read · AI not needed',
            'accepted': true,
            'pages': [1],
            'fields': [],
            'choices': [],
          });
          proposals.add({
            'field': 'policy_number',
            'value': 'MTP-1',
            'file_name': 'policy.pdf',
            'page': 1,
          });
        }
        return http.Response(
          jsonEncode({
            'service': {
              'state': 'timed_out',
              'model': 'test-small',
              'detail':
                  'Local AI timed out. Model test-small did not answer in time.',
            },
            'documents': documents,
            'proposals': proposals,
            'conflicts': [],
          }),
          200,
        );
      }
      return http.Response(jsonEncode({'assets': []}), 200);
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AssetsScreen(
            sales: SalesApi(
              client: client,
              baseUri: Uri.parse('http://127.0.0.1:8080/'),
            ),
            token: 'token',
            companyId: 'company',
            role: 'company_administrator',
            section: 'fleet-vehicles',
            pickFile: () async => queue.removeAt(0),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('New vehicle'));
    await tester.pumpAndSettle();
    await tester.enterText(_field('Plate number'), '999001');
    await _tap(tester, find.byKey(const Key('vehicle-upload-documents')));
    expect(find.text('999001'), findsOneWidget);
    expect(find.text('123456'), findsNothing);
    expect(
      find.text('Local AI timed out. Model test-small did not answer in time.'),
      findsOneWidget,
    );
    expect(find.text('PDF text read · AI not needed'), findsOneWidget);
    await _tap(tester, find.byKey(const Key('vehicle-upload-documents')));
    expect(find.text('MTP-1'), findsOneWidget);
    expect(find.text('999001'), findsOneWidget);
    await _tap(tester, find.byKey(const Key('vehicle-remove-0')));
    expect(find.text('MTP-1'), findsOneWidget);
    expect(find.textContaining('2027'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a conflicting chassis and an unidentified policy are not merged silently', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final client = MockClient((request) async {
      final path = request.url.path;
      if (path.endsWith('asset-categories')) {
        return http.Response(
          jsonEncode({
            'categories': [
              {'id': 'cat-vehicle', 'name': 'Vehicles', 'kind': 'vehicle'},
            ],
          }),
          200,
        );
      }
      if (path.endsWith('suggest-vehicle-files')) {
        return http.Response(
          jsonEncode({
            'service': {
              'state': 'unavailable',
              'model': '',
              'detail':
                  'Local AI unavailable. No model answered a check on this computer.',
            },
            'documents': [
              {
                'file_name': 'other.pdf',
                'kind': 'vehicle_insurance',
                'role': 'held',
                'message': 'These documents may belong to different vehicles.',
                'status': 'PDF text read · AI not needed',
                'accepted': false,
                'pages': [1],
                'fields': [
                  {'field': 'policy_number', 'value': 'MTP-9', 'page': 1},
                ],
                'choices': [],
              },
              {
                'file_name': 'bare.pdf',
                'kind': 'vehicle_insurance',
                'role': 'confirm',
                'message':
                    'This policy has no plate or chassis. Does it belong to this vehicle?',
                'status': 'PDF text read · AI not needed',
                'accepted': true,
                'pages': [1],
                'fields': [
                  {'field': 'policy_number', 'value': 'MTP-1', 'page': 1},
                ],
                'choices': [],
              },
              {
                'file_name': 'fleet.pdf',
                'kind': 'vehicle_insurance',
                'role': 'choose',
                'message':
                    'This policy lists more than one vehicle. Choose the matching vehicle before its fields are used.',
                'status': 'OCR completed · Local AI used',
                'accepted': true,
                'pages': [1],
                'fields': [
                  {'field': 'policy_number', 'value': 'FLT-1', 'page': 1},
                ],
                'choices': [
                  {'plate': '001234', 'chassis_vin': 'JTDBR32E720123456'},
                  {'plate': '222222', 'chassis_vin': '1HGBH41JXMN109186'},
                ],
              },
            ],
            'proposals': [],
            'conflicts': [
              {
                'field': 'plate_number',
                'options': [
                  {'value': '001234', 'file_name': 'registration.pdf', 'page': 1},
                  {'value': '009999', 'file_name': 'policy.pdf', 'page': 2},
                ],
              },
            ],
          }),
          200,
        );
      }
      return http.Response(jsonEncode({'assets': []}), 200);
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AssetsScreen(
            sales: SalesApi(
              client: client,
              baseUri: Uri.parse('http://127.0.0.1:8080/'),
            ),
            token: 'token',
            companyId: 'company',
            role: 'company_administrator',
            section: 'fleet-vehicles',
            pickFile: () async => PickedLocalFile(
              name: 'batch.pdf',
              bytes: Uint8List.fromList('%PDF'.codeUnits),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('New vehicle'));
    await tester.pumpAndSettle();
    await _tap(tester, find.byKey(const Key('vehicle-upload-documents')));
    expect(
      find.text('These documents may belong to different vehicles.'),
      findsOneWidget,
    );
    expect(
      find.text(
        'This policy has no plate or chassis. Does it belong to this vehicle?',
      ),
      findsOneWidget,
    );
    expect(find.text('MTP-1'), findsNothing);
    expect(find.text('OCR completed · Local AI used'), findsOneWidget);
    await _tap(tester, find.byKey(const Key('vehicle-use-doc-1')));
    expect(find.text('MTP-1'), findsOneWidget);
    await _tap(tester, find.byKey(const Key('vehicle-choice-2-0')));
    expect(find.text('001234'), findsWidgets);
    expect(find.text('MTP-1'), findsOneWidget);
    expect(
      find.text('Plate number has two printed values. Choose one.'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('a failed attachment does not create a second vehicle on retry', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    var assetPosts = 0;
    var assetPuts = 0;
    var uploads = 0;
    var journals = 0;
    final client = MockClient((request) async {
      final path = request.url.path;
      if (path.contains('journal')) {
        journals += 1;
      }
      if (path.endsWith('asset-categories')) {
        return http.Response(
          jsonEncode({
            'categories': [
              {'id': 'cat-vehicle', 'name': 'Vehicles', 'kind': 'vehicle'},
            ],
          }),
          200,
        );
      }
      if (path.endsWith('asset-document-types')) {
        return http.Response(
          jsonEncode({
            'types': [
              {
                'id': 'type-reg',
                'code': 'vehicle_registration',
                'name': 'Vehicle registration',
              },
            ],
          }),
          200,
        );
      }
      if (path.endsWith('suggest-vehicle-files')) {
        return http.Response(
          jsonEncode({
            'service': {
              'state': 'unavailable',
              'model': '',
              'detail':
                  'Local AI unavailable. No model answered a check on this computer.',
            },
            'documents': [
              {
                'file_name': 'licence.pdf',
                'kind': 'vehicle_registration',
                'role': 'contribute',
                'message': '',
                'status': 'PDF text read · AI not needed',
                'accepted': true,
                'pages': [1],
                'fields': [],
                'choices': [],
              },
            ],
            'proposals': [
              {
                'field': 'plate_number',
                'value': '123456',
                'file_name': 'licence.pdf',
                'page': 1,
              },
              {
                'field': 'registration_expiry',
                'value': '2027-01-14',
                'file_name': 'licence.pdf',
                'page': 1,
              },
            ],
            'conflicts': [],
          }),
          200,
        );
      }
      if (request.method == 'POST' && path.endsWith('/assets')) {
        assetPosts += 1;
        return http.Response(
          jsonEncode({'id': 'asset-9', 'version': 1}),
          200,
        );
      }
      if (request.method == 'PUT' && path.contains('/assets/')) {
        assetPuts += 1;
        return http.Response(
          jsonEncode({'id': 'asset-9', 'version': 2}),
          200,
        );
      }
      if (request.method == 'POST' && path.endsWith('/asset-documents')) {
        return http.Response(jsonEncode({'id': 'doc-1'}), 200);
      }
      if (request.method == 'POST' && path.endsWith('/attachments')) {
        uploads += 1;
        if (uploads == 1) {
          return http.Response(
            jsonEncode({'message': 'The file could not be stored.'}),
            500,
          );
        }
        return http.Response(
          jsonEncode({
            'duplicate': false,
            'attachment': {'id': 'file-1'},
          }),
          200,
        );
      }
      return http.Response(jsonEncode({'assets': []}), 200);
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AssetsScreen(
            sales: SalesApi(
              client: client,
              baseUri: Uri.parse('http://127.0.0.1:8080/'),
            ),
            token: 'token',
            companyId: 'company',
            role: 'company_administrator',
            section: 'fleet-vehicles',
            pickFile: () async => PickedLocalFile(
              name: 'licence.pdf',
              bytes: Uint8List.fromList('%PDF-licence'.codeUnits),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('New vehicle'));
    await tester.pumpAndSettle();
    await tester.enterText(_field('Fleet reference'), 'VH-9');
    await _tap(tester, find.byKey(const Key('vehicle-upload-documents')));
    await tester.enterText(_field('Vehicle name'), 'Hilux');
    await tester.enterText(_field('Chassis / VIN'), 'JTDBR32E720123456');
    await tester.enterText(_field('Registered owner'), 'Zoom Transport');
    await _tap(tester, find.widgetWithText(FilledButton, 'Save'));
    expect(find.text('123456'), findsOneWidget);
    expect(assetPosts, 1);
    expect(uploads, 1);
    await _tap(tester, find.widgetWithText(FilledButton, 'Save'));
    expect(assetPosts, 1);
    expect(assetPuts, 1);
    expect(uploads, 2);
    expect(journals, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a viewer can download a vehicle file but cannot add one', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final client = MockClient((request) async {
      if (request.url.path.endsWith('/attachments')) {
        return http.Response(
          jsonEncode({
            'attachments': [
              {
                'id': 'file-1',
                'file_name': 'cv.docx',
                'description': 'Vehicle document',
              },
            ],
          }),
          200,
        );
      }
      if (request.url.path.endsWith('/assets/asset-1')) {
        return http.Response(
          jsonEncode({
            'id': 'asset-1',
            'reference': 'VH-1',
            'name': 'Hilux',
            'status': 'available',
            'category_kind': 'vehicle',
            'vehicle': {'plate_number': ''},
          }),
          200,
        );
      }
      return http.Response(
        jsonEncode({
          'assets': [
            {
              'id': 'asset-1',
              'reference': 'VH-1',
              'name': 'Hilux',
              'status': 'available',
            },
          ],
        }),
        200,
      );
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AssetsScreen(
            sales: SalesApi(
              client: client,
              baseUri: Uri.parse('http://127.0.0.1:8080/'),
            ),
            token: 'token',
            companyId: 'company',
            role: 'viewer',
            section: 'fleet-vehicles',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('New vehicle'), findsNothing);
    await tester.tap(find.text('VH-1'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ChoiceChip, 'Vehicle'));
    await tester.pumpAndSettle();
    expect(find.text('Vehicle document · cv.docx'), findsOneWidget);
    expect(find.byKey(const Key('vehicle-download-file-1')), findsOneWidget);
    expect(find.text('Edit'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('one picker selection sends both vehicle files to the batch reader', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    var reads = 0;
    String body = '';
    final client = MockClient((request) async {
      final path = request.url.path;
      if (path.endsWith('asset-categories')) {
        return http.Response(
          jsonEncode({
            'categories': [
              {'id': 'cat-vehicle', 'name': 'Vehicles', 'kind': 'vehicle'},
            ],
          }),
          200,
        );
      }
      if (path.endsWith('suggest-vehicle-files')) {
        reads += 1;
        body = latin1.decode(request.bodyBytes);
        expect(path.contains('suggest-file'), isFalse);
        return http.Response(
          jsonEncode({
            'service': {
              'state': 'unavailable',
              'model': '',
              'inference': false,
              'detail':
                  'Local AI unavailable. No model answered a check on this computer.',
            },
            'documents': [
              {
                'file_name': 'dummy-vehicle-registration.pdf',
                'kind': 'vehicle_registration',
                'role': 'contribute',
                'message': '',
                'status': 'PDF text read · AI not needed',
                'accepted': true,
                'pages': [1],
                'fields': [
                  {'field': 'plate_number', 'value': '001234', 'page': 1},
                ],
                'choices': [],
              },
              {
                'file_name': 'dummy-motor-insurance.pdf',
                'kind': 'vehicle_insurance',
                'role': 'contribute',
                'message': '',
                'status': 'PDF text read · AI not needed',
                'accepted': true,
                'pages': [1],
                'fields': [
                  {'field': 'policy_number', 'value': 'MTP-2026-1188', 'page': 1},
                ],
                'choices': [],
              },
            ],
            'proposals': [
              {
                'field': 'plate_number',
                'value': '001234',
                'file_name': 'dummy-vehicle-registration.pdf',
                'page': 1,
              },
              {
                'field': 'registration_expiry',
                'value': '2027-01-14',
                'file_name': 'dummy-vehicle-registration.pdf',
                'page': 1,
              },
              {
                'field': 'policy_number',
                'value': 'MTP-2026-1188',
                'file_name': 'dummy-motor-insurance.pdf',
                'page': 1,
              },
              {
                'field': 'insurance_expiry',
                'value': '2027-01-31',
                'file_name': 'dummy-motor-insurance.pdf',
                'page': 1,
              },
            ],
            'conflicts': [],
          }),
          200,
        );
      }
      return http.Response(jsonEncode({'assets': []}), 200);
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AssetsScreen(
            sales: SalesApi(
              client: client,
              baseUri: Uri.parse('http://127.0.0.1:8080/'),
            ),
            token: 'token',
            companyId: 'company',
            role: 'company_administrator',
            section: 'fleet-vehicles',
            pickFiles: () async => [
              PickedLocalFile(
                name: 'dummy-vehicle-registration.pdf',
                bytes: Uint8List.fromList('%PDF-reg'.codeUnits),
              ),
              PickedLocalFile(
                name: 'dummy-motor-insurance.pdf',
                bytes: Uint8List.fromList('%PDF-ins'.codeUnits),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('New vehicle'));
    await tester.pumpAndSettle();
    expect(find.text('Upload registration'), findsNothing);
    expect(find.text('Upload insurance'), findsNothing);
    await _tap(tester, find.byKey(const Key('vehicle-upload-documents')));
    expect(reads, 1);
    expect(body, contains('filename="dummy-vehicle-registration.pdf"'));
    expect(body, contains('filename="dummy-motor-insurance.pdf"'));
    expect(body, isNot(contains('suggest-file')));
    expect(find.text('001234'), findsOneWidget);
    expect(find.text('MTP-2026-1188'), findsOneWidget);
    expect(find.text('14/01/2027'), findsWidgets);
    expect(find.text('31/01/2027'), findsWidgets);
    expect(find.textContaining('2027-01-14'), findsOneWidget);
    expect(find.textContaining('2027-01-31'), findsOneWidget);
    expect(find.text('Read'), findsNWidgets(2));
    expect(tester.takeException(), isNull);
  });

  testWidgets('categories can be added without opening vehicles', (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    String? posted;
    final client = MockClient((request) async {
      if (request.method == 'POST' && request.url.path.endsWith('asset-categories')) {
        posted = request.body;
        return http.Response(jsonEncode({'id': 'cat-new'}), 200);
      }
      if (request.url.path.endsWith('asset-categories')) {
        return http.Response(
          jsonEncode({
            'categories': [
              {
                'id': 'cat-computers',
                'code': 'computers',
                'name': 'Computers',
                'kind': 'computer',
                'shared_use': false,
                'active': true,
              },
            ],
          }),
          200,
        );
      }
      return http.Response(jsonEncode({'assets': []}), 200);
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AssetsScreen(
            sales: SalesApi(
              client: client,
              baseUri: Uri.parse('http://127.0.0.1:8080/'),
            ),
            token: 'token',
            companyId: 'company',
            role: 'company_administrator',
            section: 'fleet-categories',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Computers'), findsOneWidget);
    expect(find.text('New vehicle'), findsNothing);
    await tester.enterText(find.byKey(const Key('fleet-category-code')), 'printers');
    await tester.enterText(find.byKey(const Key('fleet-category-name')), 'Printers');
    await tester.tap(find.byKey(const Key('fleet-category-save')));
    await tester.pumpAndSettle();
    expect(posted, contains('printers'));
    expect(posted, contains('Printers'));
    expect(tester.takeException(), isNull);
  });
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  final topLeft = tester.getTopLeft(finder);
  final size = tester.getSize(finder);
  final center = topLeft + Offset(size.width / 2, size.height / 2);
  final view = tester.view.physicalSize / tester.view.devicePixelRatio;
  final visible =
      center.dx >= 0 &&
      center.dy >= 0 &&
      center.dx < view.width &&
      center.dy < view.height;
  if (!visible) {
    await tester.scrollUntilVisible(
      finder,
      240,
      scrollable: find
          .descendant(
            of: find.byType(AlertDialog),
            matching: find.byType(Scrollable),
          )
          .first,
    );
  }
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Finder _field(String label) {
  return find.byWidgetPredicate(
    (widget) => widget is TextField && widget.decoration?.labelText == label,
  );
}
