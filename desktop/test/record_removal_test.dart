import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zoom_accounting/ledger_api.dart';
import 'package:zoom_accounting/record_removal.dart';
import 'package:zoom_accounting/ui/zoom_list_view.dart';
import 'package:zoom_accounting/zoom_design.dart';

void main() {
  testWidgets('confirms, cancels, reports a dependency, and refreshes', (
    tester,
  ) async {
    var refreshed = 0;
    String? appliedAction;
    await tester.pumpWidget(
      MaterialApp(
        theme: zoomTheme(),
        home: Scaffold(
          body: Builder(
            builder: (context) => ZoomListView<Map<String, String>>(
              columns: [
                ZoomColumn(
                  id: 'name',
                  label: 'Name',
                  text: (row) => row['name']!,
                ),
              ],
              rows: const [
                {'id': 'draft', 'name': 'Draft invoice'},
                {'id': 'used', 'name': 'Used party'},
              ],
              rowKey: (row) => row['id']!,
              rowActions: (row) => [
                ZoomRowAction(
                  label: row['id'] == 'draft' ? 'Delete draft' : 'Archive contact',
                  onSelected: () => confirmRecordRemoval(
                    context: context,
                    post: (path, body) async {
                      if (path.endsWith('preview')) {
                        final ids = body['ids'] as List;
                        if (ids.contains('used')) {
                          return {
                            'eligible': 0,
                            'blocked': 1,
                            'items': [
                              {
                                'id': 'used',
                                'reference': 'Used party',
                                'action': 'archive',
                                'label': 'Archive contact',
                                'allowed': false,
                                'explanation':
                                    'This party has an invoice, so it cannot be deleted.',
                                'dependencies': 'Invoices: INV-1',
                              },
                            ],
                          };
                        }
                        return {
                          'eligible': 1,
                          'blocked': 0,
                          'items': [
                            {
                              'id': 'draft',
                              'reference': 'Draft invoice',
                              'action': 'cancel',
                              'label': 'Delete draft',
                              'allowed': true,
                              'explanation':
                                  'Cancel draft Draft invoice. The number is not reused.',
                            },
                          ],
                        };
                      }
                      appliedAction = body['action'] as String;
                      return {
                        'results': [
                          {
                            'id': 'draft',
                            'status': 'done',
                            'reference': 'Draft invoice',
                            'message': 'Draft invoice cancelled.',
                          },
                        ],
                      };
                    },
                    kind: 'sales_invoice',
                    ids: [row['id']!],
                    onFinished: () async {
                      refreshed += 1;
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.byKey(const Key('row-actions-used')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Archive contact'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('record-removal-dialog')), findsOneWidget);
    expect(find.textContaining('cannot be deleted'), findsOneWidget);
    expect(find.textContaining('Invoices: INV-1'), findsOneWidget);
    expect(tester.widget<TextButton>(find.byKey(const Key('record-removal-confirm'))).onPressed, isNull);
    await tester.tap(find.byKey(const Key('record-removal-cancel')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('record-removal-dialog')), findsNothing);
    expect(refreshed, 0);

    await tester.tap(find.byKey(const Key('row-actions-draft')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete draft'));
    await tester.pumpAndSettle();
    expect(find.textContaining('1 eligible, 0 blocked'), findsOneWidget);
    await tester.tap(find.byKey(const Key('record-removal-confirm')));
    await tester.pumpAndSettle();
    expect(find.textContaining('Draft invoice cancelled.'), findsOneWidget);
    expect(appliedAction, 'cancel');
    expect(refreshed, 1);
  });

  testWidgets('a dependency error from the server stays on the dialog', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => confirmRecordRemoval(
              context: context,
              post: (path, body) async {
                throw const LedgerException('This invoice was posted before it could be deleted.');
              },
              kind: 'sales_invoice',
              ids: const ['one'],
              onFinished: () async {},
            ),
            child: const Text('Open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('record-removal-error')), findsOneWidget);
    expect(find.textContaining('posted before it could be deleted'), findsOneWidget);
  });
}
