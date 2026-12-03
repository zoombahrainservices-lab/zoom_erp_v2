import 'dart:math';

import 'package:flutter/material.dart';

import 'amount_input.dart';
import 'date_fields.dart';
import 'document_marks_panel.dart';
import 'ledger_api.dart';
import 'ledger_page.dart';
import 'shell/zoom_nav.dart';
import 'ui/zoom_control_panel.dart';
import 'zoom_design.dart';

class RecordsScreen extends StatefulWidget {
  const RecordsScreen({
    required this.api,
    required this.token,
    required this.companyId,
    required this.companyName,
    required this.role,
    this.onSignedOut,
    this.section = 'all',
    super.key,
  });

  /// `documents` for branding, document details, and numbering; `controls`
  /// for the control account and opening balances; `all` for both.
  final String section;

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
  bool get _documents => widget.section != 'controls';
  bool get _controls => widget.section != 'documents';

  final _legalName = TextEditingController();
  final _address = TextEditingController();
  final _tax = TextEditingController();
  final _phone = TextEditingController();
  final _email = TextEditingController();
  final _reason = TextEditingController();
  final _nextNumber = TextEditingController(text: '1');
  final _date = TextEditingController();
  final _debit = TextEditingController();
  final _credit = TextEditingController();
  List<LedgerAccount> _accounts = const [];
  String? _controlAccountId;
  String? _openingAccountId;
  var _roleName = 'opening_balance_equity';
  var _documentKind = 'INV';
  var _groupContext = false;
  Map<String, dynamic>? _numbering;
  List<Map<String, dynamic>> _bindings = const [];
  String? _bindingId;
  var _busy = false;
  var _refreshing = false;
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
    _reason.dispose();
    _nextNumber.dispose();
    _date.dispose();
    _debit.dispose();
    _credit.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (_refreshing) {
      return;
    }
    setState(() => _refreshing = true);
    try {
      final accounts = await widget.api.accounts(
        widget.token,
        widget.companyId,
      );
      Map<String, dynamic>? numbering;
      List<Map<String, dynamic>> bindings = const [];
      try {
        numbering = await widget.api.referenceStatus(
          widget.token,
          widget.companyId,
        );
        final registry = await widget.api.referenceRegistry(
          widget.token,
          widget.companyId,
        );
        final rows = registry['bindings'];
        if (rows is List) {
          bindings = rows.whereType<Map<String, dynamic>>().toList();
        }
      } on LedgerException {
        numbering = null;
      }
      if (!mounted) {
        return;
      }
      setState(() {
        _accounts = accounts.where((account) => account.active).toList();
        _controlAccountId ??= _accounts.isEmpty ? null : _accounts.first.id;
        _openingAccountId ??= _accounts.isEmpty ? null : _accounts.first.id;
        _numbering = numbering;
        _bindings = bindings;
        _bindingId ??= bindings.isEmpty
            ? null
            : '${bindings.first['vertical_id']}';
        _refreshing = false;
      });
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() => _refreshing = false);
      }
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

  String _numberingText() {
    final status = _numbering;
    if (status == null) {
      return 'Series status is not loaded. Issued legacy numbers stay as they were stored.';
    }
    final series = status['series'];
    final gaps = status['gaps'];
    final lines = <String>[
      'Year policy: ${status['year_policy'] ?? 'continuous, no reset'}.',
      'Largest number: ${status['maximum_number']}. A committed number is never reused.',
    ];
    if (series is List && series.isEmpty) {
      lines.add('No series is initialized for this workspace yet.');
    }
    if (series is List) {
      for (final row in series) {
        if (row is! Map) {
          continue;
        }
        final vertical = row['vertical_code'] == ''
            ? 'group'
            : row['vertical_code'];
        lines.add(
          '$vertical ${row['document_type']}: last ${row['last_allocated_reference'] ?? 'none'}, next candidate ${row['example']} (not reserved). ${row['allocation_event']}',
        );
      }
    }
    if (gaps is List && gaps.isNotEmpty) {
      lines.add(
        'Unresolved cutover items: ${gaps.length}. They were not guessed.',
      );
    }
    return lines.join('\n');
  }

  Future<void> _saveSequence() async {
    final nextNumber = int.tryParse(_nextNumber.text.trim());
    if (nextNumber == null || nextNumber < 1) {
      setState(
        () => _error = 'The next document number must be a whole number.',
      );
      return;
    }
    await _run(() async {
      final status = await widget.api.initializeReferenceSeries(
        widget.token,
        widget.companyId,
        documentType: _documentKind,
        nextNumber: nextNumber,
        reason: _reason.text.trim(),
        verticalId: _groupContext ? null : _bindingId,
        groupContext: _groupContext,
      );
      _numbering = status;
    });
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
        debit: _debit.text.trim().isEmpty ? '0.000' : plainAmount(_debit.text),
        credit: _credit.text.trim().isEmpty ? '0.000' : plainAmount(_credit.text),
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
    final controlsOnly = _controls && !_documents;
    return LedgerPage(
      title: controlsOnly ? 'Control accounts' : 'Business details',
      embedded: true,
      children: [
        ZoomControlPanel(
          crumbs: ZoomNav.maybeOf(context)?.crumbs() ?? const [],
          onRefresh: _busy || _refreshing ? null : _load,
          refreshing: _busy || _refreshing,
        ),
        const SizedBox(height: ZoomSpace.chip),
        Text(
          controlsOnly
              ? 'Choose the account for each role, then post an opening balance when the books start.'
              : 'Name and address printed on invoices, which account tracks money customers owe, and the next invoice number.',
          style: ZoomType.muted,
        ),
        LedgerErrorText(_error),
        if (_documents)
          DocumentMarksPanel(
            ledger: widget.api,
            token: widget.token,
            companyId: widget.companyId,
            canManage: _canManage,
          ),
        if (_documents)
          Wrap(
            spacing: ZoomSpace.button,
            runSpacing: ZoomSpace.button,
            children: [
              ZoomOutlineButton(
                label: 'Company details',
                onPressed: () => ZoomNav.maybeOf(context)?.open('companies'),
              ),
              ZoomOutlineButton(
                label: 'Company documents',
                onPressed: () => ZoomNav.maybeOf(context)?.open(
                  'documents',
                  const ZoomOpenArgs(filters: {'view': 'company'}),
                ),
              ),
            ],
          ),
        const SizedBox(height: ZoomSpace.section),
        if (_canManage) ...[
          if (_documents)
            ZoomFormCard(
              title: 'Document details',
              children: [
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
                  decoration: const InputDecoration(
                    labelText: 'Tax identifier',
                  ),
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
                Align(
                  alignment: Alignment.centerLeft,
                  child: ZoomPrimaryButton(
                    label: 'Save document details',
                    onPressed: _busy ? null : _saveProfile,
                  ),
                ),
              ],
            ),
          if (_documents && _controls)
            const SizedBox(height: ZoomSpace.section),
          if (_controls)
            ZoomFormCard(
              title: 'Control account',
              children: [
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
                    DropdownMenuItem(
                      value: 'vat_output',
                      child: Text('VAT output'),
                    ),
                    DropdownMenuItem(
                      value: 'vat_input',
                      child: Text('VAT input'),
                    ),
                    DropdownMenuItem(
                      value: 'default_cash',
                      child: Text('Default cash'),
                    ),
                    DropdownMenuItem(
                      value: 'default_bank',
                      child: Text('Default bank'),
                    ),
                    DropdownMenuItem(
                      value: 'transfer_clearing',
                      child: Text('Transfer in transit'),
                    ),
                    DropdownMenuItem(
                      value: 'bank_charges',
                      child: Text('Bank charges'),
                    ),
                    DropdownMenuItem(
                      value: 'bank_interest',
                      child: Text('Bank interest income'),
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
                  onChanged: (value) =>
                      setState(() => _controlAccountId = value),
                ),
                Align(
                  alignment: Alignment.centerLeft,
                  child: ZoomPrimaryButton(
                    label: 'Save control account',
                    onPressed: _busy ? null : _saveControl,
                  ),
                ),
              ],
            ),
          if (_documents) const SizedBox(height: ZoomSpace.section),
          if (_documents)
            ZoomFormCard(
              title: 'Document numbers',
              note: 'Document numbers are continuous. The year is shown and does not restart the series. The next candidate is informational and is not reserved.',
              children: [
                Text(_numberingText(), style: ZoomType.body),
                if (_bindings.isNotEmpty)
                  DropdownButtonFormField<String>(
                    key: ValueKey('binding-$_bindingId'),
                    initialValue: _bindingId,
                    decoration: const InputDecoration(
                      labelText: 'Vertical series',
                    ),
                    items: [
                      for (final binding in _bindings)
                        DropdownMenuItem(
                          value: '${binding['vertical_id']}',
                          child: Text(
                            '${binding['official_code']} ${binding['vertical_name']}',
                          ),
                        ),
                    ],
                    onChanged: _busy || _groupContext
                        ? null
                        : (value) => setState(() => _bindingId = value),
                  ),
                DropdownButtonFormField<String>(
                  key: ValueKey('kind-$_documentKind'),
                  initialValue: _documentKind,
                  decoration: const InputDecoration(labelText: 'Document type'),
                  items: const [
                    DropdownMenuItem(
                      value: 'QTN',
                      child: Text('Quotation QTN'),
                    ),
                    DropdownMenuItem(value: 'INV', child: Text('Invoice INV')),
                    DropdownMenuItem(value: 'RCT', child: Text('Receipt RCT')),
                    DropdownMenuItem(
                      value: 'BIL',
                      child: Text('Supplier bill BIL'),
                    ),
                    DropdownMenuItem(value: 'PAY', child: Text('Payment PAY')),
                    DropdownMenuItem(value: 'EXP', child: Text('Expense EXP')),
                    DropdownMenuItem(
                      value: 'CRN',
                      child: Text('Customer credit CRN'),
                    ),
                    DropdownMenuItem(
                      value: 'DBN',
                      child: Text('Additional charge DBN'),
                    ),
                    DropdownMenuItem(
                      value: 'CRF',
                      child: Text('Customer refund CRF'),
                    ),
                    DropdownMenuItem(
                      value: 'SCN',
                      child: Text('Supplier credit SCN'),
                    ),
                    DropdownMenuItem(
                      value: 'SRF',
                      child: Text('Supplier refund SRF'),
                    ),
                    DropdownMenuItem(value: 'JNL', child: Text('Journal JNL')),
                    DropdownMenuItem(value: 'ORG', child: Text('Party ORG')),
                    DropdownMenuItem(value: 'CON', child: Text('Contact CON')),
                    DropdownMenuItem(
                      value: 'ROP',
                      child: Text('Customer opening ROP'),
                    ),
                    DropdownMenuItem(
                      value: 'POP',
                      child: Text('Supplier opening POP'),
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
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Explicit group reference'),
                  subtitle: const Text(
                    'Uses ZGC-TYPE-YEAR-NUMBER. It does not invent a vertical.',
                  ),
                  value: _groupContext,
                  onChanged: _busy || !_canManage
                      ? null
                      : (value) => setState(() => _groupContext = value),
                ),
                TextField(
                  controller: _nextNumber,
                  enabled: !_busy && _canManage,
                  decoration: const InputDecoration(
                    labelText: 'Next number to initialize or advance',
                  ),
                ),
                TextField(
                  controller: _reason,
                  enabled: !_busy && _canManage,
                  decoration: const InputDecoration(
                    labelText: 'Reason, 8 to 200 characters',
                  ),
                ),
                Align(
                  alignment: Alignment.centerLeft,
                  child: ZoomPrimaryButton(
                    label: 'Initialize or advance series',
                    onPressed: _busy || !_canManage ? null : _saveSequence,
                  ),
                ),
              ],
            ),
          if (_controls) const SizedBox(height: ZoomSpace.section),
          if (_controls)
            ZoomFormCard(
              title: 'Opening balance',
              children: [
                _accountPicker(
                  label: 'Account to open',
                  value: _openingAccountId,
                  onChanged: (value) =>
                      setState(() => _openingAccountId = value),
                ),
                AccountingDateField(
                  controller: _date,
                  label: 'Opening date',
                  enabled: !_busy,
                ),
                TextField(
                  controller: _debit,
                  enabled: !_busy,
                  inputFormatters: amountInputFormatters,
                  decoration: const InputDecoration(labelText: 'Debit'),
                ),
                TextField(
                  controller: _credit,
                  inputFormatters: amountInputFormatters,
                  enabled: !_busy,
                  decoration: const InputDecoration(labelText: 'Credit'),
                ),
                Align(
                  alignment: Alignment.centerLeft,
                  child: ZoomPrimaryButton(
                    label: 'Post opening balance',
                    onPressed: _busy ? null : _postOpening,
                  ),
                ),
              ],
            ),
        ] else
          const ZoomNotice(
            'A company administrator maintains these records.',
            tone: ZoomTone.warning,
          ),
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
