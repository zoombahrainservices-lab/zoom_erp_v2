import 'package:flutter/material.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import 'date_fields.dart';
import 'jobs_api.dart';
import 'ledger_api.dart';
import 'list_report_pdf.dart';
import 'local_files.dart';
import 'party_search_field.dart';
import 'report_chart.dart';
import 'report_excel.dart';
import 'sales_api.dart';
import 'shell/zoom_nav.dart';
import 'ui/list_memory.dart';
import 'ui/zoom_control_panel.dart';
import 'ui/zoom_list_view.dart';
import 'zoom_design.dart';

const transactionTypes = [
  ('sales_invoice', 'Customer invoice'),
  ('customer_receipt', 'Customer receipt'),
  ('customer_credit', 'Credit note'),
  ('customer_charge', 'Customer charge'),
  ('customer_refund', 'Customer refund'),
  ('supplier_bill', 'Supplier bill'),
  ('direct_expense', 'Expense'),
  ('supplier_payment', 'Supplier payment'),
  ('supplier_credit', 'Supplier credit'),
  ('supplier_charge', 'Supplier charge'),
  ('supplier_refund', 'Supplier refund'),
  ('bank_transfer', 'Transfer'),
  ('bank_charge', 'Bank charge'),
  ('bank_interest', 'Bank interest'),
  ('journal', 'Journal entry'),
];

String transactionTypeLabel(String kind) => transactionTypes
    .firstWhere((option) => option.$1 == kind, orElse: () => (kind, kind))
    .$2;

/// One row per business event. Transfers between the company's own accounts
/// are shown apart from money in and out. Totals, Excel, and print all use the
/// server's figures for the same filters.
class TransactionsReportScreen extends StatefulWidget {
  const TransactionsReportScreen({
    required this.sales,
    required this.ledger,
    required this.token,
    required this.companyId,
    required this.companyName,
    super.key,
  });

  final SalesApi sales;
  final LedgerApi ledger;
  final String token;
  final String companyId;
  final String companyName;

  @override
  State<TransactionsReportScreen> createState() =>
      _TransactionsReportScreenState();
}

class _TransactionsReportScreenState extends State<TransactionsReportScreen>
    with RefreshOnChange {
  static const _pageSize = 50;
  late final _jobs = JobsApi(widget.sales);
  final _generation = LoadGeneration();
  final _from = TextEditingController();
  final _to = TextEditingController();
  Map<String, dynamic> _page = const {};
  List<Map<String, dynamic>> _rows = const [];
  List<LedgerAccount> _accounts = const [];
  List<Map<String, dynamic>> _jobOptions = const [];
  var _offset = 0;
  var _loading = false;
  var _working = false;
  var _started = false;
  String? _error;
  String? _notice;

  ListState get _memory => ListMemoryScope.of(context).of('transactions');

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started) {
      return;
    }
    _started = true;
    final now = DateTime.now();
    _from.text =
        _memory.filters['from'] ?? dateToApi(DateTime(now.year, now.month, 1));
    _to.text = _memory.filters['to'] ?? dateToApi(now);
    _load();
    _loadChoices();
  }

  @override
  void dispose() {
    _from.dispose();
    _to.dispose();
    super.dispose();
  }

  @override
  void refreshData() => _load();

  Future<void> _loadChoices() async {
    try {
      final accounts = await widget.ledger.accounts(
        widget.token,
        widget.companyId,
      );
      final jobs = await _jobs.jobs(widget.token, widget.companyId);
      if (mounted) {
        setState(() {
          _accounts = accounts;
          _jobOptions = JobsApi.rows(jobs['jobs']);
        });
      }
    } on LedgerException {
      // The account and job filters stay empty; the report itself still loads.
    }
  }

  Map<String, String?> _parameters({bool all = false}) {
    final filters = _memory.filters;
    return {
      'from': _from.text.trim(),
      'to': _to.text.trim(),
      'types': filters['types'],
      'status': filters['status'],
      'organization_id': filters['organization_id'],
      'job_id': filters['job_id'],
      'account_id': filters['account_id'],
      'search': _memory.search,
      'order': filters['order'],
      if (!all) 'offset': '$_offset',
      if (!all) 'limit': '$_pageSize',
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
      final page = await _jobs.transactions(
        widget.token,
        widget.companyId,
        _parameters(),
      );
      if (!mounted || !_generation.current(generation)) {
        return;
      }
      setState(() {
        _page = page;
        _rows = JobsApi.rows(page['rows']);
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
      if (value == null || value.isEmpty) {
        _memory.filters.remove(key);
      } else {
        _memory.filters[key] = value;
      }
    });
    _load();
  }

  Set<String> get _types =>
      {...?_memory.filters['types']?.split(',')}
        ..removeWhere((kind) => kind.isEmpty);

  void _toggleType(String kind) {
    final types = _types;
    if (!types.remove(kind)) {
      types.add(kind);
    }
    _setFilter(
      'types',
      [
        for (final option in transactionTypes)
          if (types.contains(option.$1)) option.$1,
      ].join(','),
    );
  }

  void _applyDates() {
    final invalid = validateReportRange(_from.text, _to.text);
    if (invalid != null) {
      setState(() => _error = invalid);
      return;
    }
    _memory.filters['from'] = _from.text.trim();
    _memory.filters['to'] = _to.text.trim();
    _offset = 0;
    _load();
  }

  static const _headers = [
    'Date',
    'Type',
    'Number',
    'Party',
    'Description',
    'Accounts',
    'Jobs',
    'Status',
    'Money in',
    'Money out',
    'Transfer in',
    'Transfer out',
  ];

  List<String> _cells(Map row) => [
    '${row['date']}',
    transactionTypeLabel('${row['kind']}'),
    '${row['number']}',
    '${row['party'] ?? ''}',
    '${row['description']}',
    '${row['accounts'] ?? ''}',
    '${row['jobs'] ?? ''}',
    zoomStateLabel('${row['status']}'),
    '${row['money_in']}',
    '${row['money_out']}',
    '${row['transfer_in']}',
    '${row['transfer_out']}',
  ];

  List<String> _totalCells(Map totals) => [
    'Total',
    '${totals['count'] ?? 0} transactions',
    '',
    '',
    'Net money ${totals['net_money'] ?? ''}',
    '',
    '',
    '',
    '${totals['money_in'] ?? ''}',
    '${totals['money_out'] ?? ''}',
    '${totals['transfers_in'] ?? ''}',
    '${totals['transfers_out'] ?? ''}',
  ];

  Future<Map<String, dynamic>?> _fullReport() async {
    try {
      final page = await _jobs.transactions(
        widget.token,
        widget.companyId,
        _parameters(all: true),
      );
      if (page['truncated'] == true) {
        setState(
          () => _error =
              'Narrow the dates or filters: the report is too long to export.',
        );
        return null;
      }
      return page;
    } on LedgerException catch (error) {
      setState(() => _error = error.message);
      return null;
    }
  }

  Future<void> _export() async {
    setState(() {
      _working = true;
      _notice = null;
      _error = null;
    });
    final page = await _fullReport();
    if (page != null && mounted) {
      final rows = JobsApi.rows(page['rows']);
      final totals = page['totals'] is Map ? page['totals'] as Map : const {};
      final body = [for (final row in rows) _cells(row), _totalCells(totals)];
      final bytes = buildReportXlsx(
        sheetName: 'Transactions',
        title: 'Transaction register',
        details: [
          widget.companyName,
          '${page['from']} to ${page['to']}',
          if ('${page['scope'] ?? ''}'.isNotEmpty) '${page['scope']}',
        ],
        headers: _headers,
        rows: body,
        boldRows: {body.length - 1},
        amountFrom: 8,
      );
      final path = await saveWorkbookDownload(
        'transaction-register-${page['from']}-${page['to']}.xlsx',
        bytes,
      );
      if (mounted) {
        setState(() => _notice = 'Saved to $path');
      }
    }
    if (mounted) {
      setState(() => _working = false);
    }
  }

  Future<void> _exportPdf() async {
    setState(() {
      _working = true;
      _notice = null;
      _error = null;
    });
    final page = await _fullReport();
    if (page != null && mounted) {
      final rows = JobsApi.rows(page['rows']);
      final totals = page['totals'] is Map ? page['totals'] as Map : const {};
      final body = [for (final row in rows) _cells(row), _totalCells(totals)];
      final path = await saveToDownloads(
        'transaction-register-${page['from']}-${page['to']}.pdf',
        await buildListReportPdf(
          title: 'Transaction register',
          companyName: widget.companyName,
          details: [
            '${page['from']} to ${page['to']}',
            if ('${page['scope'] ?? ''}'.isNotEmpty) '${page['scope']}',
          ],
          headers: _headers,
          rows: body,
          amountFrom: 8,
        ),
      );
      if (mounted) {
        setState(() => _notice = 'Saved to $path');
      }
    }
    if (mounted) {
      setState(() => _working = false);
    }
  }

  Future<void> _print() async {
    setState(() {
      _working = true;
      _notice = null;
      _error = null;
    });
    final page = await _fullReport();
    if (page != null && mounted) {
      final rows = JobsApi.rows(page['rows']);
      final totals = page['totals'] is Map ? page['totals'] as Map : const {};
      final document = pw.Document();
      document.addPage(
        pw.MultiPage(
          pageFormat: PdfPageFormat.a4.landscape,
          margin: const pw.EdgeInsets.all(24),
          build: (context) => [
            pw.Text(
              'Transaction register',
              style: const pw.TextStyle(fontSize: 16),
            ),
            pw.Text(widget.companyName),
            pw.Text('${page['from']} to ${page['to']}'),
            if ('${page['scope'] ?? ''}'.isNotEmpty)
              pw.Text('${page['scope']}'),
            pw.SizedBox(height: 8),
            pw.TableHelper.fromTextArray(
              headers: _headers,
              data: [for (final row in rows) _cells(row), _totalCells(totals)],
              cellStyle: const pw.TextStyle(fontSize: 7),
              headerStyle: pw.TextStyle(
                fontSize: 7,
                fontWeight: pw.FontWeight.bold,
              ),
              cellAlignments: {
                for (var index = 8; index < 12; index += 1)
                  index: pw.Alignment.centerRight,
              },
            ),
          ],
        ),
      );
      final bytes = await document.save();
      final path = await openForPrint(
        'transaction-register-${page['from']}-${page['to']}.pdf',
        bytes,
      );
      if (mounted) {
        setState(() => _notice = 'Opened for printing: $path');
      }
    }
    if (mounted) {
      setState(() => _working = false);
    }
  }

  void _openRow(Map<String, dynamic> row) {
    final nav = ZoomNav.maybeOf(context);
    if (nav == null) {
      return;
    }
    final id = '${row['document_id']}';
    switch ('${row['kind']}') {
      case 'sales_invoice':
        nav.open('invoices', ZoomOpenArgs(recordId: id));
      case 'customer_receipt':
        nav.open('receipts', ZoomOpenArgs(recordId: id));
      case 'customer_credit' || 'customer_charge':
        nav.open('customer-corrections', ZoomOpenArgs(recordId: id));
      case 'supplier_bill':
        nav.open('bills', ZoomOpenArgs(recordId: id));
      case 'direct_expense':
        nav.open('expenses', ZoomOpenArgs(recordId: id));
      case 'supplier_payment':
        nav.open('supplier-payments', ZoomOpenArgs(recordId: id));
      case 'supplier_credit' || 'supplier_charge':
        nav.open('supplier-corrections', ZoomOpenArgs(recordId: id));
      case 'bank_transfer':
        nav.open('bank-transfers', ZoomOpenArgs(recordId: id));
      case 'bank_charge' ||
          'bank_interest' ||
          'customer_refund' ||
          'supplier_refund':
        nav.open('bank-transactions');
      default:
        nav.open('journal-entries');
    }
  }

  @override
  Widget build(BuildContext context) {
    final memory = _memory;
    final filters = memory.filters;
    final types = _types;
    final status = filters['status'];
    final order = filters['order'] ?? 'asc';
    final totals = _page['totals'] is Map ? _page['totals'] as Map : const {};
    final total = (_page['total_rows'] as num?)?.toInt() ?? 0;
    final jobId = filters['job_id'];
    final accountId = filters['account_id'];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ZoomControlPanel(
          crumbs: ZoomNav.maybeOf(context)?.crumbs() ?? const [],
          actions: [
            ZoomActionItem(
              key: const Key('transactions-export'),
              label: 'Export to Excel',
              onPressed: _working ? null : _export,
            ),
            ZoomActionItem(
              key: const Key('transactions-export-pdf'),
              label: 'Download PDF',
              onPressed: _working ? null : _exportPdf,
            ),
            ZoomActionItem(
              key: const Key('transactions-print'),
              label: 'Print',
              onPressed: _working ? null : _print,
            ),
          ],
          onRefresh: _load,
          refreshing: _loading,
          pager: total == 0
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
            hint: 'Search number, party, description, or reference',
            facets: [
              if (types.isNotEmpty)
                ZoomFacet(
                  label: 'Type',
                  value: types.map(transactionTypeLabel).join(', '),
                  onRemove: () => _setFilter('types', null),
                ),
              if (status != null)
                ZoomFacet(
                  label: 'Status',
                  value: zoomStateLabel(status),
                  onRemove: () => _setFilter('status', null),
                ),
              if (order == 'desc')
                ZoomFacet(
                  label: 'Order',
                  value: 'Newest first',
                  onRemove: () => _setFilter('order', null),
                ),
            ],
            filters: [
              for (final option in transactionTypes)
                ZoomMenuOption(
                  id: 'type:${option.$1}',
                  label: option.$2,
                  selected: types.contains(option.$1),
                ),
              for (final option in const [
                ('posted', 'Posted'),
                ('reversed', 'Reversed'),
                ('reversal', 'Reversal entries'),
              ])
                ZoomMenuOption(
                  id: 'status:${option.$1}',
                  label: option.$2,
                  selected: status == option.$1,
                  group: 'Status',
                ),
            ],
            groupBy: [
              ZoomMenuOption(
                id: 'asc',
                label: 'Oldest first',
                selected: order == 'asc',
                group: 'Order',
              ),
              ZoomMenuOption(
                id: 'desc',
                label: 'Newest first',
                selected: order == 'desc',
                group: 'Order',
              ),
            ],
            onGroupBy: (id) =>
                _setFilter('order', id == 'desc' ? 'desc' : null),
            onFilter: (id) {
              final parts = id.split(':');
              if (parts.length != 2) {
                return;
              }
              if (parts[0] == 'type') {
                _toggleType(parts[1]);
              } else {
                _setFilter('status', status == parts[1] ? null : parts[1]);
              }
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
              width: 420,
              child: AccountingDateRange(from: _from, to: _to, enabled: !_loading),
            ),
            ZoomOutlineButton(
              key: const Key('transactions-apply'),
              label: 'Apply',
              onPressed: _loading ? null : _applyDates,
            ),
            ZoomOutlineButton(
              key: const Key('transactions-refresh'),
              label: 'Refresh',
              onPressed: _loading ? null : _load,
            ),
            SizedBox(
              width: 240,
              child: PartySearchField(
                key: ValueKey(
                  'transactions-party-${filters['organization_id']}',
                ),
                ledger: widget.ledger,
                token: widget.token,
                companyId: widget.companyId,
                role: '',
                label: 'Contact',
                selectedId: filters['organization_id'],
                allowEmpty: true,
                emptySelectionLabel: 'All contacts',
                onSelected: (party) =>
                    _setFilter('organization_id', party?['id'] as String?),
              ),
            ),
            SizedBox(
              width: 200,
              child: DropdownButtonFormField<String?>(
                key: ValueKey('transactions-job-${_jobOptions.length}-$jobId'),
                initialValue: _jobOptions.any((job) => job['id'] == jobId)
                    ? jobId
                    : null,
                isExpanded: true,
                decoration: const InputDecoration(labelText: 'Job'),
                items: [
                  const DropdownMenuItem<String?>(
                    value: null,
                    child: Text('All jobs'),
                  ),
                  for (final job in _jobOptions)
                    DropdownMenuItem<String?>(
                      value: '${job['id']}',
                      child: Text(
                        '${job['code']} ${job['name']}',
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
                onChanged: (value) => _setFilter('job_id', value),
              ),
            ),
            SizedBox(
              width: 240,
              child: DropdownButtonFormField<String?>(
                key: ValueKey(
                  'transactions-account-${_accounts.length}-$accountId',
                ),
                initialValue:
                    _accounts.any((account) => account.id == accountId)
                    ? accountId
                    : null,
                isExpanded: true,
                decoration: const InputDecoration(labelText: 'Account'),
                items: [
                  const DropdownMenuItem<String?>(
                    value: null,
                    child: Text('All accounts'),
                  ),
                  for (final account in _accounts)
                    DropdownMenuItem<String?>(
                      value: account.id,
                      child: Text(
                        account.name,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
                onChanged: (value) => _setFilter('account_id', value),
              ),
            ),
          ],
        ),
        if (_notice != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: ZoomNotice(_notice!, tone: ZoomTone.success),
          ),
        if (_error != null && _rows.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: ZoomNotice(_error!, tone: ZoomTone.danger),
          ),
        const SizedBox(height: 12),
        _summary(totals),
        const SizedBox(height: 12),
        ZoomListView<Map<String, dynamic>>(
          key: const Key('transactions-list'),
          columns: [
            ZoomColumn(
              id: 'date',
              label: 'Date',
              text: (row) => '${row['date']}',
              width: 100,
            ),
            ZoomColumn(
              id: 'kind',
              label: 'Type',
              text: (row) => transactionTypeLabel('${row['kind']}'),
              width: 130,
            ),
            ZoomColumn(
              id: 'number',
              label: 'Number',
              text: (row) => '${row['number']}',
              width: 120,
            ),
            ZoomColumn(
              id: 'party',
              label: 'Party',
              text: (row) => '${row['party'] ?? ''}',
              width: 150,
              optional: true,
            ),
            ZoomColumn(
              id: 'description',
              label: 'Description',
              text: (row) => '${row['description']}',
              width: 200,
              flex: 2,
              optional: true,
            ),
            ZoomColumn(
              id: 'accounts',
              label: 'Accounts',
              text: (row) => '${row['accounts'] ?? ''}',
              width: 160,
              optional: true,
              hiddenByDefault: true,
            ),
            ZoomColumn(
              id: 'jobs',
              label: 'Jobs',
              text: (row) => '${row['jobs'] ?? ''}',
              width: 100,
              optional: true,
              hiddenByDefault: true,
            ),
            ZoomColumn(
              id: 'status',
              label: 'Status',
              text: (row) => zoomStateLabel('${row['status']}'),
              build: (row) => ZoomStatusTag.state('${row['status']}'),
              width: 100,
            ),
            ZoomColumn(
              id: 'money_in',
              label: 'Money in',
              text: (row) => _blankZero(row['money_in']),
              numeric: true,
              width: 110,
            ),
            ZoomColumn(
              id: 'money_out',
              label: 'Money out',
              text: (row) => _blankZero(row['money_out']),
              numeric: true,
              width: 110,
            ),
            ZoomColumn(
              id: 'transfer',
              label: 'Transfer',
              text: (row) => row['kind'] == 'bank_transfer'
                  ? '${row['transfer_out']} moved'
                  : '',
              numeric: true,
              width: 120,
              optional: true,
            ),
          ],
          rows: _rows,
          rowKey: (row) => '${row['kind']}-${row['journal_id']}',
          onOpen: _openRow,
          highlight: (row) => row['kind'] == 'bank_transfer',
          loading: _loading && _rows.isEmpty,
          error: _rows.isEmpty ? _error : null,
          onRetry: _load,
          empty: 'No transactions in this period.',
          totals: {
            'money_in': '${totals['money_in'] ?? ''}',
            'money_out': '${totals['money_out'] ?? ''}',
            'transfer': '${totals['transfers_out'] ?? ''}',
          },
          totalsLabel: 'Total of ${totals['count'] ?? 0}',
        ),
        const SizedBox(height: 8),
        if ('${_page['note'] ?? ''}'.isNotEmpty)
          Text('${_page['note']}', style: ZoomType.muted),
        if ('${_page['scope'] ?? ''}'.isNotEmpty)
          Text('${_page['scope']}', style: ZoomType.muted),
      ],
    );
  }

  String _blankZero(Object? value) =>
      value == null || value == '0.000' ? '' : '$value';

  Widget _summary(Map totals) {
    final byType = JobsApi.rows(totals['by_type']);
    Widget tile(String label, Object? amount, {Key? key}) => Container(
      key: key,
      width: 160,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        border: Border.all(color: ZoomColors.lineSoft),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: ZoomType.muted),
          Text(
            'BHD ${amount ?? '0.000'}',
            style: const TextStyle(
              fontWeight: FontWeight.w700,
              color: ZoomColors.ink,
            ),
          ),
        ],
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ReportChart(
          subtitle:
              'Money in and money out for the period. Transfers between the company\'s own accounts are kept apart.',
          kpis: [
            ReportKpi('Money in', reportBhd(totals['money_in'])),
            ReportKpi('Money out', reportBhd(totals['money_out'])),
            ReportKpi(
              'Net money',
              reportBhd(totals['net_money']),
              color: reportTone(totals['net_money']),
            ),
          ],
          measures: const [ReportMeasure('Amount', ZoomColors.action)],
          groups: [
            ReportBarGroup('Money in', ['${totals['money_in'] ?? '0.000'}']),
            ReportBarGroup(
              'Money out',
              ['${totals['money_out'] ?? '0.000'}'],
              color: ZoomColors.warning,
            ),
            ReportBarGroup(
              'Net money',
              ['${totals['net_money'] ?? '0.000'}'],
              color: reportTone(totals['net_money']),
            ),
            for (final row in byType)
              ReportBarGroup(transactionTypeLabel('${row['kind']}'), [
                '${row['amount'] ?? '0.000'}',
              ]),
          ],
        ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            tile(
              'Money in',
              totals['money_in'],
              key: const Key('transactions-money-in'),
            ),
            tile(
              'Money out',
              totals['money_out'],
              key: const Key('transactions-money-out'),
            ),
            tile(
              'Net money',
              totals['net_money'],
              key: const Key('transactions-net'),
            ),
            tile('Moved between own accounts', totals['transfers_out']),
          ],
        ),
        if (byType.isNotEmpty) ...[
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              for (final row in byType)
                ActionChip(
                  key: Key('transactions-type-${row['kind']}'),
                  label: Text(
                    '${transactionTypeLabel('${row['kind']}')} ${row['count']}',
                  ),
                  onPressed: () => _setFilter('types', '${row['kind']}'),
                ),
            ],
          ),
        ],
      ],
    );
  }
}
