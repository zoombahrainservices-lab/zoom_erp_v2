import 'package:flutter/material.dart';

import 'date_fields.dart';
import 'ledger_api.dart';
import 'local_files.dart';
import 'ledger_page.dart';
import 'report_chart.dart';
import 'report_excel.dart';
import 'zoom_design.dart';

class BooksScreen extends StatefulWidget {
  const BooksScreen({
    required this.api,
    required this.token,
    required this.companyId,
    required this.companyName,
    this.onSignedOut,
    this.initialReport = 'Day book',
    super.key,
  });

  /// The shell opens one report per menu entry.
  final String initialReport;

  final LedgerApi api;
  final String token;
  final String companyId;
  final String companyName;
  final VoidCallback? onSignedOut;

  @override
  State<BooksScreen> createState() => _BooksScreenState();
}

class _BooksScreenState extends State<BooksScreen> {
  final _from = TextEditingController();
  final _to = TextEditingController();
  final _reportSearch = TextEditingController();
  var _report = 'Day book';
  Map<String, dynamic>? _result;
  var _busy = false;
  String? _error;
  String? _notice;

  @override
  void initState() {
    super.initState();
    _report = widget.initialReport;
  }

  @override
  void dispose() {
    _from.dispose();
    _to.dispose();
    _reportSearch.dispose();
    super.dispose();
  }

  bool get _asOfReport =>
      _report == 'Trial balance' ||
      _report == 'Balance sheet' ||
      _report.endsWith('reconciliation');

  Future<void> _load() async {
    if (_busy) {
      return;
    }
    final invalid = validateReportRange(
      _from.text,
      _to.text,
      asOf: _asOfReport,
    );
    if (invalid != null) {
      setState(() {
        _error = invalid;
        _result = null;
        _notice = null;
      });
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
      _result = null;
    });
    final from = _from.text.trim();
    final to = _to.text.trim();
    final path = switch (_report) {
      'General ledger' =>
        'reports/general-ledger?from=${Uri.encodeQueryComponent(from)}&to=${Uri.encodeQueryComponent(to)}',
      'Trial balance' =>
        'reports/trial-balance?to=${Uri.encodeQueryComponent(to)}',
      'Profit and loss' =>
        'reports/profit-and-loss?from=${Uri.encodeQueryComponent(from)}&to=${Uri.encodeQueryComponent(to)}',
      'Balance sheet' =>
        'reports/balance-sheet?to=${Uri.encodeQueryComponent(to)}',
      'Cash flow' =>
        'reports/cash-flow?from=${Uri.encodeQueryComponent(from)}&to=${Uri.encodeQueryComponent(to)}',
      'Changes in equity' =>
        'reports/changes-in-equity?from=${Uri.encodeQueryComponent(from)}&to=${Uri.encodeQueryComponent(to)}',
      'Receivables reconciliation' =>
        'reports/receivables-control?as_of=${Uri.encodeQueryComponent(to)}',
      'Payables reconciliation' =>
        'reports/payables-control?as_of=${Uri.encodeQueryComponent(to)}',
      _ =>
        'reports/day-book?from=${Uri.encodeQueryComponent(from)}&to=${Uri.encodeQueryComponent(to)}',
    };
    try {
      final result = await widget.api.report(
        widget.token,
        widget.companyId,
        path,
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _result = result;
        _busy = false;
      });
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      if (error.statusCode == 401) {
        (widget.onSignedOut ?? () => Navigator.pop(context, 'signed-out'))();
        return;
      }
      setState(() {
        _result = null;
        _busy = false;
        _error = error.message;
      });
    }
  }

  static const _catalog = <(String, String)>[
    ('Ledgers', 'Day book'),
    ('Ledgers', 'General ledger'),
    ('Ledgers', 'Trial balance'),
    ('Statements', 'Profit and loss'),
    ('Statements', 'Balance sheet'),
    ('Statements', 'Cash flow'),
    ('Statements', 'Changes in equity'),
    ('Control', 'Receivables reconciliation'),
    ('Control', 'Payables reconciliation'),
  ];

  Widget _reportPicker() {
    final query = _reportSearch.text.trim().toLowerCase();
    final choices = [
      for (final entry in _catalog)
        if (query.isEmpty ||
            entry.$1.toLowerCase().contains(query) ||
            entry.$2.toLowerCase().contains(query))
          entry,
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Align(
          alignment: Alignment.centerLeft,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 360),
            child: TextField(
              key: const Key('books-report-search'),
              controller: _reportSearch,
              decoration: const InputDecoration(labelText: 'Find a report'),
              onChanged: (_) => setState(() {}),
            ),
          ),
        ),
        const SizedBox(height: ZoomSpace.button),
        Align(
          alignment: Alignment.centerLeft,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: DropdownButtonFormField<String>(
              key: const Key('books-report'),
              initialValue: choices.any((entry) => entry.$2 == _report)
                  ? _report
                  : null,
              isExpanded: true,
              decoration: const InputDecoration(labelText: 'Report'),
              items: [
                for (final entry in choices)
                  DropdownMenuItem(
                    value: entry.$2,
                    child: Text('${entry.$1} · ${entry.$2}'),
                  ),
              ],
              onChanged: _busy
                  ? null
                  : (value) {
                      if (value == null || value == _report) {
                        return;
                      }
                      setState(() {
                        _report = value;
                        _result = null;
                        _error = null;
                      });
                    },
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final result = _result;
    return LedgerPage(
      title: 'Reports',
      embedded: true,
      children: [
        if (_asOfReport)
          Align(
            alignment: Alignment.centerLeft,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 280),
              child: AccountingDateField(
                controller: _to,
                label: 'As of Date',
                enabled: !_busy,
              ),
            ),
          )
        else
          AccountingDateRange(from: _from, to: _to, enabled: !_busy),
        const SizedBox(height: ZoomSpace.button),
        _reportPicker(),
        const SizedBox(height: ZoomSpace.button),
        ZoomButtonRow(
          children: [
            ZoomToolbarButton(
              key: const Key('books-run'),
              label: 'Apply',
              onPressed: _busy ? null : _load,
            ),
            ZoomOutlineButton(
              key: const Key('books-refresh'),
              label: 'Refresh',
              onPressed: _busy ? null : _load,
            ),
            ZoomOutlineButton(
              key: const Key('books-excel'),
              label: 'Download Excel',
              onPressed: _busy || result == null ? null : _downloadExcel,
            ),
          ],
        ),
        if (_notice != null) ...[
          const SizedBox(height: ZoomSpace.chip),
          ZoomNotice(_notice!, tone: ZoomTone.success),
        ],
        if (_busy) const LinearProgressIndicator(minHeight: 2),
        if (_error != null) ...[
          LedgerErrorText(_error),
          Align(
            alignment: Alignment.centerLeft,
            child: ZoomQuietButton(
              key: const Key('books-retry'),
              label: 'Retry',
              onPressed: _busy ? null : _load,
            ),
          ),
        ],
        if (result != null) ...[
          const SizedBox(height: 12),
          Text(result['basis'] as String? ?? ''),
          if (result['scope'] is Map &&
              result['scope']['complete'] == false) ...[
            const SizedBox(height: 8),
            Text(
              '${result['scope']['note']}',
              key: const Key('books-scope-note'),
              style: ZoomType.muted,
            ),
          ],
          const SizedBox(height: 12),
          _chart(result),
          const SizedBox(height: 12),
          _table(result),
        ],
      ],
    );
  }

  Future<void> _downloadExcel() async {
    final result = _result;
    if (result == null || _busy) {
      return;
    }
    final sheet = _sheet(result);
    final asOf = _asOfReport;
    final bytes = buildReportXlsx(
      sheetName: _report,
      title: _report,
      details: [
        widget.companyName,
        asOf
            ? 'As of ${_to.text.trim()}'
            : '${_from.text.trim()}  to  ${_to.text.trim()}',
        'Amounts in BHD',
      ],
      headers: sheet.headers,
      rows: [for (final row in sheet.rows) row.cells],
      boldRows: {
        for (var index = 0; index < sheet.rows.length; index += 1)
          if (sheet.rows[index].bold) index,
      },
      amountFrom: sheet.amountFrom,
    );
    final from = _from.text.trim().isEmpty ? 'start' : _from.text.trim();
    final to = _to.text.trim().isEmpty ? 'end' : _to.text.trim();
    final name = _asOfReport
        ? '${_report.toLowerCase().replaceAll(' ', '-')}-$to.xlsx'
        : '${_report.toLowerCase().replaceAll(' ', '-')}-$from-to-$to.xlsx';
    final saved = await saveToDownloads(name, bytes);
    if (!mounted) {
      return;
    }
    setState(() => _notice = saved);
  }

  String _partyName(Object? value) {
    final name = value?.toString().trim() ?? '';
    return name.isEmpty ? '—' : name;
  }

  String _partySuffix(Object? value) {
    final name = value?.toString().trim() ?? '';
    return name.isEmpty ? '' : '  ·  $name';
  }

  Widget _chart(Map<String, dynamic> result) {
    final chart = switch (_report) {
      'Profit and loss' => ReportChart(
        subtitle: 'Revenue down to net profit for the selected dates. Gross profit is revenue minus cost of sales.',
        kpis: [
          ReportKpi('Revenue', reportBhd(result['revenue'])),
          ReportKpi(
            'Gross profit',
            reportBhd(result['gross_profit']),
            color: reportTone(result['gross_profit']),
          ),
          ReportKpi(
            'Net profit',
            reportBhd(result['net_profit']),
            color: reportTone(result['net_profit']),
          ),
        ],
        measures: const [ReportMeasure('Amount', ZoomColors.action)],
        groups: [
          ReportBarGroup('Revenue', ['${result['revenue']}']),
          ReportBarGroup('Cost of sales', [
            '${result['cost_of_sales']}',
          ], color: ZoomColors.warning),
          ReportBarGroup('Gross profit', [
            '${result['gross_profit']}',
          ], color: reportTone(result['gross_profit'])),
          ReportBarGroup('Operating expenses', [
            '${result['operating_expenses']}',
          ], color: ZoomColors.warning),
          ReportBarGroup('Operating profit', [
            '${result['operating_profit']}',
          ], color: reportTone(result['operating_profit'])),
          ReportBarGroup('Net profit', [
            '${result['net_profit']}',
          ], color: reportTone(result['net_profit'])),
        ],
      ),
      'Balance sheet' => ReportChart(
        subtitle: 'Assets, liabilities, and equity as of the selected date.',
        kpis: [
          ReportKpi('Assets', reportBhd(result['asset_total'])),
          ReportKpi('Liabilities', reportBhd(result['liability_total'])),
          ReportKpi('Equity', reportBhd(result['equity_total'])),
        ],
        measures: const [ReportMeasure('Amount', ZoomColors.action)],
        groups: [
          ReportBarGroup('Assets', ['${result['asset_total']}']),
          ReportBarGroup('Liabilities', [
            '${result['liability_total']}',
          ], color: ZoomColors.warning),
          ReportBarGroup('Equity', [
            '${result['equity_total']}',
          ], color: ZoomColors.success),
        ],
      ),
      'Cash flow' => ReportChart(
        subtitle: 'Operating, investing, and financing movement, then the net change in cash.',
        kpis: [
          ReportKpi('Opening cash', reportBhd(result['opening_cash'])),
          ReportKpi(
            'Net change',
            reportBhd(result['net_change']),
            color: reportTone(result['net_change']),
          ),
          ReportKpi('Closing cash', reportBhd(result['closing_cash'])),
        ],
        measures: const [ReportMeasure('Amount', ZoomColors.action)],
        groups: [
          ReportBarGroup('Operating', ['${result['operating']}']),
          ReportBarGroup('Investing', [
            '${result['investing']}',
          ], color: ZoomColors.warning),
          ReportBarGroup('Financing', ['${result['financing']}']),
          ReportBarGroup('Net change', [
            '${result['net_change']}',
          ], color: reportTone(result['net_change'])),
        ],
      ),
      'Changes in equity' => ReportChart(
        subtitle:
            'How equity moved from the opening balance to the closing balance.',
        kpis: [
          ReportKpi('Opening', reportBhd(result['opening'])),
          ReportKpi(
            'Profit',
            reportBhd(result['profit']),
            color: reportTone(result['profit']),
          ),
          ReportKpi('Closing', reportBhd(result['closing'])),
        ],
        measures: const [ReportMeasure('Amount', ZoomColors.action)],
        groups: [
          ReportBarGroup('Opening', ['${result['opening']}']),
          ReportBarGroup('Profit', [
            '${result['profit']}',
          ], color: reportTone(result['profit'])),
          ReportBarGroup('Other movements', ['${result['other_movements']}']),
          ReportBarGroup('Closing', ['${result['closing']}']),
        ],
      ),
      'Trial balance' => _accountChart(
        result['accounts'],
        'Debit and credit for the largest accounts. The table has every account.',
        [
          ReportKpi('Debit', reportBhd(result['debit_total'])),
          ReportKpi('Credit', reportBhd(result['credit_total'])),
        ],
        const [
          ReportMeasure('Debit', ZoomColors.action),
          ReportMeasure('Credit', ZoomColors.warning),
        ],
        'debit',
        'credit',
      ),
      'General ledger' => _accountChart(
        result['accounts'],
        'Closing balance of the largest accounts. The table has every account and its lines.',
        [
          ReportKpi('Opening', reportBhd(result['opening_total'])),
          ReportKpi('Debit', reportBhd(result['movement_debit_total'])),
          ReportKpi('Credit', reportBhd(result['movement_credit_total'])),
          ReportKpi('Closing', reportBhd(result['closing_total'])),
        ],
        const [ReportMeasure('Closing', ZoomColors.action)],
        'closing',
        null,
      ),
      'Receivables reconciliation' || 'Payables reconciliation' => ReportChart(
        subtitle: 'The control account against the party balances. A difference needs the items in the table.',
        kpis: [
          ReportKpi('Control account', reportBhd(result['control_balance'])),
          ReportKpi('Party balances', reportBhd(result['subledger_balance'])),
          ReportKpi(
            'Difference',
            reportBhd(result['difference']),
            color: reportAmount(result['difference']) == BigInt.zero
                ? ZoomColors.success
                : ZoomColors.danger,
          ),
        ],
        measures: const [ReportMeasure('Amount', ZoomColors.action)],
        groups: [
          ReportBarGroup('Control account', ['${result['control_balance']}']),
          ReportBarGroup('Party balances', ['${result['subledger_balance']}']),
          ReportBarGroup(
            'Difference',
            ['${result['difference']}'],
            color: reportAmount(result['difference']) == BigInt.zero
                ? ZoomColors.success
                : ZoomColors.danger,
          ),
        ],
      ),
      _ => ReportChart(
        subtitle: 'Debit and credit posted in the selected dates.',
        kpis: [
          ReportKpi('Debit', reportBhd(result['debit_total'])),
          ReportKpi('Credit', reportBhd(result['credit_total'])),
        ],
        measures: const [ReportMeasure('Amount', ZoomColors.action)],
        groups: [
          ReportBarGroup('Debit', ['${result['debit_total']}']),
          ReportBarGroup('Credit', [
            '${result['credit_total']}',
          ], color: ZoomColors.warning),
        ],
      ),
    };
    return chart;
  }

  Widget _accountChart(
    Object? accounts,
    String subtitle,
    List<ReportKpi> kpis,
    List<ReportMeasure> measures,
    String first,
    String? second,
  ) {
    final rows = [
      for (final row in accounts is List ? accounts : const [])
        if (row is Map) row,
    ];
    rows.sort((left, right) {
      final leftSize = _accountSize(left, first, second);
      final rightSize = _accountSize(right, first, second);
      return rightSize.compareTo(leftSize);
    });
    return ReportChart(
      subtitle: subtitle,
      kpis: kpis,
      measures: measures,
      groups: [
        for (final row in rows.take(8))
          ReportBarGroup('${row['code']} ${row['name']}', [
            '${row[first] ?? '0.000'}',
            if (second != null) '${row[second] ?? '0.000'}',
          ]),
      ],
    );
  }

  BigInt _accountSize(Map row, String first, String? second) {
    final primary = reportAmount(row[first]).abs();
    if (second == null) {
      return primary;
    }
    final other = reportAmount(row[second]).abs();
    return primary > other ? primary : other;
  }

  Widget _table(Map<String, dynamic> result) {
    final sheet = _sheet(result);
    return _ReportTable(
      headers: sheet.headers,
      amountFrom: sheet.amountFrom,
      columnWidths: sheet.columnWidths,
      empty: sheet.empty,
      rows: sheet.rows,
    );
  }

  _ReportSheet _reconciliationSheet(Map<String, dynamic> result) {
    final receivables = result['ledger'] == 'receivables';
    final differences = result['differences'] as List<dynamic>? ?? const [];
    final components = result['components'] as List<dynamic>? ?? const [];
    final parties = result['parties'] as List<dynamic>? ?? const [];
    return _ReportSheet(
      headers: const ['Item', 'Detail', 'Amount'],
      amountFrom: 2,
      columnWidths: const {
        0: FlexColumnWidth(3),
        1: FlexColumnWidth(4),
        2: FixedColumnWidth(150),
      },
      empty: null,
      rows: [
        _ReportRow([
          'Control account balance',
          '${result['control_account_code']} ${result['control_account_name']}',
          '${result['control_balance']}',
        ], bold: true),
        _ReportRow([
          receivables ? 'Customer balances' : 'Supplier balances',
          'Net of every document dated on or before ${result['as_of']}',
          '${result['subledger_balance']}',
        ], bold: true),
        _ReportRow([
          'Difference',
          'Control account minus party balances',
          '${result['difference']}',
        ], bold: true),
        _ReportRow([
          'Explained by the items below',
          '',
          '${result['explained_difference']}',
        ]),
        _ReportRow(
          [
            'Unexplained difference',
            'Must be 0.000. Anything else needs investigation.',
            '${result['unexplained_difference']}',
          ],
          bold: true,
          rowKey: const Key('books-unexplained'),
        ),
        _ReportRow([
          receivables
              ? 'Open invoices, charges, and openings'
              : 'Open bills, charges, and openings',
          'Gross amounts still outstanding',
          '${result['open_documents']}',
        ]),
        _ReportRow([
          'Available credits',
          receivables
              ? 'Credit notes not yet applied or refunded'
              : 'Supplier credits not yet applied or refunded',
          '${result['available_credits']}',
        ]),
        _ReportRow([
          receivables
              ? 'Unapplied receipts'
              : 'Unapplied payments and advances',
          'Received or paid but not yet allocated or refunded',
          '${result['unapplied_payments']}',
        ]),
        if (result['breakdown_difference'] != '0.000')
          _ReportRow([
            'Allocation breakdown difference',
            'Open documents less credits and unapplied amounts do not equal the party balances',
            '${result['breakdown_difference']}',
          ], bold: true),
        _ReportRow([
          'Documents by type',
          'Ledger amount on the control account',
          'Subledger',
        ], bold: true),
        for (final component in components)
          _ReportRow([
            '${component['label']} (${component['count']})',
            '${component['ledger']}',
            '${component['subledger']}',
          ]),
        _ReportRow([
          'Differences',
          'Select a journal to open it',
          '',
        ], bold: true),
        if (differences.isEmpty)
          const _ReportRow([
            'No differences',
            '',
            '',
          ], rowKey: Key('books-no-differences')),
        for (final item in differences)
          _ReportRow(
            [
              [
                item['accounting_date'] ?? '',
                if (item['journal_number'] != null)
                  'Journal ${item['journal_number']}',
                if (item['document_number'] != null &&
                    '${item['document_number']}'.isNotEmpty)
                  '${item['document_number']}',
                item['description'] ?? '',
              ].where((part) => '$part'.isNotEmpty).join('  ·  '),
              [
                '${item['explanation']}',
                if (item['organization_name'] != null)
                  '${item['organization_name']}',
                if (item['vertical_code'] != null)
                  'Vertical ${item['vertical_code']}',
              ].join('  ·  '),
              '${item['amount']}',
            ],
            onTap: item['journal_id'] is String
                ? () => _openJournal(item['journal_id'] as String)
                : null,
          ),
        _ReportRow([
          receivables ? 'Customers' : 'Suppliers',
          'Open  ·  Credits  ·  Unapplied  ·  Ledger',
          'Net balance',
        ], bold: true),
        for (final party in parties)
          _ReportRow([
            '${'${party['party_id'] ?? ''}'.trim().isEmpty ? party['name'] : '${party['party_id']} — ${party['name']}'}',
            '${party['open_documents']}  ·  ${party['available_credits']}  ·  ${party['unapplied_payments']}  ·  ${party['ledger_balance']}',
            '${party['net_balance']}',
          ]),
      ],
    );
  }

  Future<void> _openJournal(String journalId) async {
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Journal'),
        content: SizedBox(
          width: 560,
          child: FutureBuilder<JournalEntry>(
            future: widget.api.journal(
              widget.token,
              widget.companyId,
              journalId,
            ),
            builder: (context, snapshot) {
              if (snapshot.hasError) {
                final error = snapshot.error;
                return LedgerErrorText(
                  error is LedgerException
                      ? error.message
                      : 'The journal could not be loaded.',
                );
              }
              final journal = snapshot.data;
              if (journal == null) {
                return const Text('Loading journal...');
              }
              return Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    'Journal ${journal.postedNumber ?? ''}  ·  ${journal.accountingDate ?? ''}  ·  ${journal.state}',
                    style: ZoomType.sectionTitle,
                  ),
                  const SizedBox(height: 4),
                  Text(journal.description),
                  if (journal.reversalReason != null)
                    Text('Reversal: ${journal.reversalReason}'),
                  const SizedBox(height: 12),
                  _ReportTable(
                    headers: const ['Account', 'Debit', 'Credit'],
                    amountFrom: 1,
                    columnWidths: const {
                      0: FlexColumnWidth(),
                      1: FixedColumnWidth(120),
                      2: FixedColumnWidth(120),
                    },
                    rows: [
                      for (final line in journal.lines)
                        _ReportRow([
                          '${line.accountCode} ${line.accountName}',
                          line.debit,
                          line.credit,
                        ]),
                    ],
                  ),
                ],
              );
            },
          ),
        ),
        actions: [
          ZoomQuietButton(
            label: 'Close',
            onPressed: () => Navigator.pop(context),
          ),
        ],
      ),
    );
  }

  _ReportSheet _sheet(Map<String, dynamic> result) {
    if (_report.endsWith('reconciliation')) {
      return _reconciliationSheet(result);
    }
    if (_report == 'Profit and loss') {
      return _ReportSheet(
        headers: const ['Item', 'Amount'],
        amountFrom: 1,
        columnWidths: const {0: FlexColumnWidth(), 1: FixedColumnWidth(140)},
        empty: null,
        rows: [
          _ReportRow(['Revenue', '${result['revenue']}']),
          _ReportRow(['Cost of sales', '${result['cost_of_sales']}']),
          _ReportRow(['Gross profit', '${result['gross_profit']}'], bold: true),
          _ReportRow(['Gross margin', '${result['gross_margin'] ?? ''}']),
          _ReportRow(['Operating expenses', '${result['operating_expenses']}']),
          _ReportRow([
            'Operating profit',
            '${result['operating_profit']}',
          ], bold: true),
          _ReportRow(['Other income', '${result['other_income']}']),
          _ReportRow(['Other expenses', '${result['other_expenses']}']),
          _ReportRow(['Finance costs', '${result['finance_costs']}']),
          _ReportRow(['Income tax', '${result['income_tax']}']),
          _ReportRow(
            ['Net profit', '${result['net_profit']}'],
            bold: true,
            rowKey: const Key('books-totals'),
          ),
          _ReportRow(['Net margin', '${result['net_margin'] ?? ''}']),
          _ReportRow([
            'Comparative net profit',
            '${result['comparative_net_profit']}',
          ]),
          for (final line in result['lines'] as List<dynamic>? ?? const [])
            _ReportRow([
              '${line['code']} ${line['name']}',
              '${line['amount']}',
            ]),
        ],
      );
    }
    if (_report == 'Balance sheet') {
      return _ReportSheet(
        headers: const ['Account', 'Amount'],
        amountFrom: 1,
        columnWidths: const {0: FlexColumnWidth(), 1: FixedColumnWidth(140)},
        empty: null,
        rows: [
          for (final line in result['assets'] as List<dynamic>? ?? const [])
            _ReportRow([
              '${line['code']} ${line['name']}',
              '${line['amount']}',
            ]),
          _ReportRow(['Assets', '${result['asset_total']}'], bold: true),
          for (final line
              in result['liabilities'] as List<dynamic>? ?? const [])
            _ReportRow([
              '${line['code']} ${line['name']}',
              '${line['amount']}',
            ]),
          _ReportRow([
            'Liabilities',
            '${result['liability_total']}',
          ], bold: true),
          for (final line in result['equity'] as List<dynamic>? ?? const [])
            _ReportRow([
              '${line['code']} ${line['name']}',
              '${line['amount']}',
            ]),
          _ReportRow(['Current earnings', '${result['current_earnings']}']),
          _ReportRow(
            ['Equity', '${result['equity_total']}'],
            bold: true,
            rowKey: const Key('books-totals'),
          ),
        ],
      );
    }
    if (_report == 'Cash flow') {
      return _ReportSheet(
        headers: const ['Item', 'Amount'],
        amountFrom: 1,
        columnWidths: const {0: FlexColumnWidth(), 1: FixedColumnWidth(140)},
        empty: null,
        rows: [
          _ReportRow(['Opening cash', '${result['opening_cash']}']),
          _ReportRow(['Operating', '${result['operating']}']),
          _ReportRow(['Investing', '${result['investing']}']),
          _ReportRow(['Financing', '${result['financing']}']),
          _ReportRow(['Net change', '${result['net_change']}'], bold: true),
          _ReportRow(
            ['Closing cash', '${result['closing_cash']}'],
            bold: true,
            rowKey: const Key('books-totals'),
          ),
        ],
      );
    }
    if (_report == 'Changes in equity') {
      return _ReportSheet(
        headers: const ['Item', 'Amount'],
        amountFrom: 1,
        columnWidths: const {0: FlexColumnWidth(), 1: FixedColumnWidth(140)},
        empty: null,
        rows: [
          _ReportRow(['Opening', '${result['opening']}']),
          _ReportRow(['Profit', '${result['profit']}']),
          _ReportRow(['Other movements', '${result['other_movements']}']),
          _ReportRow(
            ['Closing', '${result['closing']}'],
            bold: true,
            rowKey: const Key('books-totals'),
          ),
        ],
      );
    }
    if (_report == 'Trial balance') {
      final rows = result['accounts'] as List<dynamic>? ?? const [];
      return _ReportSheet(
        headers: const ['Account', 'Name', 'Debit', 'Credit'],
        amountFrom: 2,
        columnWidths: const {
          0: FixedColumnWidth(96),
          1: FlexColumnWidth(),
          2: FixedColumnWidth(120),
          3: FixedColumnWidth(120),
        },
        empty: rows.isEmpty ? 'No posted balances on this date.' : null,
        rows: [
          for (final row in rows)
            _ReportRow([
              '${row['code']}',
              '${row['name']}',
              '${row['debit']}',
              '${row['credit']}',
            ]),
          _ReportRow(
            [
              '',
              'Totals',
              '${result['debit_total']}',
              '${result['credit_total']}',
            ],
            bold: true,
            rowKey: const Key('books-totals'),
          ),
        ],
      );
    }
    if (_report == 'General ledger') {
      final accounts = result['accounts'] as List<dynamic>? ?? const [];
      return _ReportSheet(
        headers: const ['Account', 'Opening', 'Debit', 'Credit', 'Closing'],
        amountFrom: 1,
        columnWidths: const {
          0: FlexColumnWidth(3),
          1: FixedColumnWidth(110),
          2: FixedColumnWidth(110),
          3: FixedColumnWidth(110),
          4: FixedColumnWidth(110),
        },
        empty: accounts.isEmpty ? 'No posted movement for this range.' : null,
        rows: [
          for (final account in accounts) ...[
            _ReportRow([
              '${account['code']} ${account['name']}',
              '${account['opening']}',
              '${account['movement_debit']}',
              '${account['movement_credit']}',
              '${account['closing']}',
            ], bold: true),
            for (final line in account['lines'] as List<dynamic>? ?? const [])
              _ReportRow([
                '${line['accounting_date']}  ${line['posted_number']}  ${line['journal_description'] ?? line['description']}${_partySuffix(line['party_name'])}',
                '',
                '${line['debit']}',
                '${line['credit']}',
                '',
              ]),
          ],
          _ReportRow(
            [
              'Totals',
              '${result['opening_total']}',
              '${result['movement_debit_total']}',
              '${result['movement_credit_total']}',
              '${result['closing_total']}',
            ],
            bold: true,
            rowKey: const Key('books-totals'),
          ),
        ],
      );
    }
    final journals = result['journals'] as List<dynamic>? ?? const [];
    return _ReportSheet(
      headers: const ['Date', 'Journal', 'Name', 'Account', 'Debit', 'Credit'],
      amountFrom: 4,
      columnWidths: const {
        0: FixedColumnWidth(108),
        1: FlexColumnWidth(2),
        2: FlexColumnWidth(2),
        3: FlexColumnWidth(3),
        4: FixedColumnWidth(110),
        5: FixedColumnWidth(110),
      },
      empty: journals.isEmpty ? 'No posted journals in this range.' : null,
      rows: [
        for (final journal in journals)
          for (
            var index = 0;
            index < (journal['lines'] as List<dynamic>? ?? const []).length;
            index += 1
          )
            _ReportRow([
              index == 0 ? '${journal['accounting_date']}' : '',
              index == 0
                  ? '${journal['posted_number']}  ${journal['description']}'
                  : '',
              index == 0 ? _partyName(journal['party_name']) : '',
              '${journal['lines'][index]['account_code']} ${journal['lines'][index]['account_name']}',
              '${journal['lines'][index]['debit']}',
              '${journal['lines'][index]['credit']}',
            ]),
        _ReportRow(
          [
            'Totals',
            '',
            '',
            '',
            '${result['debit_total']}',
            '${result['credit_total']}',
          ],
          bold: true,
          rowKey: const Key('books-totals'),
        ),
      ],
    );
  }
}

class _ReportSheet {
  const _ReportSheet({
    required this.headers,
    required this.rows,
    required this.columnWidths,
    required this.amountFrom,
    this.empty,
  });

  final List<String> headers;
  final List<_ReportRow> rows;
  final Map<int, TableColumnWidth> columnWidths;
  final int amountFrom;
  final String? empty;
}

class _ReportRow {
  const _ReportRow(this.cells, {this.bold = false, this.rowKey, this.onTap});

  final List<String> cells;
  final bool bold;
  final Key? rowKey;
  final VoidCallback? onTap;
}

class _ReportTable extends StatelessWidget {
  const _ReportTable({
    required this.headers,
    required this.rows,
    required this.columnWidths,
    required this.amountFrom,
    this.empty,
  });

  final List<String> headers;
  final List<_ReportRow> rows;
  final Map<int, TableColumnWidth> columnWidths;
  final int amountFrom;
  final String? empty;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (empty != null)
          Padding(
            padding: const EdgeInsets.only(bottom: ZoomSpace.chip),
            child: Text(
              empty!,
              key: const Key('books-empty'),
              style: ZoomType.body,
            ),
          ),
        Table(
          columnWidths: columnWidths,
          border: TableBorder.all(color: ZoomColors.line),
          defaultVerticalAlignment: TableCellVerticalAlignment.middle,
          children: [
            TableRow(
              decoration: const BoxDecoration(color: ZoomColors.heading),
              children: [
                for (var index = 0; index < headers.length; index += 1)
                  _cell(headers[index], index, header: true),
              ],
            ),
            for (final row in rows)
              TableRow(
                decoration: BoxDecoration(
                  color: row.bold ? ZoomColors.heading : ZoomColors.surface,
                ),
                children: [
                  for (var index = 0; index < row.cells.length; index += 1)
                    _cell(
                      row.cells[index],
                      index,
                      bold: row.bold,
                      cellKey: index == 0 ? row.rowKey : null,
                      onTap: row.onTap,
                    ),
                ],
              ),
          ],
        ),
      ],
    );
  }

  Widget _cell(
    String value,
    int index, {
    bool header = false,
    bool bold = false,
    Key? cellKey,
    VoidCallback? onTap,
  }) {
    final amount = index >= amountFrom;
    final cell = ConstrainedBox(
      key: cellKey,
      constraints: const BoxConstraints(minHeight: 40),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Align(
          alignment: amount ? Alignment.centerRight : Alignment.centerLeft,
          child: Text(
            value,
            textAlign: amount ? TextAlign.right : TextAlign.left,
            style: (header ? ZoomType.tableHeader : ZoomType.tableCell)
                .copyWith(
                  fontWeight: header || bold
                      ? FontWeight.w700
                      : FontWeight.w400,
                  decoration: onTap != null && index == 0
                      ? TextDecoration.underline
                      : null,
                ),
          ),
        ),
      ),
    );
    return onTap == null ? cell : InkWell(onTap: onTap, child: cell);
  }
}
