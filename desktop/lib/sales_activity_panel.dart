import 'dart:typed_data';

import 'package:flutter/material.dart';

import 'date_fields.dart';
import 'document_files.dart';
import 'document_images.dart';
import 'ledger_api.dart';
import 'list_report_pdf.dart';
import 'money.dart';
import 'party_form.dart';
import 'party_search_field.dart';
import 'ledger_page.dart';
import 'local_files.dart';
import 'report_excel.dart';
import 'sales_api.dart';
import 'statement_pdf.dart';
import 'zoom_design.dart';

class SalesActivityPanel extends StatefulWidget {
  const SalesActivityPanel({
    required this.sales,
    required this.ledger,
    required this.token,
    required this.companyId,
    required this.companyName,
    required this.customers,
    required this.canWrite,
    required this.active,
    required this.onOpen,
    this.initialCustomerId,
    this.initialView,
    super.key,
  });

  /// `activity`, `statement`, or `aging`. The shell opens each one from its
  /// own menu entry.
  final String? initialView;

  final SalesApi sales;
  final LedgerApi ledger;
  final String token;
  final String companyId;
  final String companyName;
  final List<Map<String, dynamic>> customers;
  final bool canWrite;
  final bool active;
  final void Function(String area, String id, String? customerId) onOpen;
  final String? initialCustomerId;

  @override
  State<SalesActivityPanel> createState() => _SalesActivityPanelState();
}

class _SalesActivityPanelState extends State<SalesActivityPanel> {
  final _search = TextEditingController();
  final _from = TextEditingController();
  final _to = TextEditingController();
  final _statementFrom = TextEditingController();
  final _statementTo = TextEditingController();
  final _asOf = TextEditingController();
  String _view = 'activity';
  String _activityView = 'recent';
  String? _customerId;
  String _documentType = '';
  String _documentStatus = '';
  String _settlement = '';
  bool _overdueOnly = false;
  bool _loading = true;
  bool _loaded = false;
  String? _error;
  String? _notice;
  Map<String, dynamic>? _page;
  Map<String, dynamic>? _statement;
  Map<String, dynamic>? _aging;
  final List<String?> _cursors = [null];
  int _pageIndex = 0;
  int _generation = 0;
  String? _yearStart;
  String? _yearEnd;

  @override
  void initState() {
    super.initState();
    final today = DateTime.now();
    final recent = today.subtract(const Duration(days: 90));
    _from.text = dateToApi(recent);
    _to.text = dateToApi(today);
    _asOf.text = dateToApi(today);
    _applyMonth(today, statement: true);
    _customerId = widget.initialCustomerId;
    if (widget.initialView != null) {
      _view = widget.initialView!;
    } else if (_customerId != null) {
      _view = 'statement';
    }
    _loadYear();
    _loadCurrent();
  }

  @override
  void didUpdateWidget(SalesActivityPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.initialCustomerId != null &&
        widget.initialCustomerId != oldWidget.initialCustomerId) {
      _customerId = widget.initialCustomerId;
      _view = 'statement';
      _loadCurrent();
    } else if (!oldWidget.active && widget.active) {
      _loadCurrent();
    } else if (oldWidget.companyId != widget.companyId) {
      _generation += 1;
      _page = null;
      _statement = null;
      _aging = null;
      _loaded = false;
      _loadCurrent();
    }
  }

  @override
  void dispose() {
    _search.dispose();
    _from.dispose();
    _to.dispose();
    _statementFrom.dispose();
    _statementTo.dispose();
    _asOf.dispose();
    super.dispose();
  }

  Future<void> _loadYear() async {
    try {
      final periods = await widget.ledger.periods(
        widget.token,
        widget.companyId,
      );
      final today = dateToApi(DateTime.now());
      for (final period in periods) {
        if (period.startsOn.compareTo(today) <= 0 &&
            period.endsOn.compareTo(today) >= 0) {
          if (!mounted) {
            return;
          }
          setState(() {
            _yearStart = period.startsOn;
            _yearEnd = period.endsOn;
          });
          return;
        }
      }
    } on LedgerException {
      return;
    }
  }

  void _applyMonth(DateTime day, {required bool statement}) {
    final start = DateTime(day.year, day.month, 1);
    final end = DateTime(day.year, day.month + 1, 0);
    final from = dateToApi(start);
    final to = dateToApi(end.isAfter(DateTime.now()) ? DateTime.now() : end);
    if (statement) {
      _statementFrom.text = from;
      _statementTo.text = to;
    }
  }

  Future<void> _loadCurrent() {
    return switch (_view) {
      'statement' => _loadStatement(),
      'aging' => _loadAging(),
      _ => _loadActivity(resetPage: false),
    };
  }

  Future<void> _loadActivity({required bool resetPage}) async {
    if (resetPage) {
      _cursors
        ..clear()
        ..add(null);
      _pageIndex = 0;
    }
    final generation = ++_generation;
    final customer = _customerId;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final page = await widget.sales.activity(widget.token, widget.companyId, {
        'view': _activityView,
        'as_of': _asOf.text.trim(),
        if (_activityView == 'recent') 'from': _from.text.trim(),
        if (_activityView == 'recent') 'to': _to.text.trim(),
        'organization_id': ?customer,
        if (_documentType.isNotEmpty) 'document_type': _documentType,
        if (_documentStatus.isNotEmpty) 'document_status': _documentStatus,
        if (_settlement.isNotEmpty) 'settlement': _settlement,
        if (_overdueOnly) 'overdue': 'true',
        if (_search.text.trim().isNotEmpty) 'q': _search.text.trim(),
        if (_cursors[_pageIndex] != null) 'cursor': _cursors[_pageIndex]!,
        'limit': '25',
      });
      if (!mounted || generation != _generation || customer != _customerId) {
        return;
      }
      setState(() {
        _page = page;
        _loading = false;
        _loaded = true;
      });
    } on LedgerException catch (error) {
      if (!mounted || generation != _generation) {
        return;
      }
      setState(() {
        _loading = false;
        _loaded = true;
        _error = error.message;
      });
    }
  }

  Future<void> _loadStatement() async {
    final customer = _customerId;
    if (customer == null) {
      setState(() {
        _statement = null;
        _loading = false;
        _loaded = true;
        _error = null;
      });
      return;
    }
    final generation = ++_generation;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final statement = await widget.sales.statement(
        widget.token,
        widget.companyId,
        customer,
        _statementFrom.text.trim(),
        _statementTo.text.trim(),
        limit: 100,
      );
      if (!mounted || generation != _generation || customer != _customerId) {
        return;
      }
      setState(() {
        _statement = statement;
        _loading = false;
        _loaded = true;
      });
    } on LedgerException catch (error) {
      if (!mounted || generation != _generation) {
        return;
      }
      setState(() {
        _loading = false;
        _loaded = true;
        _error = error.message;
      });
    }
  }

  Future<void> _loadAging() async {
    final generation = ++_generation;
    final customer = _customerId;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final aging = await widget.sales.aging(
        widget.token,
        widget.companyId,
        _asOf.text.trim(),
        organizationId: customer,
      );
      if (!mounted || generation != _generation || customer != _customerId) {
        return;
      }
      setState(() {
        _aging = aging;
        _loading = false;
        _loaded = true;
      });
    } on LedgerException catch (error) {
      if (!mounted || generation != _generation) {
        return;
      }
      setState(() {
        _loading = false;
        _loaded = true;
        _error = error.message;
      });
    }
  }

  Future<void> _saveBytes(
    String filename,
    List<int> bytes, {
    bool print = false,
  }) async {
    try {
      final saved = print
          ? await openForPrint(filename, bytes)
          : await saveToDownloads(filename, bytes);
      if (!mounted) {
        return;
      }
      setState(() => _notice = saved);
    } on LocalFileException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
    }
  }

  Future<void> _shareBytes(
    String filename,
    List<int> bytes, {
    String? recipient,
    String? message,
  }) async {
    try {
      final saved = await sharePreparedPdf(
        filename: filename,
        bytes: bytes,
        recipient: recipient,
        message: message ?? 'Please find $filename attached.',
      );
      if (!mounted) {
        return;
      }
      setState(() => _notice = saved);
    } on LocalFileException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: ZoomSpace.field),
        if (_error != null) LedgerErrorText(_error),
        if (_notice != null)
          Padding(
            padding: const EdgeInsets.only(bottom: ZoomSpace.field),
            child: Text(_notice!),
          ),
        _filters(),
        const SizedBox(height: ZoomSpace.field),
        if (_loading && !_loaded) const LinearProgressIndicator(),
        if (_view == 'activity') ...[
          _summary(),
          const SizedBox(height: ZoomSpace.field),
          _activityTable(),
        ] else if (_view == 'statement')
          _statementBody()
        else
          _agingBody(),
      ],
    );
  }

  Widget _filters() {
    return Wrap(
      spacing: ZoomSpace.button,
      runSpacing: ZoomSpace.button,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        SizedBox(width: 220, child: _customerPicker()),
        if (_view == 'activity') ...[
          _choice(
            'List',
            _activityView,
            const {'recent': 'Recent activity', 'outstanding': 'Outstanding'},
            (value) {
              _activityView = value;
              _loadActivity(resetPage: true);
            },
          ),
          SizedBox(
            width: 180,
            child: TextField(
              controller: _search,
              decoration: const InputDecoration(
                labelText: 'Search',
                isDense: true,
              ),
              onSubmitted: (_) => _loadActivity(resetPage: true),
            ),
          ),
          _choice(
            'Type',
            _documentType,
            const {
              '': 'All types',
              'invoice': 'Invoice',
              'receipt': 'Receipt',
              'credit': 'Credit',
              'charge': 'Extra charge',
              'refund': 'Refund',
              'opening': 'Opening',
            },
            (value) {
              _documentType = value;
              _loadActivity(resetPage: true);
            },
          ),
          _choice(
            'Status',
            _documentStatus,
            const {
              '': 'Any status',
              'draft': 'Draft',
              'issued': 'Issued',
              'posted': 'Posted',
              'cancelled': 'Cancelled',
              'reversed': 'Reversed',
            },
            (value) {
              _documentStatus = value;
              _loadActivity(resetPage: true);
            },
          ),
          _choice(
            'Settlement',
            _settlement,
            const {
              '': 'Any settlement',
              'unpaid': 'Unpaid',
              'part_paid': 'Partially paid',
              'paid': 'Paid',
              'part_credited': 'Partially credited',
              'credited': 'Fully credited',
              'part_settled': 'Partially settled',
              'settled': 'Settled',
              'on_account': 'On account',
              'part_allocated': 'Partly allocated',
              'allocated': 'Allocated',
            },
            (value) {
              _settlement = value;
              _loadActivity(resetPage: true);
            },
          ),
          FilterChip(
            label: const Text('Overdue'),
            selected: _overdueOnly,
            onSelected: (value) {
              setState(() => _overdueOnly = value);
              _loadActivity(resetPage: true);
            },
          ),
          if (_activityView == 'recent') ...[
            SizedBox(
              width: 150,
              child: AccountingDateField(
                controller: _from,
                label: 'Invoice date from',
              ),
            ),
            SizedBox(
              width: 150,
              child: AccountingDateField(
                controller: _to,
                label: 'Invoice date to',
              ),
            ),
          ],
        ],
        if (_view == 'statement') ...[
          OutlinedButton(
            onPressed: () {
              _applyMonth(DateTime.now(), statement: true);
              _loadStatement();
            },
            child: const Text('This month'),
          ),
          OutlinedButton(
            onPressed: () {
              final now = DateTime.now();
              _applyMonth(
                DateTime(now.year, now.month - 1, 1),
                statement: true,
              );
              _statementTo.text = dateToApi(DateTime(now.year, now.month, 0));
              _loadStatement();
            },
            child: const Text('Last month'),
          ),
          OutlinedButton(
            onPressed: () {
              final today = DateTime.now();
              _statementFrom.text = _yearStart ?? '${today.year}-01-01';
              _statementTo.text =
                  _yearEnd != null && _yearEnd!.compareTo(dateToApi(today)) < 0
                  ? _yearEnd!
                  : dateToApi(today);
              _loadStatement();
            },
            child: const Text('This financial year'),
          ),
          SizedBox(
            width: 150,
            child: AccountingDateField(
              controller: _statementFrom,
              label: 'Start Date',
            ),
          ),
          SizedBox(
            width: 150,
            child: AccountingDateField(
              controller: _statementTo,
              label: 'End Date',
            ),
          ),
        ],
        SizedBox(
          width: 160,
          child: AccountingDateField(controller: _asOf, label: 'As of Date'),
        ),
        FilledButton(
          onPressed: _loading ? null : _loadCurrent,
          style: statementActionStyle(),
          child: const Text('Refresh'),
        ),
        if (_view == 'activity') ...[
          OutlinedButton(
            key: const Key('sales-activity-download-csv'),
            onPressed: _loading ? null : _downloadActivity,
            child: const Text('Download CSV'),
          ),
          OutlinedButton(
            key: const Key('sales-activity-download-excel'),
            onPressed: _loading ? null : () => _downloadActivityTable(reportPdf: false),
            child: const Text('Download Excel'),
          ),
          OutlinedButton(
            key: const Key('sales-activity-download-report'),
            onPressed: _loading ? null : () => _downloadActivityTable(reportPdf: true),
            child: const Text('Download report'),
          ),
          OutlinedButton(
            key: const Key('sales-activity-download-pdf'),
            onPressed: _loading ? null : _downloadActivityPdfs,
            child: const Text('Download invoice PDFs'),
          ),
        ],
        if (_view == 'statement') ...[
          FilledButton(
            key: const Key('sales-statement-print'),
            onPressed: _statement == null
                ? null
                : () async {
                    await _saveBytes(
                      'customer-statement.pdf',
                      await _preparedStatementPdf(_statement!),
                      print: true,
                    );
                  },
            child: const Text('Print statement'),
          ),
          OutlinedButton(
            key: const Key('sales-statement-download-pdf'),
            onPressed: _statement == null
                ? null
                : () async {
                    await _saveBytes(
                      'customer-statement.pdf',
                      await _preparedStatementPdf(_statement!),
                    );
                  },
            child: const Text('Download PDF'),
          ),
          OutlinedButton(
            key: const Key('sales-statement-share'),
            onPressed: _statement == null
                ? null
                : () async {
                    await _shareBytes(
                      'customer-statement.pdf',
                      await _preparedStatementPdf(_statement!),
                      recipient: '${_statement!['customer_name'] ?? ''}',
                      message:
                          'Customer statement ${_statement!['from']} to ${_statement!['to']}.',
                    );
                  },
            child: const Text('WhatsApp / Share'),
          ),
          OutlinedButton(
            key: const Key('sales-statement-download-excel'),
            onPressed: _statement == null ? null : _downloadStatementExcel,
            child: const Text('Download Excel'),
          ),
          OutlinedButton(
            key: const Key('sales-statement-download-csv'),
            onPressed: _statement == null ? null : _downloadStatementCsv,
            child: const Text('Download CSV'),
          ),
        ],
      ],
    );
  }

  Widget _customerPicker() {
    return PartySearchField(
      ledger: widget.ledger,
      token: widget.token,
      companyId: widget.companyId,
      role: 'customer',
      label: 'Customer',
      selectedId: _customerId,
      allowEmpty: true,
      emptySelectionLabel: 'All customers',
      onSelected: (party) {
        setState(() => _customerId = party?['id'] as String?);
        _loadCurrent();
      },
    );
  }

  Widget _choice(
    String label,
    String value,
    Map<String, String> options,
    void Function(String value) onChanged,
  ) {
    return SizedBox(
      width: 180,
      child: DropdownButtonFormField<String>(
        key: ValueKey('$label-$value'),
        initialValue: options.containsKey(value) ? value : options.keys.first,
        isExpanded: true,
        decoration: InputDecoration(labelText: label, isDense: true),
        items: [
          for (final entry in options.entries)
            DropdownMenuItem(value: entry.key, child: Text(entry.value)),
        ],
        onChanged: (selected) {
          if (selected == null) {
            return;
          }
          onChanged(selected);
        },
      ),
    );
  }

  Widget _summary() {
    final summary = _page?['summary'];
    if (summary is! Map) {
      return const SizedBox.shrink();
    }
    final reconciliation = _page?['reconciliation'];
    final scope = _page?['scope'];
    return ZoomRecordCard(
      title: 'Receivables as of ${summary['as_of'] ?? _asOf.text}',
      detail: scope is Map ? '${scope['note'] ?? ''}' : '',
      children: [
        Wrap(
          spacing: ZoomSpace.section,
          runSpacing: ZoomSpace.field,
          children: [
            _figure('Open invoice amount', summary['open_invoice_amount']),
            _figure(
              'Overdue invoice amount',
              summary['overdue_invoice_amount'],
            ),
            _figure(
              'Unapplied customer receipts',
              summary['unapplied_customer_receipts'],
            ),
            _figure(
              'Available customer credits',
              summary['available_customer_credits'],
            ),
            _figure(
              'Net customer receivable',
              summary['net_customer_receivable'],
            ),
          ],
        ),
        const SizedBox(height: ZoomSpace.field),
        Text('${summary['note'] ?? ''}', style: ZoomType.muted),
        if (reconciliation is Map) ...[
          const SizedBox(height: ZoomSpace.field),
          Text(
            'Control account ${reconciliation['control_balance']} · customer subledger ${reconciliation['customer_subledger_total']} · unassigned ${reconciliation['unassigned_balance']}',
            style: ZoomType.body,
          ),
          Text('${reconciliation['note'] ?? ''}', style: ZoomType.muted),
        ],
      ],
    );
  }

  Widget _figure(String label, Object? amount) {
    return SizedBox(
      width: 180,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: ZoomType.muted),
          Text('$amount', style: ZoomType.body),
        ],
      ),
    );
  }

  Widget _activityTable() {
    final rows = _rows(_page?['rows']);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (rows.isEmpty)
          _loaded
              ? Text(
                  _activityView == 'outstanding'
                      ? 'No outstanding customer documents in this scope.'
                      : 'No activity in this date range. Outstanding documents outside the range are on the Outstanding list.',
                  style: ZoomType.body,
                )
              : const SizedBox.shrink()
        else
          ZoomTable(
            headers: const [
              'Date',
              'Number',
              'Customer',
              'Type',
              'Total',
              'Receipts / credits',
              'Balance',
              'Status',
              'Settlement',
            ],
            amountFrom: 4,
            amountUntil: 7,
            onRowTap: (index) => _openRow(rows[index]),
            trailing: [
              for (final row in rows)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    ZoomQuietButton(
                      label: 'Open',
                      onPressed: () => _openRow(row),
                    ),
                    if (_customerCollection(row) != null)
                      documentFileActions(
                        word: true,
                        busy: _loading,
                        onPdf: () => _downloadCustomer(row, word: false),
                        onWord: () => _downloadCustomer(row, word: true),
                        onShare: () =>
                            _downloadCustomer(row, word: false, share: true),
                      ),
                  ],
                ),
            ],
            rows: [
              for (final row in rows)
                [
                  '${row['document_date'] ?? ''}',
                  _number(row),
                  '${row['customer_name'] ?? ''}',
                  _typeLabel('${row['document_type']}'),
                  '${row['total'] ?? ''}',
                  _movement(row),
                  _balance(row),
                  _status(row),
                  settlementLabel('${row['settlement']}'),
                ],
            ],
          ),
        const SizedBox(height: ZoomSpace.field),
        ZoomButtonRow(
          children: [
            OutlinedButton(
              onPressed: _pageIndex == 0 || _loading
                  ? null
                  : () {
                      setState(() => _pageIndex -= 1);
                      _loadActivity(resetPage: false);
                    },
              child: const Text('Previous'),
            ),
            OutlinedButton(
              onPressed: _page?['next_cursor'] == null || _loading
                  ? null
                  : () {
                      final cursor = _page?['next_cursor'] as String?;
                      setState(() {
                        if (_cursors.length == _pageIndex + 1) {
                          _cursors.add(cursor);
                        } else {
                          _cursors[_pageIndex + 1] = cursor;
                        }
                        _pageIndex += 1;
                      });
                      _loadActivity(resetPage: false);
                    },
              child: const Text('Next'),
            ),
          ],
        ),
      ],
    );
  }

  Widget _statementBody() {
    if (_customerId == null) {
      return const Text('Choose a customer to load the statement.');
    }
    if (_loading && _statement == null) {
      return const LinearProgressIndicator(minHeight: 2);
    }
    final statement = _statement;
    if (statement == null) {
      return const SizedBox.shrink();
    }
    final lines = _rows(statement['lines']);
    final outstanding = _rows(statement['outstanding']);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ZoomRecordCard(
          title: 'Transaction statement',
          detail:
              '${statement['customer_name'] ?? ''} · ${statement['from']} to ${statement['to']} · opening ${statement['opening_balance']} · closing ${statement['closing_balance']}',
          children: [
            Text(
              'Opening ${statement['opening_balance']} + debits ${statement['debit_total']} − credits ${statement['credit_total']} = closing ${statement['closing_balance']}. A receipt is included once, on its receipt date. A later allocation does not add a second line.',
              style: ZoomType.muted,
            ),
            const SizedBox(height: ZoomSpace.field),
            ZoomTable(
              headers: const [
                'Date',
                'Kind',
                'Number',
                'Debit',
                'Credit',
                'Balance',
              ],
              amountFrom: 3,
              empty: 'No posted movements in this period.',
              trailing: [
                for (final line in lines)
                  _customerCollection(line) == null
                      ? const SizedBox.shrink()
                      : documentFileActions(
                          word: true,
                          busy: _loading,
                          onPdf: () =>
                              _downloadStatementDocument(line, word: false),
                          onWord: () =>
                              _downloadStatementDocument(line, word: true),
                          onShare: () => _downloadStatementDocument(
                            line,
                            word: false,
                            share: true,
                          ),
                        ),
              ],
              rows: [
                for (final line in lines)
                  [
                    '${line['line_date'] ?? ''}',
                    _kindLabel('${line['kind'] ?? ''}'),
                    '${line['document_number'] ?? ''}',
                    '${line['debit'] ?? ''}',
                    '${line['credit'] ?? ''}',
                    '${line['running_balance'] ?? ''}',
                  ],
              ],
            ),
            for (final line in lines)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  onPressed: () => _openStatementLine(line),
                  child: Text(
                    'Open ${line['document_number'] ?? line['kind']}',
                  ),
                ),
              ),
            if ('${statement['opening_subledger_note'] ?? ''}'
                .trim()
                .isNotEmpty)
              Text(
                '${statement['opening_subledger_note']}',
                style: ZoomType.muted,
              ),
          ],
        ),
        const SizedBox(height: ZoomSpace.section),
        ZoomRecordCard(
          title: 'Outstanding invoices',
          detail: 'Outstanding ${statement['outstanding_total'] ?? ''}',
          children: [
            const Text(
              'This list is the invoices still open. It is not the running statement.',
            ),
            ZoomTable(
              headers: const ['Date', 'Due', 'Number', 'Total', 'Outstanding'],
              amountFrom: 3,
              empty: 'No outstanding invoices.',
              trailing: [
                for (final row in outstanding)
                  documentFileActions(
                    word: true,
                    busy: _loading,
                    onPdf: () =>
                        _downloadCustomer(row, word: false, invoice: true),
                    onWord: () =>
                        _downloadCustomer(row, word: true, invoice: true),
                    onShare: () => _downloadCustomer(
                      row,
                      word: false,
                      invoice: true,
                      share: true,
                    ),
                  ),
              ],
              rows: [
                for (final row in outstanding)
                  [
                    '${row['invoice_date'] ?? ''}',
                    '${row['due_date'] ?? ''}',
                    '${row['document_number'] ?? ''}',
                    '${row['total'] ?? ''}',
                    '${row['outstanding'] ?? ''}',
                  ],
              ],
            ),
            for (final row in outstanding)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  onPressed: () => widget.onOpen(
                    'invoices',
                    '${row['invoice_id']}',
                    _customerId,
                  ),
                  child: Text('Open ${row['document_number'] ?? 'invoice'}'),
                ),
              ),
          ],
        ),
      ],
    );
  }

  Widget _agingBody() {
    final aging = _aging;
    if (_loading && aging == null) {
      return const LinearProgressIndicator(minHeight: 2);
    }
    if (aging == null) {
      return const SizedBox.shrink();
    }
    final rows = _rows(aging['rows']);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ZoomRecordCard(
          title: 'Receivables aging as of ${aging['as_of'] ?? _asOf.text}',
          detail:
              'This aging date is separate from the customer statement range. Gross outstanding ${aging['outstanding_total']}.',
          children: [
            ZoomTable(
              headers: const [
                'Not yet due',
                '1–30',
                '31–60',
                '61–90',
                'Over 90',
              ],
              amountFrom: 0,
              rows: [
                [
                  '${aging['current']}',
                  '${aging['days_1_30']}',
                  '${aging['days_31_60']}',
                  '${aging['days_61_90']}',
                  '${aging['days_over_90']}',
                ],
              ],
            ),
            const SizedBox(height: ZoomSpace.field),
            Text(
              'Unapplied receipts ${aging['unallocated_receipts'] ?? '0.000'} are not placed in an aging bucket. Available credits are also kept out of these columns. Gross invoice aging can therefore be higher than net customer receivables.',
              style: ZoomType.muted,
            ),
            if ('${aging['opening_subledger_note'] ?? ''}'.trim().isNotEmpty)
              Text('${aging['opening_subledger_note']}', style: ZoomType.muted),
            const SizedBox(height: ZoomSpace.field),
            ZoomTable(
              headers: const [
                'Customer',
                'Number',
                'Due',
                'Outstanding',
                'Bucket',
              ],
              amountFrom: 3,
              empty: 'No open invoices at this date.',
              trailing: [
                for (final row in rows)
                  documentFileActions(
                    word: true,
                    busy: _loading,
                    onPdf: () =>
                        _downloadCustomer(row, word: false, invoice: true),
                    onWord: () =>
                        _downloadCustomer(row, word: true, invoice: true),
                    onShare: () => _downloadCustomer(
                      row,
                      word: false,
                      invoice: true,
                      share: true,
                    ),
                  ),
              ],
              rows: [
                for (final row in rows)
                  [
                    '${row['customer_name'] ?? ''}',
                    '${row['document_number'] ?? ''}',
                    '${row['due_date'] ?? ''}',
                    '${row['outstanding'] ?? ''}',
                    '${row['bucket'] ?? ''}',
                  ],
              ],
            ),
            for (final row in rows)
              if ('${row['invoice_id'] ?? ''}'.isNotEmpty)
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton(
                    onPressed: () => widget.onOpen(
                      'invoices',
                      '${row['invoice_id']}',
                      '${row['organization_id'] ?? _customerId}',
                    ),
                    child: Text('Open ${row['document_number'] ?? 'invoice'}'),
                  ),
                ),
          ],
        ),
      ],
    );
  }

  Future<void> _downloadActivity() async {
    final query = {
      'view': _activityView,
      'as_of': _asOf.text.trim(),
      if (_activityView == 'recent') 'from': _from.text.trim(),
      if (_activityView == 'recent') 'to': _to.text.trim(),
      'organization_id': ?_customerId,
      if (_documentType.isNotEmpty) 'document_type': _documentType,
      if (_documentStatus.isNotEmpty) 'document_status': _documentStatus,
      if (_settlement.isNotEmpty) 'settlement': _settlement,
      if (_overdueOnly) 'overdue': 'true',
      if (_search.text.trim().isNotEmpty) 'q': _search.text.trim(),
    };
    final text = query.entries
        .map(
          (entry) =>
              '${Uri.encodeQueryComponent(entry.key)}=${Uri.encodeQueryComponent(entry.value)}',
        )
        .join('&');
    final bytes = await widget.sales.download(
      widget.token,
      'companies/${widget.companyId}/reports/receivables-activity.csv?$text',
    );
    await _saveBytes('receivables-activity.csv', bytes);
  }

  Map<String, String> _activityQuery({String? cursor, String limit = '100'}) {
    return {
      'view': _activityView,
      'as_of': _asOf.text.trim(),
      if (_activityView == 'recent') 'from': _from.text.trim(),
      if (_activityView == 'recent') 'to': _to.text.trim(),
      'organization_id': ?_customerId,
      if (_documentType.isNotEmpty) 'document_type': _documentType,
      if (_documentStatus.isNotEmpty) 'document_status': _documentStatus,
      if (_settlement.isNotEmpty) 'settlement': _settlement,
      if (_overdueOnly) 'overdue': 'true',
      if (_search.text.trim().isNotEmpty) 'q': _search.text.trim(),
      if (cursor != null && cursor.isNotEmpty) 'cursor': cursor,
      'limit': limit,
    };
  }

  String _activityExportDetail() {
    if (_activityView == 'outstanding') {
      return 'Outstanding as of ${_asOf.text.trim()}';
    }
    final from = _from.text.trim();
    final to = _to.text.trim();
    return 'From ${from.isEmpty ? '…' : from} to ${to.isEmpty ? '…' : to}';
  }

  BigInt _moneyOf(Object? value) {
    try {
      return parseBhd('${value ?? '0'}');
    } on MoneyException {
      return BigInt.zero;
    }
  }

  List<String> _activityExportRow(Map<String, dynamic> row) {
    return [
      '${row['document_date'] ?? ''}',
      _number(row),
      '${row['customer_name'] ?? ''}',
      _typeLabel('${row['document_type']}'),
      '${row['total'] ?? ''}',
      _movement(row),
      _balance(row),
      _status(row),
      settlementLabel('${row['settlement']}'),
    ];
  }

  List<List<String>> _activityReportRows(List<Map<String, dynamic>> rows) {
    var total = BigInt.zero;
    var outstanding = BigInt.zero;
    final table = <List<String>>[];
    for (final row in rows) {
      total += _moneyOf(row['total']);
      outstanding += _moneyOf(row['outstanding']);
      table.add(_activityExportRow(row));
    }
    table.add([
      '',
      '',
      '',
      'Total of ${rows.length}',
      formatBhd(total),
      '',
      formatBhd(outstanding),
      '',
      '',
    ]);
    return table;
  }

  Future<List<Map<String, dynamic>>> _everyActivityRow() async {
    final rows = <Map<String, dynamic>>[];
    final seen = <String>{};
    String? cursor;
    while (rows.length < 10000) {
      final page = await widget.sales.activity(
        widget.token,
        widget.companyId,
        _activityQuery(cursor: cursor),
      );
      final batch = _rows(page['rows']);
      if (batch.isEmpty) {
        break;
      }
      rows.addAll(batch);
      final next = page['next_cursor'];
      if (next is! String || next.isEmpty || !seen.add(next)) {
        break;
      }
      cursor = next;
    }
    return rows;
  }

  Future<void> _downloadActivityTable({required bool reportPdf}) async {
    if (_loading) {
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
      _notice = reportPdf
          ? 'Preparing the activity report...'
          : 'Preparing the activity spreadsheet...';
    });
    try {
      final rows = sortRowsNewestFirst(
        await _everyActivityRow(),
        'document_date',
      );
      if (!mounted) {
        return;
      }
      if (rows.isEmpty) {
        setState(() {
          _loading = false;
          _error = 'There is no activity to download.';
        });
        return;
      }
      const headers = [
        'Date',
        'Number',
        'Customer',
        'Type',
        'Total',
        'Receipts / credits',
        'Balance',
        'Status',
        'Settlement',
      ];
      final table = _activityReportRows(rows);
      if (reportPdf) {
        await _saveBytes(
          'sales-activity-report.pdf',
          await buildListReportPdf(
            title: 'Sales activity',
            companyName: widget.companyName,
            details: [_activityExportDetail(), 'Total of ${rows.length}'],
            headers: headers,
            rows: table,
            amountFrom: 4,
          ),
        );
      } else {
        await _saveBytes(
          'sales-activity.xlsx',
          buildReportXlsx(
            sheetName: 'Activity',
            title: 'Sales activity',
            details: [_activityExportDetail()],
            headers: headers,
            amountFrom: 4,
            boldRows: {table.length - 1},
            rows: table,
          ),
        );
      }
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
    } catch (_) {
      if (mounted) {
        setState(() => _error = 'The activity download could not be saved.');
      }
    } finally {
      if (mounted) {
        setState(() => _loading = false);
      }
    }
  }

  /// Invoices in the same invoice-date range as this activity list.
  Future<void> _downloadActivityPdfs() async {
    final from = _from.text.trim();
    final to = _to.text.trim();
    if (_activityView == 'recent' &&
        (dateFromApi(from) == null || dateFromApi(to) == null)) {
      setState(() => _error = 'Enter the invoice dates before downloading.');
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
      _notice = 'Preparing invoice PDFs...';
    });
    try {
      final state = switch (_documentStatus) {
        'draft' || 'issued' || 'cancelled' => _documentStatus,
        _ => '',
      };
      final parameters = <String, String>{
        'limit': '10000',
        if (_activityView == 'recent') 'from': from,
        if (_activityView == 'recent') 'to': to,
        if (_customerId != null) 'organization_id': _customerId!,
        if (state.isNotEmpty) 'state': state,
        if (_search.text.trim().isNotEmpty) 'search': _search.text.trim(),
      };
      final query = Uri(queryParameters: parameters).query;
      final bytes = await widget.sales.download(
        widget.token,
        'companies/${widget.companyId}/invoices.pdfs.zip?$query',
        timeout: const Duration(seconds: 120),
      );
      await _saveBytes('sales-invoices.zip', bytes);
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
    } finally {
      if (mounted) {
        setState(() => _loading = false);
      }
    }
  }

  String _partyIdFor(String? id) {
    for (final customer in widget.customers) {
      if (customer['id'] == id) {
        return partyReferenceLabel(customer);
      }
    }
    return '';
  }

  Future<void> _downloadStatementExcel() async {
    final statement = _statement;
    if (statement == null) {
      return;
    }
    final bytes = buildPartyStatementXlsx(
      title: 'Customer statement',
      companyName: widget.companyName,
      partyLabel: 'Customer',
      partyName: '${statement['customer_name'] ?? ''}',
      partyId: _partyIdFor(_customerId),
      from: '${statement['from'] ?? ''}',
      to: '${statement['to'] ?? ''}',
      opening: '${statement['opening_balance'] ?? ''}',
      closing: '${statement['closing_balance'] ?? ''}',
      lines: statement['lines'] as List<dynamic>? ?? const [],
      balanceKey: 'running_balance',
    );
    await _saveBytes(
      'customer-statement-${statement['from']}-to-${statement['to']}.xlsx',
      bytes,
    );
  }

  Future<void> _downloadStatementCsv() async {
    final customer = _customerId;
    if (customer == null) {
      return;
    }
    final bytes = await widget.sales.download(
      widget.token,
      'companies/${widget.companyId}/customers/$customer/statement.csv?from=${_statementFrom.text.trim()}&to=${_statementTo.text.trim()}',
    );
    await _saveBytes('customer-statement.csv', bytes);
  }

  Future<void> _downloadStatementDocument(
    Map<String, dynamic> line, {
    required bool word,
    bool share = false,
  }) {
    return _downloadCustomer(
      {
        ...line,
        'id': '${line['document_id'] ?? ''}',
        'document_type': '${line['kind'] ?? ''}',
      },
      word: word,
      share: share,
    );
  }

  String? _customerCollection(Map<String, dynamic> row) {
    return switch ('${row['document_type'] ?? row['kind'] ?? ''}') {
      'invoice' || 'sales_invoice' => 'invoices',
      'receipt' || 'customer_receipt' => 'receipts',
      'quotation' => 'quotations',
      _ => null,
    };
  }

  Future<void> _downloadCustomer(
    Map<String, dynamic> row, {
    required bool word,
    bool invoice = false,
    bool share = false,
  }) async {
    final collection = invoice ? 'invoices' : _customerCollection(row);
    final id = '${invoice ? row['invoice_id'] ?? row['id'] : row['id'] ?? ''}';
    if (collection == null || id.isEmpty) {
      return;
    }
    try {
      final file = await customerDocumentFile(
        sales: widget.sales,
        token: widget.token,
        companyId: widget.companyId,
        companyName: widget.companyName,
        collection: collection,
        id: id,
        number: '${row['document_number'] ?? ''}',
        word: share ? false : word,
        ledger: widget.ledger,
      );
      if (share) {
        await _shareBytes(
          file.name,
          file.bytes,
          recipient: '${row['customer_name'] ?? ''}',
          message: 'Please find ${file.name} attached.',
        );
      } else {
        await _saveBytes(file.name, file.bytes);
      }
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
    } on FormatException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
    } on LocalFileException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
    }
  }

  void _openRow(Map<String, dynamic> row) {
    final id = '${row['id'] ?? ''}';
    final type = '${row['document_type']}';
    final area = switch (type) {
      'receipt' => 'receipts',
      'credit' || 'charge' || 'refund' => 'corrections',
      _ => 'invoices',
    };
    widget.onOpen(area, id, '${row['organization_id'] ?? ''}');
  }

  void _openStatementLine(Map<String, dynamic> line) {
    final kind = '${line['kind'] ?? ''}';
    final id = '${line['document_id'] ?? ''}';
    if (id.isEmpty) {
      return;
    }
    final area = switch (kind) {
      'receipt' || 'receipt_reversal' => 'receipts',
      'credit_note' ||
      'credit_note_reversal' ||
      'additional_charge' ||
      'additional_charge_reversal' ||
      'refund' => 'corrections',
      'invoice' => 'invoices',
      _ => '',
    };
    if (area.isEmpty) {
      return;
    }
    widget.onOpen(area, id, _customerId);
  }

  String _number(Map<String, dynamic> row) {
    final number = '${row['document_number'] ?? ''}'.trim();
    if (number.isNotEmpty) {
      return number;
    }
    final reference = '${row['reference'] ?? ''}'.trim();
    return reference.isEmpty ? 'Draft' : 'Draft $reference';
  }

  String _movement(Map<String, dynamic> row) {
    final type = '${row['document_type']}';
    if (type == 'receipt') {
      return 'Allocated ${row['allocated_receipts']}';
    }
    if (type == 'credit') {
      return 'Applied ${row['credits']}';
    }
    return 'Receipts ${row['allocated_receipts']} · credits ${row['credits']}';
  }

  String _balance(Map<String, dynamic> row) {
    final type = '${row['document_type']}';
    final amount = '${row['outstanding'] ?? ''}';
    return switch (type) {
      'receipt' => 'Unallocated $amount',
      'credit' => 'Available $amount',
      'refund' => 'Refund',
      _ => 'Outstanding $amount',
    };
  }

  String _status(Map<String, dynamic> row) {
    final state = settlementLabel('${row['state']}');
    final overdue = row['overdue'] == true ? ' · Overdue' : '';
    return '$state$overdue';
  }

  Future<Uint8List> _preparedStatementPdf(
    Map<String, dynamic> statement,
  ) async {
    final complete = await _allStatementLines(statement);
    final logo = await companyLogoPng(
      widget.ledger,
      widget.token,
      widget.companyId,
    );
    return buildCustomerStatementPdf(
      complete,
      companyName: widget.companyName,
      logoPng: logo,
    );
  }

  Future<Map<String, dynamic>> _allStatementLines(
    Map<String, dynamic> statement,
  ) async {
    final customer = _customerId;
    final lines = [..._rows(statement['lines'])];
    final seen = <String>{};
    var cursor = statement['next_cursor'];
    while (customer != null &&
        cursor is String &&
        cursor.isNotEmpty &&
        seen.add(cursor)) {
      final page = await widget.sales.statement(
        widget.token,
        widget.companyId,
        customer,
        '${statement['from'] ?? _statementFrom.text.trim()}',
        '${statement['to'] ?? _statementTo.text.trim()}',
        cursor: cursor,
        limit: 100,
      );
      lines.addAll(_rows(page['lines']));
      cursor = page['next_cursor'];
    }
    return {...statement, 'lines': lines, 'next_cursor': null};
  }
}

String settlementLabel(String code) {
  return switch (code) {
    'part_paid' => 'Partially paid',
    'paid' => 'Paid',
    'unpaid' => 'Unpaid',
    'part_credited' => 'Partially credited',
    'credited' => 'Fully credited',
    'part_settled' => 'Partially settled',
    'settled' => 'Settled',
    'draft' => 'Draft',
    'issued' => 'Issued',
    'posted' => 'Posted',
    'cancelled' => 'Cancelled',
    'reversed' => 'Reversed',
    'on_account' => 'On account',
    'allocated' => 'Allocated',
    'part_allocated' => 'Partly allocated',
    'applied' => 'Applied',
    'available' => 'Available',
    _ => code,
  };
}

String _typeLabel(String type) {
  return switch (type) {
    'invoice' => 'Invoice',
    'receipt' => 'Receipt',
    'credit' => 'Credit',
    'charge' => 'Extra charge',
    'refund' => 'Refund',
    'opening' => 'Opening balance',
    _ => type,
  };
}

String _kindLabel(String kind) {
  return switch (kind) {
    'invoice' || 'sales_invoice' => 'Invoice',
    'receipt' || 'customer_receipt' => 'Receipt',
    'credit_note' => 'Credit note',
    'credit_note_reversal' => 'Credit reversal',
    'additional_charge' => 'Extra charge',
    'additional_charge_reversal' => 'Charge reversal',
    'refund' => 'Refund',
    'opening' => 'Opening balance',
    'opening_reversal' => 'Opening reversal',
    'receipt_reversal' => 'Receipt reversal',
    _ => kind,
  };
}

List<Map<String, dynamic>> _rows(Object? value) {
  final rows = value as List<dynamic>? ?? const [];
  return [
    for (final row in rows)
      if (row is Map<String, dynamic>)
        row
      else if (row is Map)
        Map<String, dynamic>.from(row),
  ];
}
