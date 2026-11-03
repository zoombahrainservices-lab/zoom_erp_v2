import 'dart:math';

import 'package:flutter/material.dart';

import 'date_fields.dart';
import 'ledger_api.dart';
import 'ledger_page.dart';

class RecordsScreen extends StatefulWidget {
  const RecordsScreen({
    required this.api,
    required this.token,
    required this.companyId,
    required this.companyName,
    required this.role,
    this.onSignedOut,
    super.key,
  });

  final LedgerApi api;
  final String token;
  final String companyId;
  final String companyName;
  final String role;
  final VoidCallback? onSignedOut;

  @override
  State<RecordsScreen> createState() => _RecordsScreenState();
}

class _RecordsScreenState extends State<RecordsScreen> {
  final _legalName = TextEditingController();
  final _address = TextEditingController();
  final _tax = TextEditingController();
  final _phone = TextEditingController();
  final _email = TextEditingController();
  final _prefix = TextEditingController(text: 'INV');
  final _nextNumber = TextEditingController(text: '1');
  final _date = TextEditingController();
  final _debit = TextEditingController();
  final _credit = TextEditingController();
  List<LedgerAccount> _accounts = const [];
  String? _controlAccountId;
  String? _openingAccountId;
  var _roleName = 'opening_balance_equity';
  var _documentKind = 'invoice';
  var _busy = false;
  String? _error;
  String? _openingKey;

  bool get _canManage => widget.role == 'company_administrator';

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _legalName.dispose();
    _address.dispose();
    _tax.dispose();
    _phone.dispose();
    _email.dispose();
    _prefix.dispose();
    _nextNumber.dispose();
    _date.dispose();
    _debit.dispose();
    _credit.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final accounts = await widget.api.accounts(
        widget.token,
        widget.companyId,
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _accounts = accounts.where((account) => account.active).toList();
        _controlAccountId ??= _accounts.isEmpty ? null : _accounts.first.id;
        _openingAccountId ??= _accounts.isEmpty ? null : _accounts.first.id;
      });
    } on LedgerException catch (error) {
      _fail(error);
    }
  }

  Future<void> _saveProfile() async {
    await _run(() {
      return widget.api.saveProfile(widget.token, widget.companyId, {
        'legal_name': _legalName.text.trim(),
        'address': _address.text.trim(),
        'tax_identifier': _tax.text.trim(),
        'phone': _phone.text.trim(),
        'email': _email.text.trim(),
      });
    });
  }

  Future<void> _saveControl() async {
    final accountId = _controlAccountId;
    if (accountId == null) {
      return;
    }
    await _run(
      () => widget.api.saveControlAccount(
        widget.token,
        widget.companyId,
        role: _roleName,
        accountId: accountId,
      ),
    );
  }

  Future<void> _saveSequence() async {
    final nextNumber = int.tryParse(_nextNumber.text.trim());
    if (nextNumber == null) {
      setState(
        () => _error = 'The next document number must be a whole number.',
      );
      return;
    }
    await _run(
      () => widget.api.saveSequence(
        widget.token,
        widget.companyId,
        documentKind: _documentKind,
        prefix: _prefix.text.trim(),
        nextNumber: nextNumber,
      ),
    );
  }

  Future<void> _postOpening() async {
    final accountId = _openingAccountId;
    if (accountId == null) {
      return;
    }
    _openingKey ??= _newKey();
    final key = _openingKey!;
    await _run(() async {
      await widget.api.postOpeningBalance(
        widget.token,
        widget.companyId,
        accountId: accountId,
        accountingDate: _date.text.trim(),
        debit: _debit.text.trim().isEmpty ? '0.000' : _debit.text.trim(),
        credit: _credit.text.trim().isEmpty ? '0.000' : _credit.text.trim(),
        idempotencyKey: key,
      );
      _openingKey = null;
    });
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
      if (!mounted) {
        return;
      }
      setState(() => _busy = false);
    } on LedgerException catch (error) {
      if (!error.uncertain) {
        _openingKey = null;
      }
      _fail(error);
    }
  }

  void _fail(LedgerException error) {
    if (!mounted) {
      return;
    }
    if (error.statusCode == 401) {
      (widget.onSignedOut ?? () => Navigator.pop(context, 'signed-out'))();
      return;
    }
    setState(() {
      _busy = false;
      _error = error.message;
    });
  }

  String _newKey() {
    final random = Random.secure();
    return List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  @override
  Widget build(BuildContext context) {
    return LedgerPage(
      title: 'Business details',
      embedded: true,
      children: [
        const Text(
          'Name and address printed on invoices, which account tracks money customers owe, and the next invoice number.',
        ),
        LedgerErrorText(_error),
        if (_canManage) ...[
          TextField(
            controller: _legalName,
            enabled: !_busy,
            decoration: const InputDecoration(labelText: 'Legal name'),
          ),
          TextField(
            controller: _address,
            enabled: !_busy,
            decoration: const InputDecoration(labelText: 'Address'),
          ),
          TextField(
            controller: _tax,
            enabled: !_busy,
            decoration: const InputDecoration(labelText: 'Tax identifier'),
          ),
          TextField(
            controller: _phone,
            enabled: !_busy,
            decoration: const InputDecoration(labelText: 'Phone'),
          ),
          TextField(
            controller: _email,
            enabled: !_busy,
            decoration: const InputDecoration(labelText: 'Email'),
          ),
          FilledButton(
            onPressed: _busy ? null : _saveProfile,
            style: ledgerButtonStyle(),
            child: const Text('Save document details'),
          ),
          const SizedBox(height: 16),
          DropdownButtonFormField<String>(
            key: ValueKey('role-$_roleName'),
            initialValue: _roleName,
            decoration: const InputDecoration(
              labelText: 'Control account role',
            ),
            items: const [
              DropdownMenuItem(
                value: 'opening_balance_equity',
                child: Text('Opening balance equity'),
              ),
              DropdownMenuItem(
                value: 'accounts_receivable',
                child: Text('Accounts receivable'),
              ),
              DropdownMenuItem(
                value: 'accounts_payable',
                child: Text('Accounts payable'),
              ),
              DropdownMenuItem(
                value: 'employee_reimbursements',
                child: Text('Employee reimbursements'),
              ),
              DropdownMenuItem(
                value: 'sales_revenue',
                child: Text('Sales revenue'),
              ),
              DropdownMenuItem(value: 'vat_output', child: Text('VAT output')),
              DropdownMenuItem(value: 'vat_input', child: Text('VAT input')),
              DropdownMenuItem(
                value: 'default_cash',
                child: Text('Default cash'),
              ),
              DropdownMenuItem(
                value: 'default_bank',
                child: Text('Default bank'),
              ),
            ],
            onChanged: _busy
                ? null
                : (value) {
                    if (value != null) {
                      setState(() => _roleName = value);
                    }
                  },
          ),
          _accountPicker(
            label: 'Control account',
            value: _controlAccountId,
            onChanged: (value) => setState(() => _controlAccountId = value),
          ),
          FilledButton(
            onPressed: _busy ? null : _saveControl,
            style: ledgerButtonStyle(),
            child: const Text('Save control account'),
          ),
          const SizedBox(height: 16),
          DropdownButtonFormField<String>(
            key: ValueKey('kind-$_documentKind'),
            initialValue: _documentKind,
            decoration: const InputDecoration(labelText: 'Document type'),
            items: const [
              DropdownMenuItem(value: 'quotation', child: Text('Quotation')),
              DropdownMenuItem(value: 'invoice', child: Text('Invoice')),
              DropdownMenuItem(value: 'receipt', child: Text('Receipt')),
              DropdownMenuItem(value: 'bill', child: Text('Supplier bill')),
              DropdownMenuItem(value: 'payment', child: Text('Payment')),
              DropdownMenuItem(value: 'expense', child: Text('Expense')),
              DropdownMenuItem(
                value: 'customer_credit',
                child: Text('Customer credit'),
              ),
              DropdownMenuItem(
                value: 'supplier_credit',
                child: Text('Supplier credit'),
              ),
              DropdownMenuItem(
                value: 'receivable_opening',
                child: Text('Customer opening'),
              ),
              DropdownMenuItem(
                value: 'payable_opening',
                child: Text('Supplier opening'),
              ),
            ],
            onChanged: _busy
                ? null
                : (value) {
                    if (value != null) {
                      setState(() => _documentKind = value);
                    }
                  },
          ),
          TextField(
            controller: _prefix,
            enabled: !_busy,
            decoration: const InputDecoration(labelText: 'Number prefix'),
          ),
          TextField(
            controller: _nextNumber,
            enabled: !_busy,
            decoration: const InputDecoration(labelText: 'Next number'),
          ),
          FilledButton(
            onPressed: _busy ? null : _saveSequence,
            style: ledgerButtonStyle(),
            child: const Text('Save numbering'),
          ),
          const SizedBox(height: 16),
          _accountPicker(
            label: 'Account to open',
            value: _openingAccountId,
            onChanged: (value) => setState(() => _openingAccountId = value),
          ),
          AccountingDateField(
            controller: _date,
            label: 'Opening date',
            enabled: !_busy,
          ),
          TextField(
            controller: _debit,
            enabled: !_busy,
            decoration: const InputDecoration(labelText: 'Debit'),
          ),
          TextField(
            controller: _credit,
            enabled: !_busy,
            decoration: const InputDecoration(labelText: 'Credit'),
          ),
          FilledButton(
            onPressed: _busy ? null : _postOpening,
            style: ledgerButtonStyle(),
            child: const Text('Post opening balance'),
          ),
        ] else
          const Text('A company administrator maintains these records.'),
      ],
    );
  }

  Widget _accountPicker({
    required String label,
    required String? value,
    required ValueChanged<String?> onChanged,
  }) {
    if (_accounts.isEmpty || value == null) {
      return Text('Create an account before choosing $label.');
    }
    return DropdownButtonFormField<String>(
      key: ValueKey('$label-$value'),
      initialValue: value,
      decoration: InputDecoration(labelText: label),
      items: [
        for (final account in _accounts)
          DropdownMenuItem(
            value: account.id,
            child: Text('${account.code} ${account.name}'),
          ),
      ],
      onChanged: _busy ? null : onChanged,
    );
  }
}
