import 'dart:async';

import 'package:flutter/material.dart';

import 'amount_input.dart';
import 'date_fields.dart';
import 'ledger_api.dart';
import 'money.dart';
import 'sales_api.dart';
import 'zoom_design.dart';

const _methods = ['Cash', 'Cheque', 'Bank transfer', 'Card'];

class RecordInvoicePaymentForm extends StatefulWidget {
  const RecordInvoicePaymentForm({
    required this.sales,
    required this.token,
    required this.companyId,
    required this.accounts,
    required this.accountLabel,
    required this.attemptKey,
    required this.clearAttempt,
    required this.onRecorded,
    required this.onBack,
    this.initialInvoice,
    super.key,
  });

  final SalesApi sales;
  final String token;
  final String companyId;
  final List<LedgerAccount> accounts;
  final String Function(LedgerAccount account) accountLabel;
  final Future<String?> Function(String fingerprint) attemptKey;
  final Future<void> Function() clearAttempt;
  final Future<void> Function(Map<String, dynamic> receipt, String invoiceId)
  onRecorded;
  final VoidCallback onBack;
  final Map<String, dynamic>? initialInvoice;

  @override
  State<RecordInvoicePaymentForm> createState() =>
      _RecordInvoicePaymentFormState();
}

class _RecordInvoicePaymentFormState extends State<RecordInvoicePaymentForm> {
  final _search = TextEditingController();
  final _amount = TextEditingController();
  final _foreign = TextEditingController();
  final _rate = TextEditingController();
  final _rateDate = TextEditingController();
  final _rateSource = TextEditingController();
  final _rateNote = TextEditingController();
  final _reference = TextEditingController();
  final _date = TextEditingController();
  Timer? _searchTimer;
  List<_PayableInvoice> _matches = const [];
  _PayableInvoice? _selected;
  String? _accountId;
  String _method = _methods.first;
  String? _error;
  var _busy = false;
  var _searching = false;
  var _amountFollowsRate = false;
  var _writingAmount = false;

  @override
  void initState() {
    super.initState();
    _date.text = dateToApi(DateTime.now());
    _amount.addListener(_onAmount);
    _foreign.addListener(_onSettlement);
    _rate.addListener(_onSettlement);
    _search.addListener(_queueSearch);
    _selected = _fromDocument(widget.initialInvoice);
    if (widget.initialInvoice != null && _selected == null) {
      _error = 'Only an issued invoice with a balance can be paid.';
    }
    if (widget.accounts.length == 1) {
      _accountId = widget.accounts.first.id;
    }
    _loadMatches('');
  }

  @override
  void didUpdateWidget(RecordInvoicePaymentForm oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_accountId != null &&
        widget.accounts.every((account) => account.id != _accountId)) {
      _accountId = null;
    }
  }

  @override
  void dispose() {
    _searchTimer?.cancel();
    _search.dispose();
    _amount.dispose();
    _foreign.dispose();
    _rate.dispose();
    _rateDate.dispose();
    _rateSource.dispose();
    _rateNote.dispose();
    _reference.dispose();
    _date.dispose();
    super.dispose();
  }

  _PayableInvoice? _fromDocument(Map<String, dynamic>? raw) {
    if (raw == null || raw['id'] == null) {
      return null;
    }
    final state = '${raw['state'] ?? ''}';
    if (state.isNotEmpty && state != 'issued') {
      return null;
    }
    final invoice = _PayableInvoice.fromDocument(raw);
    if (!_stillOpen(invoice.outstanding)) {
      return null;
    }
    return invoice;
  }

  void _queueSearch() {
    _searchTimer?.cancel();
    _searchTimer = Timer(const Duration(milliseconds: 250), () {
      _loadMatches(_search.text);
    });
  }

  Future<void> _loadMatches(String search) async {
    setState(() => _searching = true);
    try {
      final rows = await widget.sales.payableInvoices(
        widget.token,
        widget.companyId,
        search,
      );
      if (!mounted || _search.text.trim() != search.trim()) {
        return;
      }
      setState(() {
        _matches = [for (final row in rows) _PayableInvoice.fromList(row)];
        _searching = false;
      });
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _searching = false;
        _error = error.message;
      });
    }
  }

  void _onAmount() {
    if (_writingAmount) {
      return;
    }
    _amountFollowsRate = false;
    setState(() {});
  }

  void _onSettlement() {
    final invoice = _selected;
    if (invoice == null || invoice.currency == 'BHD') {
      setState(() {});
      return;
    }
    final cash = bhdAtRate(_foreign.text, _rate.text);
    if (cash != null && (_amount.text.trim().isEmpty || _amountFollowsRate)) {
      _writingAmount = true;
      _amount.text = groupAmount(cash);
      _writingAmount = false;
      _amountFollowsRate = true;
    }
    setState(() {});
  }

  void _choose(_PayableInvoice invoice) {
    setState(() {
      _selected = invoice;
      _error = null;
      _amount.clear();
      _foreign.clear();
      _amountFollowsRate = false;
    });
  }

  void _payFull() {
    final invoice = _selected;
    if (invoice == null) {
      return;
    }
    if (invoice.currency == 'BHD') {
      final full = _shownBhd(invoice.outstanding);
      if (full == null) {
        return;
      }
      _writingAmount = true;
      _amount.text = groupAmount(full);
      _writingAmount = false;
      _amountFollowsRate = false;
    } else {
      final foreign = invoice.foreignOutstanding;
      if (foreign != null && foreign.isNotEmpty) {
        _foreign.text = foreign;
      }
      final cash = bhdAtRate(_foreign.text, _rate.text);
      if (cash != null) {
        _writingAmount = true;
        _amount.text = groupAmount(cash);
        _writingAmount = false;
        _amountFollowsRate = true;
      }
    }
    setState(() {});
  }

  Future<void> _save() async {
    final invoice = _selected;
    if (invoice == null) {
      setState(() => _error = 'Select an invoice.');
      return;
    }
    if (dateFromApi(_date.text.trim()) == null) {
      setState(() => _error = 'Enter the payment date.');
      return;
    }
    if (_accountId == null) {
      setState(() => _error = 'Choose the account the money was deposited to.');
      return;
    }
    final foreign = invoice.currency != 'BHD';
    String paid;
    String? settledForeign;
    try {
      paid = formatBhd(parseBhd(_amount.text));
      if (parseBhd(paid) <= BigInt.zero) {
        throw const MoneyException('Enter the amount received.');
      }
      if (!foreign && parseBhd(paid) > parseBhd(invoice.outstanding)) {
        throw const MoneyException(
          'That amount is more than the invoice balance.',
        );
      }
    } on MoneyException catch (error) {
      setState(() => _error = error.message);
      return;
    }
    if (foreign) {
      final openForeign = invoice.foreignOutstanding ?? '';
      try {
        settledForeign = plainAmount(_foreign.text);
        if (_rate.text.trim().isNotEmpty) {
          plainAmount(_rate.text);
        }
      } on MoneyException catch (error) {
        setState(() => _error = error.message);
        return;
      }
      final settledUnits = _scaled(settledForeign);
      final remaining = subtractAmounts(openForeign, settledForeign);
      if (settledUnits == null ||
          settledUnits.$1 <= BigInt.zero ||
          remaining == null) {
        setState(
          () => _error =
              'Enter the ${invoice.currency} amount being settled, up to the invoice balance.',
        );
        return;
      }
      final expected = bhdAtRate(settledForeign, _rate.text);
      if (expected == null || expected != paid) {
        setState(
          () => _error = expected == null
              ? 'Enter the settlement rate. BHD received follows that rate.'
              : 'BHD received must equal the invoice amount at this rate ($expected).',
        );
        return;
      }
      if (_rateDate.text.trim().length != 10 ||
          _rateSource.text.trim().length < 3 ||
          _rateNote.text.trim().length < 3) {
        setState(
          () => _error = 'Enter the rate date, where the rate came from, and a short note.',
        );
        return;
      }
    }
    final fingerprint = [
      invoice.id,
      paid,
      _accountId,
      _date.text.trim(),
      _method,
      _reference.text.trim(),
      settledForeign ?? '',
      _rate.text.trim(),
    ].join('|');
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final key = await widget.attemptKey(fingerprint);
      if (key == null) {
        setState(() {
          _busy = false;
          _error = 'Check the previous receipt before changing it.';
        });
        return;
      }
      final recorded = await widget.sales.command(
        widget.token,
        widget.companyId,
        'invoices/${invoice.id}/record-payment',
        {
          'idempotency_key': key,
          'receipt_date': _date.text.trim(),
          'cash_account_id': _accountId,
          'amount': paid,
          'reference': _reference.text.trim(),
          'description': 'Payment method: $_method',
          'organization_id': invoice.organizationId,
          if (foreign) 'settlement_rate': plainAmount(_rate.text),
          if (foreign) 'settlement_rate_date': _rateDate.text.trim(),
          if (foreign) 'settlement_rate_source': _rateSource.text.trim(),
          if (foreign) 'settlement_rate_note': _rateNote.text.trim(),
          'allocations': [
            {
              'invoice_id': invoice.id,
              'amount': paid,
              if (foreign) 'foreign_amount': settledForeign,
            },
          ],
        },
      );
      await widget.clearAttempt();
      if (!mounted) {
        return;
      }
      final receipt = recorded['receipt'] is Map
          ? Map<String, dynamic>.from(recorded['receipt'] as Map)
          : Map<String, dynamic>.from(recorded);
      await widget.onRecorded(receipt, invoice.id);
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = error.message;
      });
    } on MoneyException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = error.message;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final invoice = _selected;
    final foreign = invoice != null && invoice.currency != 'BHD';
    return ZoomFormCard(
      title: 'Record Invoice Payment',
      note: 'Choose an issued invoice that still has a balance. The receipt is allocated to that invoice.',
      children: [
        Text('Select Invoice', style: ZoomType.sectionTitle),
        const SizedBox(height: 8),
        if (invoice == null) ...[
          TextField(
            key: const Key('invoice-payment-search'),
            controller: _search,
            decoration: const InputDecoration(
              labelText: 'Invoice number or customer',
            ),
          ),
          const SizedBox(height: 8),
          if (_searching)
            const LinearProgressIndicator()
          else if (_matches.isEmpty)
            Text(
              'No issued invoice with a balance matches that search.',
              style: ZoomType.muted,
            )
          else
            for (final match in _matches)
              ListTile(
                key: Key('invoice-payment-option-${match.id}'),
                contentPadding: EdgeInsets.zero,
                title: Text(_resultLine(match)),
                onTap: _busy ? null : () => _choose(match),
              ),
        ] else ...[
          Text(_resultLine(invoice), style: ZoomType.body),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              onPressed: _busy
                  ? null
                  : () => setState(() {
                      _selected = null;
                      _amount.clear();
                      _foreign.clear();
                    }),
              child: const Text('Choose a different invoice'),
            ),
          ),
          const SizedBox(height: 8),
          Text('Customer', style: ZoomType.muted),
          Text(invoice.customer, style: ZoomType.body),
          const SizedBox(height: 8),
          Text('Balance', style: ZoomType.muted),
          Text(_balanceLine(invoice), style: ZoomType.body),
          const SizedBox(height: 12),
          if (foreign) ...[
            TextField(
              key: const Key('invoice-payment-foreign'),
              controller: _foreign,
              inputFormatters: amountInputFormatters,
              enabled: !_busy,
              decoration: InputDecoration(
                labelText: '${invoice.currency} settled',
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _rate,
              inputFormatters: amountInputFormatters,
              enabled: !_busy,
              decoration: InputDecoration(
                labelText: '1 ${invoice.currency} = … BHD',
              ),
            ),
            const SizedBox(height: 12),
            AccountingDateField(
              controller: _rateDate,
              label: 'Rate date',
              enabled: !_busy,
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _rateSource,
              enabled: !_busy,
              decoration: const InputDecoration(labelText: 'Rate source'),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _rateNote,
              enabled: !_busy,
              decoration: const InputDecoration(labelText: 'Rate note'),
            ),
            const SizedBox(height: 12),
          ],
          TextField(
            key: const Key('invoice-payment-amount'),
            controller: _amount,
            inputFormatters: amountInputFormatters,
            enabled: !_busy,
            decoration: InputDecoration(
              labelText: foreign ? 'BHD received' : 'Amount Received',
              helperText: foreign
                  ? 'The amount that arrived in the bank. It follows the settlement rate.'
                  : null,
            ),
          ),
          const SizedBox(height: 8),
          Align(
            alignment: Alignment.centerLeft,
            child: ZoomOutlineButton(
              key: const Key('invoice-payment-full'),
              label: 'Pay Full Balance',
              onPressed: _busy ? null : _payFull,
            ),
          ),
          const SizedBox(height: 12),
          AccountingDateField(
            controller: _date,
            label: 'Payment Date',
            enabled: !_busy,
          ),
          const SizedBox(height: 12),
          DropdownButtonFormField<String>(
            key: const Key('invoice-payment-method'),
            initialValue: _method,
            isExpanded: true,
            decoration: const InputDecoration(labelText: 'Payment Method'),
            items: [
              for (final method in _methods)
                DropdownMenuItem(value: method, child: Text(method)),
            ],
            onChanged: _busy
                ? null
                : (value) {
                    if (value != null) {
                      setState(() => _method = value);
                    }
                  },
          ),
          const SizedBox(height: 12),
          if (widget.accounts.isEmpty)
            const Text(
              'No deposit account yet. Add a cash or bank account in Setup.',
            )
          else
            DropdownButtonFormField<String>(
              key: ValueKey('invoice-payment-account-$_accountId'),
              initialValue:
                  widget.accounts.any((account) => account.id == _accountId)
                  ? _accountId
                  : null,
              isExpanded: true,
              decoration: const InputDecoration(labelText: 'Deposit To'),
              items: [
                for (final account in widget.accounts)
                  DropdownMenuItem(
                    value: account.id,
                    child: Text(widget.accountLabel(account)),
                  ),
              ],
              onChanged: _busy
                  ? null
                  : (value) => setState(() => _accountId = value),
            ),
          const SizedBox(height: 12),
          TextField(
            key: const Key('invoice-payment-reference'),
            controller: _reference,
            enabled: !_busy,
            decoration: const InputDecoration(
              labelText: 'Reference',
              hintText: 'Optional',
            ),
          ),
          const SizedBox(height: 12),
          Text(
            _remainingLine(invoice),
            key: const Key('invoice-payment-remaining'),
            style: TextStyle(
              color: _overAllocated(invoice)
                  ? ZoomColors.danger
                  : ZoomColors.body,
            ),
          ),
        ],
        if (_error != null) ...[
          const SizedBox(height: 12),
          Text(_error!, style: const TextStyle(color: ZoomColors.danger)),
        ],
        const SizedBox(height: 16),
        Align(
          alignment: Alignment.centerRight,
          child: ZoomButtonRow(
            children: [
              ZoomQuietButton(
                label: 'Back',
                onPressed: _busy ? null : widget.onBack,
              ),
              ZoomPrimaryButton(
                key: const Key('invoice-payment-save'),
                label: 'Save',
                onPressed: _busy || invoice == null ? null : _save,
              ),
            ],
          ),
        ),
      ],
    );
  }

  String _resultLine(_PayableInvoice invoice) {
    final number = invoice.number.isEmpty ? 'Invoice' : invoice.number;
    if (invoice.currency == 'BHD') {
      return '$number    ${invoice.customer}    BHD ${_shownBhd(invoice.outstanding) ?? invoice.outstanding}';
    }
    final foreign = invoice.foreignOutstanding;
    final foreignText = foreign == null || foreign.isEmpty
        ? ''
        : '    ${invoice.currency} $foreign';
    return '$number    ${invoice.customer}$foreignText    BHD ${_shownBhd(invoice.outstanding) ?? invoice.outstanding}';
  }

  String _balanceLine(_PayableInvoice invoice) {
    if (invoice.currency == 'BHD') {
      return '${_shownBhd(invoice.outstanding) ?? invoice.outstanding} BHD';
    }
    final foreign = invoice.foreignOutstanding;
    final foreignText = foreign == null || foreign.isEmpty
        ? invoice.currency
        : '$foreign ${invoice.currency}';
    return '$foreignText    BHD ${_shownBhd(invoice.outstanding) ?? invoice.outstanding}';
  }

  String _remainingLine(_PayableInvoice invoice) {
    if (_overAllocated(invoice)) {
      return 'That amount is more than the invoice balance.';
    }
    if (invoice.currency == 'BHD') {
      final open = _shownBhd(invoice.outstanding) ?? invoice.outstanding;
      final paid = _amount.text.trim();
      if (paid.isEmpty) {
        return 'Balance remaining $open BHD';
      }
      try {
        final left = parseBhd(invoice.outstanding) - parseBhd(paid);
        return 'Balance remaining ${displayBhd(left)} BHD';
      } on MoneyException {
        return 'Balance remaining $open BHD';
      }
    }
    final openForeign = invoice.foreignOutstanding ?? '';
    final settled = _foreign.text.trim();
    final left = settled.isEmpty
        ? openForeign
        : subtractAmounts(openForeign, settled);
    final foreignLeft = left == null || left.isEmpty ? openForeign : left;
    final parts = <String>[
      if (settled.isNotEmpty && left != null)
        'Settling $settled ${invoice.currency}.',
      if (_amount.text.trim().isNotEmpty)
        'BHD received ${_amount.text.trim()}.',
      'Balance remaining $foreignLeft ${invoice.currency}.',
    ];
    return parts.join(' ');
  }

  bool _overAllocated(_PayableInvoice invoice) {
    if (invoice.currency == 'BHD') {
      final paid = _amount.text.trim();
      if (paid.isEmpty) {
        return false;
      }
      try {
        return parseBhd(paid) > parseBhd(invoice.outstanding);
      } on MoneyException {
        return false;
      }
    }
    final settled = _foreign.text.trim();
    if (settled.isEmpty) {
      return false;
    }
    return subtractAmounts(invoice.foreignOutstanding ?? '', settled) == null;
  }

  String? _shownBhd(String value) {
    try {
      return displayBhd(parseBhd(value));
    } on MoneyException {
      return null;
    }
  }
}

class _PayableInvoice {
  const _PayableInvoice({
    required this.id,
    required this.number,
    required this.customer,
    required this.organizationId,
    required this.currency,
    required this.outstanding,
    this.foreignOutstanding,
  });

  factory _PayableInvoice.fromList(Map<String, dynamic> row) {
    return _PayableInvoice(
      id: '${row['id'] ?? ''}',
      number: '${row['document_number'] ?? ''}'.trim(),
      customer: '${row['customer_name'] ?? ''}'.trim(),
      organizationId: '${row['organization_id'] ?? ''}',
      currency: '${row['currency_code'] ?? 'BHD'}',
      outstanding: '${row['outstanding'] ?? ''}'.trim(),
      foreignOutstanding: _text(row['foreign_outstanding']),
    );
  }

  factory _PayableInvoice.fromDocument(Map<String, dynamic> row) {
    final currency = row['currency'];
    final code = currency is Map ? '${currency['code'] ?? 'BHD'}' : 'BHD';
    final foreign = currency is Map
        ? currency['foreign_outstanding'] ?? currency['foreign_total']
        : null;
    return _PayableInvoice(
      id: '${row['id'] ?? ''}',
      number: '${row['document_number'] ?? ''}'.trim(),
      customer: '${row['customer_name'] ?? ''}'.trim(),
      organizationId: '${row['organization_id'] ?? ''}',
      currency: code,
      outstanding: '${row['outstanding'] ?? ''}'.trim(),
      foreignOutstanding: code == 'BHD' ? null : _text(foreign),
    );
  }

  final String id;
  final String number;
  final String customer;
  final String organizationId;
  final String currency;
  final String outstanding;
  final String? foreignOutstanding;

  static String? _text(Object? value) {
    if (value == null) {
      return null;
    }
    final text = '$value'.trim();
    return text.isEmpty ? null : text;
  }
}

bool _stillOpen(String outstanding) {
  try {
    return parseBhd(outstanding) > BigInt.zero;
  } on MoneyException {
    return false;
  }
}

String? bhdAtRate(String foreignText, String rateText) {
  final foreign = _scaled(foreignText);
  final rate = _scaled(rateText);
  if (foreign == null || rate == null) {
    return null;
  }
  if (foreign.$1 <= BigInt.zero || rate.$1 <= BigInt.zero) {
    return null;
  }
  final millimes = _roundTo(foreign.$1 * rate.$1, foreign.$2 + rate.$2, 3);
  if (millimes == null || millimes <= BigInt.zero) {
    return null;
  }
  return formatBhd(millimes);
}

String? subtractAmounts(String left, String right) {
  final a = _scaled(left);
  final b = _scaled(right);
  if (a == null || b == null) {
    return null;
  }
  final scale = a.$2 > b.$2 ? a.$2 : b.$2;
  final av = _shift(a.$1, scale - a.$2);
  final bv = _shift(b.$1, scale - b.$2);
  if (bv > av) {
    return null;
  }
  return _formatScaled(av - bv, scale);
}

(BigInt, int)? _scaled(String text) {
  final String trimmed;
  try {
    trimmed = ungroupAmount(text.trim());
  } on MoneyException {
    return null;
  }
  if (trimmed.isEmpty || trimmed.startsWith('-')) {
    return null;
  }
  final parts = trimmed.split('.');
  if (parts.length > 2 || parts[0].isEmpty) {
    return null;
  }
  if (!RegExp(r'^\d+$').hasMatch(parts[0])) {
    return null;
  }
  if (parts[0].length > 1 && parts[0].startsWith('0')) {
    return null;
  }
  final fraction = parts.length == 2 ? parts[1] : '';
  if (fraction.length > 12 ||
      (fraction.isNotEmpty && !RegExp(r'^\d+$').hasMatch(fraction))) {
    return null;
  }
  if (parts.length == 2 && fraction.isEmpty) {
    return null;
  }
  return (BigInt.parse('${parts[0]}$fraction'), fraction.length);
}

BigInt _shift(BigInt value, int places) {
  var result = value;
  for (var index = 0; index < places; index++) {
    result *= BigInt.from(10);
  }
  return result;
}

BigInt? _roundTo(BigInt value, int fromScale, int toScale) {
  if (fromScale < 0 || toScale < 0 || fromScale > 24 || toScale > 12) {
    return null;
  }
  if (fromScale <= toScale) {
    return _shift(value, toScale - fromScale);
  }
  final divisor = _shift(BigInt.one, fromScale - toScale);
  return (value + (divisor ~/ BigInt.two)) ~/ divisor;
}

String _formatScaled(BigInt value, int scale) {
  if (scale == 0) {
    return value.toString();
  }
  final digits = value.toString().padLeft(scale + 1, '0');
  final split = digits.length - scale;
  return '${digits.substring(0, split)}.${digits.substring(split)}';
}
