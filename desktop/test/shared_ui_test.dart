import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zoom_accounting/ui/list_memory.dart';
import 'package:zoom_accounting/ui/zoom_control_panel.dart';
import 'package:zoom_accounting/ui/zoom_list_view.dart';
import 'package:zoom_accounting/ui/zoom_record_form.dart';
import 'package:zoom_accounting/zoom_design.dart';

Widget _app(Widget child, {Size size = const Size(1440, 900)}) {
  return MaterialApp(
    theme: zoomTheme(),
    home: MediaQuery(
      data: MediaQueryData(size: size),
      child: Scaffold(body: SingleChildScrollView(child: child)),
    ),
  );
}

final _columns = <ZoomColumn<Map<String, String>>>[
  ZoomColumn(
    id: 'number',
    label: 'Number',
    text: (row) => row['number']!,
    sortable: true,
  ),
  ZoomColumn(id: 'party', label: 'Customer', text: (row) => row['party']!),
  ZoomColumn(
    id: 'total',
    label: 'Total',
    text: (row) => row['total']!,
    numeric: true,
  ),
  ZoomColumn(
    id: 'note',
    label: 'Note',
    text: (row) => row['note'] ?? '',
    optional: true,
    hiddenByDefault: true,
  ),
];

void main() {
  testWidgets('search chips can be removed and search is submitted', (
    tester,
  ) async {
    String? searched;
    var removed = false;
    await tester.pumpWidget(
      _app(
        ZoomControlPanel(
          crumbs: const [ZoomCrumb('Sales'), ZoomCrumb('Customer invoices')],
          primaryLabel: 'New',
          onPrimary: () {},
          onRefresh: () {},
          search: ZoomSearchBar(
            onSearch: (value) => searched = value,
            facets: [
              ZoomFacet(
                label: 'Status',
                value: 'Overdue',
                onRemove: () => removed = true,
              ),
            ],
            filters: const [
              ZoomMenuOption(id: 'overdue', label: 'Overdue', selected: true),
            ],
            onFilter: (_) {},
          ),
          pager: const ZoomPager(first: 1, last: 25, total: 132),
        ),
      ),
    );
    expect(find.text('Customer invoices'), findsOneWidget);
    expect(find.text('1-25 / 132'), findsOneWidget);
    expect(find.byKey(const Key('control-refresh')), findsOneWidget);
    await tester.tap(find.byTooltip('Remove Status'));
    expect(removed, isTrue);
    await tester.enterText(find.byKey(const Key('search-input')), 'INV-7');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    expect(searched, 'INV-7');
  });

  testWidgets('list shows server totals, empty, and error states', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        ZoomListView<Map<String, String>>(
          columns: _columns,
          rows: const [
            {
              'number': 'INV-1',
              'party': 'A very long customer name that should not overflow the row at all',
              'total': '99999999999999999.999',
            },
          ],
          totals: const {'total': '99999999999999999.999'},
          rowKey: (row) => row['number']!,
          onOpen: (_) {},
        ),
      ),
    );
    expect(find.byKey(const Key('list-totals')), findsOneWidget);
    expect(find.text('Note'), findsNothing);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(
      _app(
        ZoomListView<Map<String, String>>(
          columns: _columns,
          rows: const [],
          empty: 'No invoices match.',
          emptyHint: 'Remove a filter to see more.',
        ),
      ),
    );
    expect(find.text('No invoices match.'), findsOneWidget);

    var retried = false;
    await tester.pumpWidget(
      _app(
        ZoomListView<Map<String, String>>(
          columns: _columns,
          rows: const [],
          error: 'Could not load invoices.',
          onRetry: () => retried = true,
        ),
      ),
    );
    await tester.tap(find.text('Retry'));
    expect(retried, isTrue);
  });

  testWidgets(
    'selection appears only with a bulk action and sorting calls back',
    (tester) async {
      var selected = <String>{};
      String? sorted;
      await tester.pumpWidget(
        StatefulBuilder(
          builder: (context, setState) => _app(
            ZoomListView<Map<String, String>>(
              columns: _columns,
              rows: const [
                {'number': 'INV-1', 'party': 'A', 'total': '1.000'},
                {'number': 'INV-2', 'party': 'B', 'total': '2.000'},
              ],
              rowKey: (row) => row['number']!,
              bulkActions: [ZoomBulkAction('Export', (_) {})],
              selected: selected,
              onSelectionChanged: (next) => setState(() => selected = next),
              onSort: (column) => sorted = column,
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const Key('select-all')));
      await tester.pump();
      expect(selected, {'INV-1', 'INV-2'});
      expect(find.text('2 selected'), findsOneWidget);
      await tester.tap(find.byKey(const Key('sort-number')));
      expect(sorted, 'number');
    },
  );

  testWidgets('narrow list is drawn as cards without overflow', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      _app(
        ZoomListView<Map<String, String>>(
          columns: _columns,
          rows: const [
            {
              'number': 'ZGC-EVN-INV-2026-000001',
              'party': 'Very long customer trading name WLL',
              'total': '1234567.890',
            },
          ],
          totals: const {'total': '1234567.890'},
        ),
        size: const Size(390, 844),
      ),
    );
    expect(find.byKey(const Key('list-header')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('status bar marks the current state and tabs switch', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        Column(
          children: [
            const ZoomStatusBar(
              states: [
                ZoomWorkflowState('draft', 'Draft'),
                ZoomWorkflowState('issued', 'Posted'),
              ],
              current: 'issued',
            ),
            ZoomFormTabs(
              tabs: [
                ZoomFormTab('Invoice lines', (_) => const Text('lines body')),
                ZoomFormTab('Other info', (_) => const Text('other body')),
              ],
            ),
          ],
        ),
      ),
    );
    expect(find.bySemanticsLabel('Posted, current'), findsOneWidget);
    expect(find.text('lines body'), findsOneWidget);
    await tester.tap(find.byKey(const Key('tab-Other info')));
    await tester.pump();
    expect(find.text('other body'), findsOneWidget);
  });

  test('an older load cannot replace a newer one', () {
    final loads = LoadGeneration();
    final first = loads.begin();
    final second = loads.begin();
    expect(loads.current(first), isFalse);
    expect(loads.current(second), isTrue);
  });
}
