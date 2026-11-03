import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';

import 'date_fields.dart';
import 'ledger_api.dart';
import 'ledger_page.dart';
import 'sales_api.dart';

class PurchasesScreen extends StatefulWidget {
  const PurchasesScreen({
    required this.ledger,
    required this.sales,
    required this.token,
    required this.companyId,
    required this.role,
    super.key,
  });

  final LedgerApi ledger;
  final SalesApi sales;
  final String token;
  final String companyId;
  final String role;

  @override
  State<PurchasesScreen> createState() => _PurchasesScreenState();
}

class _PurchasesScreenState extends State<PurchasesScreen> {
  final _billDate = TextEditingController();
  final _supplyDate = TextEditingController();
  final _dueDate = TextEditingController();
  final _supplierNumber = TextEditingController();
  final _description = TextEditingController();
  final _quantity = TextEditingController(text: '1');
  final _price = TextEditingController();
  final _discount = TextEditingController(text: '0.000');
  final _paymentDate = TextEditingController();
  final _paymentAmount = TextEditingController();
  final _allocationAmount = TextEditingController();
  final _expenseDate = TextEditingController();
  final _from = TextEditingController();
  final _to = TextEditingController();
  final _asOf = TextEditingController();
  final _openingDate = TextEditingController();
  final _openingDue = TextEditingController();
  final _openingAmount = TextEditingController();
  final _attachmentPath = TextEditingController();

  var _area = 'bills';
  var _loaded = false;
  var _busy = false;
  String? _error;
  String? _notice;
  String? _supplierId;
  String? _taxCodeId;
  String? _accountId;
  String? _cashAccountId;
  String? _billId;
  String _classification = 'expense';
  String _settlement = 'paid';
  String _liabilityRole = 'accounts_payable';
  String _openingKind = 'payable';
  var _recoverable = true;
  List<LedgerAccount> _accounts = const [];
  List<Map<String, dynamic>> _parties = const [];
  List<Map<String, dynamic>> _taxes = const [];
  List<Map<String, dynamic>> _bills = const [];
  Map<String, dynamic>? _statement;
  Map<String, dynamic>? _aging;
  Map<String, dynamic>? _openBill;

  bool get _canWrite =>
      widget.role == 'company_administrator' || widget.role == 'accountant';

  @override
  void initState() {
    super.initState();
    final today = dateToApi(DateTime.now());
    _billDate.text = today;
    _supplyDate.text = today;
    _dueDate.text = today;
    _paymentDate.text = today;
    _expenseDate.text = today;
    _openingDate.text = today;
    _openingDue.text = today;
    _asOf.text = today;
    _from.text = '${DateTime.now().year}-01-01';
    _to.text = today;
    _load();
  }

  @override
  void dispose() {
    for (final controller in [
      _billDate,
      _supplyDate,
      _dueDate,
      _supplierNumber,
      _description,
      _quantity,
      _price,
      _discount,
      _paymentDate,
      _paymentAmount,
      _allocationAmount,
      _expenseDate,
      _from,
      _to,
      _asOf,
      _openingDate,
      _openingDue,
      _openingAmount,
      _attachmentPath,
    ]) {
      controller.dispose();
    }
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final accounts = await widget.ledger.accounts(
        widget.token,
        widget.companyId,
      );
      final parties = await widget.ledger.organizations(
        widget.token,
        widget.companyId,
      );
      final taxes = await widget.sales.taxCodes(widget.token, widget.companyId);
      final bills = await widget.sales.listDocuments(
        widget.token,
        widget.companyId,
        'bills',
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _accounts = accounts.where((account) => account.active).toList();
        _parties = parties;
        _taxes = taxes;
        _bills = [
          for (final row in bills['bills'] as List<dynamic>? ?? const [])
            if (row is Map<String, dynamic>) row,
        ];
        _loaded = true;
        _busy = false;
      });
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _loaded = true;
        _error = error.message;
      });
    }
  }

  Map<String, Object?> _line() {
    return {
      'description': _description.text.trim(),
      'quantity': _quantity.text.trim(),
      'unit_price': _price.text.trim(),
      'discount_kind': 'amount',
      'discount_value': _discount.text.trim().isEmpty
          ? '0.000'
          : _discount.text.trim(),
      'tax_code_id': _taxCodeId,
      'account_id': _accountId,
      'classification': _classification,
      'recoverable': _recoverable,
    };
  }

  Future<void> _saveBill() async {
    await _run(() async {
      final saved = await widget.sales.saveDocument(
        widget.token,
        widget.companyId,
        'bills',
        {
          'organization_id': _supplierId,
          'bill_date': _billDate.text.trim(),
          'supply_date': _supplyDate.text.trim(),
          'due_date': _dueDate.text.trim(),
          'supplier_document_number': _supplierNumber.text.trim(),
          'description': _description.text.trim(),
          'lines': [_line()],
        },
      );
      _openBill = saved;
      _notice = 'Draft bill saved. Post it when the amounts are right.';
    });
  }

  Future<void> _postBill() async {
    final bill = _openBill;
    if (bill == null) {
      return;
    }
    await _run(() async {
      final posted = await widget.sales.command(
        widget.token,
        widget.companyId,
        'bills/${bill['id']}/post',
        {'version': bill['version'], 'idempotency_key': _key()},
      );
      _openBill = posted;
      _notice = 'Bill posted. The cost and payable are recorded once.';
    });
  }

  Future<void> _cancelBill() async {
    final bill = _openBill;
    if (bill == null) {
      return;
    }
    await _run(() async {
      await widget.sales.command(
        widget.token,
        widget.companyId,
        'bills/${bill['id']}/cancel',
        {'version': bill['version']},
      );
      _openBill = null;
      _notice = 'Draft bill cancelled.';
    });
  }

  Future<void> _pay() async {
    await _run(() async {
      final allocation = _allocationAmount.text.trim();
      final body = <String, Object?>{
        'organization_id': _supplierId,
        'payment_date': _paymentDate.text.trim(),
        'cash_account_id': _cashAccountId,
        'amount': _paymentAmount.text.trim(),
        'reference': '',
        'description': 'Supplier payment',
        'liability_role': _liabilityRole,
        'vertical_id': widget.sales.scope.verticalId,
        'idempotency_key': _key(),
        'allocations': allocation.isEmpty || _billId == null
            ? <Object>[]
            : [
                {'target_id': _billId, 'amount': allocation},
              ],
      };
      final payment = await widget.sales.command(
        widget.token,
        widget.companyId,
        'supplier-payments',
        body,
      );
      _notice =
          'Payment ${payment['document_number']} posted. Unallocated ${payment['unallocated_amount']}.';
    });
  }

  Future<void> _expense() async {
    await _run(() async {
      final draft = await widget.sales.command(
        widget.token,
        widget.companyId,
        'expenses',
        {
          'organization_id': _settlement == 'employee' ? _supplierId : null,
          'settlement': _settlement,
          'expense_date': _expenseDate.text.trim(),
          'cash_account_id': _settlement == 'paid' ? _cashAccountId : null,
          'description': _description.text.trim(),
          'supplier_document_number': _supplierNumber.text.trim(),
          'vertical_id': widget.sales.scope.verticalId,
          'lines': [_line()],
        },
      );
      final posted = await widget.sales.command(
        widget.token,
        widget.companyId,
        'expenses/${draft['id']}/post',
        {'version': draft['version'], 'idempotency_key': _key()},
      );
      _notice = _settlement == 'paid'
          ? 'Paid expense ${posted['document_number']} posted to cash.'
          : 'Employee expense ${posted['document_number']} posted as a reimbursement payable.';
    });
  }

  Future<void> _opening() async {
    await _run(() async {
      await widget.sales.command(
        widget.token,
        widget.companyId,
        'party-openings',
        {
          'organization_id': _supplierId,
          'kind': _openingKind,
          'document_date': _openingDate.text.trim(),
          'due_date': _openingDue.text.trim(),
          'amount': _openingAmount.text.trim(),
          'reference': _supplierNumber.text.trim(),
          'description': 'Opening balance',
          'vertical_id': widget.sales.scope.verticalId,
          'idempotency_key': _key(),
        },
      );
      _notice = 'Opening balance posted to the party and its control account.';
    });
  }

  Future<void> _loadStatement() async {
    await _run(() async {
      final supplier = _supplierId;
      if (supplier == null) {
        throw const LedgerException('Choose a supplier.');
      }
      final statement = await widget.sales.get(
        widget.token,
        'companies/${widget.companyId}/suppliers/$supplier/statement?from=${_from.text.trim()}&to=${_to.text.trim()}',
      );
      final aging = await widget.sales.get(
        widget.token,
        'companies/${widget.companyId}/reports/payables-aging?as_of=${_asOf.text.trim()}&organization_id=$supplier',
      );
      _statement = statement;
      _aging = aging;
    });
  }

  Future<void> _attach() async {
    final bill = _openBill;
    if (bill == null) {
      return;
    }
    await _run(() async {
      final file = File(_attachmentPath.text.trim());
      final bytes = await file.readAsBytes();
      final name = file.uri.pathSegments.last;
      final type = name.toLowerCase().endsWith('.pdf')
          ? 'application/pdf'
          : name.toLowerCase().endsWith('.png')
          ? 'image/png'
          : name.toLowerCase().endsWith('.webp')
          ? 'image/webp'
          : 'image/jpeg';
      await widget.sales.command(
        widget.token,
        widget.companyId,
        'attachments',
        {
          'source_kind': 'supplier_bill',
          'source_id': bill['id'],
          'file_name': name,
          'content_type': type,
          'content_base64': base64Encode(bytes),
        },
      );
      _notice = 'Attachment saved.';
    });
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      await action();
      if (!mounted) {
        return;
      }
      await _load();
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = error.message;
      });
    } catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = 'The purchase could not be saved.';
      });
    }
  }

  String _key() {
    final random = Random.secure();
    return List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  @override
  Widget build(BuildContext context) {
    return LedgerPage(
      title: 'Purchase',
      embedded: true,
      children: [
        Wrap(
          spacing: 8,
          children: [
            for (final area in const [
              ('bills', 'Bills'),
              ('expenses', 'Expenses'),
              ('payments', 'Payments'),
              ('statement', 'Statement'),
            ])
              ChoiceChip(
                label: Text(area.$2),
                selected: _area == area.$1,
                onSelected: _busy
                    ? null
                    : (_) => setState(() {
                        _area = area.$1;
                        _statement = null;
                        _aging = null;
                      }),
              ),
          ],
        ),
        const SizedBox(height: 12),
        const Text(
          'A bill records the cost and the payable once. A payment settles the payable and does not record the cost again.',
        ),
        LedgerErrorText(_error),
        if (_notice != null) Text(_notice!),
        if (!_loaded)
          const LinearProgressIndicator()
        else if (_area == 'bills')
          _billsPage()
        else if (_area == 'expenses')
          _expensePage()
        else if (_area == 'payments')
          _paymentPage()
        else
          _statementPage(),
      ],
    );
  }

  Widget _billsPage() {
    final bill = _openBill;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_canWrite) ...[
          _supplierMenu(),
          AccountingDateField(controller: _billDate, label: 'Bill date'),
          AccountingDateField(controller: _supplyDate, label: 'Supply date'),
          AccountingDateField(controller: _dueDate, label: 'Due date'),
          TextField(
            controller: _supplierNumber,
            decoration: const InputDecoration(
              labelText: 'Supplier invoice number',
            ),
          ),
          _lineFields(),
          FilledButton(
            onPressed: _busy ? null : _saveBill,
            style: ledgerButtonStyle(),
            child: const Text('Save draft bill'),
          ),
        ],
        if (bill != null) ...[
          Text(
            '${bill['document_number'] ?? 'Draft'} ${bill['state']} ${bill['total']}',
          ),
          if (_canWrite && bill['state'] == 'draft') ...[
            FilledButton(
              onPressed: _busy ? null : _postBill,
              style: ledgerButtonStyle(),
              child: const Text('Post bill'),
            ),
            TextButton(
              onPressed: _busy ? null : _cancelBill,
              child: const Text('Cancel draft'),
            ),
          ],
          TextField(
            controller: _attachmentPath,
            decoration: const InputDecoration(
              labelText: 'Attachment path (PDF, JPEG, PNG, or WebP)',
            ),
          ),
          TextButton(
            onPressed: _busy ? null : _attach,
            child: const Text('Save attachment'),
          ),
        ],
        const SizedBox(height: 12),
        for (final row in _bills)
          ListTile(
            title: Text(
              '${row['document_number'] ?? 'Draft'}  ${row['supplier_name'] ?? ''}',
            ),
            subtitle: Text(
              '${row['supplier_document_number'] ?? ''}  ${row['total']}  ${row['state']}  open ${row['outstanding']}',
            ),
            onTap: () => _open(row['id'] as String),
          ),
      ],
    );
  }

  Future<void> _open(String id) async {
    await _run(() async {
      _openBill = await widget.sales.document(
        widget.token,
        widget.companyId,
        'bills',
        id,
      );
    });
  }

  Widget _expensePage() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DropdownButtonFormField<String>(
          initialValue: _settlement,
          decoration: const InputDecoration(labelText: 'How this is settled'),
          items: const [
            DropdownMenuItem(
              value: 'paid',
              child: Text('Paid now from cash or bank'),
            ),
            DropdownMenuItem(
              value: 'employee',
              child: Text('Owed to an employee'),
            ),
          ],
          onChanged: (value) =>
              setState(() => _settlement = value ?? 'paid'),
        ),
        if (_settlement == 'employee') _supplierMenu(),
        if (_settlement == 'paid') _cashMenu(),
        AccountingDateField(controller: _expenseDate, label: 'Expense date'),
        TextField(
          controller: _supplierNumber,
          decoration: const InputDecoration(labelText: 'Supplier document'),
        ),
        _lineFields(),
        FilledButton(
          onPressed: _busy || !_canWrite ? null : _expense,
          style: ledgerButtonStyle(),
          child: const Text('Post expense'),
        ),
      ],
    );
  }

  Widget _paymentPage() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _supplierMenu(),
        _cashMenu(),
        AccountingDateField(controller: _paymentDate, label: 'Payment date'),
        TextField(
          controller: _paymentAmount,
          decoration: const InputDecoration(labelText: 'Amount'),
        ),
        DropdownButtonFormField<String>(
          initialValue: _liabilityRole,
          decoration: const InputDecoration(labelText: 'Settles'),
          items: const [
            DropdownMenuItem(
              value: 'accounts_payable',
              child: Text('Supplier bills'),
            ),
            DropdownMenuItem(
              value: 'employee_reimbursements',
              child: Text('Employee reimbursements'),
            ),
          ],
          onChanged: (value) => setState(
            () => _liabilityRole = value ?? 'accounts_payable',
          ),
        ),
        DropdownButtonFormField<String>(
          initialValue: _billId,
          decoration: const InputDecoration(
            labelText: 'Allocate to a posted bill, or leave blank',
          ),
          items: [
            const DropdownMenuItem(value: null, child: Text('Advance')),
            for (final bill in _bills.where((row) => row['state'] == 'posted'))
              DropdownMenuItem(
                value: bill['id'] as String,
                child: Text(
                  '${bill['document_number']} ${bill['outstanding']}',
                ),
              ),
          ],
          onChanged: (value) => setState(() => _billId = value),
        ),
        TextField(
          controller: _allocationAmount,
          decoration: const InputDecoration(labelText: 'Amount to allocate'),
        ),
        FilledButton(
          onPressed: _busy || !_canWrite ? null : _pay,
          style: ledgerButtonStyle(),
          child: const Text('Post payment'),
        ),
      ],
    );
  }

  Widget _statementPage() {
    final statement = _statement;
    final aging = _aging;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _partyMenu('Supplier', false, keyName: 'statement'),
        AccountingDateField(controller: _from, label: 'From'),
        AccountingDateField(controller: _to, label: 'To'),
        AccountingDateField(controller: _asOf, label: 'Aging date'),
        FilledButton(
          onPressed: _busy ? null : _loadStatement,
          style: ledgerButtonStyle(),
          child: const Text('Show statement and aging'),
        ),
        if (statement != null) ...[
          Text(statement['basis'] as String? ?? ''),
          Text('Opening ${statement['opening_balance']}'),
          Text('Closing ${statement['closing_balance']}'),
          for (final line in statement['lines'] as List<dynamic>? ?? const [])
            Text(
              '${line['line_date']} ${line['kind']} ${line['document_number']} ${line['balance']}',
            ),
        ],
        if (aging != null) ...[
          Text(
            'Current ${aging['current']}  1-30 ${aging['days_1_30']}  31-60 ${aging['days_31_60']}  61-90 ${aging['days_61_90']}  over 90 ${aging['days_over_90']}',
          ),
          Text('Outstanding ${aging['outstanding_total']}'),
          Text('Unallocated payments ${aging['unallocated_payments']}'),
        ],
        const SizedBox(height: 16),
        const Text(
          'An opening balance is the amount already owed before the first bill in these books. It uses the control account and does not also post an account-level opening.',
        ),
        DropdownButtonFormField<String>(
          initialValue: _openingKind,
          decoration: const InputDecoration(labelText: 'Opening'),
          items: const [
            DropdownMenuItem(value: 'payable', child: Text('Supplier payable')),
            DropdownMenuItem(
              value: 'receivable',
              child: Text('Customer receivable'),
            ),
          ],
          onChanged: (value) =>
              setState(() => _openingKind = value ?? 'payable'),
        ),
        _partyMenu(
          _openingKind == 'receivable' ? 'Customer' : 'Supplier',
          _openingKind == 'receivable',
          keyName: 'opening',
        ),
        AccountingDateField(controller: _openingDate, label: 'Document date'),
        AccountingDateField(controller: _openingDue, label: 'Due date'),
        TextField(
          controller: _openingAmount,
          decoration: const InputDecoration(labelText: 'Amount'),
        ),
        FilledButton(
          onPressed: _busy || !_canWrite ? null : _opening,
          style: ledgerButtonStyle(),
          child: const Text('Post opening balance'),
        ),
      ],
    );
  }

  Widget _lineFields() {
    return Column(
      children: [
        TextField(
          controller: _description,
          decoration: const InputDecoration(labelText: 'Description'),
        ),
        TextField(
          controller: _quantity,
          decoration: const InputDecoration(labelText: 'Quantity'),
        ),
        TextField(
          controller: _price,
          decoration: const InputDecoration(labelText: 'Unit price'),
        ),
        TextField(
          controller: _discount,
          decoration: const InputDecoration(labelText: 'Discount amount'),
        ),
        DropdownButtonFormField<String>(
          initialValue: _taxCodeId,
          decoration: const InputDecoration(labelText: 'Tax code'),
          items: [
            for (final tax in _taxes)
              DropdownMenuItem(
                value: tax['id'] as String,
                child: Text('${tax['code']} ${tax['name']}'),
              ),
          ],
          onChanged: (value) => setState(() => _taxCodeId = value),
        ),
        DropdownButtonFormField<String>(
          initialValue: _accountId,
          decoration: const InputDecoration(labelText: 'Cost, stock, or asset account'),
          items: [
            for (final account in _accounts)
              DropdownMenuItem(
                value: account.id,
                child: Text('${account.code} ${account.name}'),
              ),
          ],
          onChanged: (value) => setState(() => _accountId = value),
        ),
        DropdownButtonFormField<String>(
          initialValue: _classification,
          decoration: const InputDecoration(labelText: 'Classification'),
          items: const [
            DropdownMenuItem(value: 'expense', child: Text('Expense')),
            DropdownMenuItem(value: 'inventory', child: Text('Inventory')),
            DropdownMenuItem(value: 'asset', child: Text('Asset')),
          ],
          onChanged: (value) =>
              setState(() => _classification = value ?? 'expense'),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Recover input VAT'),
          value: _recoverable,
          onChanged: (value) => setState(() => _recoverable = value),
        ),
      ],
    );
  }

  Widget _supplierMenu() {
    return _partyMenu('Supplier', false);
  }

  Widget _partyMenu(String label, bool customers, {String keyName = 'party'}) {
    final parties = _parties.where((party) {
      return customers ? party['is_customer'] == true : party['is_supplier'] == true;
    }).toList();
    final selected = parties.any((party) => party['id'] == _supplierId)
        ? _supplierId
        : null;
    return DropdownButtonFormField<String>(
      key: ValueKey('$keyName-$selected'),
      initialValue: selected,
      decoration: InputDecoration(labelText: label),
      items: [
        for (final party in parties)
          DropdownMenuItem(
            value: party['id'] as String,
            child: Text(party['name'] as String? ?? ''),
          ),
      ],
      onChanged: (value) => setState(() => _supplierId = value),
    );
  }

  Widget _cashMenu() {
    return DropdownButtonFormField<String>(
      initialValue: _cashAccountId,
      decoration: const InputDecoration(labelText: 'Cash or bank account'),
      items: [
        for (final account in _accounts.where(
          (account) => account.accountType == 'asset',
        ))
          DropdownMenuItem(
            value: account.id,
            child: Text('${account.code} ${account.name}'),
          ),
      ],
      onChanged: (value) => setState(() => _cashAccountId = value),
    );
  }
}
