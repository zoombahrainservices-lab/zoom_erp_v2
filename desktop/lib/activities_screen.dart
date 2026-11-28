import 'package:flutter/material.dart';

import 'date_fields.dart';
import 'ledger_api.dart';
import 'record_api.dart';
import 'sales_api.dart';
import 'shell/zoom_nav.dart';
import 'ui/list_memory.dart';
import 'ui/zoom_control_panel.dart';
import 'ui/zoom_list_view.dart';
import 'zoom_design.dart';

const _recordKinds = {
  'sales_quotation': 'Quotation',
  'sales_invoice': 'Customer invoice',
  'customer_receipt': 'Receipt',
  'customer_correction': 'Credit note',
  'supplier_bill': 'Supplier bill',
  'direct_expense': 'Expense',
  'supplier_payment': 'Supplier payment',
  'supplier_correction': 'Supplier credit',
  'organization': 'Contact',
  'job': 'Job',
  'journal': 'Journal entry',
};

/// Opens the page of a record that notes and activities are attached to.
void openRecord(BuildContext context, String kind, String id) {
  final nav = ZoomNav.maybeOf(context);
  if (nav == null) {
    return;
  }
  switch (kind) {
    case 'sales_quotation':
      nav.open('quotations', ZoomOpenArgs(recordId: id));
    case 'sales_invoice':
      nav.open('invoices', ZoomOpenArgs(recordId: id));
    case 'customer_receipt':
      nav.open('receipts', ZoomOpenArgs(recordId: id));
    case 'customer_correction':
      nav.open('customer-corrections');
    case 'supplier_bill':
      nav.open('bills', ZoomOpenArgs(recordId: id));
    case 'direct_expense':
      nav.open('expenses');
    case 'supplier_payment':
      nav.open('supplier-payments');
    case 'supplier_correction':
      nav.open('supplier-corrections');
    case 'organization':
      nav.open('all-parties');
    case 'job':
      nav.open('jobs', ZoomOpenArgs(recordId: id));
    case 'journal':
      nav.open('journal-entries');
  }
}

/// Follow-up activities across records. Nothing is sent to customers; an
/// activity is a reminder for a member of the company.
class ActivitiesScreen extends StatefulWidget {
  const ActivitiesScreen({
    required this.sales,
    required this.token,
    required this.companyId,
    super.key,
  });

  final SalesApi sales;
  final String token;
  final String companyId;

  @override
  State<ActivitiesScreen> createState() => _ActivitiesScreenState();
}

class _ActivitiesScreenState extends State<ActivitiesScreen>
    with RefreshOnChange {
  late final _records = RecordApi(widget.sales);
  final _generation = LoadGeneration();
  List<Map<String, dynamic>> _rows = const [];
  var _loading = false;
  var _started = false;
  String? _error;
  String? _notice;

  ListState get _memory => ListMemoryScope.of(context).of('activities');

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_started) {
      _started = true;
      _load();
    }
  }

  @override
  void refreshData() => _load();

  Future<void> _load() async {
    final memory = _memory;
    final generation = _generation.begin();
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final rows = await _records.myActivities(
        widget.token,
        widget.companyId,
        assigned: memory.filters['assigned'] ?? 'me',
        state: memory.filters['state'] ?? 'open',
      );
      if (!mounted || !_generation.current(generation)) {
        return;
      }
      setState(() {
        _rows = rows;
        _loading = false;
      });
    } on LedgerException catch (error) {
      if (!mounted || !_generation.current(generation)) {
        return;
      }
      setState(() {
        _loading = false;
        _error = error.message;
      });
    }
  }

  Future<void> _finish(Map<String, dynamic> row, {required bool cancel}) async {
    try {
      await _records.finishActivity(
        widget.token,
        widget.companyId,
        '${row['id']}',
        cancel: cancel,
      );
      announceChange();
      if (mounted) {
        setState(
          () => _notice = cancel
              ? 'Activity cancelled.'
              : 'Activity marked done.',
        );
      }
      await _load();
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
    }
  }

  void _setFilter(String key, String? value) {
    setState(() {
      if (value == null) {
        _memory.filters.remove(key);
      } else {
        _memory.filters[key] = value;
      }
    });
    _load();
  }

  bool _late(Map<String, dynamic> row) =>
      row['state'] == 'open' &&
      '${row['due_date']}'.compareTo(dateToApi(DateTime.now())) < 0;

  @override
  Widget build(BuildContext context) {
    final memory = _memory;
    final state = memory.filters['state'] ?? 'open';
    final assigned = memory.filters['assigned'] ?? 'me';
    final search = memory.search.toLowerCase();
    final rows = search.isEmpty
        ? _rows
        : _rows
              .where(
                (row) =>
                    '${row['summary']} ${row['note']} ${row['record_label'] ?? ''}'
                        .toLowerCase()
                        .contains(search),
              )
              .toList();
    const states = [
      ('open', 'Open'),
      ('done', 'Done'),
      ('cancelled', 'Cancelled'),
      ('all', 'Any state'),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ZoomControlPanel(
          crumbs: ZoomNav.maybeOf(context)?.crumbs() ?? const [],
          onRefresh: _load,
          refreshing: _loading,
          search: ZoomSearchBar(
            text: memory.search,
            hint: 'Search summary, note, or record',
            facets: [
              if (state != 'open')
                ZoomFacet(
                  label: 'State',
                  value: states.firstWhere((option) => option.$1 == state).$2,
                  onRemove: () => _setFilter('state', null),
                ),
              if (assigned == 'all')
                ZoomFacet(
                  label: 'Assigned',
                  value: 'Everyone',
                  onRemove: () => _setFilter('assigned', null),
                ),
            ],
            filters: [
              for (final option in states)
                ZoomMenuOption(
                  id: 'state:${option.$1}',
                  label: option.$2,
                  selected: state == option.$1,
                  group: 'State',
                ),
              ZoomMenuOption(
                id: 'assigned:me',
                label: 'Assigned to me',
                selected: assigned == 'me',
                group: 'Assigned',
              ),
              ZoomMenuOption(
                id: 'assigned:all',
                label: 'Everyone',
                selected: assigned == 'all',
                group: 'Assigned',
              ),
            ],
            onFilter: (id) {
              final parts = id.split(':');
              if (parts.length != 2) {
                return;
              }
              final defaults = {'state': 'open', 'assigned': 'me'};
              _setFilter(
                parts[0],
                parts[1] == defaults[parts[0]] ? null : parts[1],
              );
            },
            onSearch: (text) => setState(() => memory.search = text.trim()),
          ),
        ),
        const SizedBox(height: 8),
        Text(
          'Activities are reminders for people in the company. Nothing is sent to customers or suppliers.',
          style: ZoomType.muted,
        ),
        if (_notice != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: ZoomNotice(_notice!, tone: ZoomTone.success),
          ),
        const SizedBox(height: 12),
        ZoomListView<Map<String, dynamic>>(
          key: const Key('activities-list'),
          columns: [
            ZoomColumn(
              id: 'due',
              label: 'Due',
              text: (row) => '${row['due_date']}',
              width: 100,
            ),
            ZoomColumn(
              id: 'summary',
              label: 'Summary',
              text: (row) => '${row['summary']}',
              width: 200,
              flex: 2,
            ),
            ZoomColumn(
              id: 'record',
              label: 'Record',
              text: (row) =>
                  '${_recordKinds[row['record_kind']] ?? row['record_kind']} ${row['record_label'] ?? ''}',
              width: 180,
            ),
            ZoomColumn(
              id: 'assigned',
              label: 'Assigned to',
              text: (row) =>
                  '${(row['assigned_to'] as Map?)?['username'] ?? 'Nobody'}',
              width: 120,
              optional: true,
            ),
            ZoomColumn(
              id: 'state',
              label: 'State',
              text: (row) => _late(row) ? 'Late' : '${row['state']}',
              build: (row) => _late(row)
                  ? const ZoomStatusTag('Late', tone: ZoomTone.danger)
                  : ZoomStatusTag.state('${row['state']}'),
              width: 100,
            ),
            ZoomColumn(
              id: 'actions',
              label: '',
              text: (_) => '',
              width: 170,
              build: (row) => row['state'] == 'open'
                  ? Wrap(
                      children: [
                        TextButton(
                          key: Key('activity-done-${row['id']}'),
                          onPressed: () => _finish(row, cancel: false),
                          child: const Text('Done'),
                        ),
                        TextButton(
                          key: Key('activity-cancel-${row['id']}'),
                          onPressed: () => _finish(row, cancel: true),
                          child: const Text('Cancel'),
                        ),
                      ],
                    )
                  : const SizedBox.shrink(),
            ),
          ],
          rows: rows,
          rowKey: (row) => '${row['id']}',
          onOpen: (row) => openRecord(
            context,
            '${row['record_kind']}',
            '${row['record_id']}',
          ),
          highlight: _late,
          loading: _loading && _rows.isEmpty,
          error: _error,
          onRetry: _load,
          empty: state == 'open' ? 'No open activities.' : 'No activities.',
          emptyHint: 'Plan an activity from the Activities tab of any invoice, bill, job, or contact.',
        ),
      ],
    );
  }
}
