import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zoom_accounting/document_marks_panel.dart';
import 'package:zoom_accounting/ledger_api.dart';
import 'package:zoom_accounting/local_files.dart';

void main() {
  testWidgets('settings can add a second named stamp after the first', (
    tester,
  ) async {
    final marks = <Map<String, dynamic>>[];
    final png = Uint8List.fromList([
      137,
      80,
      78,
      71,
      13,
      10,
      26,
      10,
      0,
      0,
      0,
      13,
      73,
      72,
      68,
      82,
      0,
      0,
      0,
      1,
      0,
      0,
      0,
      1,
      8,
      6,
      0,
      0,
      0,
      31,
      21,
      196,
      137,
      0,
      0,
      0,
      13,
      73,
      68,
      65,
      84,
      120,
      156,
      99,
      252,
      207,
      192,
      80,
      15,
      0,
      4,
      133,
      1,
      128,
      132,
      169,
      140,
      33,
      0,
      0,
      0,
      0,
      73,
      69,
      78,
      68,
      174,
      66,
      96,
      130,
    ]);
    var uploads = 0;
    final client = MockClient((request) async {
      final path = request.url.path;
      if (request.method == 'GET' && path.endsWith('/document-marks')) {
        return http.Response(jsonEncode({'marks': marks}), 200);
      }
      if (request.method == 'GET' && path.endsWith('/document-appearance')) {
        return http.Response(
          jsonEncode({
            'logo_key': 'group',
            'logo_asset': 'assets/logos/logo-zoom-group-of-companies.svg',
            'default_stamp_mark_id': null,
            'default_signature_mark_id': null,
          }),
          200,
        );
      }
      if (request.method == 'POST' && path.endsWith('/document-marks')) {
        uploads += 1;
        final mark = {
          'id': 'mark-$uploads',
          'name': uploads == 1 ? 'Company Stamp' : 'Accounts Stamp',
          'kind': 'stamp',
          'current_version_id': 'version-$uploads',
          'archived': false,
        };
        marks.add(mark);
        return http.Response(jsonEncode({'mark': mark}), 200);
      }
      if (path.contains('/document-mark-versions/')) {
        return http.Response.bytes(
          png,
          200,
          headers: {'content-type': 'image/png'},
        );
      }
      return http.Response('{}', 404);
    });
    var pick = 0;
    await tester.binding.setSurfaceSize(const Size(1200, 1600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: DocumentMarksPanel(
              ledger: LedgerApi(
                client: client,
                baseUri: Uri.parse('http://127.0.0.1:8080'),
              ),
              token: 'token',
              companyId: 'company',
              canManage: true,
              pickImage: () async {
                pick += 1;
                return PickedLocalFile(name: 'stamp.png', bytes: png);
              },
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('No stamps or signatures yet.'), findsOneWidget);

    await tester.enterText(find.byKey(const Key('mark-name')), 'Company Stamp');
    await tester.tap(find.text('Add image'));
    await tester.pumpAndSettle();
    expect(find.text('Company Stamp'), findsWidgets);

    await tester.enterText(
      find.byKey(const Key('mark-name')),
      'Accounts Stamp',
    );
    await tester.tap(find.text('Add image'));
    await tester.pumpAndSettle();

    expect(find.text('Company Stamp'), findsWidgets);
    expect(find.text('Accounts Stamp'), findsWidgets);
    expect(uploads, 2);
    expect(pick, 2);
    expect(tester.takeException(), isNull);
  });
}
