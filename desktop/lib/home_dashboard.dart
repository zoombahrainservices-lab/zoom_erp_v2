import 'package:flutter/material.dart';

import 'banking_api.dart';
import 'date_fields.dart';
import 'ledger_api.dart';
import 'ledger_page.dart';
import 'money.dart';
import 'sales_api.dart';
import 'zoom_design.dart';
import 'zoom_layout.dart';

class HomeDashboard extends StatefulWidget {
  const HomeDashboard({
    required this.ledger,
    required this.sales,
    required this.token,
    required this.companyId,
    required this.companyName,
    required this.role,
    required this.onAction,
    required this.onSignedOut,
    super.key,
  });

  final LedgerApi ledger;
  final SalesApi sales;
  final String token;
  final String companyId;
  final String companyName;
  final String role;
  final void Function(String action) onAction;
  final VoidCallback onSignedOut;

  @override
  State<HomeDashboard> createState() => _HomeDashboardState();
}

class _HomeDashboardState extends State<HomeDashboard> {
  String _sold = '0.000';
  String _purchases = '0.000';
  Map<String, dynamic>? _receivables;
  Map<String, dynamic>? _payables;
  String? _receivablesNote;
  String? _payablesNote;
  String? _cash;
  String? _bank;
  List<Map<String, String>> _extraBanks = const [];
  List<Map<String, dynamic>> _invoices = const [];
  var _loaded = false;
  var _busy = false;
  String? _error;
  String? _status;
  final _from = TextEditingController();
  final _to = TextEditingController();

  @override
  void initState() {
    super.initState();
    final today = DateTime.now();
    _from.text = '${today.year}-01-01';
    _to.text = dateToApi(today);
    _load();
  }

  @override
  void didUpdateWidget(HomeDashboard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.companyId != widget.companyId ||
        oldWidget.sales.scope.query != widget.sales.scope.query ||
        oldWidget.sales.scope.verticalId != widget.sales.scope.verticalId) {
      _load();
    }
  }

  @override
  void dispose() {
    _from.dispose();
    _to.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final invoicePage = await widget.sales.listDocuments(
        widget.token,
        widget.companyId,
        'invoices',
      );
      final invoices = _rows(invoicePage['invoices']);
      final from = _from.text.trim();
      final to = _to.text.trim().isEmpty
          ? dateToApi(DateTime.now())
          : _to.text.trim();
      final issued = await widget.sales.listDocuments(
        widget.token,
        widget.companyId,
        'invoices?state=issued&limit=1${from.isEmpty ? '' : '&from=${Uri.encodeQueryComponent(from)}'}&to=${Uri.encodeQueryComponent(to)}',
      );
      final sold = issued['total_amount'] as String? ?? '0.000';
      final (receivables, receivablesNote) = await _control(
        'reports/receivables-control?as_of=${Uri.encodeQueryComponent(to)}',
      );
      final (payables, payablesNote) = await _control(
        'reports/payables-control?as_of=${Uri.encodeQueryComponent(to)}',
      );
      String? cash;
      String? bank;
      var purchases = '0.000';
      try {
        final controls = await widget.ledger.report(
          widget.token,
          widget.companyId,
          'control-accounts',
        );
        final trial = await widget.ledger.report(
          widget.token,
          widget.companyId,
          'reports/trial-balance?to=$to',
        );
        final balances = {
          for (final row in _rows(trial['accounts']))
            row['account_id'] as String: _signedBalance(row),
        };
        for (final control in _rows(controls['control_accounts'])) {
          final balance = balances[control['account_id']];
          if (control['role'] == 'default_cash') {
            cash = balance ?? '0.000';
          }
          if (control['role'] == 'default_bank') {
            bank = balance ?? '0.000';
          }
        }
        final bills = await widget.sales.listDocuments(
          widget.token,
          widget.companyId,
          'bills',
        );
        purchases = bills['posted_amount'] as String? ?? '0.000';
        final banks = await BankingApi(
          client: widget.ledger.client,
          baseUri: widget.ledger.baseUri,
          scope: widget.ledger.scope,
        ).getJson(widget.token, 'companies/${widget.companyId}/bank-accounts');
        final mappedBank = _rows(controls['control_accounts'])
            .where((row) => row['role'] == 'default_bank')
            .map((row) => row['account_id'])
            .whereType<String>()
            .toSet();
        _extraBanks = [
          for (final account in _rows(banks['accounts']))
            if (account['ledger_account_id'] is String &&
                !mappedBank.contains(account['ledger_account_id']))
              {
                'name': '${account['display_name']}',
                'balance': '${account['book_balance']}',
              },
        ];
      } on LedgerException catch (error) {
        if (error.statusCode == 401) {
          rethrow;
        }
      }
      if (!mounted) {
        return;
      }
      setState(() {
        _sold = sold;
        _purchases = purchases;
        _receivables = receivables;
        _payables = payables;
        _receivablesNote = receivablesNote;
        _payablesNote = payablesNote;
        _cash = cash;
        _bank = bank;
        _invoices = invoices;
        _loaded = true;
        _busy = false;
        _error = null;
        _status = null;
      });
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      if (error.statusCode == 401) {
        widget.onSignedOut();
        return;
      }
      setState(() {
        _loaded = true;
        _busy = false;
        _error = error.message;
        _status = null;
      });
    }
  }

  Future<(Map<String, dynamic>?, String?)> _control(String path) async {
    try {
      return (
        await widget.ledger.report(widget.token, widget.companyId, path),
        null,
      );
    } on LedgerException catch (error) {
      if (error.statusCode == 401) {
        rethrow;
      }
      return (null, error.message);
    }
  }

  String _controlDetail(
    Map<String, dynamic>? report,
    String? note,
    String open,
    String unapplied,
  ) {
    if (report == null) {
      return note ?? 'Not available.';
    }
    final detail =
        'Ledger balance as of ${report['as_of']}. $open ${report['open_documents']}, $unapplied ${report['unapplied_payments']}, available credits ${report['available_credits']}.';
    if (report['difference'] == '0.000') {
      return detail;
    }
    return '$detail Not reconciled: difference ${report['difference']}. See Reports.';
  }

  String _signedBalance(Map<String, dynamic> row) {
    final debit = row['debit'] as String? ?? '0.000';
    final credit = row['credit'] as String? ?? '0.000';
    if (debit == '0.000') {
      return credit == '0.000' ? '0.000' : '-$credit';
    }
    return debit;
  }

  List<Map<String, dynamic>> get _periodInvoices {
    final from = _from.text.trim();
    final to = _to.text.trim();
    return [
      for (final invoice in _invoices)
        if (_between(invoice['invoice_date'] as String? ?? '', from, to))
          invoice,
    ];
  }

  bool _between(String date, String from, String to) {
    if (date.isEmpty) {
      return false;
    }
    if (from.isNotEmpty && date.compareTo(from) < 0) {
      return false;
    }
    if (to.isNotEmpty && date.compareTo(to) > 0) {
      return false;
    }
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final period = _periodInvoices;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            const Expanded(
              child: Text(
                'Home',
                overflow: TextOverflow.ellipsis,
                style: ZoomType.pageTitle,
              ),
            ),
            const SizedBox(width: ZoomSpace.button),
            ZoomPrimaryButton(
              label: '+ Add Sale',
              onPressed: () => widget.onAction('sale'),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Text(widget.companyName, style: ZoomType.muted),
        const SizedBox(height: ZoomSpace.section),
        zoomPhone(context)
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  AccountingDateField(controller: _from, label: 'From'),
                  const SizedBox(height: 8),
                  AccountingDateField(controller: _to, label: 'To'),
                  const SizedBox(height: 8),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: ZoomToolbarButton(
                      label: 'Apply',
                      onPressed: _busy ? null : _load,
                    ),
                  ),
                ],
              )
            : Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  SizedBox(
                    width: 220,
                    child: AccountingDateField(controller: _from, label: 'From'),
                  ),
                  const SizedBox(width: 12),
                  SizedBox(
                    width: 220,
                    child: AccountingDateField(controller: _to, label: 'To'),
                  ),
                  const SizedBox(width: ZoomSpace.button),
                  Padding(
                    padding: const EdgeInsets.only(bottom: 2),
                    child: ZoomToolbarButton(
                      label: 'Apply',
                      onPressed: _busy ? null : _load,
                    ),
                  ),
                ],
              ),
        if (_status != null) ...[
          const SizedBox(height: 12),
          const LinearProgressIndicator(),
          const SizedBox(height: 8),
          Text(_status!),
        ],
        if (_error != null) ...[
          LedgerErrorText(_error),
          Align(
            alignment: Alignment.centerLeft,
            child: ZoomOutlineButton(
              label: 'Retry',
              onPressed: _busy ? null : _load,
            ),
          ),
        ],
        if (!_loaded && _status == null)
          const Padding(
            padding: EdgeInsets.only(top: 16),
            child: Text('Loading...'),
          )
        else if (_loaded) ...[
          const SizedBox(height: 20),
          _cardGrid([
            _SummaryCard(
              label: 'Total Sales',
              value: _bhd(_sold),
              detail: 'Issued invoices dated in the selected dates, before credit notes',
            ),
            _SummaryCard(
              label: 'Total Purchases',
              value: _bhd(_purchases),
              detail: 'Posted supplier bills. Drafts and cancelled bills are excluded.',
            ),
            _SummaryCard(
              label: 'To Receive',
              value: _receivables == null
                  ? 'Not available'
                  : _bhd('${_receivables!['control_balance']}'),
              detail: _controlDetail(
                _receivables,
                _receivablesNote,
                'Open invoices',
                'unapplied receipts',
              ),
            ),
            _SummaryCard(
              label: 'To Pay',
              value: _payables == null
                  ? 'Not available'
                  : _bhd('${_payables!['control_balance']}'),
              detail: _controlDetail(
                _payables,
                _payablesNote,
                'Open bills',
                'unapplied payments',
              ),
            ),
            _SummaryCard(
              label: 'Cash in Hand',
              value: _cash == null ? 'Not configured' : _bhd(_cash!),
              detail: 'Mapped default cash account as of ${_to.text}',
            ),
            _SummaryCard(
              label: 'Bank Balance',
              value: _bank == null ? 'Not configured' : _bhd(_bank!),
              detail: 'Mapped default bank book balance. This is not customer income.',
            ),
            for (final account in _extraBanks)
              _SummaryCard(
                label: '${account['name']} book balance',
                value: _bhd(account['balance'] ?? ''),
                detail: 'Posted ledger balance for this bank register. This is not a statement balance.',
              ),
          ]),
          const SizedBox(height: 16),
          _cardGrid([
            _Panel(
              title: 'Sales & Purchases',
              body: period.isEmpty
                  ? 'No issued sales in this period.'
                  : '${period.where((row) => row['state'] == 'issued' || row['state'] == null).length} invoices in this period.',
            ),
            _Panel(
              title: 'Money In & Money Out',
              body: _cash == null
                  ? 'Map a default cash account under Records before cash is shown.'
                  : 'Cash in hand ${_bhd(_cash!)}. Customer receipts are under Sale. Internal transfers are under Banking and are not income.',
            ),
          ], columns: 2),
          const SizedBox(height: ZoomSpace.section),
          const Text('Recent transactions', style: ZoomType.sectionTitle),
          const SizedBox(height: ZoomSpace.chip),
          ZoomTable(
            headers: const ['Date', 'Number', 'Customer', 'Total', 'Settlement'],
            amountFrom: 3,
            empty: 'No invoices in this period.',
            onRowTap: (_) => widget.onAction('invoices'),
            rows: [
              for (final invoice in period.take(8))
                [
                  invoice['invoice_date'] as String? ?? '',
                  invoice['document_number'] as String? ?? 'Draft',
                  '${invoice['customer_name'] ?? ''}',
                  _bhd(invoice['total'] as String?),
                  _settlement(invoice),
                ],
            ],
          ),
          const SizedBox(height: 16),
          const Text('Shortcuts', style: ZoomType.sectionTitle),
          const SizedBox(height: ZoomSpace.chip),
          Wrap(
            spacing: ZoomSpace.chip,
            runSpacing: ZoomSpace.chip,
            children: [
              for (final shortcut in const [
                ('sale', '+ Add Sale'),
                ('purchase', 'Purchase'),
                ('estimate', 'Add Estimate'),
                ('payment', 'Payment In'),
                ('invoices', 'Sale Invoices'),
                ('receipts', 'Payments & Receipts'),
                ('reports', 'Reports'),
                ('journal', 'Journal entry'),
                ('parties', 'Parties'),
              ])
                ZoomOutlineButton(
                  label: shortcut.$2,
                  onPressed: () => widget.onAction(shortcut.$1),
                ),
            ],
          ),
        ],
      ],
    );
  }
}

Widget _cardGrid(List<Widget> cards, {int columns = 3}) {
  return LayoutBuilder(
    builder: (context, constraints) {
      final count = constraints.maxWidth < 720 ? 1 : columns;
      final width = (constraints.maxWidth - (count - 1) * 12) / count;
      return Wrap(
        spacing: 12,
        runSpacing: 12,
        children: [
          for (final card in cards) SizedBox(width: width, child: card),
        ],
      );
    },
  );
}

class _Panel extends StatelessWidget {
  const _Panel({required this.title, required this.body});

  final String title;
  final String body;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: ZoomColors.surface,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: ZoomColors.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: ZoomType.sectionTitle),
          const SizedBox(height: ZoomSpace.chip),
          Text(body, style: ZoomType.body),
        ],
      ),
    );
  }
}

class _SummaryCard extends StatelessWidget {
  const _SummaryCard({
    required this.label,
    required this.value,
    required this.detail,
  });

  final String label;
  final String value;
  final String detail;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: ZoomColors.surface,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: ZoomColors.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: ZoomType.muted),
          const SizedBox(height: ZoomSpace.chip),
          Text(
            value,
            style: const TextStyle(
              color: ZoomColors.ink,
              fontSize: 20,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 4),
          Text(detail, style: ZoomType.muted),
        ],
      ),
    );
  }
}

List<Map<String, dynamic>> _rows(Object? value) {
  if (value is! List) {
    return const [];
  }
  return [
    for (final row in value)
      if (row is Map<String, dynamic>) row,
  ];
}

String _bhd(String? amount) {
  final raw = amount ?? '0.000';
  if (raw.startsWith('-')) {
    return 'BHD $raw';
  }
  try {
    return 'BHD ${formatBhd(parseBhd(raw))}';
  } on MoneyException {
    return 'BHD $raw';
  }
}

String _settlement(Map<String, dynamic> invoice) {
  return switch (invoice['settlement']) {
    'paid' => 'Paid',
    'part_paid' => 'Part paid',
    'unpaid' => invoice['overdue'] == true ? 'Overdue' : 'Unpaid',
    _ => invoice['state'] as String? ?? '',
  };
}
