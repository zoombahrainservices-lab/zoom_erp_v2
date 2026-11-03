import 'package:flutter/material.dart';

import 'connection_screen.dart';
import 'date_fields.dart';
import 'ledger_api.dart';
import 'ledger_page.dart';
import 'money.dart';
import 'sample_business.dart';
import 'sales_api.dart';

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
  String _owed = '0.000';
  String? _cash;
  List<Map<String, dynamic>> _invoices = const [];
  var _sampleParty = false;
  var _loaded = false;
  var _busy = false;
  var _seedStarted = false;
  String? _error;
  String? _status;
  final _from = TextEditingController();
  final _to = TextEditingController();

  bool get _canManage => widget.role == 'company_administrator';

  @override
  void initState() {
    super.initState();
    final today = DateTime.now();
    _from.text = '${today.year}-01-01';
    _to.text = dateToApi(today);
    _load();
  }

  @override
  void dispose() {
    _from.dispose();
    _to.dispose();
    super.dispose();
  }

  Future<void> _load({bool allowSeed = true}) async {
    try {
      final accounts = await widget.ledger.accounts(
        widget.token,
        widget.companyId,
      );
      final parties = await widget.ledger.organizations(
        widget.token,
        widget.companyId,
      );
      final invoicePage = await widget.sales.listDocuments(
        widget.token,
        widget.companyId,
        'invoices',
      );
      final invoices = _rows(invoicePage['invoices']);
      String? cash;
      try {
        final to = _to.text.trim().isEmpty
            ? dateToApi(DateTime.now())
            : _to.text.trim();
        final trial = await widget.ledger.report(
          widget.token,
          widget.companyId,
          'reports/trial-balance?to=$to',
        );
        for (final row in _rows(trial['accounts'])) {
          if (row['code'] == '1000') {
            final debit = row['debit'] as String? ?? '0.000';
            final credit = row['credit'] as String? ?? '0.000';
            cash = debit == '0.000' ? '-$credit' : debit;
          }
        }
        cash ??= '0.000';
      } on LedgerException catch (error) {
        if (error.statusCode == 401) {
          rethrow;
        }
      }
      if (!mounted) {
        return;
      }
      final sampleParty = parties.any(
        (party) => party['name'] == 'Ahmed Al Kooheji',
      );
      setState(() {
        _owed = invoicePage['total_outstanding'] as String? ?? '0.000';
        _cash = cash;
        _invoices = invoices;
        _sampleParty = sampleParty;
        _loaded = true;
        _busy = false;
        _error = null;
        _status = null;
      });
      if (allowSeed &&
          _canManage &&
          invoices.isEmpty &&
          (accounts.isEmpty || sampleParty) &&
          !_seedStarted) {
        await _addSample();
      }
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

  Future<void> _addSample() async {
    if (_busy) {
      return;
    }
    setState(() {
      _busy = true;
      _seedStarted = true;
      _error = null;
      _status = 'Adding sample customers, invoices, and payments...';
    });
    try {
      await loadSampleBusiness(
        ledger: widget.ledger,
        sales: widget.sales,
        token: widget.token,
        companyId: widget.companyId,
      );
      if (!mounted) {
        return;
      }
      await _load(allowSeed: false);
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      if (error.statusCode == 401) {
        widget.onSignedOut();
        return;
      }
      setState(() {
        _busy = false;
        _loaded = true;
        _status = null;
        _error = error.message;
      });
    }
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

  String _issuedTotal(List<Map<String, dynamic>> rows) {
    var total = BigInt.zero;
    for (final row in rows) {
      if (row['state'] != null && row['state'] != 'issued') {
        continue;
      }
      try {
        total = addBhd(total, parseBhd(row['total'] as String? ?? '0'));
      } on MoneyException {
        // Skip a row the API did not return as BHD.
      }
    }
    return formatBhd(total);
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
                style: TextStyle(
                  color: zoomDarkBlue,
                  fontSize: 26,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            FilledButton(
              onPressed: () => widget.onAction('sale'),
              style: ledgerButtonStyle(),
              child: const Text('+ Add Sale'),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Text(
          widget.companyName,
          style: const TextStyle(color: Color(0xFF5C6B73)),
        ),
        const SizedBox(height: 16),
        Row(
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
            const SizedBox(width: 12),
            Padding(
              padding: const EdgeInsets.only(bottom: 2),
              child: FilledButton(
                onPressed: _busy ? null : () => _load(allowSeed: false),
                style: ledgerButtonStyle(),
                child: const Text('Apply'),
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
          const SizedBox(height: 8),
          Text(_error!, style: const TextStyle(color: Color(0xFFFFB4B4))),
          if (_canManage)
            TextButton(
              onPressed: _busy ? null : _addSample,
              child: const Text('Try sample sales again'),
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
              value: _bhd(_issuedTotal(period)),
              detail: 'Issued invoices in the selected dates',
            ),
            const _SummaryCard(
              label: 'Total Purchases',
              value: 'BHD 0.000',
              detail: 'Supplier bills are not in this version',
            ),
            _SummaryCard(
              label: 'To Receive',
              value: _bhd(_owed),
              detail: 'What customers still owe',
            ),
            const _SummaryCard(
              label: 'To Pay',
              value: 'BHD 0.000',
              detail: 'Supplier payments are not in this version',
            ),
            _SummaryCard(
              label: 'Cash in Hand',
              value: _cash == null ? 'Not ready' : _bhd(_cash!),
              detail: 'Cash as of ${_to.text}',
            ),
            const _SummaryCard(
              label: 'Bank Balance',
              value: 'BHD 0.000',
              detail: 'No bank account is posted yet',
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
                  ? 'Cash is not ready until the year and accounts are saved.'
                  : 'Cash in hand ${_bhd(_cash!)}. Payments in are recorded under Sale.',
            ),
          ], columns: 2),
          const SizedBox(height: 16),
          const Text(
            'Recent transactions',
            style: TextStyle(
              color: zoomDarkBlue,
              fontSize: 18,
              fontWeight: FontWeight.w700,
            ),
          ),
          if (period.isEmpty)
            const Text('No invoices in this period.')
          else
            for (final invoice in period.take(8))
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(
                  '${invoice['customer_name'] ?? ''}  ·  ${invoice['document_number'] ?? 'Draft'}',
                ),
                subtitle: Text(_saleSubtitle(invoice)),
                trailing: Text(_bhd(invoice['total'] as String?)),
                onTap: () => widget.onAction('invoices'),
              ),
          if (_sampleParty)
            const Padding(
              padding: EdgeInsets.only(top: 8),
              child: Text(
                'Ahmed, Sara, and Gulf Builders are sample customers.',
              ),
            ),
          const SizedBox(height: 16),
          const Text(
            'Shortcuts',
            style: TextStyle(
              color: zoomDarkBlue,
              fontSize: 18,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final shortcut in const [
                ('sale', '+ Add Sale'),
                ('estimate', 'Add Estimate'),
                ('payment', 'Payment In'),
                ('invoices', 'Sale Invoices'),
                ('receipts', 'Payments & Receipts'),
                ('reports', 'Reports'),
                ('journal', 'Journal entry'),
                ('parties', 'Parties'),
              ])
                OutlinedButton(
                  onPressed: () => widget.onAction(shortcut.$1),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: zoomDarkBlue,
                    side: const BorderSide(color: Color(0xFFD0D7DC)),
                  ),
                  child: Text(shortcut.$2),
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
        color: Colors.white,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: const Color(0xFFD0D7DC)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: const TextStyle(
              color: zoomDarkBlue,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 8),
          Text(body),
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
        color: Colors.white,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: const Color(0xFFD0D7DC)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: const TextStyle(color: Color(0xFF5C6B73))),
          const SizedBox(height: 8),
          Text(
            value,
            style: const TextStyle(
              color: zoomDarkBlue,
              fontSize: 20,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 4),
          Text(detail),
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

String _saleSubtitle(Map<String, dynamic> invoice) {
  final settlement = switch (invoice['settlement']) {
    'paid' => 'Paid',
    'part_paid' => 'Part paid',
    'unpaid' => invoice['overdue'] == true ? 'Overdue' : 'Unpaid',
    _ => invoice['state'] as String? ?? '',
  };
  final total = _bhd(invoice['total'] as String?);
  final date = invoice['invoice_date'] as String? ?? '';
  return '$date  ·  $total  ·  $settlement';
}
