import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

import 'ui/zoom_shadcn.dart';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'date_fields.dart';
import 'staff_centre.dart';
import 'field_error.dart';
import 'ledger_page.dart';
import 'record_api.dart';
import 'sales_api.dart';
import 'ui/record_panel.dart';
import 'ui/zoom_control_panel.dart';
import 'ui/zoom_kanban.dart';
import 'ui/zoom_list_view.dart';
import 'ui/zoom_record_form.dart';
import 'zoom_design.dart';

void _noop() {}

/// Answers the record panel sample from memory so the design page never
/// reaches the server.
RecordApi _sampleRecordApi() {
  final notes = <Map<String, Object?>>[
    {
      'id': 'note-1',
      'body':
          'Sample note: customer asked for the delivery date on the invoice.',
      'author': {'id': 'u1', 'username': 'sample.user'},
      'created_at': '2026-10-21T09:15:00Z',
    },
  ];
  final client = MockClient((request) async {
    final path = request.url.path;
    Map<String, Object?> body = const {};
    if (path.endsWith('/notes') && request.method == 'POST') {
      final sent = jsonDecode(request.body) as Map<String, dynamic>;
      final note = {
        'id': 'note-${notes.length + 1}',
        'body': sent['body'],
        'author': {'id': 'u1', 'username': 'sample.user'},
        'created_at': DateTime.now().toUtc().toIso8601String(),
      };
      notes.insert(0, note);
      body = note;
    } else if (path.endsWith('/notes')) {
      body = {'notes': notes};
    } else if (path.endsWith('/activities')) {
      body = {
        'activities': [
          {
            'id': 'activity-1',
            'summary': 'Sample follow-up on payment',
            'note': '',
            'due_date': '2026-10-25',
            'state': 'open',
            'assigned_to': {'id': 'u1', 'username': 'sample.user'},
          },
        ],
      };
    } else if (path.endsWith('/history')) {
      body = {
        'events': [
          {
            'event_type': 'sales_invoice_issued',
            'actor': {'id': 'u1', 'username': 'sample.user'},
            'occurred_at': '2026-10-20T08:00:00Z',
            'outcome': 'success',
            'detail': 'SAMPLE-INV-0004',
          },
        ],
      };
    } else if (path.endsWith('/people')) {
      body = {
        'people': [
          {'id': 'u1', 'username': 'sample.user', 'role': 'accountant'},
        ],
      };
    } else {
      return http.Response(jsonEncode({'error': 'sample_only'}), 409);
    }
    return http.Response(jsonEncode(body), 200);
  });
  return RecordApi(
    SalesApi(client: client, baseUri: Uri.parse('http://sample.invalid')),
  );
}

/// Live sample of the controls every screen should use. Everything below is
/// drawn by the production widgets with sample data held on this page only.
class DesignScreen extends StatefulWidget {
  const DesignScreen({super.key});

  @override
  State<DesignScreen> createState() => _DesignScreenState();
}

class _SampleInvoice {
  const _SampleInvoice(
    this.number,
    this.customer,
    this.date,
    this.due,
    this.total,
    this.open,
    this.state,
  );

  final String number;
  final String customer;
  final String date;
  final String due;
  final String total;
  final String open;
  final String state;
}

const _invoices = [
  _SampleInvoice(
    'SAMPLE-INV-0001',
    'Harbour Trading WLL',
    '2026-09-02',
    '2026-10-02',
    '1,250.000',
    '0.000',
    'paid',
  ),
  _SampleInvoice(
    'SAMPLE-INV-0002',
    'Gulf Lines Logistics',
    '2026-09-15',
    '2026-10-15',
    '880.500',
    '880.500',
    'overdue',
  ),
  _SampleInvoice(
    'SAMPLE-INV-0003',
    'Harbour Trading WLL',
    '2026-10-01',
    '2026-10-31',
    '2,400.000',
    '1,400.000',
    'part_paid',
  ),
  _SampleInvoice(
    'SAMPLE-INV-0004',
    'Pearl Interiors',
    '2026-10-20',
    '',
    '315.750',
    '315.750',
    'no_due_date',
  ),
  _SampleInvoice(
    'SAMPLE-INV-0005',
    'Gulf Lines Logistics',
    '2026-11-01',
    '2026-12-01',
    '4,120.000',
    '4,120.000',
    'unpaid',
  ),
  _SampleInvoice(
    'SAMPLE-INV-0006',
    'Pearl Interiors',
    '2026-11-05',
    '',
    '96.000',
    '96.000',
    'draft',
  ),
];

const _filters = {
  'overdue': 'Overdue',
  'unpaid': 'Not fully paid',
  'paid': 'Paid',
  'no_due_date': 'No due date',
};

class _DesignScreenState extends State<DesignScreen> {
  static const _pageSize = 4;

  final _sampleRecords = _sampleRecordApi();
  var _area = 'Bills';
  var _search = '';
  final _active = <String>{};
  String? _groupBy;
  String? _sort;
  var _ascending = true;
  var _page = 0;
  var _listState = 'Rows';
  var _refreshing = false;
  var _selected = <String>{};
  String? _selectionNote;
  final _saved = <String, Set<String>>{
    'Overdue only': {'overdue'},
  };
  var _record = 2;
  var _reference = '';
  var _savedReference = '';
  String? _recordNote;
  Timer? _refreshTimer;

  @override
  void dispose() {
    _refreshTimer?.cancel();
    super.dispose();
  }

  bool _matches(_SampleInvoice row) {
    final term = _search.trim().toLowerCase();
    if (term.isNotEmpty &&
        !row.number.toLowerCase().contains(term) &&
        !row.customer.toLowerCase().contains(term)) {
      return false;
    }
    if (_active.isEmpty) {
      return true;
    }
    return _active.any(
      (filter) => switch (filter) {
        'unpaid' => row.open != '0.000' && row.state != 'draft',
        _ => row.state == filter,
      },
    );
  }

  List<_SampleInvoice> get _rows {
    final rows = _invoices.where(_matches).toList();
    final sort = _sort;
    if (sort != null) {
      String key(_SampleInvoice row) => switch (sort) {
        'customer' => row.customer,
        'date' => row.date,
        _ => row.number,
      };
      rows.sort(
        (a, b) =>
            _ascending ? key(a).compareTo(key(b)) : key(b).compareTo(key(a)),
      );
    }
    return rows;
  }

  void _refresh() {
    setState(() => _refreshing = true);
    _refreshTimer?.cancel();
    _refreshTimer = Timer(const Duration(milliseconds: 600), () {
      if (mounted) {
        setState(() => _refreshing = false);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return LedgerPage(
      title: 'Design',
      embedded: true,
      children: [
        const ZoomNotice(
          'Sample data — design page only. Nothing on this page is saved or sent to the server.',
          key: Key('design-sample-banner'),
          tone: ZoomTone.warning,
        ),
        const SizedBox(height: ZoomSpace.section),
        ZoomSection(
          title: 'shadcn controls',
          note: 'shadcn_ui 0.60. These sit on the Zoom theme. Tables that sort and page stay on ZoomTable.',
          child: ShadTheme(
            data: zoomShadTheme(),
            child: const Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: ZoomSpace.button,
                  runSpacing: ZoomSpace.button,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    ShadButton(onPressed: _noop, child: Text('Save')),
                    ShadButton.outline(onPressed: _noop, child: Text('Cancel')),
                    ShadButton.ghost(onPressed: _noop, child: Text('Open')),
                    ShadBadge(child: Text('Posted')),
                    ShadBadge.outline(child: Text('Draft')),
                  ],
                ),
                SizedBox(height: ZoomSpace.field),
                SizedBox(
                  width: 280,
                  child: ShadInput(placeholder: Text('Search')),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: ZoomSpace.section),
        const Text(
          'Build new screens from these controls. Keep the gaps, button roles, and table below. Do not add a one-off padding, colour, or button height.',
          style: ZoomType.body,
        ),
        const SizedBox(height: ZoomSpace.section),
        const ZoomSection(
          title: 'Spacing',
          note: 'These are the only gaps. Fields stack inside a card. Buttons sit in a row.',
          child: ZoomTable(
            headers: ['Use', 'Gap'],
            rows: [
              ['Choice chips', '8'],
              ['Buttons in a row', '12'],
              ['Fields in a card', '16'],
              ['Sections on a page', '16'],
              ['Page padding', '24'],
              ['Button height', '40, toolbar 44'],
              ['Table row', '40, list row 38'],
              ['Corner radius', '8, chips 6'],
            ],
          ),
        ),
        const SizedBox(height: ZoomSpace.section),
        ZoomSection(
          title: 'Buttons',
          note: 'One light-blue primary per form row. Outline is the other action. Cancel is quiet. Delete is danger text. Filters use the shorter dark toolbar button.',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ZoomButtonRow(
                expand: true,
                children: [
                  ZoomOutlineButton(label: 'Save draft', onPressed: () {}),
                  ZoomPrimaryButton(label: 'Post', onPressed: () {}),
                ],
              ),
              const SizedBox(height: ZoomSpace.button),
              ZoomButtonRow(
                children: [
                  ZoomToolbarButton(label: 'Run report', onPressed: () {}),
                  ZoomOutlineButton(label: 'Download Excel', onPressed: () {}),
                  ZoomQuietButton(label: 'Cancel', onPressed: () {}),
                  ZoomDangerButton(label: 'Delete', onPressed: () {}),
                  const ZoomPrimaryButton(label: 'Post', onPressed: null),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: ZoomSpace.section),
        ZoomSection(
          title: 'Status',
          note: 'Every state uses ZoomStatusTag. Green is settled, blue is in progress, amber needs attention, red is late or reversed.',
          child: Wrap(
            key: const Key('design-status-tags'),
            spacing: ZoomSpace.chip,
            runSpacing: ZoomSpace.chip,
            children: [
              for (final state in const [
                'draft',
                'posted',
                'part_paid',
                'paid',
                'overdue',
                'no_due_date',
                'reversed',
              ])
                ZoomStatusTag.state(state),
            ],
          ),
        ),
        const SizedBox(height: ZoomSpace.section),
        const ZoomSection(
          title: 'Notices',
          note: 'A notice explains the state of the page in one sentence. Use the tone that matches the status colours.',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ZoomNotice(
                'Figures are attributed in proportion to each document line.',
              ),
              SizedBox(height: ZoomSpace.chip),
              ZoomNotice(
                'Reconciled with the receivables ledger.',
                tone: ZoomTone.success,
              ),
              SizedBox(height: ZoomSpace.chip),
              ZoomNotice(
                'Two invoices have no due date.',
                tone: ZoomTone.warning,
              ),
              SizedBox(height: ZoomSpace.chip),
              ZoomNotice(
                'This period is closed. Posted entries cannot change.',
                tone: ZoomTone.danger,
              ),
            ],
          ),
        ),
        const SizedBox(height: ZoomSpace.section),
        ZoomSection(
          title: 'List page',
          note: 'Breadcrumbs, the New button, Actions, search with filters, group by, and saved filters, the pager, and Refresh. Totals and groups come from the server on real pages.',
          child: _listSample(),
        ),
        const SizedBox(height: ZoomSpace.section),
        ZoomSection(
          title: 'Record form',
          note: 'Status bar, related records, the record pager, tabs, and Save or Discard while there are changes.',
          child: _recordSample(),
        ),
        const SizedBox(height: ZoomSpace.section),
        const ZoomSection(
          title: 'Staff and documents',
          note: 'The staff form, document table, upload actions, and expiry tags used in Documents.',
          child: StaffCentre.sample(),
        ),
        const SizedBox(height: ZoomSpace.section),
        ZoomSection(
          title: 'Board',
          note: 'Jobs by stage. Columns scroll sideways on a phone. The card menu moves a job to another stage on the real page.',
          child: ZoomKanban<(String, String, String, String)>(
            key: const Key('design-board'),
            columns: const [
              ('planned', 'Planned'),
              ('in_progress', 'In progress'),
              ('done', 'Done'),
              ('cancelled', 'Cancelled'),
            ],
            items: const [
              (
                'SAMPLE-JOB-0007',
                'Sample gala dinner',
                'in_progress',
                '1,240.500',
              ),
              ('SAMPLE-JOB-0008', 'Sample office fit-out', 'planned', '0.000'),
              (
                'SAMPLE-JOB-0003',
                'Sample exhibition stand',
                'done',
                '3,005.250',
              ),
            ],
            columnOf: (job) => job.$3,
            card: (job) => ZoomKanbanCard(
              title: job.$1,
              lines: [job.$2],
              amount: 'Job profit BHD ${job.$4}',
              onTap: () => setState(
                () => _recordNote =
                    'A card opens the job workspace on the real page.',
              ),
            ),
          ),
        ),
        const SizedBox(height: ZoomSpace.section),
        ZoomSection(
          title: 'Assets and fleet',
          note:
              'The same list, status tags, and related-record buttons used by Assets & Fleet. Review, lifecycle, and inspection stay separate. A long name ellipsizes.',
          child: ZoomListView<({String reference, String name, String summary})>(
            key: const Key('design-fleet'),
            columns: [
              ZoomColumn(
                id: 'reference',
                label: 'Reference',
                width: 120,
                text: (row) => row.reference,
              ),
              ZoomColumn(
                id: 'name',
                label: 'Name',
                width: 180,
                text: (row) => row.name,
              ),
              ZoomColumn(
                id: 'summary',
                label: 'Summary',
                width: 140,
                text: (row) => row.summary,
                build: (row) => ZoomStatusTag.state(row.summary),
              ),
            ],
            rows: const [
              (
                reference: 'VH-1001',
                name: 'Sample van with a deliberately long registered name for a narrow column',
                summary: 'failed_inspection',
              ),
              (
                reference: 'EQ-14',
                name: 'Sample generator',
                summary: 'dates_unknown',
              ),
            ],
            onOpen: (_) {},
          ),
        ),
        const SizedBox(height: ZoomSpace.section),
        ZoomSection(
          title: 'Record panel',
          note: 'Notes, activities, and history beside a record. This sample keeps notes in memory only.',
          child: RecordPanel(
            key: const Key('design-record-panel'),
            api: _sampleRecords,
            token: 'sample',
            companyId: 'sample',
            kind: 'sales_invoice',
            recordId: 'sample',
            canWrite: true,
            canViewHistory: true,
          ),
        ),
        const SizedBox(height: ZoomSpace.section),
        ZoomSection(
          title: 'Choices',
          note: 'Use ZoomChoiceBar for periods and short option sets inside a page. Selected is light blue. The rest are white with a grey border. Gap is 8.',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ZoomChoiceBar(
                key: const Key('design-choices'),
                options: const ['Bills', 'Expenses', 'Payments'],
                selected: _area,
                onSelected: (value) => setState(() => _area = value),
              ),
              const SizedBox(height: ZoomSpace.chip),
              Text('Showing $_area', style: ZoomType.muted),
            ],
          ),
        ),
        const SizedBox(height: ZoomSpace.section),
        ZoomSection(
          title: 'Form',
          note: 'A form sits on the grey card. Fields are 16 apart. The error is 13, semibold, and sits above the field.',
          child: ZoomFormCard(
            title: 'New bill',
            note: 'Enter the supplier, what you bought, and the price.',
            children: [
              TextField(
                decoration: labeledDecoration(
                  'Supplier invoice reference',
                  helper: 'From the supplier’s document.',
                ),
              ),
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const FieldErrorText('Choose a supplier.'),
                  TextField(
                    decoration: labeledDecoration(
                      'Supplier',
                      error: 'Choose a supplier.',
                    ),
                  ),
                ],
              ),
              ZoomButtonRow(
                expand: true,
                children: [
                  ZoomOutlineButton(label: 'Save draft', onPressed: () {}),
                  ZoomPrimaryButton(label: 'Post', onPressed: () {}),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: ZoomSpace.section),
        ZoomSection(
          title: 'Record',
          note: 'A saved document in a short list is a white card. The title is the number. The muted line is the state and amount.',
          child: ZoomRecordCard(
            title: 'SAMPLE-BILL-0012  Harbour Supplies',
            detail: 'posted   125.000   open 0.000',
            children: [
              ZoomButtonRow(
                children: [ZoomQuietButton(label: 'Open', onPressed: () {})],
              ),
            ],
          ),
        ),
        const SizedBox(height: ZoomSpace.section),
        const ZoomSection(
          title: 'Table',
          note: 'Header row is pale blue-grey, labels are dark blue and bold, rows are 40 tall, and the grid border is the same grey as cards. Amounts align right.',
          child: ZoomTable(
            headers: ['Date', 'Number', 'Description', 'Debit', 'Credit'],
            amountFrom: 3,
            rows: [
              ['01/11/2026', 'SAMPLE-BILL-0012', 'Paper', '25.000', ''],
              ['02/11/2026', 'SAMPLE-PAY-0004', 'Bank', '', '25.000'],
            ],
          ),
        ),
        const SizedBox(height: ZoomSpace.section),
        const ZoomSection(
          key: Key('design-import-examples'),
          title: 'Import Centre',
          note: 'Samples only. They show how a file is mapped, checked, and reconciled before any record is saved.',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('Column mapping', key: Key('design-import-mapping')),
              ZoomTable(
                headers: ['Source column', 'Mapped field', 'Sample'],
                rows: [
                  ['Client', 'Party name', 'Harbour Supplies'],
                  ['VAT No', 'Tax identifier', '200000000000002'],
                  ['(ignored)', '', 'Internal note'],
                ],
              ),
              SizedBox(height: ZoomSpace.field),
              Text('Source and extraction', key: Key('design-import-preview')),
              Text(
                'Page 2 · line 4 · confidence review · 017 stays text',
                style: ZoomType.muted,
              ),
              SizedBox(height: ZoomSpace.field),
              Text('Duplicate resolution', key: Key('design-import-duplicates')),
              Text(
                'Harbour Supplies matches a VAT number. Choose Create, Update, or Skip. The name alone is not a merge.',
              ),
              SizedBox(height: ZoomSpace.field),
              Text('Validation errors', key: Key('design-import-errors')),
              ZoomTable(
                headers: ['Row', 'Field', 'Original', 'Problem'],
                rows: [
                  ['8', 'Date', '01/02/2026', 'Confirm day and month'],
                  ['9', 'Amount', 'USD 10', 'Only BHD is accepted'],
                ],
              ),
              SizedBox(height: ZoomSpace.field),
              Text(
                'Financial reconciliation',
                key: Key('design-import-reconciliation'),
              ),
              Text('File total 10.123 · calculated 10.124 · difference 0.001'),
              SizedBox(height: ZoomSpace.field),
              Text(
                'Progress and results',
                key: Key('design-import-progress'),
              ),
              Text(
                'Interrupted after invoice 3 of 5. Resume continues at the next complete document. Posted records are reversed from their own screen.',
              ),
            ],
          ),
        ),
        const SizedBox(height: ZoomSpace.section),
        const ZoomSection(
          title: 'Messages',
          note: 'A page error uses the ledger error. An empty table says what is missing in the body style.',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              LedgerErrorText('Could not load bills.'),
              SizedBox(height: ZoomSpace.chip),
              ZoomTable(
                headers: ['Date', 'Number'],
                rows: [],
                empty: 'No bills in this period.',
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _listSample() {
    final rows = _rows;
    final pages = rows.isEmpty ? 1 : (rows.length + _pageSize - 1) ~/ _pageSize;
    final page = _page.clamp(0, pages - 1);
    final visible = rows.skip(page * _pageSize).take(_pageSize).toList();
    final columns = <ZoomColumn<_SampleInvoice>>[
      ZoomColumn(
        id: 'number',
        label: 'Number',
        text: (row) => row.number,
        sortable: true,
        flex: 2,
      ),
      ZoomColumn(
        id: 'customer',
        label: 'Customer',
        text: (row) => row.customer,
        sortable: true,
        flex: 3,
      ),
      ZoomColumn(
        id: 'date',
        label: 'Invoice date',
        text: (row) => row.date,
        sortable: true,
      ),
      ZoomColumn(
        id: 'due',
        label: 'Due date',
        text: (row) => row.due.isEmpty ? 'No due date' : row.due,
        optional: true,
      ),
      ZoomColumn(
        id: 'total',
        label: 'Total',
        text: (row) => row.total,
        numeric: true,
      ),
      ZoomColumn(
        id: 'open',
        label: 'Amount due',
        text: (row) => row.open,
        numeric: true,
      ),
      ZoomColumn(
        id: 'state',
        label: 'Status',
        text: (row) => zoomStateLabel(row.state),
        build: (row) => ZoomStatusTag.state(row.state),
      ),
    ];
    final groups = _groupBy == null
        ? null
        : [
            for (final label in {
              for (final row in rows)
                _groupBy == 'customer'
                    ? row.customer
                    : zoomStateLabel(row.state),
            })
              ZoomListGroup<_SampleInvoice>(
                label: label,
                rows: [
                  for (final row in rows)
                    if ((_groupBy == 'customer'
                            ? row.customer
                            : zoomStateLabel(row.state)) ==
                        label)
                      row,
                ],
              ),
          ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ZoomControlPanel(
          crumbs: [
            ZoomCrumb('Sales', onTap: () => setState(() => _page = 0)),
            const ZoomCrumb('Customer invoices'),
          ],
          primaryLabel: 'New',
          primaryKey: const Key('design-new'),
          onPrimary: () => setState(
            () => _selectionNote = 'New opens an empty invoice on real pages.',
          ),
          actions: [
            ZoomActionItem(
              label: 'Clear filters',
              key: const Key('design-clear'),
              onPressed: () => setState(() {
                _active.clear();
                _search = '';
                _groupBy = null;
                _page = 0;
              }),
            ),
          ],
          search: ZoomSearchBar(
            text: _search,
            hint: 'Search number or customer...',
            onSearch: (value) => setState(() {
              _search = value;
              _page = 0;
            }),
            facets: [
              for (final filter in _active)
                ZoomFacet(
                  label: 'Status',
                  value: _filters[filter]!,
                  onRemove: () => setState(() => _active.remove(filter)),
                ),
              if (_groupBy != null)
                ZoomFacet(
                  label: 'Group by',
                  value: _groupBy == 'customer' ? 'Customer' : 'Status',
                  onRemove: () => setState(() => _groupBy = null),
                ),
            ],
            filters: [
              for (final entry in _filters.entries)
                ZoomMenuOption(
                  id: entry.key,
                  label: entry.value,
                  selected: _active.contains(entry.key),
                ),
            ],
            onFilter: (id) => setState(() {
              _active.contains(id) ? _active.remove(id) : _active.add(id);
              _page = 0;
            }),
            groupBy: [
              ZoomMenuOption(
                id: 'customer',
                label: 'Customer',
                selected: _groupBy == 'customer',
              ),
              ZoomMenuOption(
                id: 'state',
                label: 'Status',
                selected: _groupBy == 'state',
              ),
            ],
            onGroupBy: (id) =>
                setState(() => _groupBy = _groupBy == id ? null : id),
            saved: [
              for (final name in _saved.keys)
                ZoomMenuOption(id: name, label: name, selected: false),
            ],
            onSaved: (name) => setState(() {
              _active
                ..clear()
                ..addAll(_saved[name] ?? const {});
              _page = 0;
            }),
            onSaveCurrent: _active.isEmpty
                ? null
                : () => setState(
                    () => _saved['Saved filter ${_saved.length + 1}'] = {
                      ..._active,
                    },
                  ),
          ),
          pager: ZoomPager(
            first: rows.isEmpty ? 0 : page * _pageSize + 1,
            last: page * _pageSize + visible.length,
            total: rows.length,
            onPrevious: page == 0
                ? null
                : () => setState(() => _page = page - 1),
            onNext: page >= pages - 1
                ? null
                : () => setState(() => _page = page + 1),
          ),
          onRefresh: _refresh,
          refreshing: _refreshing,
        ),
        const SizedBox(height: ZoomSpace.chip),
        ZoomChoiceBar(
          key: const Key('design-list-state'),
          options: const ['Rows', 'Loading', 'Empty', 'Error'],
          selected: _listState,
          onSelected: (value) => setState(() => _listState = value),
        ),
        const SizedBox(height: ZoomSpace.chip),
        ZoomListView<_SampleInvoice>(
          columns: columns,
          rows: _listState == 'Rows'
              ? (groups == null ? visible : rows)
              : const [],
          groups: _listState == 'Rows' ? groups : null,
          rowKey: (row) => row.number,
          loading: _listState == 'Loading' || _refreshing,
          error: _listState == 'Error'
              ? 'Could not load invoices. Check the connection and try again.'
              : null,
          onRetry: () => setState(() => _listState = 'Rows'),
          empty: 'No invoices match these filters.',
          emptyHint: 'Remove a filter or search for another customer.',
          emptyAction: 'Clear filters',
          onEmptyAction: () => setState(() {
            _listState = 'Rows';
            _active.clear();
            _search = '';
          }),
          sortColumn: _sort,
          ascending: _ascending,
          onSort: (column) => setState(() {
            _ascending = _sort == column ? !_ascending : true;
            _sort = column;
          }),
          totals: const {'total': '9,062.250', 'open': '6,812.250'},
          totalsLabel: 'Sample totals',
          highlight: (row) => row.state == 'overdue',
          selected: _selected,
          onSelectionChanged: (keys) => setState(() => _selected = keys),
          bulkActions: [
            ZoomBulkAction(
              'Show numbers',
              (keys) => setState(
                () => _selectionNote =
                    'Selected: ${(keys.toList()..sort()).join(', ')}',
              ),
              key: const Key('design-bulk'),
            ),
          ],
          onOpen: (row) => setState(() {
            _record = _invoices.indexOf(row);
          }),
        ),
        if (_selectionNote != null) ...[
          const SizedBox(height: ZoomSpace.chip),
          Text(
            _selectionNote!,
            key: const Key('design-list-note'),
            style: ZoomType.muted,
          ),
        ],
      ],
    );
  }

  Widget _recordSample() {
    final invoice = _invoices[_record];
    final dirty = _reference != _savedReference;
    final posted = invoice.state != 'draft';
    return ZoomRecordForm(
      crumbs: const [ZoomCrumb('Customer invoices'), ZoomCrumb('Sample')],
      kind: 'Customer invoice',
      title: invoice.number,
      titleTag: ZoomStatusTag.state(invoice.state),
      statusBar: ZoomStatusBar(
        states: const [
          ZoomWorkflowState('draft', 'Draft'),
          ZoomWorkflowState('posted', 'Posted'),
        ],
        current: posted ? 'posted' : 'draft',
      ),
      actions: [
        ZoomOutlineButton(
          label: 'Print',
          onPressed: () => setState(
            () => _recordNote = 'Print opens the PDF on real pages.',
          ),
        ),
      ],
      related: [
        ZoomRelatedButton(
          icon: Icons.payments_outlined,
          label: 'Payments',
          count: invoice.state == 'part_paid' ? 1 : 0,
          onPressed: () => setState(
            () => _recordNote = 'Payments open the receipts for this invoice.',
          ),
        ),
        ZoomRelatedButton(
          icon: Icons.menu_book_outlined,
          label: 'Journal',
          count: posted ? 1 : 0,
          onPressed: () =>
              setState(() => _recordNote = 'Journal opens the posted entry.'),
        ),
      ],
      pager: ZoomRecordPager(
        position: _record + 1,
        count: _invoices.length,
        onPrevious: _record == 0 ? null : () => setState(() => _record -= 1),
        onNext: _record == _invoices.length - 1
            ? null
            : () => setState(() => _record += 1),
      ),
      dirty: dirty,
      onSave: () => setState(() => _savedReference = _reference),
      onDiscard: () => setState(() => _reference = _savedReference),
      notice: _recordNote == null ? null : ZoomNotice(_recordNote!),
      children: [
        ZoomTwoColumns(
          left: ZoomFieldGroup(
            fields: [
              ZoomField.text('Customer', invoice.customer),
              ZoomField.text('Invoice date', invoice.date),
              ZoomField.text(
                'Due date',
                invoice.due.isEmpty ? 'No due date' : invoice.due,
              ),
            ],
          ),
          right: ZoomFieldGroup(
            fields: [
              ZoomField.text('Total', 'BHD ${invoice.total}'),
              ZoomField.text('Amount due', 'BHD ${invoice.open}'),
              ZoomField(
                'Reference',
                TextFormField(
                  key: ValueKey('design-reference-$_savedReference'),
                  initialValue: _reference,
                  decoration: const InputDecoration(isDense: true),
                  onChanged: (value) => setState(() => _reference = value),
                ),
                key: const Key('design-reference'),
              ),
            ],
          ),
        ),
        const SizedBox(height: ZoomSpace.section),
        ZoomFormTabs(
          tabs: [
            ZoomFormTab(
              'Invoice lines',
              (_) => const ZoomTable(
                headers: ['Description', 'Quantity', 'Price', 'VAT', 'Amount'],
                amountFrom: 1,
                rows: [
                  ['Sample service', '1', '1,000.000', '10%', '1,100.000'],
                  ['Sample materials', '2', '500.000', '10%', '1,100.000'],
                ],
              ),
              count: 2,
            ),
            ZoomFormTab(
              'Journal items',
              (_) => const ZoomTable(
                headers: ['Account', 'Debit', 'Credit'],
                amountFrom: 1,
                rows: [
                  ['1100 Accounts receivable', '2,200.000', ''],
                  ['4000 Sales', '', '2,000.000'],
                  ['2100 Output VAT', '', '200.000'],
                ],
              ),
            ),
            ZoomFormTab(
              'Other info',
              (_) => ZoomFieldGroup(
                fields: [
                  ZoomField.text('Salesperson', 'sample.user'),
                  ZoomField.text('Job', 'SAMPLE-JOB-0007'),
                  ZoomField.text('Payment reference', invoice.number),
                ],
              ),
            ),
          ],
        ),
      ],
    );
  }
}
