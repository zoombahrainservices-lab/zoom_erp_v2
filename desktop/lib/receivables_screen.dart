import 'package:flutter/material.dart';

import 'date_fields.dart';
import 'jobs_api.dart';
import 'ledger_api.dart';
import 'record_api.dart';
import 'report_chart.dart';
import 'list_report_pdf.dart';
import 'local_files.dart';
import 'report_excel.dart';
import 'sales_api.dart';
import 'shell/zoom_nav.dart';
import 'ui/list_memory.dart';
import 'ui/zoom_control_panel.dart';
import 'ui/zoom_list_view.dart';
import 'zoom_design.dart';

const receivableBuckets = [
  ('current', 'Not yet due'),
  ('days_1_30', '1–30 days'),
  ('days_31_60', '31–60 days'),
  ('days_61_90', '61–90 days'),
  ('days_over_90', 'Over 90 days'),
  ('no_due_date', 'No due date'),
];

const _statuses = [
  ('open', 'Unpaid or partly paid'),
  ('overdue', 'Overdue'),
  ('not_due', 'Not yet due'),
  ('no_due_date', 'No due date'),
  ('partly_paid', 'Partly paid'),
  ('not_paid', 'Not paid'),
  ('paid', 'Paid'),
  ('all', 'Any status'),
];

const _customerStatuses = [
  ('open', 'Owing'),
  ('overdue', 'Overdue'),
  ('credit', 'In credit'),
  ('all', 'Any balance'),
];

String receivableBucketLabel(String? bucket) => receivableBuckets
    .firstWhere((option) => option.$1 == bucket, orElse: () => ('', ''))
    .$2;

/// Unpaid and overdue customer invoices as of a reporting date, and the same
/// figures per customer. Follow-ups are reminders for the team; nothing is
/// sent to customers.
class ReceivablesScreen extends StatefulWidget {
  const ReceivablesScreen({
    required this.sales,
    required this.token,
    required this.companyId,
    required this.companyName,
    required this.role,
    this.customers = false,
    this.initialPartyId,
    super.key,
  });

  final SalesApi sales;
  final String token;
  final String companyId;
  final String companyName;
  final String role;
  final bool customers;
  final String? initialPartyId;

  @override
  State<ReceivablesScreen> createState() => _ReceivablesScreenState();
}

class _ReceivablesScreenState extends State<ReceivablesScreen>
    with RefreshOnChange {
  static const _pageSize = 50;
  late final _jobs = JobsApi(widget.sales);
  late final _records = RecordApi(widget.sales);
  final _generation = LoadGeneration();
  final _asOf = TextEditingController();
  Map<String, dynamic> _page = const {};
  List<Map<String, dynamic>> _rows = const [];
  var _offset = 0;
  var _loading = false;
  var _exporting = false;
  var _started = false;
  String? _error;
  String? _notice;
  String? _partyId;
  String? _partyName;

  bool get _canWrite =>
      widget.role == 'company_administrator' || widget.role == 'accountant';

  ListState get _memory =>
      ListMemoryScope.of(context)
          .of(widget.customers ? 'receivables-customers' : 'receivables');

  String get _defaultStatus => 'open';

  @override
  void initState() {
    super.initState();
    _partyId = widget.initialPartyId;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_started) {
      _started = true;
      final saved = _memory.filters['as_of'];
      _asOf.text = saved ?? dateToApi(DateTime.now());
      _load();
    }
  }

  @override
  void dispose() {
    _asOf.dispose();
    super.dispose();
  }

  @override
  void refreshData() => _load();

  Map<String, String?> _parameters({bool all = false}) {
    final memory = _memory;
    return {
      'as_of': _asOf.text.trim(),
      'status': memory.filters['status'] ?? _defaultStatus,
      if (!widget.customers) 'bucket': memory.filters['bucket'],
      'search': memory.search,
      'sort': memory.filters['sort'],
      if (!widget.customers) 'organization_id': _partyId,
      if (!widget.customers && !all) 'offset': '$_offset',
      if (!widget.customers && !all) 'limit': '$_pageSize',
      if (all) 'all': 'true',
    };
  }

  Future<void> _load() async {
    final generation = _generation.begin();
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final page = widget.customers
          ? await _jobs.receivableCustomers(
              widget.token,
              widget.companyId,
              _parameters(),
            )
          : await _jobs.receivables(
              widget.token,
              widget.companyId,
              _parameters(),
            );
      if (!mounted || !_generation.current(generation)) {
        return;
      }
      setState(() {
        _page = page;
        _rows = JobsApi.rows(
          widget.customers ? page['customers'] : page['rows'],
        );
        if (_partyId != null && _rows.isNotEmpty) {
          _partyName = '${_rows.first['customer']}';
        }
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

  void _setFilter(String key, String? value) {
    setState(() {
      _offset = 0;
      if (value == null) {
        _memory.filters.remove(key);
      } else {
        _memory.filters[key] = value;
      }
    });
    _load();
  }

  void _applyDate() {
    _memory.filters['as_of'] = _asOf.text.trim();
    _offset = 0;
    _load();
  }

  Future<void> _export({bool reportPdf = false}) async {
    setState(() {
      _exporting = true;
      _notice = null;
      _error = null;
    });
    try {
      final page = widget.customers
          ? await _jobs.receivableCustomers(
              widget.token,
              widget.companyId,
              _parameters(all: true),
            )
          : await _jobs.receivables(
              widget.token,
              widget.companyId,
              _parameters(all: true),
            );
      final rows = JobsApi.rows(
        widget.customers ? page['customers'] : page['rows'],
      );
      final totals = page['totals'] is Map ? page['totals'] as Map : const {};
      final buckets = totals['buckets'] is Map
          ? totals['buckets'] as Map
          : const {};
      final List<String> headers;
      final List<List<String>> body;
      if (widget.customers) {
        headers = [
          'Customer',
          'Oldest due',
          for (final bucket in receivableBuckets) bucket.$2,
          'Open invoices',
          'Unapplied receipts',
          'Unapplied credits',
          'Balance',
        ];
        String bucketOf(Map row, String id) =>
            '${(row['buckets'] as Map?)?[id] ?? '0.000'}';
        body = [
          for (final row in rows)
            [
              '${row['customer']}',
              '${row['oldest_due_date'] ?? ''}',
              for (final bucket in receivableBuckets) bucketOf(row, bucket.$1),
              '${row['outstanding']}',
              '${row['unapplied_receipts']}',
              '${row['unapplied_credits']}',
              '${row['balance']}',
            ],
          [
            'Total',
            '',
            for (final bucket in receivableBuckets)
              '${buckets[bucket.$1] ?? '0.000'}',
            '${totals['outstanding'] ?? ''}',
            '${totals['unapplied_receipts'] ?? ''}',
            '${totals['unapplied_credits'] ?? ''}',
            '${totals['balance'] ?? ''}',
          ],
        ];
      } else {
        headers = const [
          'Invoice',
          'Customer',
          'Invoice date',
          'Due date',
          'Days overdue',
          'Age group',
          'Job',
          'Total',
          'Paid',
          'Outstanding',
        ];
        body = [
          for (final row in rows)
            [
              '${row['document_number']}',
              '${row['customer']}',
              '${row['document_date']}',
              '${row['due_date'] ?? ''}',
              '${row['days_overdue'] ?? 0}',
              receivableBucketLabel(row['bucket'] as String?),
              '${row['job_code'] ?? ''}',
              '${row['total']}',
              '${row['paid']}',
              '${row['outstanding']}',
            ],
          [
            'Total',
            '${totals['count'] ?? rows.length} invoices',
            '',
            '',
            '',
            '',
            '',
            '${totals['total'] ?? ''}',
            '${totals['paid'] ?? ''}',
            '${totals['outstanding'] ?? ''}',
          ],
        ];
      }
      final title = widget.customers
          ? 'Overdue customers and ageing'
          : 'Unpaid and overdue invoices';
      final details = [
        'As of ${page['as_of'] ?? _asOf.text}',
        if ('${page['scope'] ?? ''}'.isNotEmpty) '${page['scope']}',
      ];
      final amountFrom = widget.customers ? 2 : 7;
      final path = reportPdf
          ? await saveToDownloads(
              '${workbookFilePart(title)}-${page['as_of'] ?? _asOf.text}-report.pdf',
              await buildListReportPdf(
                title: title,
                companyName: widget.companyName,
                details: details,
                headers: headers,
                rows: body,
                amountFrom: amountFrom,
              ),
            )
          : await saveWorkbookDownload(
              '${workbookFilePart(title)}-${page['as_of'] ?? _asOf.text}.xlsx',
              buildReportXlsx(
                sheetName: widget.customers ? 'Customers' : 'Invoices',
                title: title,
                details: [widget.companyName, ...details],
                headers: headers,
                rows: body,
                boldRows: {body.length - 1},
                amountFrom: amountFrom,
              ),
            );
      if (mounted) {
        setState(() => _notice = 'Saved to $path');
      }
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
    } finally {
      if (mounted) {
        setState(() => _exporting = false);
      }
    }
  }

  Future<void> _followUp(Map<String, dynamic> row) async {
    final added = await showDialog<bool>(
      context: context,
      builder: (context) => _FollowUpDialog(
        records: _records,
        token: widget.token,
        companyId: widget.companyId,
        kind: widget.customers ? 'organization' : '${row['kind']}',
        recordId: widget.customers
            ? '${row['organization_id']}'
            : '${row['id']}',
        label: widget.customers
            ? '${row['customer']}'
            : '${row['document_number']} · ${row['customer']}',
      ),
    );
    if (added == true && mounted) {
      announceChange();
      setState(
        () => _notice = 'Follow-up planned. It shows on the record\'s Activities tab and in My activities for the person assigned.',
      );
    }
  }

  void _openInvoice(Map<String, dynamic> row) {
    ZoomNav.maybeOf(context)
        ?.open('invoices', ZoomOpenArgs(recordId: '${row['id']}'));
  }

  void _openStatement(Map<String, dynamic> row) {
    ZoomNav.maybeOf(context)?.open(
      'customer-statements',
      ZoomOpenArgs(partyId: '${row['organization_id']}'),
    );
  }

  @override
  Widget build(BuildContext context) {
    final memory = _memory;
    final status = memory.filters['status'] ?? _defaultStatus;
    final bucket = memory.filters['bucket'];
    final statuses = widget.customers ? _customerStatuses : _statuses;
    final totals = _page['totals'] is Map ? _page['totals'] as Map : const {};
    final total = (_page['total_rows'] as num?)?.toInt() ?? _rows.length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ZoomControlPanel(
          crumbs: ZoomNav.maybeOf(context)?.crumbs() ?? const [],
          actions: [
            ZoomActionItem(
              key: const Key('receivables-export'),
              label: _exporting ? 'Exporting...' : 'Export to Excel',
              onPressed: _exporting ? null : () => _export(),
            ),
            ZoomActionItem(
              key: const Key('receivables-export-report'),
              label: _exporting ? 'Exporting...' : 'Download report',
              onPressed: _exporting
                  ? null
                  : () => _export(reportPdf: true),
            ),
          ],
          onRefresh: _load,
          refreshing: _loading,
          pager: widget.customers || total == 0
              ? null
              : ZoomPager(
                  first: _offset + 1,
                  last: _offset + _rows.length,
                  total: total,
                  onPrevious: _offset == 0
                      ? null
                      : () {
                          _offset = (_offset - _pageSize).clamp(0, total);
                          _load();
                        },
                  onNext: _offset + _rows.length >= total
                      ? null
                      : () {
                          _offset += _pageSize;
                          _load();
                        },
                ),
          search: ZoomSearchBar(
            text: memory.search,
            hint: widget.customers
                ? 'Search customer'
                : 'Search invoice, customer, or reference',
            facets: [
              if (status != _defaultStatus)
                ZoomFacet(
                  label: 'Status',
                  value: statuses
                      .firstWhere(
                        (option) => option.$1 == status,
                        orElse: () => (status, status),
                      )
                      .$2,
                  onRemove: () => _setFilter('status', null),
                ),
              if (bucket != null)
                ZoomFacet(
                  label: 'Age',
                  value: receivableBucketLabel(bucket),
                  onRemove: () => _setFilter('bucket', null),
                ),
              if (_partyId != null)
                ZoomFacet(
                  label: 'Customer',
                  value: _partyName ?? 'Chosen customer',
                  onRemove: () {
                    setState(() {
                      _partyId = null;
                      _partyName = null;
                      _offset = 0;
                    });
                    _load();
                  },
                ),
            ],
            filters: [
              for (final option in statuses)
                ZoomMenuOption(
                  id: 'status:${option.$1}',
                  label: option.$2,
                  selected: status == option.$1,
                  group: 'Status',
                ),
              if (!widget.customers)
                for (final option in receivableBuckets)
                  ZoomMenuOption(
                    id: 'bucket:${option.$1}',
                    label: option.$2,
                    selected: bucket == option.$1,
                    group: 'Age',
                  ),
            ],
            onFilter: (id) {
              final parts = id.split(':');
              if (parts.length != 2) {
                return;
              }
              final current =
                  memory.filters[parts[0]] ??
                  (parts[0] == 'status' ? _defaultStatus : null);
              final next = current == parts[1] ? null : parts[1];
              _setFilter(
                parts[0],
                next == _defaultStatus && parts[0] == 'status' ? null : next,
              );
            },
            onSearch: (text) {
              memory.search = text.trim();
              _offset = 0;
              _load();
            },
          ),
        ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 12,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.end,
          children: [
            SizedBox(
              width: 180,
              child: AccountingDateField(
                key: const Key('receivables-as-of'),
                controller: _asOf,
                label: 'As of Date',
              ),
            ),
            ZoomOutlineButton(
              key: const Key('receivables-as-of-apply'),
              label: 'Apply',
              onPressed: _loading ? null : _applyDate,
            ),
            ZoomOutlineButton(
              key: const Key('receivables-refresh'),
              label: 'Refresh',
              onPressed: _loading ? null : _load,
            ),
          ],
        ),
        if (_notice != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: ZoomNotice(_notice!, tone: ZoomTone.success),
          ),
        const SizedBox(height: 12),
        _summary(totals, bucket),
        const SizedBox(height: 12),
        if (widget.customers) _customerList(totals) else _invoiceList(totals),
        const SizedBox(height: 8),
        if (_page['reconciliation'] is Map)
          _reconciliation(_page['reconciliation'] as Map),
        if ('${_page['note'] ?? ''}'.isNotEmpty)
          Text(
            '${_page['note']}',
            key: const Key('receivables-note'),
            style: ZoomType.muted,
          ),
        if ('${_page['scope'] ?? ''}'.isNotEmpty)
          Text('${_page['scope']}', style: ZoomType.muted),
      ],
    );
  }

  Widget _summary(Map totals, String? selected) {
    final buckets = totals['buckets'] is Map
        ? totals['buckets'] as Map
        : const {};
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ReportChart(
          subtitle: 'Outstanding split by how long it has been due.',
          kpis: [
            ReportKpi(
              'Outstanding',
              'BHD ${totals['outstanding'] ?? '0.000'}',
            ),
            ReportKpi(
              'Overdue',
              'BHD ${totals['overdue'] ?? '0.000'}',
              color: ZoomColors.danger,
            ),
          ],
          measures: const [ReportMeasure('Outstanding', ZoomColors.action)],
          groups: [
            for (final bucket in receivableBuckets)
              ReportBarGroup(
                bucket.$2,
                ['${buckets[bucket.$1] ?? '0.000'}'],
                color: switch (bucket.$1) {
                  'current' => ZoomColors.action,
                  'days_1_30' || 'days_31_60' => ZoomColors.warning,
                  'no_due_date' => ZoomColors.muted,
                  _ => ZoomColors.danger,
                },
              ),
          ],
        ),
        const SizedBox(height: 12),
        Wrap(
      key: const Key('receivables-buckets'),
      spacing: 8,
      runSpacing: 8,
      children: [
        _tile(
          'Outstanding',
          '${totals['outstanding'] ?? '0.000'}',
          widget.customers
              ? '${_rows.length} customers'
              : '${totals['count'] ?? 0} invoices',
          key: const Key('receivables-total'),
        ),
        _tile(
          'Overdue',
          '${totals['overdue'] ?? '0.000'}',
          '${totals['overdue_count'] ?? 0} overdue',
          tone: ZoomTone.danger,
        ),
        for (final bucket in receivableBuckets)
          _tile(
            bucket.$2,
            '${buckets[bucket.$1] ?? '0.000'}',
            bucket.$1 == 'no_due_date'
                ? '${totals['no_due_date_count'] ?? 0} without a due date'
                : '',
            key: Key('bucket-${bucket.$1}'),
            selected: selected == bucket.$1,
            onTap: widget.customers
                ? null
                : () => _setFilter(
                    'bucket',
                    selected == bucket.$1 ? null : bucket.$1,
                  ),
          ),
        ],
        ),
      ],
    );
  }

  Widget _tile(
    String label,
    String amount,
    String note, {
    Key? key,
    ZoomTone tone = ZoomTone.neutral,
    bool selected = false,
    VoidCallback? onTap,
  }) {
    final (ink, _) = zoomToneColors(tone);
    final child = Container(
      width: 150,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: selected ? ZoomColors.card : ZoomColors.surface,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(
          color: selected ? ZoomColors.ink : ZoomColors.lineSoft,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: ZoomType.muted),
          const SizedBox(height: 2),
          Text(
            'BHD $amount',
            style: TextStyle(
              fontWeight: FontWeight.w700,
              color: tone == ZoomTone.neutral ? ZoomColors.ink : ink,
            ),
          ),
          if (note.isNotEmpty) Text(note, style: ZoomType.muted),
        ],
      ),
    );
    return Semantics(
      button: onTap != null,
      selected: selected,
      child: InkWell(key: key, onTap: onTap, child: child),
    );
  }

  Widget _invoiceList(Map totals) {
    final memory = _memory;
    const sortFor = {
      'number': 'number',
      'customer': 'customer',
      'date': 'document_date',
      'due': 'due_date',
      'days': 'days_overdue',
      'outstanding': 'outstanding',
    };
    final sort = memory.filters['sort'] ?? 'due_date';
    final sortColumn = sortFor.entries
        .firstWhere((entry) => entry.value == sort)
        .key;
    return ZoomListView<Map<String, dynamic>>(
      key: const Key('receivables-list'),
      columns: [
        ZoomColumn(
          id: 'number',
          label: 'Invoice',
          text: (row) => '${row['document_number']}',
          width: 120,
          sortable: true,
        ),
        ZoomColumn(
          id: 'customer',
          label: 'Customer',
          text: (row) => '${row['customer']}',
          width: 170,
          flex: 2,
          sortable: true,
        ),
        ZoomColumn(
          id: 'date',
          label: 'Invoice date',
          text: (row) => '${row['document_date']}',
          width: 105,
          sortable: true,
          optional: true,
        ),
        ZoomColumn(
          id: 'due',
          label: 'Due date',
          text: (row) => '${row['due_date'] ?? 'None'}',
          width: 100,
          sortable: true,
        ),
        ZoomColumn(
          id: 'days',
          label: 'Days overdue',
          text: (row) =>
              row['due_status'] == 'overdue' ? '${row['days_overdue']}' : '',
          numeric: true,
          width: 100,
          sortable: true,
        ),
        ZoomColumn(
          id: 'status',
          label: 'Status',
          text: (row) => _dueLabel(row),
          build: (row) => ZoomStatusTag(_dueLabel(row), tone: _dueTone(row)),
          width: 130,
        ),
        ZoomColumn(
          id: 'job',
          label: 'Job',
          text: (row) => '${row['job_code'] ?? ''}',
          width: 90,
          optional: true,
          hiddenByDefault: true,
        ),
        ZoomColumn(
          id: 'responsible',
          label: 'Responsible',
          text: (row) => '${row['responsible'] ?? ''}',
          width: 110,
          optional: true,
          hiddenByDefault: true,
        ),
        ZoomColumn(
          id: 'total',
          label: 'Total',
          text: (row) => '${row['total']}',
          numeric: true,
          width: 100,
          optional: true,
        ),
        ZoomColumn(
          id: 'paid',
          label: 'Paid',
          text: (row) => '${row['paid']}',
          numeric: true,
          width: 100,
          optional: true,
        ),
        ZoomColumn(
          id: 'outstanding',
          label: 'Outstanding',
          text: (row) => '${row['outstanding']}',
          numeric: true,
          width: 110,
          sortable: true,
        ),
        ZoomColumn(
          id: 'actions',
          label: '',
          text: (_) => '',
          width: 120,
          build: (row) => Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              IconButton(
                key: Key('receivable-statement-${row['id']}'),
                tooltip: 'Customer statement',
                icon: const Icon(Icons.description_outlined, size: 18),
                onPressed: () => _openStatement(row),
              ),
              if (_canWrite)
                IconButton(
                  key: Key('receivable-follow-up-${row['id']}'),
                  tooltip: 'Plan a follow-up',
                  icon: const Icon(Icons.event_note_outlined, size: 18),
                  onPressed: () => _followUp(row),
                ),
            ],
          ),
        ),
      ],
      rows: _rows,
      rowKey: (row) => '${row['id']}',
      onOpen: _openInvoice,
      highlight: (row) => row['due_status'] == 'overdue',
      loading: _loading && _rows.isEmpty,
      error: _error,
      onRetry: _load,
      empty: _memory.search.isEmpty && memory.filters.isEmpty
          ? 'Nothing is owed.'
          : 'No invoices match.',
      sortColumn: sortColumn,
      ascending: !{
        'document_date',
        'days_overdue',
        'outstanding',
      }.contains(sort),
      onSort: (column) => _setFilter(
        'sort',
        sortFor[column] == 'due_date' ? null : sortFor[column],
      ),
      totals: {
        'total': '${totals['total'] ?? ''}',
        'paid': '${totals['paid'] ?? ''}',
        'outstanding': '${totals['outstanding'] ?? ''}',
      },
      totalsLabel: 'Total of ${totals['count'] ?? 0}',
    );
  }

  String _dueLabel(Map row) => switch (row['due_status']) {
    'overdue' => 'Overdue',
    'not_due' => 'Not yet due',
    'no_due_date' => 'No due date',
    _ => row['payment_status'] == 'paid' ? 'Paid' : '',
  };

  ZoomTone _dueTone(Map row) => switch (row['due_status']) {
    'overdue' => ZoomTone.danger,
    'not_due' => ZoomTone.info,
    'no_due_date' => ZoomTone.warning,
    _ => ZoomTone.success,
  };

  Widget _customerList(Map totals) {
    final memory = _memory;
    final sort = memory.filters['sort'] ?? 'outstanding';
    final buckets = totals['buckets'] is Map
        ? totals['buckets'] as Map
        : const {};
    String bucketOf(Map row, String id) =>
        '${(row['buckets'] as Map?)?[id] ?? '0.000'}';
    return ZoomListView<Map<String, dynamic>>(
      key: const Key('receivables-customers-list'),
      columns: [
        ZoomColumn(
          id: 'name',
          label: 'Customer',
          text: (row) => '${row['customer']}',
          width: 180,
          flex: 2,
          sortable: true,
        ),
        ZoomColumn(
          id: 'oldest',
          label: 'Oldest due',
          text: (row) => '${row['oldest_due_date'] ?? ''}',
          width: 100,
          optional: true,
        ),
        for (final bucket in receivableBuckets)
          ZoomColumn(
            id: bucket.$1,
            label: bucket.$2,
            text: (row) => bucketOf(row, bucket.$1),
            numeric: true,
            width: 100,
            optional: true,
          ),
        ZoomColumn(
          id: 'overdue',
          label: 'Overdue',
          text: (row) => '${row['overdue']}',
          numeric: true,
          width: 100,
          sortable: true,
        ),
        ZoomColumn(
          id: 'outstanding',
          label: 'Open invoices',
          text: (row) => '${row['outstanding']}',
          numeric: true,
          width: 110,
          sortable: true,
        ),
        ZoomColumn(
          id: 'unapplied',
          label: 'Unapplied',
          text: (row) =>
              '${row['unapplied_receipts']} / ${row['unapplied_credits']}',
          numeric: true,
          width: 120,
          optional: true,
          hiddenByDefault: true,
        ),
        ZoomColumn(
          id: 'balance',
          label: 'Balance',
          text: (row) => '${row['balance']}',
          numeric: true,
          width: 110,
        ),
        ZoomColumn(
          id: 'actions',
          label: '',
          text: (_) => '',
          width: 120,
          build: (row) => Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              IconButton(
                key: Key('customer-statement-${row['organization_id']}'),
                tooltip: 'Customer statement',
                icon: const Icon(Icons.description_outlined, size: 18),
                onPressed: () => _openStatement(row),
              ),
              if (_canWrite)
                IconButton(
                  key: Key('customer-follow-up-${row['organization_id']}'),
                  tooltip: 'Plan a follow-up',
                  icon: const Icon(Icons.event_note_outlined, size: 18),
                  onPressed: () => _followUp(row),
                ),
            ],
          ),
        ),
      ],
      rows: _rows,
      rowKey: (row) => '${row['organization_id']}',
      onOpen: (row) => ZoomNav.maybeOf(context)?.open(
        'receivables',
        ZoomOpenArgs(partyId: '${row['organization_id']}'),
      ),
      highlight: (row) => row['overdue'] != null && row['overdue'] != '0.000',
      loading: _loading && _rows.isEmpty,
      error: _error,
      onRetry: _load,
      empty: 'No customers match.',
      sortColumn: sort == 'name' ? 'name' : sort,
      ascending: sort == 'name',
      onSort: (column) => _setFilter('sort', switch (column) {
        'name' => 'name',
        'overdue' => 'overdue',
        _ => null,
      }),
      totals: {
        for (final bucket in receivableBuckets)
          bucket.$1: '${buckets[bucket.$1] ?? ''}',
        'overdue': '${totals['overdue'] ?? ''}',
        'outstanding': '${totals['outstanding'] ?? ''}',
        'balance': '${totals['balance'] ?? ''}',
      },
      totalsLabel: 'Total of ${_rows.length}',
    );
  }

  Widget _reconciliation(Map reconciliation) {
    final matches = reconciliation['matches_subledger'] == true;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Container(
        key: const Key('receivables-reconciliation'),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          border: Border.all(color: ZoomColors.lineSoft),
          borderRadius: BorderRadius.circular(6),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Text('Reconciliation', style: ZoomType.sectionTitle),
                const SizedBox(width: 8),
                ZoomStatusTag(
                  matches
                      ? 'Matches the customer ledger'
                      : 'Does not match the customer ledger',
                  tone: matches ? ZoomTone.success : ZoomTone.danger,
                ),
              ],
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 24,
              runSpacing: 4,
              children: [
                for (final (key, label) in const [
                  ('open_items', 'Open invoices'),
                  ('unapplied_receipts', 'Less unapplied receipts'),
                  ('unapplied_credits', 'Less unapplied credits'),
                  ('customer_balance', 'Customer balance'),
                  ('customer_subledger', 'Customer ledger'),
                  ('control_balance', 'Receivables control account'),
                  ('unassigned_balance', 'Not linked to a customer'),
                ])
                  if (reconciliation[key] != null)
                    Text(
                      '$label: BHD ${reconciliation[key]}',
                      style: ZoomType.body,
                    ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _FollowUpDialog extends StatefulWidget {
  const _FollowUpDialog({
    required this.records,
    required this.token,
    required this.companyId,
    required this.kind,
    required this.recordId,
    required this.label,
  });

  final RecordApi records;
  final String token;
  final String companyId;
  final String kind;
  final String recordId;
  final String label;

  @override
  State<_FollowUpDialog> createState() => _FollowUpDialogState();
}

class _FollowUpDialogState extends State<_FollowUpDialog> {
  final _summary = TextEditingController(text: 'Follow up on payment');
  final _note = TextEditingController();
  final _due = TextEditingController(
    text: dateToApi(DateTime.now().add(const Duration(days: 3))),
  );
  List<CompanyPerson> _people = const [];
  String? _assignee;
  var _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    widget.records.people(widget.token, widget.companyId).then((people) {
      if (mounted) {
        setState(() => _people = people);
      }
    }, onError: (_) {});
  }

  @override
  void dispose() {
    _summary.dispose();
    _note.dispose();
    _due.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.records.addActivity(
        widget.token,
        widget.companyId,
        widget.kind,
        widget.recordId,
        summary: _summary.text.trim(),
        dueDate: _due.text.trim(),
        note: _note.text.trim(),
        assignedTo: _assignee,
      );
      if (mounted) {
        Navigator.of(context).pop(true);
      }
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = error.message;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Plan a follow-up'),
      content: SizedBox(
        width: 440,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(widget.label, style: ZoomType.muted),
            Text(
              'This is a reminder for your team. Nothing is sent to the customer.',
              style: ZoomType.muted,
            ),
            TextField(
              key: const Key('follow-up-summary'),
              controller: _summary,
              decoration: const InputDecoration(labelText: 'Summary'),
            ),
            AccountingDateField(controller: _due, label: 'Due date'),
            DropdownButtonFormField<String?>(
              key: ValueKey('follow-up-assignee-${_people.length}'),
              initialValue: _assignee,
              isExpanded: true,
              decoration: const InputDecoration(labelText: 'Assigned to'),
              items: [
                const DropdownMenuItem<String?>(
                  value: null,
                  child: Text('Nobody yet'),
                ),
                for (final person in _people)
                  DropdownMenuItem<String?>(
                    value: person.id,
                    child: Text(person.username),
                  ),
              ],
              onChanged: (value) => setState(() => _assignee = value),
            ),
            TextField(
              controller: _note,
              maxLines: 2,
              decoration: const InputDecoration(labelText: 'Note'),
            ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  _error!,
                  style: const TextStyle(color: ZoomColors.danger),
                ),
              ),
          ],
        ),
      ),
      actions: [
        ZoomQuietButton(
          label: 'Cancel',
          onPressed: _saving ? null : () => Navigator.of(context).pop(false),
        ),
        ZoomPrimaryButton(
          key: const Key('follow-up-save'),
          label: _saving ? 'Saving...' : 'Plan',
          onPressed: _saving ? null : _save,
        ),
      ],
    );
  }
}
