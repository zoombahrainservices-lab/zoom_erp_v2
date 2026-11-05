import 'package:flutter/material.dart';

import 'attachments_panel.dart';
import 'banking_api.dart';
import 'connection_screen.dart';
import 'corrections_screen.dart';
import 'date_fields.dart';
import 'field_error.dart';
import 'ledger_api.dart';
import 'operation_recovery.dart';
import 'ledger_page.dart';
import 'money.dart';
import 'party_prompt.dart';
import 'report_excel.dart';
import 'sales_api.dart';
import 'zoom_design.dart';
import 'sales_math.dart';
import 'verticals.dart';

class PurchasesScreen extends StatefulWidget {
  const PurchasesScreen({
    required this.ledger,
    required this.sales,
    required this.token,
    required this.companyId,
    required this.role,
    this.companyName = '',
    super.key,
  });

  final LedgerApi ledger;
  final SalesApi sales;
  final String token;
  final String companyId;
  final String role;
  final String companyName;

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
  final _expenseDate = TextEditingController();
  final _from = TextEditingController();
  final _to = TextEditingController();
  final _asOf = TextEditingController();
  final _openingDate = TextEditingController();
  final _openingDue = TextEditingController();
  final _openingAmount = TextEditingController();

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
  String _settlement = 'paid';
  String _liabilityRole = 'accounts_payable';
  String _openingKind = 'payable';
  var _recoverable = false;
  var _payableMapped = false;
  String? _payableAccountId;
  var _partyMenuEpoch = 0;
  var _classification = 'expense';
  late String _companyCode;
  var _submitted = false;
  var _uncertain = false;
  var _catalogFailed = false;
  String? _actionError;
  final _operations = OperationStore();
  OperationAttempt? _billCreate;
  OperationAttempt? _billPost;
  OperationAttempt? _expenseCreate;
  OperationAttempt? _expensePost;
  OperationAttempt? _paymentOp;
  OperationAttempt? _openingOp;
  String _supplierQuery = '';
  final _fieldErrors = <String, String>{};
  final _fieldKeys = <String, GlobalKey>{};
  final _blockedAccounts = <String>{};
  final _notMoneyIds = <String>{};
  final _preferredMoneyIds = <String>{};
  String? _filledFromBill;
  final _companyFocus = FocusNode();
  final _supplierFocus = FocusNode();
  final _referenceFocus = FocusNode();
  final _descriptionFocus = FocusNode();
  final _quantityFocus = FocusNode();
  final _priceFocus = FocusNode();
  final _discountFocus = FocusNode();
  final _classificationFocus = FocusNode();
  final _accountFocus = FocusNode();
  final _taxFocus = FocusNode();
  List<LedgerAccount> _accounts = const [];
  Map<String, String> _bankLabels = const {};
  List<Map<String, dynamic>> _parties = const [];
  List<Map<String, dynamic>> _taxes = const [];
  List<Map<String, dynamic>> _bills = const [];
  Map<String, dynamic>? _statement;
  Map<String, dynamic>? _aging;
  Map<String, dynamic>? _openBill;
  Map<String, dynamic>? _openExpense;
  Map<String, dynamic>? _openPayment;

  bool get _canWrite =>
      widget.role == 'company_administrator' || widget.role == 'accountant';

  bool get _canManage => widget.role == 'company_administrator';

  @override
  void initState() {
    super.initState();
    _companyCode = verticalForCompany(widget.companyName).code;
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
    _restoreOperations();
  }

  @override
  void didUpdateWidget(PurchasesScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.companyId != widget.companyId) {
      _billCreate = null;
      _billPost = null;
      _expenseCreate = null;
      _expensePost = null;
      _paymentOp = null;
      _openingOp = null;
      _openBill = null;
      _openExpense = null;
      _openPayment = null;
      _uncertain = false;
      _actionError = null;
      _restoreOperations();
    }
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
      _expenseDate,
      _from,
      _to,
      _asOf,
      _openingDate,
      _openingDue,
      _openingAmount,
    ]) {
      controller.dispose();
    }
    for (final node in [
      _supplierFocus,
      _referenceFocus,
      _descriptionFocus,
      _quantityFocus,
      _priceFocus,
      _discountFocus,
      _classificationFocus,
      _accountFocus,
      _taxFocus,
    ]) {
      node.dispose();
    }
    super.dispose();
  }

  GlobalKey _keyFor(String field) {
    return _fieldKeys.putIfAbsent(field, GlobalKey.new);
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
      final controls = await widget.sales.get(
        widget.token,
        'companies/${widget.companyId}/control-accounts',
      );
      if (!mounted) {
        return;
      }
      final payableId = _payableId(controls['control_accounts']);
      setState(() {
        _accounts = accounts.where((account) => account.active).toList();
        _parties = parties;
        _taxes = taxes;
        _catalogFailed = false;
        _blockedAccounts
          ..clear()
          ..addAll(_controlIds(controls['control_accounts']));
        _notMoneyIds
          ..clear()
          ..addAll(
            _roleIds(controls['control_accounts'], const {
              'accounts_receivable',
              'accounts_payable',
              'vat_output',
              'vat_input',
              'transfer_clearing',
              'opening_balance_equity',
            }),
          );
        _preferredMoneyIds
          ..clear()
          ..addAll(
            _roleIds(controls['control_accounts'], const {
              'default_cash',
              'default_bank',
            }),
          );
        _selectMoneyAccount();
        if (_accountId != null && !_accountChoices().any((account) => account.id == _accountId)) {
          _accountId = null;
        }
        _payableMapped = payableId != null;
        _payableAccountId = payableId ?? _guessPayable();
        _bills = [
          for (final row in bills['bills'] as List<dynamic>? ?? const [])
            if (row is Map<String, dynamic>) row,
        ];
        _loaded = true;
        _busy = false;
      });
      _loadBankLabels();
    } on LedgerException {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _loaded = true;
        _catalogFailed = true;
        _error = 'The lists could not be loaded.';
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
      'recoverable': _recoverable && _taxAllowsRecovery(),
    };
  }

  String? _payableId(Object? rows) {
    if (rows is! List) {
      return null;
    }
    for (final row in rows) {
      if (row is Map && row['role'] == 'accounts_payable') {
        final id = row['account_id'];
        if (id is String && id.isNotEmpty) {
          return id;
        }
      }
    }
    return null;
  }

  String? _guessPayable() {
    final liabilities = _liabilityAccounts();
    final named = [
      for (final account in liabilities)
        if (account.name.toLowerCase().contains('payable')) account,
    ];
    if (named.length == 1) {
      return named.first.id;
    }
    if (liabilities.length == 1) {
      return liabilities.first.id;
    }
    return null;
  }

  bool get _scopeChoosesCompany =>
      widget.sales.scope.query == 'unassigned' ||
      widget.sales.scope.verticalId != null;

  String _scopeBillNote() {
    if (widget.sales.scope.query == 'unassigned') {
      return 'Saved with these unassigned records, so it shows on this statement.';
    }
    return 'Saved to the company selected in the header.';
  }

  Map<String, Object?> _billScopeFields() {
    if (widget.sales.scope.query == 'unassigned') {
      return {'group_numbering': true};
    }
    final verticalId = widget.sales.scope.verticalId;
    if (verticalId != null) {
      return {'vertical_id': verticalId, 'group_numbering': false};
    }
    return {
      'vertical_code': _companyCode == 'ZGC' ? null : _companyCode,
      'group_numbering': _companyCode == 'ZGC',
    };
  }

  Map<String, String> _billErrors() {
    final errors = <String, String>{};
    if (!_scopeChoosesCompany && _companyCode.trim().isEmpty) {
      errors['vertical_id'] = 'Choose a company.';
    }
    if (_supplierId == null) {
      errors['organization_id'] = 'Choose a supplier.';
    }
    if (_supplierNumber.text.trim().isEmpty) {
      errors['supplier_document_number'] =
          'Enter the supplier’s invoice reference.';
    }
    if (dateFromApi(_billDate.text.trim()) == null) {
      errors['bill_date'] = 'Enter the bill date.';
    }
    if (_supplyDate.text.trim().isNotEmpty &&
        dateFromApi(_supplyDate.text.trim()) == null) {
      errors['supply_date'] = 'Enter the supply date.';
    }
    if (dateFromApi(_dueDate.text.trim()) == null) {
      errors['due_date'] = 'Enter the due date.';
    } else if (dateFromApi(_billDate.text.trim()) != null &&
        _dueDate.text.trim().compareTo(_billDate.text.trim()) < 0) {
      errors['due_date'] = 'The due date cannot be before the bill date.';
    }
    if (_description.text.trim().isEmpty) {
      errors['description'] = 'Enter a description.';
    }
    try {
      parseQuantity(_quantity.text.trim());
    } on MoneyException {
      errors['lines[0].quantity'] = 'Quantity must be greater than zero.';
    }
    if (_price.text.trim().isEmpty) {
      errors['lines[0].unit_price'] = 'Enter the unit price.';
    } else {
      try {
        parseBhd(_price.text.trim());
      } on MoneyException {
        errors['lines[0].unit_price'] = 'Enter the unit price.';
      }
    }
    if (_discount.text.trim().isNotEmpty) {
      try {
        parseBhd(_discount.text.trim());
      } on MoneyException {
        errors['lines[0].discount_value'] = 'Enter the discount amount.';
      }
    }
    if (!_accountChoices().any((account) => account.id == _accountId)) {
      errors['lines[0].account_id'] = _accountChoices().isEmpty
          ? _emptyAccountMessage()
          : _accountPrompt();
    }
    if (_taxCodeId == null || _selectedTax() == null) {
      errors['lines[0].tax_code_id'] = 'Choose a tax code.';
    }
    if (!_payableMapped && _payableAccountId == null) {
      errors['payable'] = 'Accounts payable is not set up.';
    }
    return errors;
  }

  Future<void> _showErrors(Map<String, String> errors) async {
    setState(() {
      _submitted = true;
      _fieldErrors
        ..clear()
        ..addAll(errors);
      _actionError = 'Fix the highlighted fields before posting.';
      _error = null;
      _notice = null;
    });
    final first = _firstField(errors.keys);
    if (first != null) {
      await revealField(_keyFor(first), _focusFor(first));
    }
  }

  Map<String, dynamic>? _selectedTax() {
    for (final tax in _taxes) {
      if (tax['id'] == _taxCodeId) {
        return tax;
      }
    }
    return null;
  }

  Future<bool> _saveDraft({bool quiet = false}) async {
    final errors = _billErrors();
    if (errors.isNotEmpty) {
      await _showErrors(errors);
      return false;
    }
    if (_busy) {
      return false;
    }
    var creating = false;
    setState(() {
      _busy = true;
      _error = null;
      _actionError = null;
      _notice = null;
      _uncertain = false;
    });
    try {
      if (!_payableMapped && _canManage && _payableAccountId != null) {
        await widget.ledger.saveControlAccount(
          widget.token,
          widget.companyId,
          role: 'accounts_payable',
          accountId: _payableAccountId!,
        );
        _payableMapped = true;
      }
      final draft = _openBill;
      final draftId = draft != null && draft['state'] == 'draft'
          ? draft['id'] as String?
          : null;
      final version = draft?['version'];
      creating = draftId == null;
      _billCreate ??= OperationAttempt(
        companyId: widget.companyId,
        action: 'create_bill',
        verticalId: widget.sales.scope.verticalId,
      );
      if (creating && !_billCreate!.prepare(_billFingerprint())) {
        if (!mounted) {
          return false;
        }
        setState(() {
          _busy = false;
          _uncertain = true;
          _actionError =
              'Check the previous bill before changing these values.';
        });
        return false;
      }
      if (creating) {
        _billCreate!.uncertain = true;
        await _operations.save(_billCreate!);
      }
      final saved = await widget.sales.saveDocument(
        widget.token,
        widget.companyId,
        'bills',
        {
          'organization_id': _supplierId,
          ..._billScopeFields(),
          'bill_date': _billDate.text.trim(),
          'supply_date': _supplyDate.text.trim(),
          'due_date': _dueDate.text.trim(),
          'supplier_document_number': _supplierNumber.text.trim(),
          'description': _description.text.trim(),
          'idempotency_key': creating ? _billCreate!.key : null,
          'lines': [_line()],
        },
        id: draftId,
        version: version is int
            ? version
            : version is num
            ? version.toInt()
            : null,
      );
      if (!mounted) {
        return false;
      }
      if (creating) {
        _billCreate?.succeed();
        await _operations.clear(widget.companyId, 'create_bill');
        _billCreate = null;
      }
      setState(() {
        _openBill = saved;
        _busy = false;
        _fieldErrors.clear();
        _submitted = false;
        if (!quiet) {
          _notice = 'Draft saved.';
        }
      });
      await _load();
      return true;
    } on LedgerException catch (error) {
      if (creating) {
        _billCreate?.uncertain = error.uncertain;
        if (_billCreate != null) {
          await _operations.save(_billCreate!);
        }
      }
      if (!mounted) {
        return false;
      }
      setState(() {
        _busy = false;
        _applyServer(error);
      });
      return false;
    } catch (_) {
      if (creating) {
        _billCreate?.uncertain = true;
        if (_billCreate != null) {
          await _operations.save(_billCreate!);
        }
      }
      if (!mounted) {
        return false;
      }
      setState(() {
        _busy = false;
        _uncertain = creating;
        _actionError = creating
            ? 'The bill result is being checked.'
            : 'The bill could not be saved.';
      });
      return false;
    }
  }

  bool _taxAllowsRecovery() {
    final tax = _selectedTax();
    if (tax == null || tax['treatment'] != 'standard') {
      return false;
    }
    final rate = num.tryParse('${tax['rate'] ?? ''}') ?? 0;
    return rate > 0;
  }

  Future<void> _postBill() async {
    if (_openBill?['state'] == 'posted') {
      final postedRef = '${_openBill?['supplier_document_number'] ?? ''}'.trim();
      if (postedRef.isNotEmpty && postedRef == _supplierNumber.text.trim()) {
        setState(() {
          _error = null;
          _actionError =
              'This bill is already posted. Enter a new supplier invoice reference to add another.';
          _fieldErrors['supplier_document_number'] =
              'Enter a new supplier invoice reference.';
        });
        return;
      }
      _openBill = null;
    }
    if (_billPost?.uncertain != true) {
      final saved = await _saveDraft(quiet: true);
      if (!saved || !mounted) {
        return;
      }
    }
    final bill = _openBill;
    final id = bill?['id'] as String?;
    final version = bill?['version'];
    if (id == null || bill?['state'] != 'draft') {
      setState(() => _actionError = 'Save the draft before posting.');
      return;
    }
    final numericVersion = version is int
        ? version
        : version is num
        ? version.toInt()
        : null;
    _billPost ??= OperationAttempt(
      companyId: widget.companyId,
      action: 'post_bill',
      verticalId: widget.sales.scope.verticalId,
    );
    if (!_billPost!.prepare('$id|$numericVersion')) {
      setState(() {
        _uncertain = true;
        _actionError = 'Check the previous post before changing this bill.';
      });
      return;
    }
    _billPost!.rememberDocument(id, numericVersion);
    _billPost!.uncertain = true;
    await _operations.save(_billPost!);
    setState(() {
      _busy = true;
      _actionError = null;
      _error = null;
      _uncertain = false;
    });
    try {
      final posted = await widget.sales.command(
        widget.token,
        widget.companyId,
        'bills/$id/post',
        {'version': numericVersion, 'idempotency_key': _billPost!.key},
      );
      if (!mounted) {
        return;
      }
      final number = posted['document_number'];
      _billPost!.succeed();
      await _operations.clear(widget.companyId, 'post_bill');
      _billPost = null;
      _supplierNumber.clear();
      _description.clear();
      _price.clear();
      _quantity.text = '1';
      _discount.clear();
      setState(() {
        _openBill = null;
        _uncertain = false;
        _busy = false;
        _fieldErrors.clear();
        _notice = number is String && number.isNotEmpty
            ? 'Bill posted. Internal reference $number. It is on the supplier statement for this date.'
            : 'Bill posted. It is on the supplier statement for this date.';
      });
      await _load();
    } on LedgerException catch (error) {
      _billPost?.uncertain = error.uncertain;
      if (_billPost != null) {
        await _operations.save(_billPost!);
      }
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _applyServer(error);
      });
    }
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
    if (_busy) {
      return;
    }
    final errors = _paymentErrors();
    if (errors.isNotEmpty) {
      setState(() {
        _fieldErrors
          ..clear()
          ..addAll(errors);
        _actionError = null;
        _error = null;
      });
      _reveal(errors.keys.first);
      return;
    }
    final allocation = _billId == null ? '' : _paymentAmount.text.trim();
    _paymentOp ??= OperationAttempt(
      companyId: widget.companyId,
      action: 'post_payment',
      verticalId: widget.sales.scope.verticalId,
    );
    final fingerprint = [
      _supplierId,
      _paymentDate.text.trim(),
      _cashAccountId,
      _paymentAmount.text.trim(),
      _liabilityRole,
      _billId,
      allocation,
    ].join('\u0001');
    if (!_paymentOp!.prepare(fingerprint)) {
      setState(() {
        _uncertain = true;
        _actionError =
            'Check the previous payment before changing these values.';
      });
      return;
    }
    await _finishWrite(
      _paymentOp!,
      () async {
        final payment = await widget.sales.command(
          widget.token,
          widget.companyId,
          'supplier-payments',
          {
            'organization_id': _supplierId,
            'payment_date': _paymentDate.text.trim(),
            'cash_account_id': _cashAccountId,
            'amount': _paymentAmount.text.trim(),
            'reference': '',
            'description': 'Supplier payment',
            'liability_role': _liabilityRole,
            'vertical_id': widget.sales.scope.verticalId,
            'idempotency_key': _paymentOp!.key,
            'allocations': allocation.isEmpty || _billId == null
                ? <Object>[]
                : [
                    {'target_id': _billId, 'amount': allocation},
                  ],
          },
        );
        _openPayment = payment;
        final number = payment['document_number'];
        _notice = number is String && number.isNotEmpty
            ? 'Payment $number posted. Unallocated ${payment['unallocated_amount']}.'
            : 'Supplier payment posted.';
      },
      () => _paymentOp = null,
    );
  }

  Future<void> _expense() async {
    if (_busy) {
      return;
    }
    _expenseCreate ??= OperationAttempt(
      companyId: widget.companyId,
      action: 'create_expense',
      verticalId: widget.sales.scope.verticalId,
    );
    final fingerprint = [
      _settlement,
      _supplierId,
      _expenseDate.text.trim(),
      _cashAccountId,
      _description.text.trim(),
      _supplierNumber.text.trim(),
      jsonLine(_line()),
    ].join('\u0001');
    if (_expenseCreate!.documentId == null) {
      if (!_expenseCreate!.prepare(fingerprint)) {
        setState(() {
          _uncertain = true;
          _actionError =
              'Check the previous expense before changing these values.';
        });
        return;
      }
      _expenseCreate!.uncertain = true;
      await _operations.save(_expenseCreate!);
      setState(() {
        _busy = true;
        _error = null;
        _actionError = null;
        _notice = null;
      });
      try {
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
            'idempotency_key': _expenseCreate!.key,
            'lines': [_line()],
          },
        );
        final id = draft['id'] as String?;
        final version = draft['version'];
        if (id != null) {
          _expenseCreate!.rememberDocument(
            id,
            version is int
                ? version
                : version is num
                ? version.toInt()
                : null,
          );
        }
        _expenseCreate!.uncertain = false;
        await _operations.save(_expenseCreate!);
      } on LedgerException catch (error) {
        _expenseCreate?.uncertain = error.uncertain;
        if (_expenseCreate != null) {
          await _operations.save(_expenseCreate!);
        }
        if (!mounted) {
          return;
        }
        setState(() {
          _busy = false;
          _applyServer(error);
        });
        return;
      } catch (_) {
        _expenseCreate?.uncertain = true;
        if (_expenseCreate != null) {
          await _operations.save(_expenseCreate!);
        }
        if (!mounted) {
          return;
        }
        setState(() {
          _busy = false;
          _uncertain = true;
          _actionError = 'The expense result is being checked.';
        });
        return;
      }
    }
    final id = _expenseCreate!.documentId;
    if (id == null) {
      return;
    }
    _expensePost ??= OperationAttempt(
      companyId: widget.companyId,
      action: 'post_expense',
      verticalId: widget.sales.scope.verticalId,
    );
    if (!_expensePost!.prepare('$id|${_expenseCreate!.version}')) {
      setState(() {
        _busy = false;
        _uncertain = true;
        _actionError = 'Check the previous expense before posting again.';
      });
      return;
    }
    _expensePost!.rememberDocument(id, _expenseCreate!.version);
    await _finishWrite(
      _expensePost!,
      () async {
        final posted = await widget.sales.command(
          widget.token,
          widget.companyId,
          'expenses/$id/post',
          {
            'version': _expenseCreate!.version,
            'idempotency_key': _expensePost!.key,
          },
        );
        _openExpense = posted;
        final number = posted['document_number'];
        _notice = number is String && number.isNotEmpty
            ? 'Expense $number posted.'
            : 'Expense posted.';
        _expenseCreate?.succeed();
        await _operations.clear(widget.companyId, 'create_expense');
        _expenseCreate = null;
      },
      () => _expensePost = null,
    );
  }

  Future<void> _opening() async {
    if (_busy) {
      return;
    }
    _openingOp ??= OperationAttempt(
      companyId: widget.companyId,
      action: 'post_party_opening',
      verticalId: widget.sales.scope.verticalId,
    );
    final fingerprint = [
      _supplierId,
      _openingKind,
      _openingDate.text.trim(),
      _openingDue.text.trim(),
      _openingAmount.text.trim(),
      _supplierNumber.text.trim(),
    ].join('\u0001');
    if (!_openingOp!.prepare(fingerprint)) {
      setState(() {
        _uncertain = true;
        _actionError =
            'Check the previous opening balance before changing these values.';
      });
      return;
    }
    await _finishWrite(
      _openingOp!,
      () async {
        final opening = await widget.sales.command(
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
            'idempotency_key': _openingOp!.key,
          },
        );
        final number = opening['document_number'];
        _notice = number is String && number.isNotEmpty
            ? 'Opening balance $number posted.'
            : 'Opening balance posted to the party and its control account.';
      },
      () => _openingOp = null,
    );
  }

  String jsonLine(Map<String, Object?> line) => [
    line['description'],
    line['quantity'],
    line['unit_price'],
    line['discount_kind'],
    line['discount_value'],
    line['tax_code_id'],
    line['account_id'],
    line['classification'],
    line['recoverable'],
  ].join('\u0001');

  Future<void> _finishWrite(
    OperationAttempt attempt,
    Future<void> Function() send,
    void Function() clear,
  ) async {
    attempt.uncertain = true;
    await _operations.save(attempt);
    setState(() {
      _busy = true;
      _error = null;
      _actionError = null;
      _notice = null;
    });
    try {
      await send();
      attempt.succeed();
      await _operations.clear(widget.companyId, attempt.action);
      clear();
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _uncertain = false;
      });
    } on LedgerException catch (error) {
      attempt.uncertain = error.uncertain;
      await _operations.save(attempt);
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _applyServer(error);
      });
    } catch (_) {
      attempt.uncertain = true;
      await _operations.save(attempt);
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _uncertain = true;
        _actionError = 'The result is being checked.';
      });
    }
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

  Future<void> _downloadStatement() async {
    final statement = _statement;
    if (statement == null || _busy) {
      return;
    }
    final party = '${statement['supplier_name'] ?? ''}'.trim();
    final from = '${statement['from'] ?? _from.text.trim()}';
    final to = '${statement['to'] ?? _to.text.trim()}';
    try {
      final path = await saveWorkbookDownload(
        'supplier-statement-${workbookFilePart(party)}-$from-to-$to.xlsx',
        buildPartyStatementXlsx(
          title: 'Supplier statement',
          companyName: widget.companyName,
          partyLabel: 'Supplier',
          partyName: party,
          from: from,
          to: to,
          opening: '${statement['opening_balance'] ?? ''}',
          closing: '${statement['closing_balance'] ?? ''}',
          lines: statement['lines'] as List<dynamic>? ?? const [],
          balanceKey: 'balance',
          aging: _aging,
          unallocatedLabel: 'Unallocated payments',
        ),
      );
      if (!mounted) {
        return;
      }
      setState(() => _notice = path);
    } catch (_) {
      if (!mounted) {
        return;
      }
      setState(() => _error = 'The statement could not be saved.');
    }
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
        _applyServer(error);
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

  void _applyServer(LedgerException error) {
    _uncertain = error.uncertain;
    if (error.uncertain) {
      _actionError = 'The result is uncertain. Retry this post.';
      _error = null;
      return;
    }
    if (error.statusCode == 403) {
      final message = error.message.trim().isEmpty
          ? 'You cannot change this bill.'
          : error.message;
      _actionError = message;
      _error = message;
      return;
    }
    var field = error.field ?? _fieldForCode(error.code);
    if (_area == 'payments') {
      field = switch (error.code) {
        'period_not_open' || 'accounting_date' => 'payment_date',
        'amount_invalid' => 'amount',
        'cash_account' => 'cash_account_id',
        'not_supplier' => 'organization_id',
        _ => field,
      };
    }
    final message = _messageFor(error);
    if (field != null) {
      _fieldErrors[field] = message;
      _actionError = null;
      _error = null;
      _reveal(field);
      return;
    }
    _actionError = message;
    _error = _area == 'bills' ? null : message;
  }

  String? _fieldForCode(String? code) {
    return switch (code) {
      'numbering_context_required' ||
      'vertical_unmapped' ||
      'series_required' ||
      'admin_forbidden' => 'vertical_id',
      'not_supplier' => 'organization_id',
      'supplier_document_number' || 'duplicate_supplier_document' =>
        'supplier_document_number',
      'purchase_account' => 'lines[0].account_id',
      'quantity_invalid' => 'lines[0].quantity',
      'amount_invalid' => 'lines[0].unit_price',
      'discount_invalid' => 'lines[0].discount_value',
      'tax_code' || 'input_vat_required' => 'lines[0].tax_code_id',
      'description' => 'description',
      'due_before_invoice' => 'due_date',
      'period_not_open' || 'accounting_date' => 'bill_date',
      'payable_required' => 'payable',
      _ => null,
    };
  }

  String _messageFor(LedgerException error) {
    return switch (error.code) {
      'numbering_context_required' ||
      'vertical_unmapped' ||
      'series_required' ||
      'admin_forbidden' => 'Choose a company.',
      'not_supplier' => 'Choose a supplier.',
      'supplier_document_number' => 'Enter the supplier’s invoice reference.',
      'duplicate_supplier_document' =>
        'This supplier invoice reference is already posted.',
      'purchase_account' => _accountPrompt(),
      'quantity_invalid' => 'Quantity must be greater than zero.',
      'description' => 'Enter a description.',
      'tax_code' => 'Choose a tax code.',
      'input_vat_required' => 'This tax code has no input VAT account.',
      'period_not_open' => 'That date is in a closed period.',
      'due_before_invoice' => 'The due date cannot be before the bill date.',
      'payable_required' => 'Accounts payable is not set up.',
      'amount_invalid' => 'Enter the unit price.',
      'discount_invalid' => 'Enter the discount amount.',
      _ => _safeMessage(error.message),
    };
  }

  String _safeMessage(String message) {
    final lower = message.toLowerCase();
    if (lower.contains('sql') ||
        lower.contains('syntax') ||
        lower.contains('panic') ||
        message.length > 180) {
      return 'The bill could not be saved.';
    }
    return message;
  }

  void _clearField(String field) {
    if (_fieldErrors.remove(field) != null) {
      setState(() {});
    }
  }

  void _reveal(String field) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        revealField(_keyFor(field), _focusFor(field));
      }
    });
  }

  String? _firstField(Iterable<String> fields) {
    const order = [
      'vertical_id',
      'organization_id',
      'supplier_document_number',
      'bill_date',
      'supply_date',
      'due_date',
      'description',
      'lines[0].quantity',
      'lines[0].unit_price',
      'lines[0].discount_value',
      'lines[0].classification',
      'lines[0].account_id',
      'lines[0].tax_code_id',
      'payable',
    ];
    for (final field in order) {
      if (fields.contains(field)) {
        return field;
      }
    }
    return fields.isEmpty ? null : fields.first;
  }

  FocusNode? _focusFor(String field) {
    return switch (field) {
      'vertical_id' => _companyFocus,
      'organization_id' => _supplierFocus,
      'supplier_document_number' => _referenceFocus,
      'description' => _descriptionFocus,
      'lines[0].quantity' => _quantityFocus,
      'lines[0].unit_price' => _priceFocus,
      'lines[0].discount_value' => _discountFocus,
      'lines[0].classification' => _classificationFocus,
      'lines[0].account_id' => _accountFocus,
      'lines[0].tax_code_id' => _taxFocus,
      _ => null,
    };
  }

  void _fillFromBill(Map<String, dynamic> bill) {
    if (bill['group_numbering'] == true) {
      _companyCode = 'ZGC';
    }
    _supplierId = bill['organization_id'] as String?;
    _supplierNumber.text = '${bill['supplier_document_number'] ?? ''}';
    _billDate.text = '${bill['bill_date'] ?? _billDate.text}';
    _supplyDate.text = '${bill['supply_date'] ?? ''}';
    _dueDate.text = '${bill['due_date'] ?? _dueDate.text}';
    _description.text = '${bill['description'] ?? ''}';
    final lines = bill['lines'];
    if (lines is List && lines.isNotEmpty && lines.first is Map) {
      final line = lines.first as Map;
      _description.text = '${line['description'] ?? _description.text}';
      _quantity.text = '${line['quantity'] ?? _quantity.text}';
      _price.text = '${line['unit_price'] ?? ''}';
      _discount.text = '${line['discount_value'] ?? '0.000'}';
      _taxCodeId = line['tax_code_id'] as String?;
      _accountId = line['account_id'] as String?;
      _classification = '${line['classification'] ?? 'expense'}';
      _recoverable = line['recoverable'] == true && _taxAllowsRecovery();
    }
  }

  Widget _recoveryActions() {
    return Align(
      alignment: Alignment.centerLeft,
      child: Wrap(
        spacing: 8,
        children: [
          TextButton(
            onPressed: _busy ? null : _checkStatus,
            child: const Text('Check status'),
          ),
          TextButton(
            onPressed: _busy ? null : _retryUncertain,
            child: const Text('Retry safely'),
          ),
          TextButton(
            onPressed: _busy ? null : _startFresh,
            child: const Text('Start a new transaction'),
          ),
        ],
      ),
    );
  }

  String _billFingerprint() {
    return [
      _supplierId,
      _companyCode,
      _billDate.text.trim(),
      _supplyDate.text.trim(),
      _dueDate.text.trim(),
      _supplierNumber.text.trim(),
      _description.text.trim(),
      jsonLine(_line()),
    ].join('\u0001');
  }

  OperationAttempt? get _pendingAttempt {
    for (final attempt in [
      _billCreate,
      _billPost,
      _expenseCreate,
      _expensePost,
      _paymentOp,
      _openingOp,
    ]) {
      if (attempt != null && attempt.uncertain && attempt.key != null) {
        return attempt;
      }
    }
    return null;
  }

  void _clearAttempt(String action) {
    switch (action) {
      case 'create_bill':
        _billCreate = null;
      case 'post_bill':
        _billPost = null;
      case 'create_expense':
        _expenseCreate = null;
      case 'post_expense':
        _expensePost = null;
      case 'post_payment':
        _paymentOp = null;
      case 'post_party_opening':
        _openingOp = null;
    }
  }

  Future<void> _restoreOperations() async {
    await _operations.load();
    if (!mounted) {
      return;
    }
    final pending = _operations.pending(widget.companyId);
    if (pending.isEmpty) {
      return;
    }
    setState(() {
      for (final record in pending) {
        switch (record.action) {
          case 'create_bill':
            _billCreate = record;
          case 'post_bill':
            _billPost = record;
          case 'create_expense':
            _expenseCreate = record;
          case 'post_expense':
            _expensePost = record;
          case 'post_payment':
            _paymentOp = record;
          case 'post_party_opening':
            _openingOp = record;
        }
      }
      if (_pendingAttempt != null) {
        _uncertain = true;
        _actionError = 'A previous purchase is still being checked.';
      }
    });
  }

  Future<void> _retryUncertain() async {
    switch (_pendingAttempt?.action) {
      case 'create_bill':
        await _saveDraft();
      case 'post_bill':
        await _postBill();
      case 'create_expense':
      case 'post_expense':
        await _expense();
      case 'post_payment':
        await _pay();
      case 'post_party_opening':
        await _opening();
    }
  }

  Future<void> _checkStatus() async {
    final attempt = _pendingAttempt;
    if (attempt == null || attempt.key == null || _busy) {
      return;
    }
    setState(() {
      _busy = true;
      _actionError = null;
    });
    try {
      final status = await widget.sales.get(
        widget.token,
        'companies/${widget.companyId}/operations/${attempt.action}/${attempt.key}',
      );
      if (status['recorded'] == true) {
        final number = status['document_number'];
        final id = status['document_id'] as String?;
        final action = attempt.action;
        await _operations.clear(widget.companyId, action);
        Map<String, dynamic>? document;
        if (id != null && (action == 'create_bill' || action == 'post_bill')) {
          document = await widget.sales.document(
            widget.token,
            widget.companyId,
            'bills',
            id,
          );
        } else if (id != null && action.contains('expense')) {
          document = await widget.sales.document(
            widget.token,
            widget.companyId,
            'expenses',
            id,
          );
        }
        if (!mounted) {
          return;
        }
        setState(() {
          _clearAttempt(action);
          _busy = false;
          _uncertain = _pendingAttempt != null;
          if (document != null && action.contains('bill')) {
            _openBill = document;
            _fillFromBill(document);
          }
          if (document != null && action.contains('expense')) {
            _openExpense = document;
          }
          _notice = number is String && number.isNotEmpty
              ? 'Recovered the original record $number.'
              : 'Recovered the original record.';
        });
      } else {
        attempt.uncertain = false;
        await _operations.save(attempt);
        if (!mounted) {
          return;
        }
        setState(() {
          _busy = false;
          _uncertain = false;
          _notice = 'That attempt was not recorded. You can submit it again.';
        });
      }
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _uncertain = true;
        _actionError = error.message;
      });
    }
  }

  Future<void> _startFresh() async {
    final attempt = _pendingAttempt;
    if (attempt != null) {
      await _checkStatus();
      if (_pendingAttempt != null || attempt.uncertain) {
        return;
      }
      if (_notice?.startsWith('Recovered') == true) {
        return;
      }
    }
    for (final action in [
      'create_bill',
      'post_bill',
      'create_expense',
      'post_expense',
      'post_payment',
      'post_party_opening',
    ]) {
      await _operations.clear(widget.companyId, action);
      _clearAttempt(action);
    }
    if (!mounted) {
      return;
    }
    setState(() {
      _uncertain = false;
      _actionError = null;
      _notice = 'Starting a new transaction.';
    });
  }

  @override
  Widget build(BuildContext context) {
    return LedgerPage(
      title: 'Purchase',
      embedded: true,
      children: [
        ZoomChoiceBar(
          options: const [
            'Bills',
            'Expenses',
            'Payments',
            'Corrections',
            'Statement',
          ],
          selected: switch (_area) {
            'bills' => 'Bills',
            'expenses' => 'Expenses',
            'payments' => 'Payments',
            'corrections' => 'Corrections',
            _ => 'Statement',
          },
          onSelected: _busy
              ? null
              : (value) => setState(() {
                  _area = switch (value) {
                    'Bills' => 'bills',
                    'Expenses' => 'expenses',
                    'Payments' => 'payments',
                    'Corrections' => 'corrections',
                    _ => 'statement',
                  };
                  _statement = null;
                  _aging = null;
                }),
        ),
        const SizedBox(height: 16),
        LedgerErrorText(_error),
        if (_notice != null) Text(_notice!),
        if (_actionError != null) FieldErrorText(_actionError),
        if (_uncertain) _recoveryActions(),
        if (!_loaded)
          const LinearProgressIndicator()
        else if (_area == 'bills')
          _billsPage()
        else if (_area == 'expenses')
          _expensePage()
        else if (_area == 'payments')
          _paymentPage()
        else if (_area == 'corrections')
          CorrectionsScreen(
            ledger: widget.ledger,
            sales: widget.sales,
            token: widget.token,
            companyId: widget.companyId,
            customer: false,
            canWrite: _canWrite,
          )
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
        if (_canWrite)
          _formCard(
            title: 'New bill',
            note: 'Enter the supplier, what you bought, and the price.',
            children: [
              if (_scopeChoosesCompany)
                Text(_scopeBillNote(), style: ZoomType.muted)
              else
                _companyMenu(),
              _supplierMenu(error: _fieldErrors['organization_id']),
              LabeledField(
                fieldKey: _keyFor('supplier_document_number'),
                error: _fieldErrors['supplier_document_number'],
                child: TextField(
                  controller: _supplierNumber,
                  focusNode: _referenceFocus,
                  textInputAction: TextInputAction.next,
                  decoration: labeledDecoration(
                    'Supplier invoice reference',
                    error: _fieldErrors['supplier_document_number'],
                    helper:
                        'From the supplier’s document. This is not generated here.',
                  ),
                  onChanged: (_) => _clearField('supplier_document_number'),
                ),
              ),
              _billDates(),
              _referenceNote(
                'Internal bill reference',
                '${_openBill?['document_number'] ?? ''}',
                pending: _openBill?['state'] != 'posted',
              ),
              _referenceNote(
                'Journal reference',
                '${_openBill?['journal_reference'] ?? ''}',
                pending: _openBill?['state'] != 'posted',
              ),
              _lineFields(),
              _totals(),
              if (!_payableMapped) _payablePrompt(),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: _busy ? null : () => _saveDraft(),
                      child: const Text('Save draft'),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: FilledButton(
                      onPressed: _busy ? null : _postBill,
                      style: ledgerButtonStyle(),
                      child: const Text('Post'),
                    ),
                  ),
                ],
              ),
            ],
          ),
        if (bill != null) ...[
          const SizedBox(height: 16),
          _recordCard(
            title:
                '${bill['document_number'] ?? 'Assigned automatically when posted.'}',
            detail: '${bill['state']}  ${bill['total']}',
            children: [
              if (_canWrite && bill['state'] == 'draft')
                Row(
                  children: [
                    Expanded(
                      child: FilledButton(
                        onPressed: _busy ? null : _postBill,
                        style: ledgerButtonStyle(),
                        child: const Text('Post bill'),
                      ),
                    ),
                    const SizedBox(width: 12),
                    TextButton(
                      onPressed: _busy ? null : _cancelBill,
                      child: const Text('Cancel draft'),
                    ),
                  ],
                ),
              if (bill['id'] != null)
                _files('supplier-bills', bill['id'] as String),
            ],
          ),
        ],
        if (_bills.isNotEmpty) ...[
          const SizedBox(height: 20),
          const Text(
            'Bills',
            style: TextStyle(
              color: zoomDarkBlue,
              fontSize: 16,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 8),
          for (final row in _bills) _billTile(row),
        ],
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
      final opened = _openBill;
      if (opened != null && opened['state'] == 'draft') {
        _fillFromBill(opened);
      }
    });
  }

  Widget _expensePage() {
    return _formCard(
      title: 'Expense',
      note: 'Post a cost paid now, or an amount still owed to an employee.',
      children: [
        DropdownButtonFormField<String>(
          initialValue: _settlement,
          isExpanded: true,
          decoration: _field('How this is settled'),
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
          onChanged: (value) => setState(() => _settlement = value ?? 'paid'),
        ),
        if (_settlement == 'employee') _supplierMenu(),
        if (_settlement == 'paid') _cashMenu(),
        AccountingDateField(controller: _expenseDate, label: 'Expense date'),
        TextField(
          controller: _supplierNumber,
          decoration: _field('Supplier document'),
        ),
        _lineFields(),
        FilledButton(
          onPressed: _busy || !_canWrite ? null : _expense,
          style: ledgerButtonStyle(),
          child: const Text('Post expense'),
        ),
        if (_openExpense?['id'] != null)
          _files('expenses', _openExpense!['id'] as String),
      ],
    );
  }

  Map<String, String> _paymentErrors() {
    final errors = <String, String>{};
    if (_supplierId == null) {
      errors['organization_id'] = 'Choose a supplier.';
    }
    if (_moneyAccounts.isEmpty) {
      errors['cash_account_id'] =
          'Add a bank under Banking. Accounts receivable cannot pay a supplier.';
    } else if (_cashAccountId == null ||
        !_moneyAccounts.any((account) => account.id == _cashAccountId)) {
      errors['cash_account_id'] = 'Choose the bank or cash account.';
    }
    if (_paymentDate.text.trim().isEmpty) {
      errors['payment_date'] = 'Enter the payment date.';
    }
    final paidText = _paymentAmount.text.trim();
    if (paidText.isEmpty) {
      errors['amount'] = 'Enter the amount paid.';
    } else {
      try {
        final paid = parseBhd(paidText);
        if (paid <= BigInt.zero) {
          errors['amount'] = 'Enter an amount greater than zero.';
        } else if (_billId != null) {
          final outstanding = _billOutstanding(_billId!);
          if (outstanding != null && paid > parseBhd(outstanding)) {
            errors['amount'] = 'This is more than the bill still owes, $outstanding.';
          }
        }
      } on MoneyException catch (error) {
        errors['amount'] = error.message;
      }
    }
    return errors;
  }

  String? _billOutstanding(String id) {
    for (final bill in _bills) {
      if (bill['id'] == id && bill['outstanding'] != null) {
        return '${bill['outstanding']}';
      }
    }
    return null;
  }

  void _chooseBill(String? id) {
    _billId = id;
    _fieldErrors.remove('amount');
    final outstanding = id == null ? null : _billOutstanding(id);
    if (outstanding == null || outstanding.isEmpty) {
      return;
    }
    final current = _paymentAmount.text.trim();
    if (current.isEmpty || current == _filledFromBill) {
      _paymentAmount.text = outstanding;
      _filledFromBill = outstanding;
    }
  }

  Widget _paymentPage() {
    final postedBills = [
      for (final bill in _bills)
        if (bill['state'] == 'posted' &&
            (_supplierId == null ||
                bill['organization_id'] == null ||
                bill['organization_id'] == _supplierId))
          bill,
    ];
    return _formCard(
      title: 'Payment',
      note: 'Pays a supplier from a bank or cash account. It does not record the cost again.',
      children: [
        _supplierMenu(),
        _cashMenu(),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: AccountingDateField(
                controller: _paymentDate,
                label: 'Payment date',
                error: _fieldErrors['payment_date'],
                onEdited: () => _clearField('payment_date'),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: LabeledField(
                fieldKey: _keyFor('amount'),
                error: _fieldErrors['amount'],
                child: TextField(
                  controller: _paymentAmount,
                  decoration: _field('Amount'),
                  onChanged: (_) => _clearField('amount'),
                ),
              ),
            ),
          ],
        ),
        DropdownButtonFormField<String>(
          initialValue: postedBills.any((bill) => bill['id'] == _billId)
              ? _billId
              : null,
          isExpanded: true,
          decoration: _field('Supplier bill'),
          items: [
            const DropdownMenuItem(
              value: null,
              child: Text('No bill — this stays as an advance'),
            ),
            for (final bill in postedBills)
              DropdownMenuItem(
                value: bill['id'] as String,
                child: Text(
                  '${bill['document_number']} still owes ${bill['outstanding']}',
                ),
              ),
          ],
          onChanged: (value) => setState(() => _chooseBill(value)),
        ),
        FilledButton(
          onPressed: _busy || !_canWrite ? null : _pay,
          style: ledgerButtonStyle(),
          child: const Text('Post payment'),
        ),
        if (_openPayment?['id'] != null)
          _files('supplier-payments', _openPayment!['id'] as String),
      ],
    );
  }

  Widget _statementPage() {
    final statement = _statement;
    final aging = _aging;
    final lines = statement?['lines'] as List<dynamic>? ?? const [];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _formCard(
          title: 'Statement',
          children: [
            _partyMenu(
              'Supplier',
              false,
              keyName: 'statement',
              canAdd: false,
            ),
            _dateRow([(_from, 'From'), (_to, 'To'), (_asOf, 'Aging date')]),
            Wrap(
              spacing: 10,
              runSpacing: 10,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                FilledButton(
                  onPressed: _busy ? null : _loadStatement,
                  style: statementActionStyle(),
                  child: const Text('Show statement and aging'),
                ),
                OutlinedButton(
                  key: const Key('purchase-statement-excel'),
                  onPressed: _busy || statement == null
                      ? null
                      : _downloadStatement,
                  style: statementOutlineStyle(),
                  child: const Text('Download Excel'),
                ),
              ],
            ),
          ],
        ),
        if (statement != null) ...[
          const SizedBox(height: 16),
          _recordCard(
            title: 'Statement',
            detail: statement['basis'] as String? ?? '',
            children: [
              Row(
                children: [
                  Expanded(
                    child: _amountTile(
                      'Opening',
                      '${statement['opening_balance']}',
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: _amountTile(
                      'Closing',
                      '${statement['closing_balance']}',
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              _linesTable(lines),
            ],
          ),
        ],
        if (aging != null) ...[
          const SizedBox(height: 12),
          _recordCard(
            title: 'Aging',
            detail: 'Outstanding ${aging['outstanding_total']}',
            children: [
              _gridTable(
                const ['Current', '1-30', '31-60', '61-90', 'Over 90'],
                [
                  [
                    '${aging['current']}',
                    '${aging['days_1_30']}',
                    '${aging['days_31_60']}',
                    '${aging['days_61_90']}',
                    '${aging['days_over_90']}',
                  ],
                ],
              ),
              const SizedBox(height: 8),
              Text('Unallocated payments ${aging['unallocated_payments']}'),
              if (aging['rows'] is List &&
                  (aging['rows'] as List).isNotEmpty) ...[
                const SizedBox(height: 12),
                _gridTable(
                  const ['Number', 'Date', 'Due', 'Total', 'Open', 'Bucket'],
                  [
                    for (final row in aging['rows'] as List)
                      if (row is Map)
                        [
                          '${row['document_number'] ?? ''}',
                          '${row['document_date'] ?? ''}',
                          '${row['due_date'] ?? ''}',
                          '${row['total'] ?? ''}',
                          '${row['outstanding'] ?? ''}',
                          '${row['bucket'] ?? ''}',
                        ],
                  ],
                ),
              ],
            ],
          ),
        ],
        const SizedBox(height: 16),
        _formCard(
          title: 'Opening balance',
          note: 'An opening balance is the amount already owed before the first bill in these books. It uses the control account and does not also post an account-level opening.',
          children: [
            DropdownButtonFormField<String>(
              initialValue: _openingKind,
              isExpanded: true,
              decoration: _field('Opening'),
              items: const [
                DropdownMenuItem(
                  value: 'payable',
                  child: Text('Supplier payable'),
                ),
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
            _dateRow([
              (_openingDate, 'Document date'),
              (_openingDue, 'Due date'),
            ]),
            TextField(controller: _openingAmount, decoration: _field('Amount')),
            FilledButton(
              onPressed: _busy || !_canWrite ? null : _opening,
              style: ledgerButtonStyle(),
              child: const Text('Post opening balance'),
            ),
          ],
        ),
      ],
    );
  }

  Widget _files(String sourceKind, String sourceId) {
    return AttachmentsPanel(
      sales: widget.sales,
      token: widget.token,
      companyId: widget.companyId,
      sourceKind: sourceKind,
      sourceId: sourceId,
      canWrite: _canWrite,
      canManage: _canManage,
    );
  }

  Widget _lineFields() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        LabeledField(
          fieldKey: _keyFor('description'),
          error: _fieldErrors['description'],
          child: TextField(
            controller: _description,
            focusNode: _descriptionFocus,
            decoration: labeledDecoration(
              'Description',
              error: _fieldErrors['description'],
            ),
            onChanged: (_) => _clearField('description'),
          ),
        ),
        const SizedBox(height: 14),
        LayoutBuilder(
          builder: (context, constraints) {
            final quantity = LabeledField(
              fieldKey: _keyFor('lines[0].quantity'),
              error: _fieldErrors['lines[0].quantity'],
              child: TextField(
                controller: _quantity,
                focusNode: _quantityFocus,
                decoration: labeledDecoration(
                  'Quantity',
                  error: _fieldErrors['lines[0].quantity'],
                ),
                onChanged: (_) => _clearField('lines[0].quantity'),
              ),
            );
            final price = LabeledField(
              fieldKey: _keyFor('lines[0].unit_price'),
              error: _fieldErrors['lines[0].unit_price'],
              child: TextField(
                controller: _price,
                focusNode: _priceFocus,
                decoration: labeledDecoration(
                  'Unit price',
                  error: _fieldErrors['lines[0].unit_price'],
                ),
                onChanged: (_) {
                  _clearField('lines[0].unit_price');
                  setState(() {});
                },
              ),
            );
            final discount = LabeledField(
              fieldKey: _keyFor('lines[0].discount_value'),
              error: _fieldErrors['lines[0].discount_value'],
              child: TextField(
                controller: _discount,
                focusNode: _discountFocus,
                decoration: labeledDecoration(
                  'Discount amount',
                  error: _fieldErrors['lines[0].discount_value'],
                ),
                onChanged: (_) => _clearField('lines[0].discount_value'),
              ),
            );
            if (constraints.maxWidth < 680) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  quantity,
                  const SizedBox(height: 14),
                  price,
                  const SizedBox(height: 14),
                  discount,
                ],
              );
            }
            return Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: quantity),
                const SizedBox(width: 12),
                Expanded(flex: 2, child: price),
                const SizedBox(width: 12),
                Expanded(flex: 2, child: discount),
              ],
            );
          },
        ),
        const SizedBox(height: 14),
        _classificationMenu(),
        const SizedBox(height: 14),
        _accountMenu(),
        const SizedBox(height: 14),
        _taxMenu(),
        if (_taxAllowsRecovery()) ...[
          const SizedBox(height: 4),
          Material(
            color: const Color(0xFFF7F9FA),
            child: SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Recover input VAT'),
              value: _recoverable,
              onChanged: (value) => setState(() {
                _recoverable = value;
                _fieldErrors.remove('lines[0].tax_code_id');
              }),
            ),
          ),
        ],
      ],
    );
  }

  List<LedgerAccount> _accountChoices() {
    return [
      for (final account in _accounts)
        if (_accountEligible(account)) account,
    ];
  }

  bool _accountEligible(LedgerAccount account) {
    if (!account.active ||
        account.cashEquivalent ||
        _blockedAccounts.contains(account.id)) {
      return false;
    }
    return switch (_classification) {
      'inventory' =>
        account.accountType == 'asset' &&
            account.reportingCategory == 'inventory',
      'asset' =>
        account.accountType == 'asset' && account.reportingCategory == 'asset',
      _ =>
        account.accountType == 'expense' &&
            const {
              'cost_of_sales',
              'operating_expense',
              'other_expense',
              'finance_cost',
              'income_tax',
            }.contains(account.reportingCategory),
    };
  }

  String _accountLabel() {
    return switch (_classification) {
      'inventory' => 'Inventory account',
      'asset' => 'Asset account',
      _ => 'Expense account',
    };
  }

  String _accountPrompt() {
    return switch (_classification) {
      'inventory' => 'Choose an inventory account.',
      'asset' => 'Choose an asset account.',
      _ => 'Choose an expense account.',
    };
  }

  String _emptyAccountMessage() {
    return switch (_classification) {
      'inventory' => 'No inventory accounts available.',
      'asset' => 'No asset accounts available.',
      _ => 'No expense accounts available.',
    };
  }

  (String, String) _accountPreset() {
    return switch (_classification) {
      'inventory' => ('asset', 'inventory'),
      'asset' => ('asset', 'asset'),
      _ => ('expense', 'operating_expense'),
    };
  }

  List<LedgerAccount> _liabilityAccounts() {
    return [
      for (final account in _accounts)
        if (account.accountType == 'liability') account,
    ];
  }

  Widget _classificationMenu() {
    return LabeledField(
      fieldKey: _keyFor('lines[0].classification'),
      error: _fieldErrors['lines[0].classification'],
      child: DropdownButtonFormField<String>(
        key: ValueKey('class-$_classification'),
        initialValue: _classification,
        focusNode: _classificationFocus,
        isExpanded: true,
        menuMaxHeight: 280,
        decoration: labeledDecoration(
          'Classification',
          error: _fieldErrors['lines[0].classification'],
        ),
        items: const [
          DropdownMenuItem(value: 'expense', child: Text('Expense')),
          DropdownMenuItem(value: 'inventory', child: Text('Inventory')),
          DropdownMenuItem(value: 'asset', child: Text('Fixed asset')),
        ],
        onChanged: (value) {
          if (value == null) {
            return;
          }
          setState(() {
            _classification = value;
            if (!_accountChoices().any((account) => account.id == _accountId)) {
              _accountId = null;
            }
            if (!_taxAllowsRecovery()) {
              _recoverable = false;
            }
            _fieldErrors.remove('lines[0].classification');
            if (_submitted) {
              _fieldErrors['lines[0].account_id'] = _accountId == null
                  ? (_accountChoices().isEmpty
                        ? _emptyAccountMessage()
                        : _accountPrompt())
                  : _fieldErrors['lines[0].account_id'] ?? '';
              _fieldErrors.removeWhere((_, message) => message.isEmpty);
              if (_accountId != null) {
                _fieldErrors.remove('lines[0].account_id');
              }
            } else {
              _fieldErrors.remove('lines[0].account_id');
            }
          });
        },
      ),
    );
  }

  Widget _accountMenu() {
    final label = _accountLabel();
    final error = _fieldErrors['lines[0].account_id'];
    if (_catalogFailed) {
      return LabeledField(
        fieldKey: _keyFor('lines[0].account_id'),
        error: 'Accounts could not be loaded.',
        child: OutlinedButton(onPressed: _load, child: const Text('Retry')),
      );
    }
    final accounts = _accountChoices();
    if (accounts.isEmpty) {
      return LabeledField(
        fieldKey: _keyFor('lines[0].account_id'),
        error: error ?? _emptyAccountMessage(),
        child: Align(
          alignment: Alignment.centerLeft,
          child: _canManage
              ? TextButton(
                  onPressed: _busy ? null : _addAccount,
                  child: const Text('Add account'),
                )
              : const Text('An administrator can add an account in Setup.'),
        ),
      );
    }
    final selected = accounts.any((account) => account.id == _accountId)
        ? _accountId
        : null;
    return LabeledField(
      fieldKey: _keyFor('lines[0].account_id'),
      error: error,
      child: DropdownButtonFormField<String>(
        key: ValueKey('$label-$selected-$_classification'),
        initialValue: selected,
        focusNode: _accountFocus,
        isExpanded: true,
        menuMaxHeight: 280,
        decoration: labeledDecoration(label, error: error),
        hint: Text(_accountPrompt()),
        items: [
          for (final account in accounts)
            DropdownMenuItem(
              value: account.id,
              child: Text('${account.code} ${account.name}'),
            ),
        ],
        onChanged: (value) => setState(() {
          _accountId = value;
          _fieldErrors.remove('lines[0].account_id');
        }),
      ),
    );
  }

  Widget _taxMenu() {
    final error = _fieldErrors['lines[0].tax_code_id'];
    if (_catalogFailed) {
      return LabeledField(
        fieldKey: _keyFor('lines[0].tax_code_id'),
        error: 'Tax codes could not be loaded.',
        child: OutlinedButton(onPressed: _load, child: const Text('Retry')),
      );
    }
    if (_taxes.isEmpty) {
      return LabeledField(
        fieldKey: _keyFor('lines[0].tax_code_id'),
        error: error ?? 'No tax codes available.',
        child: const SizedBox.shrink(),
      );
    }
    final selected = _taxes.any((tax) => tax['id'] == _taxCodeId)
        ? _taxCodeId
        : null;
    return LabeledField(
      fieldKey: _keyFor('lines[0].tax_code_id'),
      error: error,
      child: DropdownButtonFormField<String>(
        key: ValueKey('tax-$selected'),
        initialValue: selected,
        focusNode: _taxFocus,
        isExpanded: true,
        menuMaxHeight: 280,
        decoration: labeledDecoration('Tax', error: error),
        items: [
          for (final tax in _taxes)
            DropdownMenuItem(
              value: tax['id'] as String,
              child: Text('${tax['code']} — ${tax['name']}'),
            ),
        ],
        onChanged: (value) => setState(() {
          _taxCodeId = value;
          if (!_taxAllowsRecovery()) {
            _recoverable = false;
          }
          _fieldErrors.remove('lines[0].tax_code_id');
        }),
      ),
    );
  }

  Widget _payablePrompt() {
    if (!_canManage) {
      return const Text(
        'An administrator needs to map Accounts payable before a bill can be posted. In Setup, open Business details, set Control account role to Accounts payable, and save.',
      );
    }
    final accounts = _liabilityAccounts();
    if (accounts.isEmpty) {
      return const Text(
        'Add a liability account such as Accounts Payable in Setup, then Accounts.',
      );
    }
    final selected = accounts.any((account) => account.id == _payableAccountId)
        ? _payableAccountId
        : null;
    return LabeledField(
      fieldKey: _keyFor('payable'),
      error: _fieldErrors['payable'],
      child: DropdownButtonFormField<String>(
      key: ValueKey('payable-$selected'),
      initialValue: selected,
      focusNode: null,
      isExpanded: true,
      menuMaxHeight: 280,
      decoration: labeledDecoration(
        'Accounts payable',
        error: _fieldErrors['payable'],
        helper: 'The liability the supplier is owed. Choose it once.',
      ),
      items: [
        for (final account in accounts)
          DropdownMenuItem(
            value: account.id,
            child: Text('${account.code} ${account.name}'),
          ),
      ],
      onChanged: (value) => setState(() {
        _payableAccountId = value;
        _fieldErrors.remove('payable');
      }),
    ),
    );
  }

  Widget _companyMenu() {
    final error = _fieldErrors['vertical_id'];
    return LabeledField(
      fieldKey: _keyFor('vertical_id'),
      error: error,
      child: DropdownButtonFormField<String>(
        key: ValueKey('bill-company-$_companyCode'),
        initialValue: tradingVerticals.any((company) => company.code == _companyCode)
            ? _companyCode
            : null,
        focusNode: _companyFocus,
        isExpanded: true,
        menuMaxHeight: 280,
        decoration: labeledDecoration('Company', error: error),
        items: [
          for (final company in tradingVerticals)
            DropdownMenuItem(value: company.code, child: Text(company.name)),
        ],
        onChanged: _busy
            ? null
            : (value) {
                if (value == null) {
                  return;
                }
                setState(() {
                  _companyCode = value;
                  _fieldErrors.remove('vertical_id');
                });
              },
      ),
    );
  }

  Widget _supplierMenu({String? error}) {
    return _partyMenu('Supplier', false, error: error);
  }

  Future<void> _createParty(bool customer) async {
    final created = await showNewPartyDialog(
      context,
      title: customer ? 'New customer' : 'New supplier',
      customer: customer,
      supplier: !customer,
      companyCode: _companyCode,
      create: (party) => widget.ledger.createOrganization(
        widget.token,
        widget.companyId,
        party,
      ),
    );
    if (created == null || !mounted) {
      return;
    }
    setState(() {
      _parties = [..._parties, created];
      _supplierId = created['id'] as String;
      _partyMenuEpoch++;
      _error = null;
      _fieldErrors.remove('organization_id');
    });
  }

  Widget _partyMenu(
    String label,
    bool customers, {
    String keyName = 'party',
    bool canAdd = true,
    String? error,
  }) {
    if (_catalogFailed && keyName == 'party') {
      return LabeledField(
        fieldKey: _keyFor('organization_id'),
        error: 'Suppliers could not be loaded.',
        child: OutlinedButton(onPressed: _load, child: const Text('Retry')),
      );
    }
    final query = _supplierQuery.trim().toLowerCase();
    final parties = _parties.where((party) {
      final enabled = customers
          ? party['is_customer'] == true
          : party['is_supplier'] == true;
      if (!enabled) {
        return false;
      }
      if (query.isEmpty || keyName != 'party') {
        return true;
      }
      return ('${party['name'] ?? ''}').toLowerCase().contains(query);
    }).toList();
    final selected = parties.any((party) => party['id'] == _supplierId)
        ? _supplierId
        : null;
    final menu = DropdownButtonFormField<String>(
      key: ValueKey('$keyName-$selected-$_partyMenuEpoch'),
      initialValue: selected,
      focusNode: keyName == 'party' ? _supplierFocus : null,
      isExpanded: true,
      menuMaxHeight: 280,
      decoration: labeledDecoration(label, error: error),
      items: [
        if (canAdd && _canWrite) newPartyMenuItem(label),
        for (final party in parties)
          DropdownMenuItem(
            value: party['id'] as String,
            child: Text(party['name'] as String? ?? ''),
          ),
      ],
      onChanged: (value) {
        if (value == newPartyValue) {
          setState(() => _partyMenuEpoch++);
          _createParty(customers);
          return;
        }
        setState(() {
          _supplierId = value;
          _fieldErrors.remove('organization_id');
        });
      },
    );
    return LabeledField(
      fieldKey: _keyFor(
        keyName == 'party' ? 'organization_id' : 'party-$keyName',
      ),
      error: error,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (keyName == 'party' &&
              _parties.where((party) => party['is_supplier'] == true).length >
                  7)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: TextField(
                decoration: labeledDecoration('Find supplier'),
                onChanged: (value) => setState(() => _supplierQuery = value),
              ),
            ),
          if (parties.isEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                query.isEmpty ? 'No suppliers yet.' : 'No matching supplier.',
              ),
            ),
          partyField(
            field: menu,
            canAdd: canAdd && _canWrite,
            label: label,
            onAdd: _busy ? null : () => _createParty(customers),
          ),
        ],
      ),
    );
  }

  Future<void> _loadBankLabels() async {
    try {
      final labels = await BankingApi(
        client: widget.ledger.client,
        baseUri: widget.ledger.baseUri,
        scope: widget.ledger.scope,
      ).ledgerLabels(widget.token, widget.companyId);
      if (mounted) {
        setState(() {
          _bankLabels = labels;
          _selectMoneyAccount();
        });
      }
    } on LedgerException {
      // The payment still posts to the selected ledger account.
    }
  }

  String _cashLabel(LedgerAccount account) {
    final bank = _bankLabels[account.id];
    if (bank == null) {
      return '${account.code} ${account.name}';
    }
    return '$bank — ${account.code} ${account.name}';
  }

  List<LedgerAccount> get _moneyAccounts {
    return [
      for (final account in _accounts)
        if (account.active &&
            account.accountType == 'asset' &&
            account.reportingCategory == 'asset' &&
            !_notMoneyIds.contains(account.id) &&
            (account.cashEquivalent ||
                _bankLabels.containsKey(account.id) ||
                _preferredMoneyIds.contains(account.id)))
          account,
    ];
  }

  void _selectMoneyAccount() {
    final choices = _moneyAccounts;
    if (_cashAccountId != null &&
        choices.any((account) => account.id == _cashAccountId)) {
      return;
    }
    _cashAccountId = choices.length == 1 ? choices.first.id : null;
  }

  Widget _cashMenu() {
    final accounts = _moneyAccounts;
    if (accounts.isEmpty) {
      return LabeledField(
        fieldKey: _keyFor('cash_account_id'),
        error: _fieldErrors['cash_account_id'],
        child: const Text(
          'Add a bank under Banking. A payment uses that bank, not accounts receivable.',
        ),
      );
    }
    return LabeledField(
      fieldKey: _keyFor('cash_account_id'),
      error: _fieldErrors['cash_account_id'],
      child: DropdownButtonFormField<String>(
        initialValue: accounts.any((account) => account.id == _cashAccountId)
            ? _cashAccountId
            : null,
        isExpanded: true,
        decoration: _field('Bank or cash account').copyWith(
          helperText: 'The money leaves this account. Accounts receivable is not listed.',
          helperMaxLines: 2,
        ),
        items: [
          for (final account in accounts)
            DropdownMenuItem(
              value: account.id,
              child: Text(_cashLabel(account)),
            ),
        ],
        onChanged: (value) => setState(() {
          _cashAccountId = value;
          _clearField('cash_account_id');
        }),
      ),
    );
  }

  InputDecoration _field(String label) {
    return InputDecoration(
      labelText: label,
      isDense: true,
      filled: true,
      fillColor: Colors.white,
      contentPadding: const EdgeInsets.fromLTRB(12, 16, 12, 12),
      border: const OutlineInputBorder(),
      enabledBorder: const OutlineInputBorder(
        borderSide: BorderSide(color: Color(0xFFD0D7DC)),
      ),
      focusedBorder: const OutlineInputBorder(
        borderSide: BorderSide(color: zoomLightBlue, width: 1.5),
      ),
    );
  }

  Set<String> _roleIds(Object? rows, Set<String> roles) {
    if (rows is! List) {
      return {};
    }
    return {
      for (final row in rows)
        if (row is Map &&
            roles.contains(row['role']) &&
            row['account_id'] is String)
          row['account_id'] as String,
    };
  }

  Set<String> _controlIds(Object? rows) {
    const blocked = {
      'accounts_receivable',
      'accounts_payable',
      'opening_balance_equity',
      'sales_revenue',
      'vat_output',
      'vat_input',
      'default_cash',
      'default_bank',
      'employee_reimbursements',
    };
    if (rows is! List) {
      return {};
    }
    return {
      for (final row in rows)
        if (row is Map &&
            blocked.contains(row['role']) &&
            row['account_id'] is String)
          row['account_id'] as String,
    };
  }

  Widget _billDates() {
    Widget date(TextEditingController controller, String label, String field) {
      return KeyedSubtree(
        key: _keyFor(field),
        child: AccountingDateField(
          controller: controller,
          label: label,
          error: _fieldErrors[field],
          onEdited: () => _clearField(field),
        ),
      );
    }

    final fields = [
      date(_billDate, 'Bill date', 'bill_date'),
      date(_supplyDate, 'Supply date', 'supply_date'),
      date(_dueDate, 'Due date', 'due_date'),
    ];
    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxWidth < 680) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var index = 0; index < fields.length; index++) ...[
                if (index > 0) const SizedBox(height: 14),
                fields[index],
              ],
            ],
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (var index = 0; index < fields.length; index++) ...[
              if (index > 0) const SizedBox(width: 12),
              Expanded(child: fields[index]),
            ],
          ],
        );
      },
    );
  }

  Widget _referenceNote(String label, String value, {bool pending = true}) {
    final trimmed = value.trim();
    final shown = trimmed.isNotEmpty
        ? trimmed
        : pending
        ? 'Assigned automatically when posted.'
        : 'Not assigned.';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: const TextStyle(color: Color(0xFF5C6B73))),
        const SizedBox(height: 2),
        Text(shown),
      ],
    );
  }

  Widget _totals() {
    String money;
    try {
      final tax = _selectedTax();
      final priced = priceSalesLine(
        quantity: parseQuantity(
          _quantity.text.trim().isEmpty ? '0' : _quantity.text,
        ),
        unitPrice: parseBhd(_price.text.trim().isEmpty ? '0.000' : _price.text),
        discountKind: 'amount',
        discountValue: parseBhd(
          _discount.text.trim().isEmpty ? '0.000' : _discount.text,
        ),
        taxRate: parseTaxRate('${tax?['rate'] ?? '0'}'),
      );
      money =
          'Subtotal ${formatBhd(priced.extended)}    VAT ${formatBhd(priced.tax)}    Total ${formatBhd(priced.total)} BHD';
    } on MoneyException {
      money = 'Total —';
    }
    return Text(money);
  }

  Future<void> _addAccount() async {
    final preset = _accountPreset();
    final created = await showDialog<LedgerAccount>(
      context: context,
      builder: (context) => _AddPurchaseAccountDialog(
        type: preset.$1,
        category: preset.$2,
        create: (code, name, type, category) => widget.ledger.createAccount(
          widget.token,
          widget.companyId,
          code: code,
          name: name,
          accountType: type,
          reportingCategory: category,
        ),
      ),
    );
    if (created == null || !mounted) {
      return;
    }
    setState(() {
      _accounts = [..._accounts, created];
      _accountId = created.id;
      _fieldErrors.remove('lines[0].account_id');
    });
  }

  Widget _dateRow(List<(TextEditingController, String)> fields) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final dates = [
          for (final field in fields)
            AccountingDateField(controller: field.$1, label: field.$2),
        ];
        if (constraints.maxWidth < 680) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var index = 0; index < dates.length; index++) ...[
                if (index > 0) const SizedBox(height: 14),
                dates[index],
              ],
            ],
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (var index = 0; index < dates.length; index++) ...[
              if (index > 0) const SizedBox(width: 12),
              Expanded(child: dates[index]),
            ],
          ],
        );
      },
    );
  }

  Widget _formCard({
    required String title,
    required List<Widget> children,
    String? note,
  }) {
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
      decoration: BoxDecoration(
        color: const Color(0xFFF7F9FA),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: const Color(0xFFD0D7DC)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            title,
            style: const TextStyle(
              color: zoomDarkBlue,
              fontSize: 16,
              fontWeight: FontWeight.w700,
            ),
          ),
          if (note != null) ...[
            const SizedBox(height: 4),
            Text(
              note,
              style: const TextStyle(color: Color(0xFF5C6B73), fontSize: 13),
            ),
          ],
          const SizedBox(height: 16),
          for (var index = 0; index < children.length; index++) ...[
            if (index > 0) const SizedBox(height: 16),
            children[index],
          ],
        ],
      ),
    );
  }

  Widget _recordCard({
    required String title,
    required String detail,
    required List<Widget> children,
  }) {
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: const Color(0xFFD0D7DC)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            title,
            style: const TextStyle(
              color: zoomDarkBlue,
              fontSize: 16,
              fontWeight: FontWeight.w700,
            ),
          ),
          if (detail.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(detail, style: const TextStyle(color: Color(0xFF5C6B73))),
          ],
          if (children.isNotEmpty) const SizedBox(height: 12),
          ...children,
        ],
      ),
    );
  }

  Widget _amountTile(String label, String amount) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: const Color(0xFFF7F9FA),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: const TextStyle(color: Color(0xFF5C6B73), fontSize: 12),
          ),
          const SizedBox(height: 2),
          Text(
            amount,
            style: const TextStyle(
              color: zoomDarkBlue,
              fontSize: 16,
              fontWeight: FontWeight.w700,
            ),
          ),
        ],
      ),
    );
  }

  Widget _linesTable(List<dynamic> lines) {
    final rows = [
      for (final line in lines)
        if (line is Map)
          [
            '${line['line_date'] ?? ''}',
            '${line['kind'] ?? ''}',
            '${line['document_number'] ?? ''}',
            '${line['description'] ?? ''}',
            '${line['debit'] ?? ''}',
            '${line['credit'] ?? ''}',
            '${line['balance'] ?? line['running_balance'] ?? ''}',
          ],
    ];
    if (rows.isEmpty) {
      return const Text('No lines in this period.');
    }
    return _gridTable(const [
      'Date',
      'Kind',
      'Number',
      'Description',
      'Debit',
      'Credit',
      'Balance',
    ], rows);
  }

  Widget _gridTable(List<String> headers, List<List<String>> rows) {
    return ZoomTable(headers: headers, rows: rows);
  }

  Widget _billTile(Map<String, dynamic> row) {
    final number = '${row['document_number'] ?? 'Draft'}';
    final supplier = '${row['supplier_name'] ?? ''}'.trim();
    final reference = '${row['supplier_document_number'] ?? ''}'.trim();
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: Colors.white,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
          side: const BorderSide(color: Color(0xFFD0D7DC)),
        ),
        child: ListTile(
          title: Text(supplier.isEmpty ? number : '$number  $supplier'),
          subtitle: Text(
            [
              if (reference.isNotEmpty) reference,
              '${row['total']}',
              'open ${row['outstanding']}',
            ].join('   '),
          ),
          trailing: Text('${row['state']}'),
          onTap: () => _open(row['id'] as String),
        ),
      ),
    );
  }
}

class _AddPurchaseAccountDialog extends StatefulWidget {
  const _AddPurchaseAccountDialog({
    required this.type,
    required this.category,
    required this.create,
  });

  final String type;
  final String category;
  final Future<LedgerAccount> Function(
    String code,
    String name,
    String type,
    String category,
  )
  create;

  @override
  State<_AddPurchaseAccountDialog> createState() =>
      _AddPurchaseAccountDialogState();
}

class _AddPurchaseAccountDialogState extends State<_AddPurchaseAccountDialog> {
  final _code = TextEditingController();
  final _name = TextEditingController();
  var _busy = false;
  String? _error;
  late String _category = widget.category;

  @override
  void dispose() {
    _code.dispose();
    _name.dispose();
    super.dispose();
  }

  List<String> get _categories {
    if (widget.type == 'expense') {
      return const [
        'cost_of_sales',
        'operating_expense',
        'other_expense',
        'finance_cost',
        'income_tax',
      ];
    }
    return [widget.category];
  }

  Future<void> _save() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final created = await widget.create(
        _code.text.trim(),
        _name.text.trim(),
        widget.type,
        _category,
      );
      if (mounted) {
        Navigator.pop(context, created);
      }
    } on LedgerException catch (error) {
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
    final label = switch (widget.category) {
      'inventory' => 'Inventory account',
      'asset' => 'Asset account',
      _ => 'Expense account',
    };
    return AlertDialog(
      title: Text('Add $label'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_error != null) FieldErrorText(_error),
          TextField(
            controller: _code,
            decoration: const InputDecoration(labelText: 'Account code'),
          ),
          TextField(
            controller: _name,
            decoration: const InputDecoration(labelText: 'Account name'),
          ),
          if (_categories.length > 1)
            DropdownButtonFormField<String>(
              initialValue: _category,
              decoration: const InputDecoration(labelText: 'Reporting category'),
              items: [
                for (final category in _categories)
                  DropdownMenuItem(value: category, child: Text(category)),
              ],
              onChanged: _busy
                  ? null
                  : (value) => setState(() => _category = value ?? _category),
            ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _busy ? null : _save,
          child: const Text('Add account'),
        ),
      ],
    );
  }
}
