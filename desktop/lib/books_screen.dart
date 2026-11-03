import 'dart:io';

import 'package:flutter/material.dart';

import 'connection_screen.dart';
import 'date_fields.dart';
import 'ledger_api.dart';
import 'ledger_page.dart';
import 'report_excel.dart';

class BooksScreen extends StatefulWidget {
  const BooksScreen({
    required this.api,
    required this.token,
    required this.companyId,
    required this.companyName,
    this.onSignedOut,
    super.key,
  });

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
  var _report = 'Day book';
  Map<String, dynamic>? _result;
  var _busy = false;
  String? _error;
  String? _notice;

  @override
  void dispose() {
    _from.dispose();
    _to.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (_busy) {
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

  @override
  Widget build(BuildContext context) {
    final result = _result;
    return LedgerPage(
      title: 'Reports',
      embedded: true,
      children: [
        const Text(
          'Posted journals only. Profit, cash flow, and the balance sheet are management statements.',
        ),
        const SizedBox(height: 12),
        ZoomChoiceBar(
          options: const [
            'Day book',
            'General ledger',
            'Trial balance',
            'Profit and loss',
            'Balance sheet',
            'Cash flow',
            'Changes in equity',
          ],
          selected: _report,
          onSelected: _busy
              ? null
              : (value) {
                  setState(() {
                    _report = value;
                    _result = null;
                    _error = null;
                  });
                },
        ),
        const SizedBox(height: 16),
        if (_report == 'Trial balance' || _report == 'Balance sheet')
          Align(
            alignment: Alignment.centerLeft,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 280),
              child: AccountingDateField(
                controller: _to,
                label: 'As of',
                enabled: !_busy,
              ),
            ),
          )
        else
          AccountingDateRange(from: _from, to: _to, enabled: !_busy),
        const SizedBox(height: 12),
        Align(
          alignment: Alignment.centerLeft,
          child: Row(
            children: [
              FilledButton(
                key: const Key('books-run'),
                onPressed: _busy ? null : _load,
                style: FilledButton.styleFrom(
                  backgroundColor: zoomLightBlue,
                  foregroundColor: Colors.white,
                  disabledBackgroundColor: zoomLightBlue.withValues(
                    alpha: 0.55,
                  ),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 12,
                  ),
                  minimumSize: const Size(0, 40),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(6),
                  ),
                ),
                child: const Text('Run report'),
              ),
              const SizedBox(width: 8),
              OutlinedButton(
                key: const Key('books-excel'),
                onPressed: _busy || result == null ? null : _downloadExcel,
                style: OutlinedButton.styleFrom(
                  foregroundColor: zoomDarkBlue,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 12,
                  ),
                  minimumSize: const Size(0, 40),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                child: const Text('Download Excel'),
              ),
            ],
          ),
        ),
        if (_notice != null) ...[const SizedBox(height: 8), Text(_notice!)],
        if (_busy) const Text('Loading report...'),
        if (_error != null) ...[
          LedgerErrorText(_error),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              key: const Key('books-retry'),
              onPressed: _busy ? null : _load,
              child: const Text('Retry'),
            ),
          ),
        ],
        if (result != null) ...[
          const SizedBox(height: 12),
          Text(result['basis'] as String? ?? ''),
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
    final bytes = buildReportXlsx(
      sheetName: _report,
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
    final name = _report == 'Trial balance' || _report == 'Balance sheet'
        ? '${_report.toLowerCase().replaceAll(' ', '-')}-$to.xlsx'
        : '${_report.toLowerCase().replaceAll(' ', '-')}-$from-to-$to.xlsx';
    final home =
        Platform.environment['USERPROFILE'] ?? Directory.systemTemp.path;
    final downloads = Directory('$home\\Downloads');
    final folder = downloads.existsSync() ? downloads : Directory.systemTemp;
    final file = File('${folder.path}\\$name');
    await file.writeAsBytes(bytes, flush: true);
    if (!mounted) {
      return;
    }
    setState(() => _notice = 'Saved ${file.path}');
  }

  String _partyName(Object? value) {
    final name = value?.toString().trim() ?? '';
    return name.isEmpty ? '—' : name;
  }

  String _partySuffix(Object? value) {
    final name = value?.toString().trim() ?? '';
    return name.isEmpty ? '' : '  ·  $name';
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

  _ReportSheet _sheet(Map<String, dynamic> result) {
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
  const _ReportRow(this.cells, {this.bold = false, this.rowKey});

  final List<String> cells;
  final bool bold;
  final Key? rowKey;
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
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(empty!, key: const Key('books-empty')),
          ),
        DecoratedBox(
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: const Color(0xFFD5DEE3)),
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: Table(
              columnWidths: columnWidths,
              defaultVerticalAlignment: TableCellVerticalAlignment.middle,
              children: [
                TableRow(
                  decoration: const BoxDecoration(color: Color(0xFFF4F8FA)),
                  children: [
                    for (var index = 0; index < headers.length; index += 1)
                      _cell(headers[index], index, header: true),
                  ],
                ),
                for (final row in rows)
                  TableRow(
                    decoration: BoxDecoration(
                      color: row.bold ? const Color(0xFFF4F8FA) : Colors.white,
                      border: const Border(
                        top: BorderSide(color: Color(0xFFE4EAEE)),
                      ),
                    ),
                    children: [
                      for (var index = 0; index < row.cells.length; index += 1)
                        _cell(
                          row.cells[index],
                          index,
                          bold: row.bold,
                          cellKey: index == 0 ? row.rowKey : null,
                        ),
                    ],
                  ),
              ],
            ),
          ),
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
  }) {
    final amount = index >= amountFrom;
    return Padding(
      key: cellKey,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      child: Text(
        value,
        textAlign: amount ? TextAlign.right : TextAlign.left,
        style: TextStyle(
          fontWeight: header || bold ? FontWeight.w700 : FontWeight.w400,
          fontSize: 13,
          color: header ? zoomDarkBlue : const Color(0xFF1C2B33),
        ),
      ),
    );
  }
}
