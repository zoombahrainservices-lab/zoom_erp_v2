import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zoom_accounting/attachments_panel.dart';
import 'package:zoom_accounting/sales_api.dart';

void main() {
  testWidgets('upload progress, preview, and proof link stay off the ledger', (
    tester,
  ) async {
    final seen = <String>[];
    var linked = false;
    final client = MockClient((request) async {
      seen.add('${request.method} ${request.url.path}');
      if (request.url.path.endsWith('/attachments') &&
          request.method == 'GET') {
        return http.Response(
          jsonEncode({
            'attachments': [
              {
                'id': 'proof-1',
                'file_name': 'proof.png',
                'content_type': 'image/png',
                'byte_size': 4,
                'category': 'payment_proof',
                'availability': 'available',
                'review_status': 'pending',
                'created_at': '2026-11-04',
                'uploader': 'accountant',
                'storage_mode': 'filesystem',
                if (linked) 'linked_receipt_number': 'RCT-1',
              },
            ],
          }),
          200,
        );
      }
      if (request.method == 'POST' &&
          request.url.path.endsWith('/attachments')) {
        return Future<http.Response>.delayed(
          const Duration(milliseconds: 40),
          () => http.Response(
            jsonEncode({
              'duplicate': false,
              'attachment': {'id': 'proof-1', 'file_name': 'proof.png'},
            }),
            200,
          ),
        );
      }
      if (request.url.path.endsWith('/content')) {
        return http.Response.bytes(Uint8List.fromList([1, 2, 3, 4]), 200);
      }
      if (request.url.path.endsWith('/link')) {
        linked = true;
        return http.Response(
          jsonEncode({
            'id': 'proof-1',
            'linked_receipt_number': 'RCT-1',
            'category': 'payment_proof',
            'availability': 'available',
            'file_name': 'proof.png',
            'content_type': 'image/png',
            'byte_size': 4,
            'review_status': 'pending',
            'created_at': '2026-11-04',
            'uploader': 'accountant',
            'storage_mode': 'filesystem',
          }),
          200,
        );
      }
      return http.Response(jsonEncode({'error': 'not_found'}), 404);
    });
    final sales = SalesApi(
      client: client,
      baseUri: Uri.parse('http://127.0.0.1:8080'),
    );
    Uint8List? previewed;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: AttachmentsPanel(
              sales: sales,
              token: 'token',
              companyId: 'company',
              sourceKind: 'customer-invoices',
              sourceId: 'invoice-1',
              canWrite: true,
              canManage: false,
              customerId: 'customer-1',
              receipts: const [
                {
                  'id': 'receipt-1',
                  'document_number': 'RCT-1',
                  'amount': '100.000',
                  'state': 'posted',
                  'organization_id': 'customer-1',
                },
              ],
              pickFile: () async => PickedProof(
                name: 'proof.png',
                bytes: Uint8List.fromList([1, 2, 3, 4]),
              ),
              previewBuilder: (bytes, _) {
                previewed = bytes;
                return const Text('proof-preview');
              },
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('proof.png'), findsOneWidget);
    expect(
      find.textContaining('does not mark the invoice paid'),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const Key('attach-document')));
    await tester.pump();
    await tester.pump();
    expect(find.byKey(const Key('attachment-progress')), findsOneWidget);
    await tester.pumpAndSettle();
    expect(seen.any((call) => call.contains('/receipts')), isFalse);

    final preview = find.byKey(const Key('preview-proof-1')).first;
    await tester.ensureVisible(preview);
    await tester.tap(preview);
    await tester.pumpAndSettle();
    expect(find.text('proof-preview'), findsOneWidget);
    expect(previewed, isNotNull);

    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('proof-receipt')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('proof-receipt')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('RCT-1 100.000').last);
    await tester.tap(find.text('RCT-1 100.000').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('proof-link')));
    await tester.pumpAndSettle();
    expect(find.textContaining('Linked receipt RCT-1'), findsOneWidget);
    expect(seen.where((call) => call.endsWith('/link')), isNotEmpty);
    expect(seen.where((call) => call.contains('/receipts')), isEmpty);
  });

  testWidgets('a rejected upload can be retried', (tester) async {
    var uploads = 0;
    final client = MockClient((request) async {
      if (request.method == 'GET') {
        return http.Response(jsonEncode({'attachments': []}), 200);
      }
      uploads += 1;
      if (uploads == 1) {
        return http.Response(
          jsonEncode({
            'error': 'attachment_content',
            'message':
                'The file is empty, malformed, or not a PDF, JPEG, or PNG.',
          }),
          422,
        );
      }
      return http.Response(
        jsonEncode({
          'duplicate': false,
          'attachment': {'id': 'proof-2'},
        }),
        200,
      );
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: AttachmentsPanel(
              sales: SalesApi(
                client: client,
                baseUri: Uri.parse('http://127.0.0.1:8080'),
              ),
              token: 'token',
              companyId: 'company',
              sourceKind: 'customer-invoices',
              sourceId: 'invoice-1',
              canWrite: true,
              canManage: true,
              pickFile: () async => PickedProof(
                name: 'proof.pdf',
                bytes: Uint8List.fromList(const [1]),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('attach-document')));
    await tester.pumpAndSettle();
    expect(find.textContaining('malformed'), findsOneWidget);
    await tester.tap(find.byKey(const Key('attachment-retry')));
    await tester.pumpAndSettle();
    expect(find.textContaining('Attachment saved'), findsOneWidget);
    expect(uploads, 2);
  });

  testWidgets('a vehicle attachment is not offered as a supplier receipt', (
    tester,
  ) async {
    final client = MockClient((request) async {
      return http.Response(jsonEncode({'attachments': []}), 200);
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: AttachmentsPanel(
              sales: SalesApi(
                client: client,
                baseUri: Uri.parse('http://127.0.0.1:8080'),
              ),
              token: 'token',
              companyId: 'company',
              sourceKind: 'assets',
              sourceId: 'asset-1',
              canWrite: true,
              canManage: false,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Supporting document'), findsOneWidget);
    expect(find.text('Supplier receipt'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
