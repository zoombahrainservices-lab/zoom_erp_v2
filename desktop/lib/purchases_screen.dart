import 'dart:async';

import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'job_link_section.dart';
import 'jobs_api.dart';
import 'jobs_screen.dart';
import 'journal_items_view.dart';
import 'record_api.dart';
import 'record_removal.dart';
import 'shell/zoom_nav.dart';
import 'ui/list_memory.dart';
import 'ui/record_panel.dart';
import 'ui/zoom_control_panel.dart';
import 'ui/zoom_list_view.dart';
import 'ui/zoom_record_form.dart';

import 'amount_input.dart';
import 'attachments_panel.dart';
import 'rental_share_panel.dart';
import 'banking_api.dart';
import 'bill_pdf.dart';
import 'connection_screen.dart';
import 'currency_field.dart';
import 'corrections_screen.dart';
import 'date_fields.dart';
import 'document_images.dart';
import 'zoom_layout.dart';
import 'document_marks_panel.dart';
import 'field_error.dart';
import 'file_drop.dart';
import 'ledger_api.dart';
import 'local_files.dart';
import 'operation_recovery.dart';
import 'ledger_page.dart';
import 'money.dart';
import 'money_accounts.dart';
import 'party_form.dart';
import 'party_prompt.dart';
import 'party_search_field.dart';
import 'list_report_pdf.dart';
import 'report_excel.dart';
import 'sales_api.dart';
import 'zoom_design.dart';
import 'sales_math.dart';
import 'verticals.dart';

/// A value chosen on the form stays when the project changes. A value copied
/// from the previous project takes the new project's default, which may be blank.
String? projectSuppliedValue({
  required bool explicit,
  required String? current,
  required String? projectDefault,
}) {
  if (explicit) {
    return current;
  }
  return projectDefault;
}

/// The saved value was chosen when it differs from the project's own default.
bool projectValueWasChosen(String? saved, String? projectDefault) =>
    saved != projectDefault;

String? blankId(Object? value) {
  if (value is! String) {
    return null;
  }
  final text = value.trim();
  return text.isEmpty ? null : text;
}

class PurchasesScreen extends StatefulWidget {
  const PurchasesScreen({
    required this.ledger,
    required this.sales,
    required this.token,
    required this.companyId,
    required this.role,
    this.companyName = '',
    this.username = '',
    this.serverIdentity = '',
    this.initialArea = 'bills',
    this.initialOrganizationId,
    this.initialDocumentId,
    this.openEditor = false,
    this.initialJobId,
    this.initialCustomerId,
    super.key,
  });

  final LedgerApi ledger;
  final SalesApi sales;
  final String token;
  final String companyId;
  final String role;
  final String companyName;
  final String initialArea;
  final String? initialOrganizationId;

  /// A supplier bill to open once the lists have loaded.
  final String? initialDocumentId;

  /// Opens a new bill or expense once the lists have loaded, attributed to
  /// [initialJobId] and [initialCustomerId]. The supplier or payee is left for
  /// staff to choose.
  final bool openEditor;
  final String? initialJobId;
  final String? initialCustomerId;
  final String username;
  final String serverIdentity;

  @override
  State<PurchasesScreen> createState() => _PurchasesScreenState();
}

class _PurchasesScreenState extends State<PurchasesScreen>
    with RefreshOnChange {
  late final _records = RecordApi(widget.sales);
  late final _jobs = JobsApi(widget.sales);
  List<Map<String, dynamic>> _activities = const [];
  final _billRental = RentalCostState();
  final _expenseRental = RentalCostState();
  String? _expenseJobId;
  Map<String, dynamic>? _expenseProject;
  String? _expenseProjectHint;
  var _offerExpenseProjects = false;
  var _expenseProjectLookup = 0;
  String? _expenseActivityId;
  String? _expenseVerticalCode;
  String? _billActivityId;
  String? _billCategoryId;
  var _expenseActivityExplicit = false;
  var _expenseCategoryExplicit = false;
  var _expenseActivityTouched = false;
  var _expenseCategoryTouched = false;
  var _expenseAccountExplicit = false;
  var _expenseActivityOpen = false;
  var _billActivityExplicit = false;
  var _billCategoryExplicit = false;
  var _billActivityTouched = false;
  var _billCategoryTouched = false;
  var _billAccountExplicit = false;
  var _billActivityOpen = false;

  /// Project and customer for a bill. The supplier stays a separate choice.
  Map<String, dynamic>? _billProject;
  String? _expenseCategoryId;
  var _expenseEditing = true;
  var _expensePayMethod = 'cash';
  String? _expenseCustomerId;
  Map<String, dynamic>? _expenseCustomer;
  String? _expensePayeeId;
  Map<String, dynamic>? _expensePayee;
  var _expensePartyEpoch = 0;
  var _expenseTotalsFromServer = false;
  final List<_ExpenseLine> _expenseLines = [_ExpenseLine()];
  final List<PickedLocalFile> _expensePendingFiles = [];
  var _expenseAttachmentEpoch = 0;
  List<Map<String, dynamic>> _expenseCategories = const [];
  final _loadGeneration = LoadGeneration();
  final _billDate = TextEditingController();
  final _billCurrency = CurrencyDraft();
  final _expenseCurrency = CurrencyDraft();
  final _foreignSettled = TextEditingController();
  final _settlementRate = TextEditingController();
  final _settlementDate = TextEditingController();
  final _settlementSource = TextEditingController();
  final _settlementNote = TextEditingController();
  var _dueFollowsBill = true;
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
  final _expenseSupplierNumber = TextEditingController();
  final _expenseReference = TextEditingController();
  final _expenseNotes = TextEditingController();
  final _from = TextEditingController();
  final _to = TextEditingController();
  final _expenseFrom = TextEditingController();
  final _expenseTo = TextEditingController();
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
  var _remindAccount = false;
  var _remindKind = 'ewa';
  var _remindMonthEnd = false;
  final _remindPayment = 'from_bill';
  final _remindTitle = TextEditingController();
  final _remindReference = TextEditingController();
  final _remindCheckDay = TextEditingController(text: '1');
  final String _liabilityRole = 'accounts_payable';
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
  DocumentMarkSelection _marks = const DocumentMarkSelection(
    recorded: false,
    usingLegacy: true,
  );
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
  static const _expensePageSize = 50;
  final _expenseListGeneration = LoadGeneration();
  List<Map<String, dynamic>> _expenses = const [];
  Map<String, dynamic> _expensePageData = const {};
  final _expenseCursors = <String?>[null];
  var _expenseListLoading = false;
  String? _expenseListError;
  String? _expenseGroupId;
  var _expenseUncategorised = false;
  var _expenseGroupLabel = '';
  var _uncategorisedExpenseCount = 0;
  var _uncategorisedExpenseTotal = '0.000';
  var _composingExpense = false;
  final _selectedBills = <String>{};
  final _selectedBillRows = <String, Map<String, dynamic>>{};
  var _billPage = 0;
  int? _billTotal;
  String? _selectionNote;
  var _matchingBillsSelected = false;
  var _initialOpened = false;
  Map<String, dynamic>? _statement;
  Map<String, dynamic>? _aging;
  Map<String, dynamic>? _openBill;
  var _composingBill = false;
  var _billFormEpoch = 0;
  Map<String, dynamic>? _openExpense;
  Map<String, dynamic>? _openPayment;
  String? _correctionSourceId;
  OperationAttempt? _paymentReverse;

  bool get _canWrite =>
      widget.role == 'company_administrator' || widget.role == 'accountant';

  final _selectedExpenses = <String>{};

  Future<void> _askRemoval(String kind, List<String> ids) {
    return confirmRecordRemoval(
      context: context,
      post: (path, body) =>
          widget.sales.command(widget.token, widget.companyId, path, body),
      kind: kind,
      ids: ids,
      onFinished: _load,
    );
  }

  bool get _canManage => widget.role == 'company_administrator';

  @override
  void initState() {
    super.initState();
    _companyCode = verticalForCompany(widget.companyName).code;
    _area = widget.initialArea;
    _supplierId = widget.initialOrganizationId;
    final today = dateToApi(DateTime.now());
    _billDate.text = today;
    _supplyDate.text = today;
    _dueDate.text = dateAfterDays(today, 30);
    _dueFollowsBill = true;
    _paymentDate.text = today;
    _expenseDate.text = today;
    _openingDate.text = today;
    _openingDue.text = today;
    _asOf.text = today;
    _from.text = '${DateTime.now().year}-01-01';
    _to.text = today;
    _load();
    _loadCategories();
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
      _expenseCustomerId = null;
      _expenseCustomer = null;
      _expensePayeeId = null;
      _expensePayee = null;
      _expenseCategoryId = null;
      _expenseJobId = null;
      _expenseActivityId = null;
      _expenseVerticalCode = null;
      _billActivityId = null;
      _billCategoryId = null;
      _billRental.attach(null);
      _expenseRental.attach(null);
      _expenseActivityExplicit = false;
      _expenseCategoryExplicit = false;
      _expenseActivityTouched = false;
      _expenseCategoryTouched = false;
      _expenseAccountExplicit = false;
      _expenseActivityOpen = false;
      _billActivityExplicit = false;
      _billCategoryExplicit = false;
      _billActivityTouched = false;
      _billCategoryTouched = false;
      _billAccountExplicit = false;
      _billActivityOpen = false;
      _billProject = null;
      _expensePartyEpoch++;
      _expenseTotalsFromServer = false;
      _expensePendingFiles.clear();
      _replaceExpenseLines([_ExpenseLine()]);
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
      _expenseSupplierNumber,
      _expenseReference,
      _expenseNotes,
      _from,
      _to,
      _expenseFrom,
      _expenseTo,
      _asOf,
      _openingDate,
      _openingDue,
      _openingAmount,
      _foreignSettled,
      _settlementRate,
      _settlementDate,
      _settlementSource,
      _settlementNote,
      _remindTitle,
      _remindReference,
      _remindCheckDay,
    ]) {
      controller.dispose();
    }
    _billCurrency.dispose();
    _expenseCurrency.dispose();
    _billRental.dispose();
    _expenseRental.dispose();
    for (final line in _expenseLines) {
      line.dispose();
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

  @override
  void refreshData() {
    if (_busy || _composingBill) {
      return;
    }
    _load();
    _loadCategories();
  }

  Future<void> _loadCategories() async {
    try {
      final page = await widget.sales.get(
        widget.token,
        'companies/${widget.companyId}/expense-categories',
      );
      final rows = page['categories'] ?? page;
      if (!mounted) {
        return;
      }
      setState(() {
        _expenseCategories = [
          for (final row in rows is List ? rows : const [])
            if (row is Map) Map<String, dynamic>.from(row),
        ];
        _uncategorisedExpenseCount =
            int.tryParse('${page['uncategorised_count'] ?? 0}') ?? 0;
        _uncategorisedExpenseTotal =
            '${page['uncategorised_total'] ?? '0.000'}';
        final savedCategory = _openExpense?['category_id'];
        if (_expenseCategoryId != savedCategory &&
            !_expenseCategories.any(
              (row) =>
                  row['id'] == _expenseCategoryId && row['active'] != false,
            )) {
          _expenseCategoryId = null;
        }
      });
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() => _error = error.message);
    }
  }

  Future<void> _loadActivities() async {
    try {
      final json = await widget.sales.get(
        widget.token,
        'companies/${widget.companyId}/business-results/activities',
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _activities = [
          for (final row in JobsApi.rows(json['activities']))
            if (row['archived'] != true) row,
        ];
      });
    } on LedgerException {
      if (mounted) {
        setState(() => _activities = const []);
      }
    }
  }

  Future<void> _load() async {
    final generation = _loadGeneration.begin();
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
      if (!mounted || !_loadGeneration.current(generation)) {
        return;
      }
      final payableId = _payableId(controls['control_accounts']);
      setState(() {
        _accounts = accounts.where((account) => account.active).toList();
        _parties = parties;
        _taxes = taxes;
        for (final line in _expenseLines) {
          line.taxCodeId ??= _zeroTaxId();
          line.recoverable = _expenseRecovers(_taxById(line.taxCodeId));
        }
        _catalogFailed = false;
        _blockedAccounts
          ..clear()
          ..addAll(_controlIds(controls['control_accounts']));
        _notMoneyIds
          ..clear()
          ..addAll(controlRoleIds(controls['control_accounts'], notMoneyRoles));
        _preferredMoneyIds
          ..clear()
          ..addAll(controlRoleIds(controls['control_accounts'], moneyRoles));
        _selectMoneyAccount();
        if (_accountId != null &&
            !_accountChoices().any((account) => account.id == _accountId)) {
          _accountId = null;
        }
        _payableMapped = payableId != null;
        _payableAccountId = payableId ?? _guessPayable();
        _bills = [
          for (final row in bills['bills'] as List<dynamic>? ?? const [])
            if (row is Map<String, dynamic>) row,
        ];
        _billTotal = bills['total_count'] is int
            ? bills['total_count'] as int
            : int.tryParse('${bills['total_count']}');
        _loaded = true;
        _busy = false;
      });
      _loadBankLabels();
      _loadActivities();
      await _loadCategories();
      if (_area == 'activity' ||
          (_area == 'expenses' &&
              (_expenseGroupId != null || _expenseUncategorised))) {
        _loadExpenseList();
      }
      final initial = widget.initialDocumentId;
      if (initial != null && !_initialOpened) {
        _initialOpened = true;
        if (_area == 'expenses') {
          await _openExpenseDocument(initial);
        } else if (_area == 'payments') {
          await _openPaymentDocument(initial);
        } else {
          await _open(initial);
        }
      } else if (widget.openEditor && !_initialOpened && _canWrite) {
        _initialOpened = true;
        await _openProjectCost();
      }
    } on LedgerException {
      if (!mounted || !_loadGeneration.current(generation)) {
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
      'unit_price': plainAmount(_price.text),
      'discount_kind': 'amount',
      'discount_value': _discount.text.trim().isEmpty
          ? '0.000'
          : plainAmount(_discount.text),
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
    final liabilities = _payableChoices();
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
    _applyProjectBillAccount();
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
        plainAmount(_price.text);
        if (_billCurrency.code == 'BHD') {
          parseBhd(_price.text);
        }
      } on MoneyException catch (error) {
        errors['lines[0].unit_price'] = error.message == amountGroupingMessage
            ? error.message
            : 'Enter the unit price.';
      }
    }
    if (_discount.text.trim().isNotEmpty) {
      try {
        plainAmount(_discount.text);
        parseBhd(_discount.text);
      } on MoneyException catch (error) {
        errors['lines[0].discount_value'] =
            error.message == amountGroupingMessage
            ? error.message
            : 'Enter the discount amount.';
      }
    }
    final serverDecides = _classification == 'expense' && _accountId == null;
    if (!serverDecides &&
        !_accountChoices().any((account) => account.id == _accountId)) {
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
          ..._billCurrency.fields(),
          'supply_date': _supplyDate.text.trim(),
          'due_date': _dueDate.text.trim(),
          'supplier_document_number': _supplierNumber.text.trim(),
          if (_remindAccount && _remindReference.text.trim().isNotEmpty)
            'reference': _remindReference.text.trim(),
          'description': _description.text.trim(),
          'category_id': _billCategoryId,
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
      if (saved['id'] is String) {
        final linked = await _saveBillProject('${saved['id']}');
        if (!linked) {
          if (mounted) {
            setState(() => _openBill = saved);
          }
          return false;
        }
        final rentalError = await saveRentalCost(
          sales: widget.sales,
          token: widget.token,
          companyId: widget.companyId,
          sourceKind: 'supplier_bill',
          sourceId: '${saved['id']}',
          activityId: _billActivityId,
          activities: _activities,
          documentDate: _billDate.text,
          state: _billRental,
        );
        if (rentalError != null) {
          if (mounted) {
            setState(() {
              _openBill = saved;
              _busy = false;
              _actionError = rentalError;
            });
          }
          return false;
        }
      }
      if (_remindAccount) {
        await _enableRecurring('supplier_bill', '${saved['id']}');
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
      if (saved['id'] is String) {
        await _saveMarks('${saved['id']}');
      }
      announceChange();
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
    return _taxRecovers(_selectedTax());
  }

  Map<String, dynamic>? _taxById(String? id) {
    for (final tax in _taxes) {
      if (tax['id'] == id) {
        return tax;
      }
    }
    return null;
  }

  bool _taxRecovers(Map<String, dynamic>? tax) {
    if (tax == null || tax['treatment'] != 'standard') {
      return false;
    }
    final rate = num.tryParse('${tax['rate'] ?? ''}') ?? 0;
    return rate > 0;
  }

  bool _expenseRecovers(Map<String, dynamic>? tax) {
    final input = tax?['input_account_id'];
    return _taxRecovers(tax) && input is String && input.isNotEmpty;
  }

  String _expenseDescriptionField() {
    for (var index = 0; index < _expenseLines.length; index++) {
      if (_expenseLines[index].description.text.trim().isEmpty) {
        return 'lines[$index].description';
      }
    }
    return 'lines[0].description';
  }

  Future<void> _postBill() async {
    if (_openBill?['state'] == 'posted') {
      final postedRef = '${_openBill?['supplier_document_number'] ?? ''}'
          .trim();
      if (postedRef.isNotEmpty && postedRef == _supplierNumber.text.trim()) {
        setState(() {
          _error = null;
          _actionError = 'This bill is already posted. Enter a new supplier invoice reference to add another.';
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
        _composingBill = false;
        _uncertain = false;
        _busy = false;
        _fieldErrors.clear();
        _notice = number is String && number.isNotEmpty
            ? 'Bill posted. Internal reference $number. It is on the supplier statement for this date.'
            : 'Bill posted. It is on the supplier statement for this date.';
      });
      announceChange();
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
      _composingBill = false;
      _notice = 'Deleted.';
    }, write: true);
  }

  Future<void> _deletePostedBill(Map<String, dynamic> bill) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete bill'),
        content: const Text(
          'This bill is already posted. Deleting it opens a supplier credit for the amount still owed. The original bill stays.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Back'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) {
      return;
    }
    setState(() {
      _correctionSourceId = bill['id'] as String?;
      _area = 'corrections';
      _openBill = null;
      _notice = 'The bill is selected for a supplier credit. Nothing is posted until you save the correction.';
    });
  }

  Future<void> _deleteExpense() async {
    final expense = _openExpense;
    if (expense == null || expense['id'] is! String) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Delete expense'),
          content: const Text('This discards the expense. Nothing was saved.'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Back'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Delete'),
            ),
          ],
        ),
      );
      if (confirmed == true && mounted) {
        _leaveExpense();
      }
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete expense'),
        content: const Text('This removes the draft expense.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Back'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) {
      return;
    }
    final id = expense['id'] as String;
    await _run(() async {
      await widget.sales.command(
        widget.token,
        widget.companyId,
        'expenses/$id/cancel',
        {'version': expense['version']},
      );
      _openExpense = null;
      _composingExpense = false;
      _notice = 'Deleted.';
    }, write: true);
  }

  Future<void> _deletePayment() async {
    final payment = _openPayment;
    final id = payment?['id'];
    if (payment == null || id is! String || payment['state'] != 'posted') {
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete payment'),
        content: const Text(
          'This reverses the payment. The money is put back and the bill can be paid again.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Back'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) {
      return;
    }
    final today = dateToApi(DateTime.now());
    _paymentReverse ??= OperationAttempt(
      companyId: widget.companyId,
      action: 'reverse_payment',
      verticalId: widget.sales.scope.verticalId,
    );
    if (!_paymentReverse!.prepare(operationFingerprint(id))) {
      setState(() {
        _uncertain = true;
        _actionError = 'Check the previous payment before deleting it.';
      });
      return;
    }
    await _finishWrite(_paymentReverse!, () async {
      final reversed = await widget.sales.command(
        widget.token,
        widget.companyId,
        'supplier-payments/$id/reverse',
        {
          'idempotency_key': _paymentReverse!.key,
          'reversal_date': today,
          'reason': 'Deleted from the payment',
        },
      );
      _openPayment = reversed;
      _notice = 'Deleted.';
    }, () => _paymentReverse = null);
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
    final String paid;
    final String settlementRate;
    final String foreignSettled;
    try {
      paid = plainAmount(_paymentAmount.text);
      settlementRate = _settlementRate.text.trim().isEmpty
          ? ''
          : plainAmount(_settlementRate.text);
      foreignSettled = _foreignSettled.text.trim().isEmpty
          ? ''
          : plainAmount(_foreignSettled.text);
    } on MoneyException catch (error) {
      setState(() => _actionError = error.message);
      return;
    }
    final allocation = _billId == null ? '' : paid;
    _paymentOp ??= OperationAttempt(
      companyId: widget.companyId,
      action: 'post_payment',
      verticalId: widget.sales.scope.verticalId,
    );
    final fingerprint = operationFingerprint(
      [
        _supplierId,
        _paymentDate.text.trim(),
        _cashAccountId,
        paid,
        _liabilityRole,
        _billId,
        allocation,
      ].join('\u0001'),
    );
    if (!_paymentOp!.prepare(fingerprint)) {
      setState(() {
        _uncertain = true;
        _actionError =
            'Check the previous payment before changing these values.';
      });
      return;
    }
    await _finishWrite(_paymentOp!, () async {
      final payment = await widget.sales.command(
        widget.token,
        widget.companyId,
        'supplier-payments',
        {
          'organization_id': _supplierId,
          'payment_date': _paymentDate.text.trim(),
          'cash_account_id': _cashAccountId,
          'amount': paid,
          'reference': '',
          'description': 'Supplier payment',
          'liability_role': _liabilityRole,
          'vertical_id': widget.sales.scope.verticalId,
          'idempotency_key': _paymentOp!.key,
          if (settlementRate.isNotEmpty) 'settlement_rate': settlementRate,
          if (_settlementDate.text.trim().isNotEmpty)
            'settlement_rate_date': _settlementDate.text.trim(),
          if (_settlementSource.text.trim().isNotEmpty)
            'settlement_rate_source': _settlementSource.text.trim(),
          if (_settlementNote.text.trim().isNotEmpty)
            'settlement_rate_note': _settlementNote.text.trim(),
          'allocations': allocation.isEmpty || _billId == null
              ? <Object>[]
              : [
                  {
                    'target_id': _billId,
                    'amount': allocation,
                    'target_kind': 'supplier_bill',
                    if (foreignSettled.isNotEmpty)
                      'foreign_amount': foreignSettled,
                  },
                ],
        },
      );
      _openPayment = payment;
      final number = payment['document_number'];
      _notice = number is String && number.isNotEmpty
          ? 'Payment $number posted. Unallocated ${payment['unallocated_amount']}.'
          : 'Supplier payment posted.';
    }, () => _paymentOp = null);
  }

  Map<String, Object?> _expenseBody({String? idempotencyKey}) {
    return {
      'organization_id': _expensePayeeId,
      'settlement': _settlement,
      'expense_date': _expenseDate.text.trim(),
      'cash_account_id': _settlement == 'paid' ? _cashAccountId : null,
      'reference': _remindAccount ? _remindReference.text.trim() : '',
      'description': _expenseNotes.text.trim(),
      'supplier_document_number': _expenseSupplierNumber.text.trim(),
      'vertical_id': widget.sales.scope.verticalId,
      'vertical_code': widget.sales.scope.verticalId == null
          ? _expenseVerticalCode
          : null,
      'category_id': _expenseCategoryId,
      'customer_organization_id': _expenseCustomerId,
      ..._expenseCurrency.fields(includeSettlement: true),
      'idempotency_key': ?idempotencyKey,
      'lines': [for (final line in _expenseLines) line.toJson()],
    };
  }

  Map<String, String> _expenseErrors() {
    _prepareExpenseAccounts();
    _fillMissingExpenseTax();
    final errors = <String, String>{};
    if (dateFromApi(_expenseDate.text.trim()) == null) {
      errors['expense_date'] = 'Enter the expense date.';
    }
    if (_settlement == 'employee' && _expensePayeeId == null) {
      errors['organization_id'] = 'Choose the employee this amount is owed to.';
    }
    if (_settlement == 'paid' &&
        (_cashAccountId == null ||
            !_moneyAccounts.any((account) => account.id == _cashAccountId))) {
      errors['cash_account_id'] = _moneyAccounts.isEmpty
          ? 'Add a bank under Banking. Accounts receivable cannot pay a cost.'
          : 'Choose the bank or cash account.';
    }
    if (_expenseLines.isEmpty || _expenseLines.length > 40) {
      errors['lines'] = 'Add between 1 and 40 lines.';
    }
    for (var index = 0; index < _expenseLines.length; index++) {
      final line = _expenseLines[index];
      final prefix = 'lines[$index]';
      if (line.description.text.trim().isEmpty) {
        errors['$prefix.description'] = 'Enter a description.';
      }
      try {
        parseQuantity(line.quantity.text.trim());
      } on MoneyException {
        errors['$prefix.quantity'] = 'Quantity must be greater than zero.';
      }
      if (line.price.text.trim().isEmpty) {
        errors['$prefix.unit_price'] = 'Enter the unit price.';
      } else {
        try {
          plainAmount(line.price.text);
          parseBhd(line.price.text);
        } on MoneyException catch (error) {
          errors['$prefix.unit_price'] = error.message == amountGroupingMessage
              ? error.message
              : 'Enter the unit price.';
        }
      }
      if (line.discount.text.trim().isNotEmpty) {
        try {
          plainAmount(line.discount.text);
          if (line.discountKind == 'percent') {
            parsePercent(line.discount.text.trim());
          } else {
            parseBhd(line.discount.text);
          }
        } on MoneyException catch (error) {
          errors['$prefix.discount_value'] =
              error.message == amountGroupingMessage
              ? error.message
              : line.discountKind == 'percent'
              ? 'Enter a discount from 0 to 100 percent.'
              : 'Enter the discount amount.';
        }
      }
      final accounts = _accountsFor(line.classification);
      // A blank expense account is decided by the server from the category.
      final serverDecides =
          line.classification == 'expense' && line.accountId == null;
      if (!serverDecides &&
          !accounts.any((account) => account.id == line.accountId)) {
        errors['$prefix.account_id'] = accounts.isEmpty
            ? 'No expense account is available for this classification.'
            : _expenseProject != null
            ? 'Choose an expense account.'
            : 'Choose the ledger account for this line.';
        line.details = true;
      }
      if (line.taxCodeId == null || _taxById(line.taxCodeId) == null) {
        errors['$prefix.tax_code_id'] = 'Choose a tax code.';
      }
    }
    return errors;
  }

  Future<bool> _rejectExpense(Map<String, String> errors) async {
    setState(() {
      _submitted = true;
      _fieldErrors
        ..clear()
        ..addAll(errors);
      _actionError = 'Fix the highlighted fields before saving.';
      _busy = false;
    });
    final field = _firstExpenseField(errors.keys);
    if (field != null) {
      await revealField(_keyFor(field), null);
    }
    return false;
  }

  String? _firstExpenseField(Iterable<String> fields) {
    const order = [
      'customer_organization_id',
      'expense_date',
      'organization_id',
      'supplier_document_number',
      'category_id',
      'cash_account_id',
      'reference',
    ];
    for (final field in order) {
      if (fields.contains(field)) {
        return field;
      }
    }
    for (var index = 0; index < _expenseLines.length; index++) {
      for (final name in [
        'description',
        'quantity',
        'unit_price',
        'discount_value',
        'tax_code_id',
        'account_id',
        'classification',
      ]) {
        final field = 'lines[$index].$name';
        if (fields.contains(field)) {
          return field;
        }
      }
    }
    return fields.isEmpty ? null : fields.first;
  }

  Future<bool> _saveExpenseDraft() async {
    if (_busy || _openExpense?['state'] == 'posted') {
      return _openExpense?['state'] == 'posted';
    }
    final errors = _expenseErrors();
    if (errors.isNotEmpty) {
      return _rejectExpense(errors);
    }
    final existingId =
        _openExpense?['id'] as String? ?? _expenseCreate?.documentId;
    if (existingId != null && _openExpense?['state'] != 'posted') {
      setState(() {
        _busy = true;
        _error = null;
        _actionError = null;
        _notice = null;
      });
      try {
        final version = _openExpense?['version'] ?? _expenseCreate?.version;
        final saved = await widget.sales.saveDocument(
          widget.token,
          widget.companyId,
          'expenses',
          _expenseBody(),
          id: existingId,
          version: version is int ? version : int.tryParse('$version'),
        );
        if (!mounted) {
          return false;
        }
        return await _finishExpenseDraft(saved, existingId);
      } on LedgerException catch (error) {
        if (!mounted) {
          return false;
        }
        setState(() {
          _busy = false;
          _applyServer(error);
        });
        return false;
      }
    }
    _expenseCreate ??= OperationAttempt(
      companyId: widget.companyId,
      action: 'create_expense',
      verticalId: widget.sales.scope.verticalId,
    );
    final fingerprint = operationFingerprint(
      [
        _settlement,
        _expensePayeeId,
        _expenseDate.text.trim(),
        _cashAccountId,
        _expenseNotes.text.trim(),
        _expenseSupplierNumber.text.trim(),
        _expenseCategoryId,
        _expenseCustomerId,
        for (final line in _expenseLines) jsonLine(line.toJson()),
      ].join('\u0001'),
    );
    if (!_expenseCreate!.prepare(fingerprint)) {
      setState(() {
        _uncertain = true;
        _actionError =
            'Check the previous expense before changing these values.';
      });
      return false;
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
        _expenseBody(idempotencyKey: _expenseCreate!.key),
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
      if (!mounted || id == null) {
        if (mounted) {
          setState(() => _busy = false);
        }
        return false;
      }
      return await _finishExpenseDraft(draft, id);
    } on LedgerException catch (error) {
      _expenseCreate?.uncertain = error.uncertain;
      if (_expenseCreate != null) {
        await _operations.save(_expenseCreate!);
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
      _expenseCreate?.uncertain = true;
      if (_expenseCreate != null) {
        await _operations.save(_expenseCreate!);
      }
      if (!mounted) {
        return false;
      }
      setState(() {
        _busy = false;
        _uncertain = true;
        _actionError = 'The expense result is being checked.';
      });
      return false;
    }
  }

  Future<bool> _finishExpenseDraft(
    Map<String, dynamic> saved,
    String id,
  ) async {
    final attachmentError = await _uploadPendingExpenseFiles(id);
    if (!mounted) {
      return false;
    }
    final jobId = _expenseJobId;
    final project = _expenseProject;
    setState(() {
      _busy = false;
      _fillExpense(saved, keepChoices: true);
      _expenseJobId = jobId;
      _expenseProject = project;
      _notice = 'Expense draft saved.';
      if (attachmentError != null) {
        _actionError = attachmentError;
        _expenseAttachmentEpoch++;
      }
    });
    if (attachmentError != null) {
      return false;
    }
    if (_remindAccount) {
      await _enableRecurring('direct_expense', id);
    }
    final linked = await _linkExpenseJob(id);
    if (!linked || !mounted) {
      return linked;
    }
    final rentalError = await saveRentalCost(
      sales: widget.sales,
      token: widget.token,
      companyId: widget.companyId,
      sourceKind: 'direct_expense',
      sourceId: id,
      activityId: _expenseActivityId,
      activities: _activities,
      documentDate: _expenseDate.text,
      state: _expenseRental,
    );
    if (rentalError != null) {
      if (mounted) {
        setState(() => _actionError = rentalError);
      }
      return false;
    }
    return true;
  }

  Future<String?> _uploadPendingExpenseFiles(String id) async {
    if (_expensePendingFiles.isEmpty) {
      return null;
    }
    final failed = <PickedLocalFile>[];
    String? message;
    for (final file in List<PickedLocalFile>.from(_expensePendingFiles)) {
      try {
        await widget.sales.uploadAttachment(
          widget.token,
          widget.companyId,
          sourceKind: 'expenses',
          sourceId: id,
          fileName: file.name,
          bytes: file.bytes,
          contentType: _expenseContentType(file.name),
          category: 'supporting',
        );
      } on LedgerException catch (error) {
        failed.add(file);
        message = error.message;
      }
    }
    _expensePendingFiles
      ..clear()
      ..addAll(failed);
    if (failed.isEmpty) {
      _expenseAttachmentEpoch++;
      return null;
    }
    final count = failed.length == 1
        ? 'One attachment'
        : '${failed.length} attachments';
    return '$count did not upload. ${message ?? 'Try again.'}';
  }

  Future<void> _pickExpenseAttachment() async {
    PickedLocalFile? picked;
    try {
      picked = await pickAttachment();
    } on LocalFileException catch (error) {
      if (mounted) {
        setState(() => _actionError = error.message);
      }
      return;
    }
    if (picked == null || !mounted) {
      return;
    }
    await _storeExpenseFile(picked);
  }

  Future<void> _storeExpenseFile(PickedLocalFile picked) async {
    final id = _openExpense?['id'] as String?;
    if (id == null) {
      setState(() => _expensePendingFiles.add(picked));
      return;
    }
    setState(() {
      _busy = true;
      _actionError = null;
    });
    try {
      await widget.sales.uploadAttachment(
        widget.token,
        widget.companyId,
        sourceKind: 'expenses',
        sourceId: id,
        fileName: picked.name,
        bytes: picked.bytes,
        contentType: _expenseContentType(picked.name),
        category: 'supporting',
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _expenseAttachmentEpoch++;
        _notice = 'Attachment saved.';
      });
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _expensePendingFiles.add(picked);
        _actionError = error.message;
      });
    }
  }

  String _expenseContentType(String name) => uploadContentType(name);

  Map<String, dynamic>? _billJob() {
    final job = _billProject?['job'];
    if (job is Map) {
      return Map<String, dynamic>.from(job);
    }
    return null;
  }

  /// One header link. Project costs are counted from that header, so a second
  /// allocation is not created.
  Future<bool> _saveBillProject(String id) async {
    final placeholder =
        _billProject != null &&
        blankId(_billJob()?['code']) == null &&
        blankId(_billJob()?['name']) == null;
    if (placeholder) {
      await _hydrateBillJob(blankId(_billJob()?['id']));
    }
    try {
      if (_billProject != null) {
        final job = _billJob();
        final customer =
            blankId(job?['organization_id']) ??
            blankId(_billProject?['customer_organization_id']);
        await _jobs.saveLink(
          widget.token,
          widget.companyId,
          'supplier_bill',
          id,
          {
            'job_id': job?['id'],
            'classification': {
              'activity_id': _billActivityId,
              'customer_organization_id': customer,
            },
          },
        );
        return true;
      }
      if (_billActivityId != null) {
        await _jobs.saveActivity(
          widget.token,
          widget.companyId,
          'supplier_bill',
          id,
          _billActivityId!,
        );
        return true;
      }
      if (_billActivityTouched) {
        final current = await _jobs.link(
          widget.token,
          widget.companyId,
          'supplier_bill',
          id,
        );
        final row =
            (current['link'] as Map?)?.cast<String, dynamic>() ?? const {};
        await _jobs.saveLink(
          widget.token,
          widget.companyId,
          'supplier_bill',
          id,
          {
            'job_id': row['job_id'],
            'classification': {
              'activity_id': null,
              'customer_organization_id': row['customer_organization_id'],
            },
          },
        );
      }
      return true;
    } on LedgerException catch (error) {
      if (!mounted) {
        return false;
      }
      setState(() {
        _busy = false;
        _actionError =
            'The bill is saved as a draft, but its project could not be set. ${error.message}';
      });
      return false;
    }
  }

  Future<bool> _linkExpenseJob(String id) async {
    try {
      await _jobs.saveLink(
        widget.token,
        widget.companyId,
        'direct_expense',
        id,
        {
          'job_id': _expenseJobId,
          'classification': {
            'activity_id': _expenseActivityId,
            'customer_organization_id': _expenseCustomerId,
          },
        },
      );
      return true;
    } on LedgerException catch (error) {
      if (!mounted) {
        return false;
      }
      setState(() {
        _busy = false;
        _actionError =
            'The expense is saved as a draft, but its job could not be set. ${error.message}';
      });
      return false;
    }
  }

  Future<void> _postExpense() async {
    if (_busy || _openExpense?['state'] == 'posted') {
      return;
    }
    final saved = await _saveExpenseDraft();
    if (!saved || !mounted) {
      return;
    }
    final id = _openExpense?['id'] as String? ?? _expenseCreate?.documentId;
    final version = _openExpense?['version'] ?? _expenseCreate?.version;
    if (id == null) {
      return;
    }
    _expensePost ??= OperationAttempt(
      companyId: widget.companyId,
      action: 'post_expense',
      verticalId: widget.sales.scope.verticalId,
    );
    if (!_expensePost!.prepare('$id|$version')) {
      setState(() {
        _busy = false;
        _uncertain = true;
        _actionError = 'Check the previous expense before posting again.';
      });
      return;
    }
    _expensePost!.rememberDocument(
      id,
      version is int ? version : int.tryParse('$version'),
    );
    await _finishWrite(_expensePost!, () async {
      final posted = await widget.sales.command(
        widget.token,
        widget.companyId,
        'expenses/$id/post',
        {'version': version, 'idempotency_key': _expensePost!.key},
      );
      _fillExpense(posted);
      final number = posted['document_number'];
      _notice = number is String && number.isNotEmpty
          ? 'Expense $number posted.'
          : 'Expense posted.';
      _expenseCreate?.succeed();
      await _operations.clear(widget.companyId, 'create_expense');
      _expenseCreate = null;
    }, () => _expensePost = null);
  }

  Future<void> _openPaymentDocument(String id) async {
    try {
      final document = await widget.sales.document(
        widget.token,
        widget.companyId,
        'supplier-payments',
        id,
      );
      if (!mounted) {
        return;
      }
      final number = '${document['document_number'] ?? ''}'.trim();
      setState(() {
        _openPayment = document;
        _notice = number.isEmpty ? 'Payment opened.' : 'Payment $number.';
      });
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() => _error = error.message);
    }
  }

  Future<void> _openExpenseDocument(String id) async {
    try {
      final document = await widget.sales.document(
        widget.token,
        widget.companyId,
        'expenses',
        id,
      );
      if (!mounted) {
        return;
      }
      setState(() => _fillExpense(document));
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() => _error = error.message);
    }
  }

  void _fillExpense(Map<String, dynamic> expense, {bool keepChoices = false}) {
    _expenseRental.attach(expense['id'] as String?);
    _openExpense = expense;
    _expenseTotalsFromServer = true;
    _expenseCustomerId = expense['customer_organization_id'] as String?;
    final customerName = '${expense['customer_name'] ?? ''}'.trim();
    _expenseCustomer = _expenseCustomerId == null || customerName.isEmpty
        ? null
        : {'id': _expenseCustomerId, 'name': customerName, 'is_customer': true};
    _expensePayeeId = expense['organization_id'] as String?;
    final payeeName = '${expense['payee_name'] ?? ''}'.trim();
    _expensePayee = _expensePayeeId == null || payeeName.isEmpty
        ? null
        : {'id': _expensePayeeId, 'name': payeeName, 'is_supplier': true};
    _settlement = expense['settlement'] == 'employee' ? 'employee' : 'paid';
    final expenseDate = '${expense['expense_date'] ?? ''}'.trim();
    if (expenseDate.isNotEmpty) {
      _expenseDate.text = expenseDate;
    }
    final cash = expense['cash_account_id'];
    _cashAccountId = cash is String && cash.isNotEmpty ? cash : _cashAccountId;
    _expenseSupplierNumber.text =
        '${expense['supplier_document_number'] ?? ''}';
    _expenseReference.text = '${expense['reference'] ?? ''}';
    _expenseNotes.text = '${expense['description'] ?? ''}';
    final category = expense['category_id'];
    if (!keepChoices) {
      _expenseCategoryId = category is String && category.isNotEmpty
          ? category
          : null;
      _expenseActivityId = blankId(expense['activity_id']);
      _expenseActivityExplicit = _expenseActivityId != null;
      _expenseCategoryExplicit = _expenseCategoryId != null;
      _expenseActivityTouched = false;
      _expenseCategoryTouched = false;
      _expenseAccountExplicit = false;
      _expenseActivityOpen =
          blankId(expense['job_id']) != null &&
          (_expenseActivityId != null || _expenseCategoryId != null);
    }
    final job = expense['job_id'];
    _offerExpenseProjects = false;
    _expenseProjectHint = null;
    if (job is String && job.isNotEmpty) {
      _expenseJobId = job;
      if (_expenseProject?['id'] != job) {
        _expenseProject = null;
        final lookup = ++_expenseProjectLookup;
        _hydrateExpenseProject(job, lookup);
      }
    } else {
      _expenseJobId = null;
      _expenseProject = null;
    }
    final rows = expense['lines'];
    if (rows is List && rows.isNotEmpty) {
      _replaceExpenseLines([
        for (final row in rows)
          if (row is Map) _ExpenseLine.fromMap(Map<String, dynamic>.from(row)),
      ]);
    }
    _expensePayMethod = 'bank';
    _syncPayMethod();
    _expenseEditing = false;
    _expensePartyEpoch++;
    _fieldErrors.clear();
  }

  void _replaceExpenseLines(List<_ExpenseLine> lines) {
    final previous = List<_ExpenseLine>.from(_expenseLines);
    _expenseLines
      ..clear()
      ..addAll(lines.isEmpty ? [_ExpenseLine()] : lines);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      for (final line in previous) {
        if (!_expenseLines.contains(line)) {
          line.dispose();
        }
      }
    });
  }

  /// Opens a new bill or expense attributed to the project the screen was
  /// opened for.
  Future<void> _openProjectCost() async {
    final jobId = widget.initialJobId;
    Map<String, dynamic>? job;
    if (jobId != null) {
      try {
        final json = await _jobs.job(widget.token, widget.companyId, jobId);
        job = json['job'] is Map
            ? Map<String, dynamic>.from(json['job'])
            : null;
      } on LedgerException catch (error) {
        if (mounted) {
          setState(
            () => _actionError =
                'The project could not be loaded. ${error.message}',
          );
        }
      }
    }
    if (!mounted) {
      return;
    }
    final customerId = widget.initialCustomerId ?? job?['organization_id'];
    final customerName = '${job?['customer_name'] ?? ''}';
    final jobCompany = job?['vertical_code'];
    final companyCode =
        jobCompany is String &&
            tradingVerticals.any((company) => company.code == jobCompany)
        ? jobCompany
        : null;
    if (_area == 'expenses') {
      _newExpense();
      if (companyCode != null) {
        _expenseVerticalCode = companyCode;
      }
      _selectExpenseProject(job);
    } else {
      _beginBill();
      if (companyCode != null) {
        _companyCode = companyCode;
      }
      if (job != null) {
        _selectBillProject(
          job,
          customerId: customerId,
          customerName: customerName,
        );
      }
    }
  }

  void _newExpense({String? categoryId}) {
    if (_uncertain || _busy) {
      return;
    }
    setState(() {
      _composingExpense = true;
      _openExpense = null;
      _expenseCreate = null;
      _expensePost = null;
      _expenseCustomerId = null;
      _expenseCustomer = null;
      _expensePayeeId = null;
      _expensePayee = null;
      _expenseCategoryId = categoryId;
      _expenseCategoryExplicit = categoryId != null;
      _expenseCategoryTouched = categoryId != null;
      _expenseActivityExplicit = false;
      _expenseActivityTouched = false;
      _expenseAccountExplicit = false;
      _expenseActivityOpen = false;
      _expenseRental.attach(null);
      _expenseJobId = null;
      _expenseProject = null;
      _expenseProjectHint = null;
      _offerExpenseProjects = false;
      _expenseProjectLookup++;
      _expenseActivityId = null;
      _expenseVerticalCode = null;
      _expenseTotalsFromServer = false;
      _expensePartyEpoch++;
      _expenseSupplierNumber.clear();
      _expenseReference.clear();
      _expenseNotes.clear();
      _expenseDate.text = dateToApi(DateTime.now());
      _settlement = 'paid';
      _expenseEditing = true;
      _expensePayMethod = 'cash';
      _expensePendingFiles.clear();
      _replaceExpenseLines([_ExpenseLine()]);
      _expenseLines.first.taxCodeId = _zeroTaxId();
      _fieldErrors.clear();
      _notice = null;
      _actionError = null;
      _selectMoneyAccount();
      _applyPayMethod();
    });
  }

  Future<void> _opening() async {
    if (_busy) {
      return;
    }
    final String openingAmount;
    try {
      openingAmount = plainAmount(_openingAmount.text);
      parseBhd(openingAmount);
    } on MoneyException catch (error) {
      setState(() => _actionError = error.message);
      return;
    }
    _openingOp ??= OperationAttempt(
      companyId: widget.companyId,
      action: 'post_party_opening',
      verticalId: widget.sales.scope.verticalId,
    );
    final fingerprint = operationFingerprint(
      [
        _supplierId,
        _openingKind,
        _openingDate.text.trim(),
        _openingDue.text.trim(),
        openingAmount,
        _supplierNumber.text.trim(),
      ].join('\u0001'),
    );
    if (!_openingOp!.prepare(fingerprint)) {
      setState(() {
        _uncertain = true;
        _actionError =
            'Check the previous opening balance before changing these values.';
      });
      return;
    }
    await _finishWrite(_openingOp!, () async {
      final opening = await widget.sales.command(
        widget.token,
        widget.companyId,
        'party-openings',
        {
          'organization_id': _supplierId,
          'kind': _openingKind,
          'document_date': _openingDate.text.trim(),
          'due_date': _openingDue.text.trim(),
          'amount': openingAmount,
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
    }, () => _openingOp = null);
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
      announceChange();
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
          partyId: _partyIdFor(_supplierId),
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

  Future<void> _downloadStatementPdf() async {
    final statement = _statement;
    if (statement == null || _busy) {
      return;
    }
    final party = '${statement['supplier_name'] ?? ''}'.trim();
    final from = '${statement['from'] ?? _from.text.trim()}';
    final to = '${statement['to'] ?? _to.text.trim()}';
    final opening = '${statement['opening_balance'] ?? ''}';
    final closing = '${statement['closing_balance'] ?? ''}';
    final lines = statement['lines'] as List<dynamic>? ?? const [];
    final table = <List<String>>[
      [from, 'Opening', '', 'Balance brought forward', '', '', opening],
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
      [to, 'Closing', '', 'Balance carried forward', '', '', closing],
    ];
    setState(() {
      _busy = true;
      _error = null;
      _notice = 'Preparing the statement PDF...';
    });
    try {
      final saved = await saveToDownloads(
        'supplier-statement-${workbookFilePart(party)}-$from-to-$to.pdf',
        await buildListReportPdf(
          title: 'Supplier statement',
          companyName: widget.companyName,
          details: [
            if (party.isNotEmpty) 'Supplier  $party',
            '$from  to  $to',
            'Amounts in BHD',
          ],
          headers: const [
            'Date',
            'Type',
            'Number',
            'Description',
            'Debit',
            'Credit',
            'Balance',
          ],
          rows: table,
          amountFrom: 4,
          boldRows: {0, table.length - 1},
        ),
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _notice = saved;
      });
    } catch (_) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _notice = null;
        _error = 'The statement PDF could not be saved.';
      });
    }
  }

  Future<void> _run(
    Future<void> Function() action, {
    bool write = false,
  }) async {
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
      if (write) {
        announceChange();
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
          ? (_area == 'expenses'
                ? 'You cannot change this expense.'
                : 'You cannot change this bill.')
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
    if (_area == 'expenses') {
      field = switch (error.code) {
        'period_not_open' || 'accounting_date' => 'expense_date',
        'cash_account' => 'cash_account_id',
        'not_supplier' => 'organization_id',
        'customer' => 'customer_organization_id',
        'category' => 'category_id',
        'description' => _expenseDescriptionField(),
        _ => field == 'description' ? _expenseDescriptionField() : field,
      };
    }
    var message = _messageFor(error);
    if (_area == 'expenses' && error.code == 'not_supplier') {
      message = 'Choose the employee this amount is owed to.';
    }
    if (field != null) {
      _fieldErrors[field] = message;
      _actionError = null;
      _error = null;
      _reveal(field);
      return;
    }
    _actionError = message;
    _error = null;
  }

  String? _fieldForCode(String? code) {
    return switch (code) {
      'numbering_context_required' ||
      'vertical_unmapped' ||
      'admin_forbidden' => 'vertical_id',
      'not_supplier' => 'organization_id',
      'supplier_document_number' ||
      'duplicate_supplier_document' => 'supplier_document_number',
      'purchase_account' => 'lines[0].account_id',
      'quantity_invalid' => 'lines[0].quantity',
      'amount_invalid' => 'lines[0].unit_price',
      'discount_invalid' => 'lines[0].discount_value',
      'tax_code' || 'input_vat_required' => 'lines[0].tax_code_id',
      'description' => 'description',
      'due_before_invoice' => 'due_date',
      'period_not_open' || 'accounting_date' => 'bill_date',
      'payable_required' || 'control_account_taken' => 'payable',
      _ => null,
    };
  }

  String _messageFor(LedgerException error) {
    return switch (error.code) {
      'numbering_context_required' ||
      'vertical_unmapped' ||
      'admin_forbidden' => 'Choose a company.',
      'series_required' =>
        _area == 'bills'
            ? 'The supplier bill series BIL is not initialized for this company. A company administrator initializes BIL in Records. Posting does not use another series.'
            : 'Initialize the document series for this vertical and type before issuing.',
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
      'control_account_taken' => 'That account is already used for another control role. Choose a different Accounts payable account.',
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
      return _area == 'expenses'
          ? 'The expense could not be saved.'
          : 'The bill could not be saved.';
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
    _dueFollowsBill = _dueDate.text.trim() == dateAfterDays(_billDate.text, 30);
    _description.text = '${bill['description'] ?? ''}';
    final lines = bill['lines'];
    if (lines is List && lines.isNotEmpty && lines.first is Map) {
      final line = lines.first as Map;
      _description.text = '${line['description'] ?? _description.text}';
      _quantity.text = '${line['quantity'] ?? _quantity.text}';
      _price.text = groupAmount(
        '${line['foreign_unit_price'] ?? line['unit_price'] ?? ''}',
      );
      _billCurrency.load(bill['currency']);
      _discount.text = groupAmount('${line['discount_value'] ?? '0.000'}');
      _taxCodeId = line['tax_code_id'] as String?;
      _accountId = line['account_id'] as String?;
      _classification = '${line['classification'] ?? 'expense'}';
      _recoverable = line['recoverable'] == true && _taxAllowsRecovery();
      _billAccountExplicit = _accountId != null;
    }
    _billRental.attach(bill['id'] as String?);
    _billActivityId = blankId(bill['activity_id']);
    _billCategoryId = blankId(bill['category_id']);
    _billActivityTouched = false;
    _billCategoryTouched = false;
    _billActivityExplicit = _billActivityId != null;
    _billCategoryExplicit = _billCategoryId != null;
    final jobId = blankId(bill['job_id']);
    if (jobId != null) {
      _billProject = {
        'job': {'id': jobId},
        'customer_organization_id': null,
        'customer_name': '',
      };
      _billActivityOpen = _billActivityId != null || _billCategoryId != null;
      _hydrateBillJob(jobId);
    } else {
      _billProject = null;
      _billActivityOpen = false;
    }
  }

  Widget _recoveryActions() {
    return Align(
      alignment: Alignment.centerLeft,
      child: ZoomButtonRow(
        children: [
          ZoomQuietButton(
            label: 'Check status',
            onPressed: _busy ? null : _checkStatus,
          ),
          ZoomQuietButton(
            label: 'Retry safely',
            onPressed: _busy ? null : _retryUncertain,
          ),
          ZoomQuietButton(
            label: 'Start a new transaction',
            onPressed: _busy ? null : _startFresh,
          ),
        ],
      ),
    );
  }

  String _billFingerprint() {
    return operationFingerprint(
      [
        _supplierId,
        _companyCode,
        _billDate.text.trim(),
        _supplyDate.text.trim(),
        _dueDate.text.trim(),
        _supplierNumber.text.trim(),
        _description.text.trim(),
        jsonLine(_line()),
      ].join('\u0001'),
    );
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
    _operations.use(
      RecoveryScope(
        server: widget.serverIdentity.isEmpty
            ? widget.sales.baseUri.origin
            : widget.serverIdentity,
        username: widget.username,
      ),
    );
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
        await _saveExpenseDraft();
      case 'post_expense':
        await _postExpense();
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
            _area = 'bills';
            _composingBill = document['state'] != 'posted';
          }
          if (document != null && action.contains('expense')) {
            _fillExpense(document);
            _area = 'expenses';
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
        LedgerErrorText(_error),
        if (_notice != null) Text(_notice!),
        if (_actionError != null) FieldErrorText(_actionError),
        if (_uncertain) _recoveryActions(),
        if (!_loaded)
          const LinearProgressIndicator()
        else if (_area == 'bills')
          _billsPage()
        else if (_area == 'expenses')
          (_openExpense != null || _composingExpense)
              ? _expensePage()
              : (_expenseGroupId != null || _expenseUncategorised)
              ? _expenseList()
              : _expenseGroups()
        else if (_area == 'activity')
          (_openExpense != null || _composingExpense)
              ? _expensePage()
              : _expenseList()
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
            initialSourceId: _correctionSourceId,
            username: widget.username,
            serverIdentity: widget.serverIdentity,
          )
        else
          _statementPage(),
      ],
    );
  }

  void _beginBill() {
    final today = dateToApi(DateTime.now());
    setState(() {
      _openBill = null;
      _composingBill = true;
      _billRental.attach(null);
      _billProject = null;
      _billFormEpoch++;
      _supplierId = null;
      _taxCodeId = null;
      _accountId = null;
      _classification = 'expense';
      _billActivityId = null;
      _billCategoryId = null;
      _billActivityExplicit = false;
      _billCategoryExplicit = false;
      _billActivityTouched = false;
      _billCategoryTouched = false;
      _billAccountExplicit = false;
      _billActivityOpen = false;
      _recoverable = false;
      _partyMenuEpoch++;
      _fieldErrors.clear();
      _submitted = false;
      _notice = null;
      _actionError = null;
      _supplierNumber.clear();
      _description.clear();
      _price.clear();
      _quantity.text = '1';
      _discount.text = '0.000';
      _billDate.text = today;
      _supplyDate.text = today;
      _dueDate.text = dateAfterDays(today, 30);
      _dueFollowsBill = true;
    });
  }

  void _leaveBill() {
    setState(() {
      _composingBill = false;
      _billProject = null;
      _openBill = null;
      _fieldErrors.clear();
    });
  }

  Widget _billsPage() {
    final bill = _openBill;
    if (_composingBill) {
      return _billEditor();
    }
    if (bill != null) {
      return _postedBillPage(bill);
    }
    final memory = ListMemoryScope.of(context).of('purchases-bills');
    final status = memory.filters['status'];
    final matching = _visibleBills(memory);
    const pageSize = 25;
    final pageStart = _billPage * pageSize;
    final rows = matching.skip(pageStart).take(pageSize).toList();
    final searching = memory.search.isNotEmpty || status != null;
    var total = BigInt.zero;
    var open = BigInt.zero;
    for (final row in matching) {
      if (row['state'] == 'cancelled') {
        continue;
      }
      total += _amountOf(row['total']);
      if (row['state'] == 'posted') {
        open += _amountOf(row['outstanding']);
      }
    }
    void setStatus(String? value) {
      setState(() {
        if (value == null) {
          memory.filters.remove('status');
        } else {
          memory.filters['status'] = value;
        }
        _selectedBills.clear();
        _matchingBillsSelected = false;
        _billPage = 0;
        _selectionNote = 'Filters changed. The previous selection was cleared.';
      });
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ZoomControlPanel(
          crumbs: ZoomNav.maybeOf(context)?.crumbs() ?? const [],
          primaryLabel: _canWrite ? 'New bill' : null,
          primaryKey: const Key('purchases-new-bill'),
          onPrimary: _busy ? null : _beginBill,
          secondaryLabel: _canWrite ? 'Import / Upload bills' : null,
          secondaryKey: const Key('purchases-import-bills'),
          onSecondary: _busy || ZoomNav.maybeOf(context) == null
              ? null
              : () => ZoomNav.maybeOf(context)?.open(
                  'import-centre',
                  const ZoomOpenArgs(filters: {'type': 'supplier_bills'}),
                ),
          onRefresh: _busy ? null : _load,
          refreshing: _busy,
          toolbarActions: [
            ZoomActionItem(
              key: const Key('bills-download-excel'),
              label: 'Download Excel',
              onPressed: _busy
                  ? null
                  : () => _downloadBillsTable(kind: 'excel'),
            ),
            ZoomActionItem(
              key: const Key('bills-download-report'),
              label: 'Download report',
              onPressed: _busy
                  ? null
                  : () => _downloadBillsTable(kind: 'report'),
            ),
            ZoomActionItem(
              key: const Key('bills-download-csv'),
              label: 'Download CSV',
              onPressed: _busy ? null : () => _downloadBillsTable(kind: 'csv'),
            ),
          ],
          search: ZoomSearchBar(
            text: memory.search,
            hint: 'Search bill, supplier, or supplier invoice',
            facets: [
              if (status != null)
                ZoomFacet(
                  label: 'Status',
                  value: _billFilters
                      .firstWhere(
                        (option) => option.$1 == status,
                        orElse: () => ('', status),
                      )
                      .$2,
                  onRemove: () => setStatus(null),
                ),
            ],
            filters: [
              for (final option in _billFilters)
                ZoomMenuOption(
                  id: option.$1,
                  label: option.$2,
                  selected: option.$1 == status,
                  group: 'Status',
                ),
            ],
            onFilter: (id) => setStatus(id == status ? null : id),
            onSearch: (text) => setState(() {
              memory.search = text.trim();
              _selectedBills.clear();
              _matchingBillsSelected = false;
              _billPage = 0;
              _selectionNote =
                  'Filters changed. The previous selection was cleared.';
            }),
          ),
        ),
        const SizedBox(height: 12),
        if (_selectionNote != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(_selectionNote!, style: ZoomType.muted),
          ),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text('${_selectedBills.length} selected', style: ZoomType.body),
            ZoomOutlineButton(
              label: 'Select this page',
              onPressed: () => setState(() {
                for (final row in rows) {
                  final id = '${row['id']}';
                  _selectedBills.add(id);
                  _selectedBillRows[id] = row;
                }
                _matchingBillsSelected = false;
                _selectionNote = null;
              }),
            ),
            ZoomOutlineButton(
              label: 'Select all matching',
              onPressed: _busy
                  ? null
                  : () => _selectAllMatchingBills(status, memory.search),
            ),
            ZoomQuietButton(
              label: 'Clear selection',
              onPressed: () => setState(() {
                _selectedBills.clear();
                _matchingBillsSelected = false;
                _selectionNote = null;
              }),
            ),
            if (pageStart > 0)
              ZoomQuietButton(
                label: 'Previous page',
                onPressed: () => setState(() => _billPage -= 1),
              ),
            if (pageStart + rows.length < matching.length)
              ZoomQuietButton(
                label: 'Next page',
                onPressed: () => setState(() => _billPage += 1),
              ),
          ],
        ),
        const SizedBox(height: 8),
        ZoomListView<Map<String, dynamic>>(
          key: const Key('bills-list'),
          columns: [
            ZoomColumn(
              id: 'number',
              label: 'Bill number',
              text: (row) {
                final number = '${row['document_number'] ?? ''}'.trim();
                return number.isEmpty ? 'Draft' : number;
              },
              width: 130,
            ),
            ZoomColumn(
              id: 'supplier',
              label: 'Supplier',
              text: (row) => '${row['supplier_name'] ?? ''}',
              width: 200,
              flex: 2,
            ),
            ZoomColumn(
              id: 'reference',
              label: 'Supplier invoice',
              text: (row) => '${row['supplier_document_number'] ?? ''}',
              optional: true,
            ),
            ZoomColumn(
              id: 'date',
              label: 'Bill date',
              text: (row) => _showDate(row['bill_date']),
              width: 110,
            ),
            ZoomColumn(
              id: 'due',
              label: 'Due',
              text: (row) => _showDate(row['due_date']),
              width: 110,
            ),
            ZoomColumn(
              id: 'status',
              label: 'Status',
              text: billStatus,
              build: (row) => _billOverdue(row)
                  ? ZoomStatusTag(billStatus(row), tone: ZoomTone.danger)
                  : ZoomStatusTag(
                      billStatus(row),
                      tone: zoomStateTone(_billBucket(row)),
                    ),
              width: 150,
            ),
            ZoomColumn(
              id: 'total',
              label: 'Total',
              text: (row) => '${row['total'] ?? ''}',
              numeric: true,
              width: 120,
            ),
            ZoomColumn(
              id: 'open',
              label: 'Open',
              text: (row) => '${row['outstanding'] ?? ''}',
              numeric: true,
              width: 120,
            ),
          ],
          rows: rows,
          rowKey: (row) => '${row['id']}',
          onOpen: (row) {
            final id = row['id'];
            if (id is String) {
              _open(id);
            }
          },
          loading: _busy && !_loaded,
          empty: searching ? 'No bills match.' : 'No bills yet.',
          emptyHint: searching
              ? 'Clear the search or filter to see every bill.'
              : 'Open is the amount still owed to the supplier.',
          totals: rows.isEmpty
              ? const {}
              : {'total': formatBhd(total), 'open': formatBhd(open)},
          totalsLabel:
              'Filtered ${matching.length}${_billTotal != null && _billTotal! > _bills.length ? ' of the latest ${_bills.length} loaded, $_billTotal in scope' : ''}, excluding cancelled',
          selected: _selectedBills,
          selectAllValue: _matchingBillsSelected,
          onSelectAll: (select) {
            if (select) {
              _selectAllMatchingBills(status, memory.search);
            } else {
              setState(() {
                _selectedBills.clear();
                _matchingBillsSelected = false;
                _selectionNote = null;
              });
            }
          },
          onSelectionChanged: (keys) => setState(() {
            _selectedBills
              ..clear()
              ..addAll(keys);
            _matchingBillsSelected = false;
            for (final row in rows) {
              final id = '${row['id']}';
              if (keys.contains(id)) {
                _selectedBillRows[id] = row;
              }
            }
          }),
          rowActions: _canWrite
              ? (row) => [
                  ZoomRowAction(
                    label: row['state'] == 'draft'
                        ? 'Delete draft'
                        : 'Credit bill',
                    onSelected: () =>
                        _askRemoval('supplier_bill', ['${row['id']}']),
                  ),
                ]
              : null,
          bulkActions: [
            if (_canWrite)
              ZoomBulkAction(
                'Review removal',
                (keys) => _askRemoval('supplier_bill', keys.toList()),
              ),
            ZoomBulkAction('Excel', (_) => _exportSelectedBills(excel: true)),
            ZoomBulkAction(
              'Generated PDFs',
              (_) => _exportSelectedBills(generated: true),
            ),
            ZoomBulkAction(
              'Original files',
              (_) => _exportSelectedBills(originals: true),
            ),
          ],
        ),
      ],
    );
  }

  Future<void> _selectAllMatchingBills(String? status, String search) async {
    setState(() => _busy = true);
    try {
      final query = [
        if (status != null) 'status=$status',
        if (search.trim().isNotEmpty)
          'q=${Uri.encodeQueryComponent(search.trim())}',
      ].join('&');
      final body = await widget.sales.get(
        widget.token,
        'companies/${widget.companyId}/bill-selection${query.isEmpty ? '' : '?$query'}',
      );
      final bills = body['bills'];
      if (!mounted) {
        return;
      }
      setState(() {
        _selectedBills.clear();
        if (bills is List) {
          for (final row in bills) {
            if (row is Map<String, dynamic>) {
              final id = '${row['id']}';
              _selectedBills.add(id);
              _selectedBillRows[id] = row;
            }
          }
        }
        final total = body['total_count'];
        _matchingBillsSelected = body['capped'] != true;
        _selectionNote = body['capped'] == true
            ? 'Selected ${_selectedBills.length} of $total matching bills. The rest were not selected.'
            : 'Selected ${_selectedBills.length} bills matching the current filters.';
        _busy = false;
      });
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = error.message;
        });
      }
    }
  }

  Future<void> _exportSelectedBills({
    bool excel = false,
    bool generated = false,
    bool originals = false,
  }) async {
    final ids = _selectedBills.toList();
    if (ids.isEmpty) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final failures = <String>[];
    try {
      if (excel) {
        final rows = [
          for (final id in ids) _selectedBillRows[id] ?? {'id': id},
        ];
        final bytes = buildReportXlsx(
          sheetName: 'Bills',
          title: 'Selected supplier bills',
          headers: const [
            'Bill',
            'Supplier',
            'Supplier invoice',
            'Date',
            'Total',
            'Outstanding',
          ],
          rows: [
            for (final row in rows)
              [
                '${row['document_number'] ?? ''}',
                '${row['supplier_name'] ?? ''}',
                '${row['supplier_document_number'] ?? ''}',
                '${row['bill_date'] ?? ''}',
                '${row['total'] ?? ''}',
                '${row['outstanding'] ?? ''}',
              ],
          ],
        );
        final saved = await saveToDownloads('selected-bills.xlsx', bytes);
        if (mounted) {
          setState(() {
            _notice = '$saved Exported ${rows.length} selected bills.';
          });
        }
      }
      if (generated || originals) {
        final archive = Archive();
        var added = 0;
        for (final id in ids) {
          try {
            if (generated) {
              final document = await widget.sales.document(
                widget.token,
                widget.companyId,
                'bills',
                id,
              );
              final pdf = await buildBillPdf(
                document,
                companyName: widget.companyName,
              );
              archive.addFile(
                ArchiveFile(
                  'generated/${document['document_number'] ?? id}.pdf',
                  pdf.length,
                  pdf,
                ),
              );
              added += 1;
            }
            if (originals) {
              final files = await widget.sales.attachments(
                widget.token,
                widget.companyId,
                'supplier-bills',
                id,
              );
              if (files.isEmpty) {
                failures.add('$id has no original attachment');
              }
              for (final file in files) {
                final attachmentId = '${file['id']}';
                final bytes = await widget.sales.attachmentBytes(
                  widget.token,
                  widget.companyId,
                  attachmentId,
                  inline: false,
                );
                final name = '${file['file_name'] ?? attachmentId}';
                archive.addFile(
                  ArchiveFile('originals/$id-$name', bytes.length, bytes),
                );
                added += 1;
              }
            }
          } catch (_) {
            failures.add(id);
          }
        }
        final zip = ZipEncoder().encode(archive);
        final saved = await saveToDownloads(
          generated ? 'generated-bills.zip' : 'original-bills.zip',
          zip,
        );
        if (mounted) {
          setState(() {
            _notice =
                '$saved $added files from ${ids.length} selected bills. Failed: ${failures.length}.${failures.isEmpty ? '' : ' ${failures.take(8).join(', ')}'}';
          });
        }
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  static const _billFilters = [
    ('draft', 'Draft'),
    ('open', 'Posted, still owed'),
    ('overdue', 'Overdue'),
    ('paid', 'Paid'),
    ('cancelled', 'Cancelled'),
  ];

  BigInt _amountOf(Object? value) {
    try {
      return parseBhd('${value ?? '0'}');
    } on MoneyException {
      return BigInt.zero;
    }
  }

  String _billBucket(Map<String, dynamic> row) {
    final state = '${row['state'] ?? ''}';
    if (state != 'posted') {
      return state;
    }
    return _amountOf(row['outstanding']) == BigInt.zero ? 'paid' : 'open';
  }

  bool _billOverdue(Map<String, dynamic> row) {
    if (_billBucket(row) != 'open') {
      return false;
    }
    final due = dateFromApi('${row['due_date'] ?? ''}');
    final now = DateTime.now();
    return due != null && due.isBefore(DateTime(now.year, now.month, now.day));
  }

  List<Map<String, dynamic>> _visibleBills(ListState memory) {
    final needle = memory.search.toLowerCase();
    final status = memory.filters['status'];
    return [
      for (final row in _bills)
        if ((needle.isEmpty ||
                [
                  row['document_number'],
                  row['supplier_name'],
                  row['supplier_document_number'],
                ].join(' ').toLowerCase().contains(needle)) &&
            (status == null ||
                (status == 'overdue'
                    ? _billOverdue(row)
                    : _billBucket(row) == status)))
          row,
    ];
  }

  static const _billReportHeaders = [
    'Bill number',
    'Supplier',
    'Supplier invoice',
    'Bill date',
    'Due',
    'Status',
    'Total',
    'Open',
  ];

  List<String> _billExportRow(Map<String, dynamic> row) {
    final number = '${row['document_number'] ?? ''}'.trim();
    return [
      number.isEmpty ? 'Draft' : number,
      '${row['supplier_name'] ?? ''}',
      '${row['supplier_document_number'] ?? ''}',
      _showDate(row['bill_date']),
      _showDate(row['due_date']),
      billStatus(row),
      '${row['total'] ?? ''}',
      '${row['outstanding'] ?? ''}',
    ];
  }

  List<List<String>> _billReportRows(List<Map<String, dynamic>> rows) {
    var total = BigInt.zero;
    var open = BigInt.zero;
    final table = <List<String>>[];
    for (final row in rows) {
      if (row['state'] != 'cancelled') {
        total += _amountOf(row['total']);
        if (row['state'] == 'posted') {
          open += _amountOf(row['outstanding']);
        }
      }
      table.add(_billExportRow(row));
    }
    table.add([
      '',
      '',
      '',
      '',
      '',
      'Total of ${rows.length}',
      formatBhd(total),
      formatBhd(open),
    ]);
    return table;
  }

  Future<void> _downloadBillsTable({required String kind}) async {
    if (_busy) {
      return;
    }
    final memory = ListMemoryScope.of(context).of('purchases-bills');
    setState(() {
      _busy = true;
      _error = null;
      _notice = switch (kind) {
        'csv' => 'Preparing the bill list...',
        'report' => 'Preparing the bill report...',
        _ => 'Preparing the bill spreadsheet...',
      };
    });
    try {
      final rows = sortRowsNewestFirst(_visibleBills(memory), 'bill_date');
      if (rows.isEmpty) {
        setState(() {
          _busy = false;
          _notice = null;
          _error = 'There are no bills to download.';
        });
        return;
      }
      final table = _billReportRows(rows);
      final detail = memory.filters['status'] == null && memory.search.isEmpty
          ? 'All bills'
          : 'Filtered bills';
      final saved = switch (kind) {
        'csv' => await saveToDownloads(
          'supplier-bills.csv',
          Uint8List.fromList(
            '${_billReportHeaders.join(',')}\n${table.map((row) => row.map(_csvCell).join(',')).join('\n')}\n'
                .codeUnits,
          ),
        ),
        'report' => await saveToDownloads(
          'supplier-bills-report.pdf',
          await buildListReportPdf(
            title: 'Supplier bills',
            companyName: widget.companyName,
            details: [detail, 'Total of ${rows.length}'],
            headers: _billReportHeaders,
            rows: table,
            amountFrom: 6,
          ),
        ),
        _ => await saveToDownloads(
          'supplier-bills.xlsx',
          buildReportXlsx(
            sheetName: 'Bills',
            title: 'Supplier bills',
            details: [detail],
            headers: _billReportHeaders,
            amountFrom: 6,
            boldRows: {table.length - 1},
            rows: table,
          ),
        ),
      };
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _notice = '$saved ${rows.length} bills.';
      });
    } catch (_) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _notice = null;
        _error = 'The bill list could not be saved.';
      });
    }
  }

  Widget _billEditor() {
    final bill = _openBill;
    final nav = ZoomNav.maybeOf(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (nav != null)
          ZoomBreadcrumbs(
            nav.crumbs(
              record: bill == null ? 'New' : 'Draft',
              onBack: _leaveBill,
            ),
          ),
        Row(
          children: [
            TextButton(
              onPressed: _busy ? null : _leaveBill,
              child: const Text('Back to bills'),
            ),
            const Spacer(),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              decoration: BoxDecoration(
                color: const Color(0xFFE7F4FA),
                borderRadius: BorderRadius.circular(12),
              ),
              child: const Text('Draft', style: TextStyle(color: zoomDarkBlue)),
            ),
          ],
        ),
        const Text(
          'Bill',
          style: TextStyle(
            color: zoomDarkBlue,
            fontSize: 28,
            fontWeight: FontWeight.w700,
          ),
        ),
        if (_supplierName().isNotEmpty)
          Text(
            _supplierName(),
            style: const TextStyle(
              color: zoomDarkBlue,
              fontSize: 22,
              fontWeight: FontWeight.w700,
            ),
          ),
        const SizedBox(height: 8),
        _billColumns(bill),
        const SizedBox(height: 12),
        const Text('Project', style: ZoomType.sectionTitle),
        const SizedBox(height: 8),
        partyField(
          field: ProjectSearchField(
            jobs: _jobs,
            token: widget.token,
            companyId: widget.companyId,
            selected: _billJob(),
            enabled: !_busy && _canWrite,
            onSelected: _selectBillProject,
          ),
          canAdd: _canWrite,
          label: 'Project',
          onAdd: _busy ? null : _createBillProject,
        ),
        if (_billProject case final project?) ...[
          if ('${project['job']['code'] ?? ''}'.trim().isNotEmpty) ...[
            ZoomNotice(
              'Project ${project['job']['code']} · ${project['job']['name']}'
              '${'${project['customer_name']}'.isEmpty ? '' : ', customer ${project['customer_name']}'}'
              ' is applied when the draft is saved. Choose the supplier above.',
              key: const Key('bill-project-preset'),
            ),
            const SizedBox(height: 8),
          ],
        ],
        if (_billProject == null)
          JobLinkSection(
            jobs: _jobs,
            people: _records,
            token: widget.token,
            companyId: widget.companyId,
            kind: 'supplier_bill',
            documentId: bill?['state'] == 'draft'
                ? bill!['id'] as String?
                : null,
            canWrite: _canWrite,
            onSaved: announceChange,
          ),
        const SizedBox(height: 12),
        if (!_payableMapped) _payablePrompt(),
        if (bill?['id'] is String) ...[
          const SizedBox(height: 12),
          Align(
            alignment: Alignment.centerLeft,
            child: Wrap(
              spacing: 8,
              children: [
                ZoomOutlineButton(
                  label: 'Download PDF',
                  onPressed: _busy ? null : () => _downloadBill(bill!),
                ),
                ZoomOutlineButton(
                  label: 'WhatsApp / Share',
                  onPressed: _busy ? null : () => _shareBill(bill!),
                ),
              ],
            ),
          ),
          _files('supplier-bills', bill!['id'] as String),
        ],
        const SizedBox(height: 12),
        Align(
          alignment: Alignment.centerRight,
          child: ZoomButtonRow(
            children: [
              if (bill?['id'] is String)
                ZoomDangerButton(
                  key: const Key('bill-delete'),
                  label: 'Delete',
                  onPressed: _busy ? null : _cancelBill,
                ),
              ZoomOutlineButton(
                label: 'Save draft',
                onPressed: _busy ? null : () => _saveDraft(),
              ),
              ZoomPrimaryButton(
                label: 'Post',
                onPressed: _busy ? null : _postBill,
              ),
            ],
          ),
        ),
      ],
    );
  }

  String _supplierName() {
    for (final party in _parties) {
      if (party['id'] == _supplierId) {
        return '${party['name'] ?? ''}'.trim();
      }
    }
    return '';
  }

  Widget _billColumns(Map<String, dynamic>? bill) {
    final details = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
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
        _lineFields(),
        const SizedBox(height: 12),
        _totals(),
      ],
    );
    final meta = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_scopeChoosesCompany)
          Text(_scopeBillNote(), style: ZoomType.muted)
        else
          _companyMenu(),
        const SizedBox(height: 8),
        if (_billProject == null)
          ActivityMenu(
            activities: _activities,
            activityId: _billActivityId,
            onChanged: _setBillActivity,
          )
        else
          _activityCategorySection(
            toggleKey: const Key('bill-activity-category'),
            open: _billActivityOpen,
            enabled: !_busy,
            onToggle: () =>
                setState(() => _billActivityOpen = !_billActivityOpen),
            summary:
                '${_activityLabel(_billActivityId)} · ${_categoryLabel(_billCategoryId)}',
            activity: ActivityMenu(
              activities: _activities,
              activityId: _billActivityId,
              onChanged: _setBillActivity,
            ),
            category: _expenseCategoryField(
              value: _billCategoryId,
              searchKey: const Key('bill-category-search'),
              onChanged: (value) => setState(() {
                _billCategoryId = value;
                _billCategoryExplicit = true;
                _billCategoryTouched = true;
              }),
            ),
          ),
        _rentalFields(
          state: _billRental,
          sourceKind: 'supplier_bill',
          activityId: _billActivityId,
          documentDate: _billDate.text,
          sourceId: bill?['id'] as String?,
          enabled: !_busy && _canWrite,
        ),
        const SizedBox(height: 8),
        DocumentMarkSelectors(
          key: ValueKey('bill-marks-$_billFormEpoch-${bill?['id']}'),
          ledger: widget.ledger,
          token: widget.token,
          companyId: widget.companyId,
          sourceKind: 'bills',
          sourceId: bill?['id'] as String?,
          enabled: !_busy,
          applyDefaults: bill?['id'] == null,
          alignEnd: true,
          showPreview: false,
          onChanged: (selection) => _marks = selection,
        ),
        const SizedBox(height: 8),
        _billDates(),
        _remindAccountFields(),
        const SizedBox(height: 8),
        CurrencyFields(
          draft: _billCurrency,
          enabled: !_busy,
          onChanged: () => setState(() {}),
        ),
      ],
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxWidth < 640) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Align(
                alignment: Alignment.centerRight,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 280),
                  child: meta,
                ),
              ),
              const SizedBox(height: 8),
              details,
            ],
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(child: details),
            const SizedBox(width: 16),
            SizedBox(width: 280, child: meta),
          ],
        );
      },
    );
  }

  String _accountName(Object? id) {
    for (final account in _accounts) {
      if (account.id == id) {
        return account.name;
      }
    }
    return '';
  }

  String _taxName(Object? id) {
    for (final tax in _taxes) {
      if (tax['id'] == id) {
        return '${tax['name'] ?? tax['code'] ?? ''}';
      }
    }
    return '';
  }

  void _payBill(Map<String, dynamic> bill) {
    final nav = ZoomNav.maybeOf(context);
    final supplier = bill['organization_id'] as String?;
    if (nav != null) {
      nav.open('supplier-payments', ZoomOpenArgs(partyId: supplier));
      return;
    }
    setState(() {
      _area = 'payments';
      _supplierId = supplier;
      _openBill = null;
      _chooseBill(bill['id'] as String?);
    });
  }

  Widget _postedBillPage(Map<String, dynamic> bill) {
    final id = bill['id'] as String?;
    final number = _billNumber(bill);
    final state = '${bill['state'] ?? ''}';
    final bucket = _billBucket(bill);
    final journal = '${bill['journal_reference'] ?? ''}'.trim();
    final lines = [
      for (final line in bill['lines'] as List<dynamic>? ?? const [])
        if (line is Map<String, dynamic>) line,
    ];
    final crumbs =
        ZoomNav.maybeOf(context)?.crumbs(record: number, onBack: _leaveBill) ??
        [ZoomCrumb('Back to bills', onTap: _leaveBill), ZoomCrumb(number)];
    return ZoomRecordForm(
      key: ValueKey('bill-record-$id'),
      crumbs: crumbs,
      kind: 'Supplier bill',
      title: number,
      titleTag: _billOverdue(bill)
          ? const ZoomStatusTag('Overdue', tone: ZoomTone.danger)
          : null,
      statusBar: ZoomStatusBar(
        states: const [
          ZoomWorkflowState('draft', 'Draft'),
          ZoomWorkflowState('posted', 'Posted'),
          ZoomWorkflowState('paid', 'Paid'),
        ],
        current: bucket == 'paid' ? 'paid' : state,
        outside: state == 'cancelled'
            ? const ZoomWorkflowState('cancelled', 'Cancelled')
            : null,
      ),
      actions: [
        if (_canWrite && bucket == 'open')
          ZoomPrimaryButton(
            key: const Key('bill-register-payment'),
            label: 'Register payment',
            onPressed: _busy ? null : () => _payBill(bill),
          ),
        if (id != null) ...[
          ZoomOutlineButton(
            label: 'Download PDF',
            onPressed: _busy ? null : () => _downloadBill(bill),
          ),
          ZoomOutlineButton(
            label: 'WhatsApp / Share',
            onPressed: _busy ? null : () => _shareBill(bill),
          ),
          if (_canWrite && state == 'posted')
            ZoomDangerButton(
              key: const Key('posted-bill-delete'),
              label: 'Delete',
              onPressed: _busy ? null : () => _deletePostedBill(bill),
            ),
        ],
      ],
      panel: id == null
          ? null
          : RecordPanel(
              api: _records,
              token: widget.token,
              companyId: widget.companyId,
              kind: 'supplier_bill',
              recordId: id,
              canWrite: _canWrite,
              canViewHistory: _canWrite,
              attachments: _files('supplier-bills', id),
            ),
      children: [
        ZoomTwoColumns(
          left: ZoomFieldGroup(
            fields: [
              ZoomField.text('Supplier', '${bill['supplier_name'] ?? ''}'),
              ZoomField.text(
                'Supplier invoice',
                '${bill['supplier_document_number'] ?? ''}'.trim(),
              ),
              ZoomField.text(
                'Description',
                '${bill['description'] ?? ''}'.trim(),
              ),
            ],
          ),
          right: ZoomFieldGroup(
            fields: [
              ZoomField.text('Bill date', _showDate(bill['bill_date'])),
              ZoomField.text('Supply date', _showDate(bill['supply_date'])),
              ZoomField.text('Due date', _showDate(bill['due_date'])),
              ZoomField.text('Currency', 'BHD'),
              ZoomField.text('Still owed', 'BHD ${bill['outstanding'] ?? ''}'),
            ],
          ),
        ),
        const SizedBox(height: 16),
        if (id != null)
          _rentalFields(
            state: _billRental,
            sourceKind: 'supplier_bill',
            activityId: blankId(bill['activity_id']),
            documentDate: '${bill['bill_date'] ?? ''}',
            sourceId: id,
            enabled: false,
          ),
        ZoomFormTabs(
          key: ValueKey('bill-tabs-$id'),
          tabs: [
            ZoomFormTab(
              'Bill lines',
              (_) => Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ZoomListView<Map<String, dynamic>>(
                    key: const Key('bill-lines'),
                    columns: [
                      ZoomColumn(
                        id: 'description',
                        label: 'Description',
                        text: (line) => '${line['description'] ?? ''}',
                        width: 220,
                        flex: 3,
                      ),
                      ZoomColumn(
                        id: 'account',
                        label: 'Account',
                        text: (line) => _accountName(line['account_id']),
                        width: 180,
                        flex: 2,
                      ),
                      ZoomColumn(
                        id: 'quantity',
                        label: 'Quantity',
                        text: (line) => '${line['quantity'] ?? ''}',
                        numeric: true,
                        width: 90,
                      ),
                      ZoomColumn(
                        id: 'price',
                        label: 'Unit price',
                        text: (line) => '${line['unit_price'] ?? ''}',
                        numeric: true,
                        width: 110,
                      ),
                      ZoomColumn(
                        id: 'tax',
                        label: 'VAT',
                        text: (line) => _taxName(line['tax_code_id']),
                        width: 120,
                      ),
                      ZoomColumn(
                        id: 'total',
                        label: 'Total',
                        text: (line) => '${line['line_total'] ?? ''}',
                        numeric: true,
                        width: 110,
                      ),
                    ],
                    rows: lines,
                    empty: 'No lines.',
                  ),
                  const SizedBox(height: 12),
                  Align(
                    alignment: Alignment.centerRight,
                    child: SizedBox(
                      width: 320,
                      child: ZoomFieldGroup(
                        labelWidth: 140,
                        fields: [
                          ZoomField.text(
                            'Subtotal',
                            'BHD ${bill['subtotal'] ?? ''}',
                          ),
                          ZoomField.text(
                            'VAT',
                            'BHD ${bill['tax_total'] ?? ''}',
                          ),
                          ZoomField.text('Total', 'BHD ${bill['total'] ?? ''}'),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
              count: lines.length,
            ),
            ZoomFormTab(
              'Journal items',
              (_) => JournalItemsView(
                ledger: widget.ledger,
                token: widget.token,
                companyId: widget.companyId,
                journalIds: [
                  if (bill['journal_id'] is String)
                    bill['journal_id'] as String,
                ],
              ),
            ),
            ZoomFormTab(
              'Other info',
              (_) => Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ZoomFieldGroup(
                    fields: [
                      ZoomField.text('Internal bill number', number),
                      ZoomField.text(
                        'Posting journal',
                        journal.isEmpty ? 'Not posted yet' : journal,
                      ),
                      ZoomField.text('Company', widget.companyName),
                    ],
                  ),
                  const SizedBox(height: 16),
                  const Text('Job', style: ZoomType.sectionTitle),
                  const SizedBox(height: 8),
                  JobLinkSection(
                    jobs: _jobs,
                    people: _records,
                    token: widget.token,
                    companyId: widget.companyId,
                    kind: 'supplier_bill',
                    documentId: id,
                    canWrite: _canWrite,
                    onSaved: announceChange,
                  ),
                ],
              ),
            ),
          ],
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
      final opened = _openBill;
      if (opened != null && opened['state'] == 'draft') {
        _fillFromBill(opened);
        _composingBill = true;
      } else {
        _composingBill = false;
      }
    });
  }

  bool get _expenseLocked =>
      !_canWrite ||
      _openExpense?['state'] == 'posted' ||
      (_openExpense != null && !_expenseEditing);

  bool _expenseAccountWasChosen() =>
      _expenseLines.any((line) => line.accountId != null);

  /// A project cost shows the account only when someone chose one, or the
  /// server could not decide it (several running-cost accounts and no
  /// category account).
  bool get _projectExpenseAccountNeeded =>
      _expenseProject != null &&
      (_expenseAccountExplicit ||
          _fieldErrors.keys.any((key) => key.endsWith('.account_id')));

  void _applyProjectExpenseAccount() {
    if (_expenseProject == null || _expenseAccountExplicit) {
      return;
    }
    for (final line in _expenseLines) {
      line.classification = 'expense';
      line.accountId = null;
    }
  }

  bool get _billAccountNeeded =>
      _billProject != null &&
      _classification == 'expense' &&
      (_billAccountExplicit || _fieldErrors.containsKey('lines[0].account_id'));

  void _applyProjectBillAccount() {
    if (_billProject == null ||
        _classification != 'expense' ||
        _billAccountExplicit) {
      return;
    }
    _accountId = null;
  }

  /// The account field is hidden here, so the screen does not pick one. A
  /// blank line account posts to the expense category's account, or to the
  /// company's only running-cost account, by the same server rule that
  /// imports and bills use. An account already on a saved line is kept
  /// unless the category changed in this edit.
  void _prepareExpenseAccounts() {
    _applyPayMethod();
    if (_expenseProject != null) {
      _applyProjectExpenseAccount();
      return;
    }
    final accounts = _accountsFor('expense');
    for (final line in _expenseLines) {
      line.classification = 'expense';
      final keep =
          !_expenseCategoryTouched &&
          accounts.any((account) => account.id == line.accountId);
      if (!keep) {
        line.accountId = null;
      }
    }
  }

  bool _isCashAccount(LedgerAccount account) {
    final name = account.name.toLowerCase();
    return account.code == '1000' || name.contains('cash');
  }

  String? _accountForMethod(String method) {
    final accounts = _moneyAccounts;
    if (accounts.isEmpty) {
      return null;
    }
    if (method == 'cash') {
      for (final account in accounts) {
        if (_isCashAccount(account)) {
          return account.id;
        }
      }
      return accounts.first.id;
    }
    for (final account in accounts) {
      if (!_isCashAccount(account)) {
        return account.id;
      }
    }
    return accounts.first.id;
  }

  void _applyPayMethod() {
    if (_settlement != 'paid') {
      return;
    }
    final accountId = _accountForMethod(_expensePayMethod);
    if (accountId != null) {
      _cashAccountId = accountId;
    }
  }

  void _syncPayMethod() {
    if (_expensePayMethod == 'cheque') {
      return;
    }
    for (final account in _moneyAccounts) {
      if (account.id == _cashAccountId) {
        _expensePayMethod = _isCashAccount(account) ? 'cash' : 'bank';
        return;
      }
    }
  }

  Widget _expensePayMethodField(bool locked) {
    if (_moneyAccounts.isEmpty) {
      return LabeledField(
        fieldKey: _keyFor('cash_account_id'),
        error: _fieldErrors['cash_account_id'],
        child: const Text(
          'Add a bank under Banking. Accounts receivable cannot pay a cost.',
        ),
      );
    }
    const choices = [('bank', 'Bank'), ('cash', 'Cash'), ('cheque', 'Cheque')];
    return LabeledField(
      fieldKey: _keyFor('cash_account_id'),
      error: _fieldErrors['cash_account_id'],
      child: DropdownButtonFormField<String>(
        key: ValueKey('expense-pay-$_expensePayMethod'),
        initialValue: _expensePayMethod,
        isExpanded: true,
        decoration: _field(
          'Payment type',
          invalid: _fieldErrors['cash_account_id'] != null,
        ),
        items: [
          for (final choice in choices)
            DropdownMenuItem(value: choice.$1, child: Text(choice.$2)),
        ],
        onChanged: locked || _busy
            ? null
            : (value) {
                if (value == null) {
                  return;
                }
                setState(() {
                  _expensePayMethod = value;
                  _applyPayMethod();
                  _fieldErrors.remove('cash_account_id');
                });
              },
      ),
    );
  }

  void _setExpenseActivity(String? value) {
    setState(() {
      _expenseActivityId = value;
      _expenseActivityExplicit = true;
      _expenseActivityTouched = true;
      final company = verticalIdForActivity(_activities, value);
      if (company != null) {
        _expenseVerticalCode = verticalById(company).code;
      }
    });
  }

  Widget _rentalFields({
    required RentalCostState state,
    required String sourceKind,
    required String? activityId,
    required String documentDate,
    required String? sourceId,
    required bool enabled,
  }) {
    return RentalCostFields(
      state: state,
      sales: widget.sales,
      token: widget.token,
      companyId: widget.companyId,
      sourceKind: sourceKind,
      activities: _activities,
      activityId: activityId,
      documentDate: documentDate,
      sourceId: sourceId,
      canWrite: _canWrite,
      enabled: enabled,
      onChanged: () => setState(() {}),
    );
  }

  void _setBillActivity(String? value) {
    setState(() {
      _billActivityId = value;
      _billActivityExplicit = true;
      _billActivityTouched = true;
      final company = verticalIdForActivity(_activities, value);
      if (company != null) {
        _companyCode = verticalById(company).code;
      }
    });
  }

  String _activityLabel(String? id) {
    if (id == null) {
      return 'No activity';
    }
    for (final row in _activities) {
      if ('${row['id']}' == id) {
        final name = '${row['name'] ?? ''}'.trim();
        if (name.isNotEmpty) {
          return name;
        }
      }
    }
    return 'Activity';
  }

  String _categoryLabel(String? id) {
    if (id == null) {
      return 'No category';
    }
    for (final row in _expenseCategories) {
      if ('${row['id']}' == id) {
        final name = '${row['name'] ?? ''}'.trim();
        if (name.isNotEmpty) {
          return name;
        }
      }
    }
    return 'Category';
  }

  Widget _activityCategorySection({
    required Key toggleKey,
    required bool open,
    required bool enabled,
    required VoidCallback onToggle,
    required Widget activity,
    required Widget category,
    required String summary,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkWell(
          key: toggleKey,
          onTap: enabled ? onToggle : null,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      open ? Icons.expand_less : Icons.expand_more,
                      size: 20,
                    ),
                    const SizedBox(width: 4),
                    const Expanded(
                      child: Text(
                        'Activity & Category',
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
                if (!open)
                  Padding(
                    padding: const EdgeInsets.only(left: 24),
                    child: Text(summary, style: ZoomType.muted),
                  ),
              ],
            ),
          ),
        ),
        if (open) ...[activity, const SizedBox(height: 8), category],
      ],
    );
  }

  Widget _expenseAccountField(bool locked) {
    final accounts = _accountsFor('expense');
    if (accounts.isEmpty) {
      return LabeledField(
        fieldKey: _keyFor('lines[0].account_id'),
        error: 'No expense accounts available.',
        child: const Text('No expense accounts available.'),
      );
    }
    String? error;
    for (final entry in _fieldErrors.entries) {
      if (entry.key.endsWith('.account_id') && entry.value.isNotEmpty) {
        error = entry.value;
        break;
      }
    }
    final selected = _sharedExpenseAccount();
    final value = accounts.any((account) => account.id == selected)
        ? selected
        : null;
    return LabeledField(
      fieldKey: _keyFor('lines[0].account_id'),
      error: error,
      child: DropdownButtonFormField<String>(
        key: ValueKey('expense-account-$value'),
        initialValue: value,
        isExpanded: true,
        decoration: _field('Expense account', invalid: error != null),
        items: [
          for (final account in accounts)
            DropdownMenuItem(value: account.id, child: Text(account.name)),
        ],
        onChanged: locked || _busy
            ? null
            : (next) => setState(() {
                _expenseAccountExplicit = true;
                for (final line in _expenseLines) {
                  line.accountId = next;
                  line.classification = 'expense';
                }
                _fieldErrors.removeWhere(
                  (key, _) => key.endsWith('.account_id'),
                );
              }),
      ),
    );
  }

  Widget _expensePartyField() {
    if (_expenseProject != null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          LabeledField(
            fieldKey: _keyFor('customer_organization_id'),
            error: _fieldErrors['customer_organization_id'],
            child: PartySearchField(
              key: ValueKey('expense-customer-$_expensePartyEpoch'),
              ledger: widget.ledger,
              token: widget.token,
              companyId: widget.companyId,
              role: 'customer',
              label: 'Customer',
              selectedId: _expenseCustomerId,
              selectedParty: _expenseCustomer,
              allowEmpty: true,
              emptySelectionLabel: 'No customer',
              enabled: !_expenseLocked && !_busy,
              onSelected: _applyProjectCustomer,
            ),
          ),
          const SizedBox(height: 8),
          LabeledField(
            fieldKey: _keyFor('organization_id'),
            error: _fieldErrors['organization_id'],
            child: PartySearchField(
              key: ValueKey('expense-payee-$_expensePartyEpoch'),
              ledger: widget.ledger,
              token: widget.token,
              companyId: widget.companyId,
              role: _settlement == 'employee' ? 'all' : 'supplier',
              label: _settlement == 'employee' ? 'Employee' : 'Payee',
              selectedId: _expensePayeeId,
              selectedParty: _expensePayee,
              allowEmpty: _settlement != 'employee',
              hintText: 'Search suppliers',
              emptySelectionLabel: _settlement == 'employee'
                  ? 'No employee'
                  : 'No payee',
              enabled: !_expenseLocked && !_busy,
              onSelected: (selected) => setState(() {
                _expensePayeeId = selected?['id'] as String?;
                _expensePayee = selected;
                _fieldErrors.remove('organization_id');
              }),
            ),
          ),
        ],
      );
    }
    final party = _expenseCustomer ?? _expensePayee;
    final partyId = _expenseCustomerId ?? _expensePayeeId;
    return LabeledField(
      fieldKey: _keyFor('customer_organization_id'),
      error:
          _fieldErrors['customer_organization_id'] ??
          _fieldErrors['organization_id'],
      child: PartySearchField(
        key: ValueKey('expense-customer-$_expensePartyEpoch'),
        ledger: widget.ledger,
        token: widget.token,
        companyId: widget.companyId,
        role: 'all',
        label: 'Customer',
        selectedId: partyId,
        selectedParty: party,
        allowEmpty: _settlement != 'employee',
        hintText: 'Search customers and suppliers',
        emptySelectionLabel: 'No customer',
        enabled: !_expenseLocked && !_busy,
        onSelected: _applyExpenseCustomer,
      ),
    );
  }

  String? _zeroTaxId() {
    for (final tax in _taxes) {
      final rate = num.tryParse('${tax['rate'] ?? ''}') ?? 0;
      if (rate == 0) {
        return '${tax['id']}';
      }
    }
    return null;
  }

  void _fillMissingExpenseTax() {
    final zero = _zeroTaxId();
    for (final line in _expenseLines) {
      if (line.taxCodeId != null && _taxById(line.taxCodeId) != null) {
        line.recoverable = _expenseRecovers(_taxById(line.taxCodeId));
        continue;
      }
      line.taxCodeId = zero;
      line.recoverable = false;
    }
  }

  List<Map<String, dynamic>> _managedCategories() {
    final rows = [..._expenseCategories];
    rows.sort(
      (a, b) =>
          '${a['name']}'.toLowerCase().compareTo('${b['name']}'.toLowerCase()),
    );
    return rows;
  }

  List<Map<String, dynamic>> _visibleCategories() {
    final ranked = [..._expenseCategories]
      ..sort((a, b) {
        final aAlias = _isCategoryAlias('${a['name']}') ? 1 : 0;
        final bAlias = _isCategoryAlias('${b['name']}') ? 1 : 0;
        return aAlias.compareTo(bAlias);
      });
    final seen = <String>{};
    final rows = <Map<String, dynamic>>[];
    for (final row in ranked) {
      final selected = '${row['id']}' == _expenseCategoryId;
      if (row['active'] == false && !selected) {
        continue;
      }
      if (!seen.add(_categoryKey('${row['name']}'))) {
        continue;
      }
      rows.add(row);
    }
    rows.sort(
      (a, b) =>
          '${a['name']}'.toLowerCase().compareTo('${b['name']}'.toLowerCase()),
    );
    return rows;
  }

  Widget _expenseCategoryField({
    String? value,
    ValueChanged<String?>? onChanged,
    Key searchKey = const Key('expense-category-search'),
    bool enabled = true,
  }) {
    final selected = onChanged == null ? _expenseCategoryId : value;
    final options = [
      for (final row in _visibleCategories())
        (
          id: '${row['id']}',
          label: row['active'] == false
              ? '${row['name']} (archived)'
              : '${row['name']}',
        ),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        LabeledField(
          fieldKey: _keyFor('category_id'),
          error: onChanged == null ? _fieldErrors['category_id'] : null,
          child: _ChoiceSearch(
            fieldKey: searchKey,
            label: 'Expense category',
            options: options,
            value: selected,
            hintText: 'Search categories',
            emptyResults: options.isEmpty
                ? 'No categories are available.'
                : 'No matching category.',
            enabled:
                enabled && !_busy && (onChanged != null || !_expenseLocked),
            emptyLabel: 'No category',
            onChanged: (next) {
              if (onChanged != null) {
                onChanged(next);
                return;
              }
              setState(() {
                _expenseCategoryId = next;
                _expenseCategoryExplicit = true;
                _expenseCategoryTouched = true;
                _fieldErrors.remove('category_id');
              });
            },
          ),
        ),
        Align(
          alignment: Alignment.centerLeft,
          child: ZoomQuietButton(
            label: 'Categories',
            onPressed: _busy || !_canWrite ? null : _editCategories,
          ),
        ),
      ],
    );
  }

  static String _profitSection(String category) => switch (category) {
    'cost_of_sales' => 'direct cost',
    'operating_expense' => 'running cost',
    'other_expense' => 'other cost',
    'finance_cost' => 'finance cost',
    'income_tax' => 'income tax',
    _ => category,
  };

  String _categoryPostsTo(Object? accountId) {
    for (final account in _accountsFor('expense')) {
      if (account.id == accountId) {
        return 'Posts to ${account.name} (${_profitSection(account.reportingCategory)})';
      }
    }
    return 'Posts to the running-cost account';
  }

  Future<void> _editCategories() async {
    final name = TextEditingController();
    String? editingId;
    var active = true;
    // Only an accounting administrator links a category to an account; the
    // link decides the profit and loss line of every expense in it.
    String? postsTo;
    await showDialog<void>(
      context: context,
      builder: (context) {
        return StatefulBuilder(
          builder: (context, setLocal) {
            return AlertDialog(
              title: const Text('Expense categories'),
              content: SizedBox(
                width: 420,
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      TextField(
                        controller: name,
                        decoration: const InputDecoration(labelText: 'Name'),
                      ),
                      if (_canManage) ...[
                        const SizedBox(height: 8),
                        DropdownButtonFormField<String?>(
                          key: ValueKey('category-posts-to-$editingId'),
                          initialValue:
                              _accountsFor('expense')
                                  .any((account) => account.id == postsTo)
                              ? postsTo
                              : null,
                          isExpanded: true,
                          decoration: const InputDecoration(
                            labelText: 'Profit and loss line',
                            helperText: 'Choose a direct-cost account for costs of customer work.',
                          ),
                          items: [
                            const DropdownMenuItem<String?>(
                              value: null,
                              child: Text('Running costs (default)'),
                            ),
                            for (final account in _accountsFor('expense'))
                              DropdownMenuItem<String?>(
                                value: account.id,
                                child: Text(
                                  '${account.name} · ${_profitSection(account.reportingCategory)}',
                                ),
                              ),
                          ],
                          onChanged: (value) => setLocal(() => postsTo = value),
                        ),
                      ],
                      const SizedBox(height: 8),
                      FilledButton(
                        onPressed: () async {
                          final label = name.text.trim();
                          if (label.isEmpty) {
                            return;
                          }
                          try {
                            if (editingId == null) {
                              await widget.sales.command(
                                widget.token,
                                widget.companyId,
                                'expense-categories',
                                {
                                  'name': label,
                                  if (_canManage && postsTo != null)
                                    'default_account_id': postsTo,
                                },
                              );
                            } else {
                              await widget.sales.saveDocument(
                                widget.token,
                                widget.companyId,
                                'expense-categories',
                                {
                                  'name': label,
                                  'active': active,
                                  if (_canManage) 'default_account_id': postsTo,
                                },
                                id: editingId,
                              );
                            }
                            name.clear();
                            editingId = null;
                            active = true;
                            postsTo = null;
                            await _loadCategories();
                            setLocal(() {});
                          } on LedgerException catch (error) {
                            if (context.mounted) {
                              setState(() => _error = error.message);
                            }
                          }
                        },
                        child: Text(
                          editingId == null ? 'Add category' : 'Save',
                        ),
                      ),
                      for (final row in _managedCategories())
                        ListTile(
                          title: Text('${row['name']}'),
                          subtitle: Text(
                            row['active'] == false
                                ? 'Archived'
                                : _categoryPostsTo(row['default_account_id']),
                          ),
                          onTap: () {
                            setLocal(() {
                              editingId = '${row['id']}';
                              name.text = '${row['name']}';
                              active = row['active'] != false;
                              postsTo = blankId(row['default_account_id']);
                            });
                          },
                          trailing: TextButton(
                            onPressed: () async {
                              try {
                                await widget.sales.saveDocument(
                                  widget.token,
                                  widget.companyId,
                                  'expense-categories',
                                  {
                                    'name': '${row['name']}',
                                    'active': row['active'] == false,
                                  },
                                  id: '${row['id']}',
                                );
                                await _loadCategories();
                                setLocal(() {});
                              } on LedgerException catch (error) {
                                if (context.mounted) {
                                  setState(() => _error = error.message);
                                }
                              }
                            },
                            child: Text(
                              row['active'] == false ? 'Restore' : 'Archive',
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('Close'),
                ),
              ],
            );
          },
        );
      },
    );
    name.dispose();
  }

  void _leaveExpense() {
    setState(() {
      _composingExpense = false;
      _openExpense = null;
      _fieldErrors.clear();
      _notice = null;
      _actionError = null;
    });
    _expenseCursors
      ..clear()
      ..add(null);
    _load();
  }

  ListState get _expenseMemory => ListMemoryScope.of(context).of(
    _area == 'activity' ? 'purchases-activity' : 'purchases-expenses',
    newestFirst: 'date',
  );

  Map<String, String> _expenseDateQuery(ListState memory) {
    final from = memory.filters['from'] ?? '';
    final to = memory.filters['to'] ?? '';
    return {if (from.isNotEmpty) 'from': from, if (to.isNotEmpty) 'to': to};
  }

  void _applyExpenseDates() {
    final from = _expenseFrom.text.trim();
    final to = _expenseTo.text.trim();
    if (from.isNotEmpty && dateFromApi(from) == null) {
      setState(
        () => _expenseListError = 'Enter the start date as a real date.',
      );
      return;
    }
    if (to.isNotEmpty && dateFromApi(to) == null) {
      setState(() => _expenseListError = 'Enter the end date as a real date.');
      return;
    }
    final memory = _expenseMemory;
    if (from.isEmpty) {
      memory.filters.remove('from');
    } else {
      memory.filters['from'] = from;
    }
    if (to.isEmpty) {
      memory.filters.remove('to');
    } else {
      memory.filters['to'] = to;
    }
    _restartExpenseList();
  }

  void _clearExpenseDates() {
    _expenseFrom.clear();
    _expenseTo.clear();
    final memory = _expenseMemory;
    memory.filters.remove('from');
    memory.filters.remove('to');
    _restartExpenseList();
  }

  Future<List<Map<String, dynamic>>> _everyExpenseRow() async {
    final memory = _expenseMemory;
    final rows = <Map<String, dynamic>>[];
    final seen = <String>{};
    String? cursor;
    while (rows.length < 10000) {
      final parameters = <String, String>{
        'limit': '100',
        if (memory.search.isNotEmpty) 'search': memory.search,
        if (memory.filters['status'] != null)
          'state': memory.filters['status']!,
        if (_area != 'activity' && _expenseUncategorised)
          'uncategorised': 'true',
        if (_area != 'activity' && _expenseGroupId != null)
          'category_id': _expenseGroupId!,
        if (_expenseDateSortParam() != null) 'sort': _expenseDateSortParam()!,
        ..._expenseDateQuery(memory),
        'cursor': ?cursor,
      };
      final page = await widget.sales.get(
        widget.token,
        'companies/${widget.companyId}/expenses?${Uri(queryParameters: parameters).query}',
      );
      final batch = [
        for (final row in page['expenses'] as List<dynamic>? ?? const [])
          if (row is Map<String, dynamic>) row,
      ];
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

  static const _expenseReportHeaders = [
    'Date',
    'Number',
    'Payee',
    'Category',
    'Status',
    'Total',
    'Open',
  ];

  List<String> _expenseExportRow(Map<String, dynamic> row) {
    final number = '${row['document_number'] ?? ''}'.trim();
    return [
      _showDate(row['expense_date']),
      number.isEmpty ? 'Draft' : number,
      '${row['payee_name'] ?? ''}',
      '${row['category_name'] ?? ''}',
      _expenseStatus(row),
      '${row['total'] ?? ''}',
      '${row['outstanding'] ?? ''}',
    ];
  }

  List<List<String>> _expenseReportRows(List<Map<String, dynamic>> rows) {
    var total = BigInt.zero;
    var open = BigInt.zero;
    final table = <List<String>>[];
    for (final row in rows) {
      total += _amountOf(row['total']);
      open += _amountOf(row['outstanding']);
      table.add(_expenseExportRow(row));
    }
    table.add([
      '',
      '',
      '',
      '',
      'Total of ${rows.length}',
      formatBhd(total),
      formatBhd(open),
    ]);
    return table;
  }

  String _expenseExportDetail() {
    final memory = _expenseMemory;
    final from = memory.filters['from'] ?? '';
    final to = memory.filters['to'] ?? '';
    if (from.isEmpty && to.isEmpty) {
      return 'All expenses';
    }
    return 'From ${from.isEmpty ? '…' : from} to ${to.isEmpty ? '…' : to}';
  }

  Future<void> _downloadExpenseExcel() async {
    await _downloadExpenseTable(kind: 'excel');
  }

  Future<void> _downloadExpenseCsv() async {
    await _downloadExpenseTable(kind: 'csv');
  }

  Future<void> _downloadExpenseReport() async {
    await _downloadExpenseTable(kind: 'report');
  }

  Future<void> _downloadExpenseTable({required String kind}) async {
    if (_busy) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _notice = switch (kind) {
        'csv' => 'Preparing the expense list...',
        'report' => 'Preparing the expense report...',
        _ => 'Preparing the expense spreadsheet...',
      };
    });
    try {
      final rows = sortRowsNewestFirst(
        await _everyExpenseRow(),
        'expense_date',
      );
      if (!mounted) {
        return;
      }
      if (rows.isEmpty) {
        setState(() {
          _busy = false;
          _notice = null;
          _error = 'There are no expenses to download.';
        });
        return;
      }
      final table = _expenseReportRows(rows);
      final saved = switch (kind) {
        'csv' => await saveToDownloads(
          'expenses.csv',
          Uint8List.fromList(
            '${_expenseReportHeaders.join(',')}\n${table.map((row) => row.map(_csvCell).join(',')).join('\n')}\n'
                .codeUnits,
          ),
        ),
        'report' => await saveToDownloads(
          'expenses-report.pdf',
          await buildListReportPdf(
            title: 'Expenses',
            companyName: widget.companyName,
            details: [_expenseExportDetail(), 'Total of ${rows.length}'],
            headers: _expenseReportHeaders,
            rows: table,
            amountFrom: 5,
          ),
        ),
        _ => await saveToDownloads(
          'expenses.xlsx',
          buildReportXlsx(
            sheetName: 'Expenses',
            title: 'Expenses',
            details: [_expenseExportDetail()],
            headers: _expenseReportHeaders,
            amountFrom: 5,
            boldRows: {table.length - 1},
            rows: table,
          ),
        ),
      };
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _notice = '$saved ${rows.length} expenses.';
      });
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _notice = null;
        _error = error.message;
      });
    } catch (_) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _notice = null;
        _error = 'The expense list could not be saved.';
      });
    }
  }

  String _csvCell(String value) {
    final text = value.replaceAll('"', '""');
    return text.contains(',') || text.contains('"') || text.contains('\n')
        ? '"$text"'
        : text;
  }

  Future<void> _downloadExpensePdfs() async {
    if (_busy) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _notice = 'Preparing expense PDFs...';
    });
    try {
      final rows = sortRowsNewestFirst(
        await _everyExpenseRow(),
        'expense_date',
      );
      if (!mounted) {
        return;
      }
      if (rows.isEmpty) {
        setState(() {
          _busy = false;
          _notice = null;
          _error = 'There are no expenses to download.';
        });
        return;
      }
      final logo = await companyLogoPng(
        widget.ledger,
        widget.token,
        widget.companyId,
      );
      final archive = Archive();
      final used = <String>{};
      final failures = <String>[];
      var added = 0;
      for (var index = 0; index < rows.length; index += 1) {
        final row = rows[index];
        final id = '${row['id']}';
        if (index == 0 || index % 10 == 0) {
          setState(() {
            _notice = 'Preparing expense PDF ${index + 1} of ${rows.length}...';
          });
          await Future<void>.delayed(Duration.zero);
        }
        try {
          final document = await widget.sales.document(
            widget.token,
            widget.companyId,
            'expenses',
            id,
            timeout: const Duration(seconds: 30),
          );
          final pdf = await buildExpensePdf(
            document,
            companyName: widget.companyName,
            logoPng: logo,
          );
          final number = '${document['document_number'] ?? ''}'.trim();
          var name = number.isEmpty ? id : number;
          if (!used.add(name)) {
            name = '$name-$id';
          }
          archive.addFile(ArchiveFile('$name.pdf', pdf.length, pdf));
          added += 1;
        } catch (error) {
          failures.add(error is LedgerException ? '$id ${error.message}' : id);
        }
      }
      if (added == 0) {
        throw StateError('none');
      }
      final zip = ZipEncoder().encode(archive);
      final saved = await saveToDownloads(
        'expenses.zip',
        Uint8List.fromList(zip),
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _notice =
            '$saved $added expenses.${failures.isEmpty ? '' : ' ${failures.length} could not be included.'}';
      });
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _notice = null;
        _error = error.message;
      });
    } catch (_) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _notice = null;
        _error = 'The expense PDFs could not be saved.';
      });
    }
  }

  void _restartExpenseList() {
    _expenseCursors
      ..clear()
      ..add(null);
    _loadExpenseList();
  }

  /// Expenses open sorted by expense date, newest first. Null only when no
  /// date column is chosen; the server then lists the newest added first.
  String? _expenseDateSortParam() {
    final column = _expenseMemory.sort;
    if (column == null) {
      return null;
    }
    return _expenseMemory.ascending ? 'expense_date_asc' : 'expense_date';
  }

  void _sortExpensesByDate(String column) {
    final memory = _expenseMemory;
    if (memory.sort == column) {
      memory.ascending = !memory.ascending;
    } else {
      memory.sort = column;
      memory.ascending = false;
    }
    _restartExpenseList();
  }

  Future<void> _loadExpenseList() async {
    if ((_area != 'expenses' && _area != 'activity') || !mounted) {
      return;
    }
    final memory = _expenseMemory;
    final generation = _expenseListGeneration.begin();
    final parameters = <String, String>{
      'limit': '$_expensePageSize',
      if (memory.search.isNotEmpty) 'search': memory.search,
      if (memory.filters['status'] != null) 'state': memory.filters['status']!,
      if (_expenseCursors.last != null) 'cursor': _expenseCursors.last!,
      if (_area != 'activity' && _expenseUncategorised) 'uncategorised': 'true',
      if (_area != 'activity' && _expenseGroupId != null)
        'category_id': _expenseGroupId!,
      if (_expenseDateSortParam() != null) 'sort': _expenseDateSortParam()!,
      ..._expenseDateQuery(memory),
    };
    setState(() {
      _expenseListLoading = true;
      _expenseListError = null;
    });
    try {
      final page = await widget.sales.get(
        widget.token,
        'companies/${widget.companyId}/expenses?${Uri(queryParameters: parameters).query}',
      );
      if (!mounted || !_expenseListGeneration.current(generation)) {
        return;
      }
      setState(() {
        _expensePageData = page;
        _expenses = [
          for (final row in page['expenses'] as List<dynamic>? ?? const [])
            if (row is Map<String, dynamic>) row,
        ];
        _expenseListLoading = false;
      });
    } on LedgerException catch (error) {
      if (!mounted || !_expenseListGeneration.current(generation)) {
        return;
      }
      setState(() {
        _expenseListLoading = false;
        _expenseListError = error.message;
      });
    }
  }

  static const _expenseFilters = [
    ('draft', 'Draft'),
    ('posted', 'Paid'),
    ('cancelled', 'Cancelled'),
  ];

  void _openExpenseGroup(Map<String, dynamic> group) {
    final memory = _expenseMemory;
    memory.search = '';
    memory.filters.remove('status');
    setState(() {
      _expenseUncategorised = group['uncategorised'] == true;
      _expenseGroupId = _expenseUncategorised ? null : '${group['id']}';
      _expenseGroupLabel = '${group['name'] ?? ''}';
    });
    _restartExpenseList();
  }

  void _closeExpenseGroup() {
    setState(() {
      _expenseGroupId = null;
      _expenseUncategorised = false;
      _expenseGroupLabel = '';
      _expenses = const [];
      _expensePageData = const {};
      _expenseListError = null;
    });
  }

  Widget _expenseGroups() {
    final memory = ListMemoryScope.of(context).of('purchases-expense-groups');
    final needle = memory.search.toLowerCase();
    final rows =
        <Map<String, dynamic>>[
          for (final category in _expenseCategories)
            if (category['active'] != false ||
                (int.tryParse('${category['expense_count'] ?? 0}') ?? 0) > 0)
              {
                'id': category['id'],
                'name': '${category['name'] ?? ''}',
                'count': '${category['expense_count'] ?? 0}',
                'total': '${category['expense_total'] ?? '0.000'}',
              },
          if (_uncategorisedExpenseCount > 0)
            {
              'uncategorised': true,
              'name': 'No category',
              'count': '$_uncategorisedExpenseCount',
              'total': _uncategorisedExpenseTotal,
            },
        ].where((row) {
          final name = '${row['name']}'.toLowerCase();
          return needle.isEmpty || name.contains(needle);
        }).toList();
    var combined = BigInt.zero;
    for (final row in rows) {
      combined += _amountOf(row['total']);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ZoomControlPanel(
          crumbs: ZoomNav.maybeOf(context)?.crumbs() ?? const [],
          primaryLabel: _canWrite ? 'New expense' : null,
          primaryKey: const Key('purchases-new-expense'),
          onPrimary: _busy ? null : () => _newExpense(),
          secondaryLabel: _canWrite ? 'Import records' : null,
          secondaryKey: const Key('purchases-import-expenses'),
          onSecondary: _busy || ZoomNav.maybeOf(context) == null
              ? null
              : () => ZoomNav.maybeOf(context)?.open(
                  'import-centre',
                  const ZoomOpenArgs(filters: {'type': 'expenses'}),
                ),
          extraLabel: _canWrite ? 'Categories' : null,
          extraKey: const Key('purchases-expense-categories'),
          onExtra: _busy ? null : _editCategories,
          onRefresh: _busy ? null : _load,
          refreshing: _busy,
          toolbarActions: [
            ZoomActionItem(
              key: const Key('expense-groups-download-excel'),
              label: 'Download Excel',
              onPressed: _busy
                  ? null
                  : () =>
                        _downloadExpenseGroupsTable(rows: rows, kind: 'excel'),
            ),
            ZoomActionItem(
              key: const Key('expense-groups-download-report'),
              label: 'Download report',
              onPressed: _busy
                  ? null
                  : () =>
                        _downloadExpenseGroupsTable(rows: rows, kind: 'report'),
            ),
            ZoomActionItem(
              key: const Key('expense-groups-download-csv'),
              label: 'Download CSV',
              onPressed: _busy
                  ? null
                  : () => _downloadExpenseGroupsTable(rows: rows, kind: 'csv'),
            ),
          ],
          search: ZoomSearchBar(
            text: memory.search,
            hint: 'Search categories',
            onSearch: (text) => setState(() => memory.search = text.trim()),
          ),
        ),
        const SizedBox(height: 12),
        ZoomListView<Map<String, dynamic>>(
          key: const Key('expense-groups'),
          columns: [
            ZoomColumn(
              id: 'name',
              label: 'Categories',
              text: (row) => '${row['name'] ?? ''}',
              flex: 2,
            ),
            ZoomColumn(
              id: 'count',
              label: 'Expenses',
              text: (row) => '${row['count'] ?? ''}',
              numeric: true,
              width: 120,
            ),
            ZoomColumn(
              id: 'total',
              label: 'Total',
              text: (row) => '${row['total'] ?? ''}',
              numeric: true,
              width: 140,
            ),
          ],
          rows: rows,
          rowKey: (row) =>
              row['uncategorised'] == true ? 'none' : '${row['id']}',
          onOpen: _openExpenseGroup,
          empty: needle.isEmpty ? 'No categories yet.' : 'No categories match.',
          emptyHint: needle.isEmpty
              ? 'Categories such as Batelco and LMRA collect the expenses of that kind.'
              : 'Clear the search to see every category.',
          totals: rows.isEmpty ? const {} : {'total': formatBhd(combined)},
          totalsLabel: 'Grand total',
        ),
      ],
    );
  }

  Future<void> _downloadExpenseGroupsTable({
    required List<Map<String, dynamic>> rows,
    required String kind,
  }) async {
    if (_busy) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _notice = switch (kind) {
        'csv' => 'Preparing the category list...',
        'report' => 'Preparing the category report...',
        _ => 'Preparing the category spreadsheet...',
      };
    });
    try {
      if (rows.isEmpty) {
        setState(() {
          _busy = false;
          _notice = null;
          _error = 'There are no categories to download.';
        });
        return;
      }
      var combined = BigInt.zero;
      final table = <List<String>>[];
      for (final row in rows) {
        combined += _amountOf(row['total']);
        table.add([
          '${row['name'] ?? ''}',
          '${row['count'] ?? ''}',
          '${row['total'] ?? ''}',
        ]);
      }
      table.add(['Grand total', '', formatBhd(combined)]);
      const headers = ['Categories', 'Expenses', 'Total'];
      final saved = switch (kind) {
        'csv' => await saveToDownloads(
          'expense-categories.csv',
          Uint8List.fromList(
            '${headers.join(',')}\n${table.map((row) => row.map(_csvCell).join(',')).join('\n')}\n'
                .codeUnits,
          ),
        ),
        'report' => await saveToDownloads(
          'expense-categories-report.pdf',
          await buildListReportPdf(
            title: 'Expense categories',
            companyName: widget.companyName,
            details: ['Grand total of ${rows.length} categories'],
            headers: headers,
            rows: table,
            amountFrom: 2,
          ),
        ),
        _ => await saveToDownloads(
          'expense-categories.xlsx',
          buildReportXlsx(
            sheetName: 'Categories',
            title: 'Expense categories',
            details: const ['By category'],
            headers: headers,
            amountFrom: 2,
            boldRows: {table.length - 1},
            rows: table,
          ),
        ),
      };
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _notice = '$saved ${rows.length} categories.';
      });
    } catch (_) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _notice = null;
        _error = 'The category list could not be saved.';
      });
    }
  }

  String _expenseStatus(Map<String, dynamic> row) {
    final state = '${row['state'] ?? ''}';
    if (state == 'posted' &&
        row['settlement'] == 'employee' &&
        _amountOf(row['outstanding']) > BigInt.zero) {
      return 'Owed';
    }
    if (state == 'posted') {
      return 'Paid';
    }
    return zoomStateLabel(state);
  }

  Widget _expenseList() {
    final memory = _expenseMemory;
    final status = memory.filters['status'];
    final from = memory.filters['from'];
    final to = memory.filters['to'];
    final rows = _expenses;
    final page = _expensePageData;
    final searching =
        memory.search.isNotEmpty ||
        status != null ||
        from != null ||
        to != null;
    final total = page['total_count'] is int
        ? page['total_count'] as int
        : int.tryParse('${page['total_count'] ?? ''}');
    final first = rows.isEmpty
        ? 0
        : (_expenseCursors.length - 1) * _expensePageSize + 1;
    final next = page['next_cursor'];
    void setStatus(String? value) {
      if (value == null) {
        memory.filters.remove('status');
      } else {
        memory.filters['status'] = value;
      }
      _restartExpenseList();
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ZoomControlPanel(
          crumbs: _area == 'activity'
              ? (ZoomNav.maybeOf(context)?.crumbs() ??
                    const [ZoomCrumb('Expense activity')])
              : ZoomNav.maybeOf(context)?.crumbs(
                      record: _expenseGroupLabel.isEmpty
                          ? null
                          : _expenseGroupLabel,
                      onBack: _closeExpenseGroup,
                    ) ??
                    [
                      ZoomCrumb('Expenses', onTap: _closeExpenseGroup),
                      if (_expenseGroupLabel.isNotEmpty)
                        ZoomCrumb(_expenseGroupLabel),
                    ],
          primaryLabel: _canWrite ? 'New expense' : null,
          primaryKey: const Key('purchases-new-expense'),
          onPrimary: _busy
              ? null
              : () => _newExpense(categoryId: _expenseGroupId),
          secondaryLabel: _canWrite ? 'Import records' : null,
          secondaryKey: const Key('purchases-import-expenses'),
          onSecondary: _busy || ZoomNav.maybeOf(context) == null
              ? null
              : () => ZoomNav.maybeOf(context)?.open(
                  'import-centre',
                  const ZoomOpenArgs(filters: {'type': 'expenses'}),
                ),
          onRefresh: _busy || _expenseListLoading
              ? null
              : () {
                  _load();
                },
          refreshing: _busy || _expenseListLoading,
          toolbarActions: [
            ZoomActionItem(
              key: const Key('expenses-download-pdf'),
              label: 'Download PDFs',
              onPressed: _busy ? null : _downloadExpensePdfs,
            ),
            ZoomActionItem(
              key: const Key('expenses-download-excel'),
              label: 'Download Excel',
              onPressed: _busy ? null : _downloadExpenseExcel,
            ),
            ZoomActionItem(
              key: const Key('expenses-download-report'),
              label: 'Download report',
              onPressed: _busy ? null : _downloadExpenseReport,
            ),
            ZoomActionItem(
              key: const Key('expenses-download-csv'),
              label: 'Download CSV',
              onPressed: _busy ? null : _downloadExpenseCsv,
            ),
          ],
          pager: ZoomPager(
            first: first,
            last: rows.isEmpty ? 0 : first + rows.length - 1,
            total: total,
            onPrevious: _expenseCursors.length > 1 && !_expenseListLoading
                ? () {
                    _expenseCursors.removeLast();
                    _loadExpenseList();
                  }
                : null,
            onNext: next is String && !_expenseListLoading
                ? () {
                    _expenseCursors.add(next);
                    _loadExpenseList();
                  }
                : null,
          ),
          search: ZoomSearchBar(
            text: memory.search,
            hint: 'Search number, payee, category, or reference',
            facets: [
              if (status != null)
                ZoomFacet(
                  label: 'Status',
                  value: _expenseFilters
                      .firstWhere(
                        (option) => option.$1 == status,
                        orElse: () => ('', status),
                      )
                      .$2,
                  onRemove: () => setStatus(null),
                ),
              if (from != null || to != null)
                ZoomFacet(
                  label: 'Dates',
                  value: '${from ?? '…'} to ${to ?? '…'}',
                  onRemove: _clearExpenseDates,
                ),
            ],
            filters: [
              for (final option in _expenseFilters)
                ZoomMenuOption(
                  id: option.$1,
                  label: option.$2,
                  selected: option.$1 == status,
                  group: 'Status',
                ),
            ],
            onFilter: (id) => setStatus(id == status ? null : id),
            onSearch: (text) {
              memory.search = text.trim();
              _restartExpenseList();
            },
          ),
        ),
        const SizedBox(height: 12),
        AccountingDateRange(
          from: _expenseFrom,
          to: _expenseTo,
          enabled: !_busy && !_expenseListLoading,
          startLabel: 'From',
          endLabel: 'To',
          onPreset: (_) => _applyExpenseDates(),
        ),
        const SizedBox(height: 8),
        Align(
          alignment: Alignment.centerLeft,
          child: ZoomOutlineButton(
            key: const Key('expenses-apply-dates'),
            label: 'Apply dates',
            onPressed: _busy || _expenseListLoading ? null : _applyExpenseDates,
          ),
        ),
        const SizedBox(height: 12),
        ZoomListView<Map<String, dynamic>>(
          key: const Key('expenses-list'),
          columns: [
            ZoomColumn(
              id: 'date',
              label: 'Date',
              text: (row) => _showDate(row['expense_date']),
              width: 110,
              sortable: true,
            ),
            ZoomColumn(
              id: 'number',
              label: 'Number',
              text: (row) {
                final number = '${row['document_number'] ?? ''}'.trim();
                return number.isEmpty ? 'Draft' : number;
              },
              width: 160,
            ),
            ZoomColumn(
              id: 'payee',
              label: 'Payee',
              text: (row) => '${row['payee_name'] ?? ''}',
              width: 180,
              flex: 2,
            ),
            ZoomColumn(
              id: 'category',
              label: 'Category',
              text: (row) => '${row['category_name'] ?? ''}',
              width: 160,
            ),
            ZoomColumn(
              id: 'status',
              label: 'Status',
              text: _expenseStatus,
              build: (row) => ZoomStatusTag(
                _expenseStatus(row),
                tone: zoomStateTone('${row['state'] ?? ''}'),
              ),
              width: 120,
            ),
            ZoomColumn(
              id: 'total',
              label: 'Total',
              text: (row) => '${row['total'] ?? ''}',
              numeric: true,
              width: 120,
            ),
            ZoomColumn(
              id: 'open',
              label: 'Open',
              text: (row) => '${row['outstanding'] ?? ''}',
              numeric: true,
              width: 120,
            ),
          ],
          rows: rows,
          rowKey: (row) => '${row['id']}',
          onOpen: (row) {
            final id = row['id'];
            if (id is String) {
              _openExpenseDocument(id);
            }
          },
          loading: _expenseListLoading && rows.isEmpty,
          error: _expenseListError,
          onRetry: _loadExpenseList,
          empty: searching ? 'No expenses match.' : 'No expenses yet.',
          emptyHint: searching
              ? 'Clear the search or filter to see every expense.'
              : 'New expense opens a blank expense.',
          sortColumn: memory.sort,
          ascending: memory.ascending,
          onSort: _sortExpensesByDate,
          totals: {
            if (page['total_amount'] != null)
              'total': '${page['total_amount']}',
            if (page['total_outstanding'] != null)
              'open': '${page['total_outstanding']}',
          },
          totalsLabel: total == null ? 'Total' : 'Total of $total',
          selected: _selectedExpenses,
          onSelectionChanged: (next) => setState(() {
            _selectedExpenses
              ..clear()
              ..addAll(next);
          }),
          bulkActions: _canWrite
              ? [
                  ZoomBulkAction(
                    'Review removal',
                    (keys) => _askRemoval('direct_expense', keys.toList()),
                  ),
                ]
              : const [],
          rowActions: _canWrite
              ? (row) => [
                  ZoomRowAction(
                    label: row['state'] == 'draft'
                        ? 'Delete draft'
                        : 'Reverse expense',
                    onSelected: () =>
                        _askRemoval('direct_expense', ['${row['id']}']),
                  ),
                ]
              : null,
        ),
      ],
    );
  }

  Widget _expensePage() {
    final locked = _expenseLocked;
    final posted = _openExpense?['state'] == 'posted';
    final reviewing = _openExpense != null && !_expenseEditing;
    final savedId = _openExpense?['id'];
    return Material(
      color: const Color(0xFFF7F8FA),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
        side: const BorderSide(color: ZoomColors.line),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: _busy ? null : _leaveExpense,
                child: const Text('Back to expenses'),
              ),
            ),
            Row(
              children: [
                const Text('Expense', style: ZoomType.sectionTitle),
                if (_openExpense != null) ...[
                  const SizedBox(width: 8),
                  ZoomStatusTag(
                    _expenseStatus(_openExpense!),
                    tone: zoomStateTone('${_openExpense!['state'] ?? ''}'),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 8),
            if (_expenseProject == null) ...[
              ActivityMenu(
                activities: _activities,
                activityId: _expenseActivityId,
                enabled: !locked && !_busy,
                onChanged: _setExpenseActivity,
              ),
              const SizedBox(height: 8),
            ],
            _expensePartyField(),
            _expenseProjectField(locked),
            if (_expenseProject != null) ...[
              const SizedBox(height: 8),
              _activityCategorySection(
                toggleKey: const Key('expense-activity-category'),
                open: _expenseActivityOpen,
                enabled: !locked && !_busy,
                onToggle: () => setState(
                  () => _expenseActivityOpen = !_expenseActivityOpen,
                ),
                summary:
                    '${_activityLabel(_expenseActivityId)} · ${_categoryLabel(_expenseCategoryId)}',
                activity: ActivityMenu(
                  activities: _activities,
                  activityId: _expenseActivityId,
                  enabled: !locked && !_busy,
                  onChanged: _setExpenseActivity,
                ),
                category: _expenseCategoryField(),
              ),
              if (_projectExpenseAccountNeeded) ...[
                const SizedBox(height: 8),
                _expenseAccountField(locked),
              ],
            ],
            _rentalFields(
              state: _expenseRental,
              sourceKind: 'direct_expense',
              activityId: _expenseActivityId,
              documentDate: _expenseDate.text,
              sourceId: _openExpense?['id'] as String?,
              enabled: !locked && !_busy,
            ),
            const SizedBox(height: 8),
            LayoutBuilder(
              builder: (context, constraints) {
                final category = _expenseProject == null
                    ? _expenseCategoryField()
                    : null;
                final number = _expenseNumberField();
                final date = Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    AccountingDateField(
                      controller: _expenseDate,
                      label: 'Date',
                      enabled: !locked && !_busy,
                      error: _fieldErrors['expense_date'],
                      onEdited: () => _clearField('expense_date'),
                    ),
                    const SizedBox(height: 8),
                    CurrencyFields(
                      draft: _expenseCurrency,
                      enabled: !locked && !_busy,
                      includeSettlement: true,
                      onChanged: () => setState(() {}),
                    ),
                  ],
                );
                if (constraints.maxWidth < 760) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (category != null) ...[
                        category,
                        const SizedBox(height: 8),
                      ],
                      number,
                      const SizedBox(height: 8),
                      date,
                    ],
                  );
                }
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (category != null) ...[
                      Expanded(flex: 2, child: category),
                      const Spacer(),
                    ] else
                      const Spacer(),
                    SizedBox(width: 180, child: number),
                    const SizedBox(width: 12),
                    SizedBox(width: 170, child: date),
                  ],
                );
              },
            ),
            const SizedBox(height: 12),
            _expenseSheet(locked),
            _remindAccountFields(),
            _expenseTotals(),
            const SizedBox(height: 12),
            if (_settlement == 'paid') _expensePayMethodField(locked),
            const SizedBox(height: 8),
            _expenseDescriptionAndFiles(locked),
            if (posted && _settlement == 'employee')
              _expenseAmountRow(
                'Still owed',
                '${_openExpense?['outstanding'] ?? ''}',
              ),
            if (savedId is String)
              Align(
                alignment: Alignment.centerLeft,
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    if (posted && _canWrite)
                      ZoomOutlineButton(
                        key: const Key('expense-reverse'),
                        label: 'Reverse expense',
                        onPressed: _busy
                            ? null
                            : () => _askRemoval('direct_expense', [savedId]),
                      ),
                    if (!posted && _canWrite && reviewing)
                      ZoomPrimaryButton(
                        key: const Key('expense-issue'),
                        label: 'Issue',
                        onPressed: _busy ? null : _postExpense,
                      ),
                    if (!posted && _canWrite && reviewing)
                      ZoomOutlineButton(
                        key: const Key('expense-edit'),
                        label: 'Edit',
                        onPressed: _busy
                            ? null
                            : () => setState(() => _expenseEditing = true),
                      ),
                    ZoomOutlineButton(
                      label: 'Download PDF',
                      onPressed: _busy ? null : _downloadExpensePdf,
                    ),
                    ZoomOutlineButton(
                      key: const Key('expense-share'),
                      label: 'WhatsApp / Share',
                      onPressed: _busy ? null : _shareExpense,
                    ),
                    if (_canWrite && !posted && reviewing)
                      ZoomDangerButton(
                        key: const Key('expense-delete'),
                        label: 'Delete',
                        onPressed: _busy ? null : _deleteExpense,
                      ),
                  ],
                ),
              ),
            if (!posted && !reviewing)
              Align(
                alignment: Alignment.centerRight,
                child: ZoomButtonRow(
                  children: [
                    if (_canWrite)
                      ZoomDangerButton(
                        key: const Key('expense-delete-form'),
                        label: 'Delete',
                        onPressed: _busy || locked ? null : _deleteExpense,
                      ),
                    ZoomOutlineButton(
                      label: 'Save draft',
                      onPressed: _busy || locked
                          ? null
                          : () {
                              _saveExpenseDraft();
                            },
                    ),
                    ZoomPrimaryButton(
                      key: const Key('expense-issue'),
                      label: 'Issue',
                      onPressed: _busy || locked
                          ? null
                          : () {
                              _postExpense();
                            },
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  String? _sharedExpenseAccount() {
    String? account;
    for (final line in _expenseLines) {
      if (line.accountId == null) {
        continue;
      }
      account ??= line.accountId;
      if (account != line.accountId) {
        return null;
      }
    }
    return account;
  }

  void _applyProjectCustomer(Map<String, dynamic>? selected) {
    final id = selected?['id'] as String?;
    final drop = !projectCustomerMatches(_expenseProject, id);
    setState(() {
      _expenseCustomerId = id;
      _expenseCustomer = selected;
      _fieldErrors.remove('customer_organization_id');
      if (drop) {
        _expenseProject = null;
        _expenseJobId = null;
        _expenseProjectHint = null;
      }
    });
  }

  void _applyExpenseCustomer(Map<String, dynamic>? selected) {
    final customer = selected?['is_customer'] == true;
    final supplier = selected?['is_supplier'] == true;
    final id = selected?['id'] as String?;
    final customerId = customer ? id : null;
    final drop = !projectCustomerMatches(_expenseProject, customerId);
    final lookup = ++_expenseProjectLookup;
    setState(() {
      _expenseCustomerId = customerId;
      _expenseCustomer = customer ? selected : null;
      _expensePayeeId = supplier ? id : null;
      _expensePayee = supplier ? selected : null;
      _offerExpenseProjects = false;
      _fieldErrors.remove('customer_organization_id');
      _fieldErrors.remove('organization_id');
      if (drop) {
        _expenseProject = null;
        _expenseJobId = null;
        _expenseProjectHint = customerId == null
            ? null
            : 'Choose a project for this customer';
      }
    });
    if (customerId != null && customerId.isNotEmpty) {
      _chooseExpenseProject(customerId, lookup);
    }
  }

  /// One project is selected. Several stay listed. Expense lines are not touched.
  Future<void> _chooseExpenseProject(String customerId, int lookup) async {
    try {
      final page = await _jobs.jobs(
        widget.token,
        widget.companyId,
        organizationId: customerId,
        stage: 'all',
      );
      if (!mounted ||
          lookup != _expenseProjectLookup ||
          _expenseCustomerId != customerId) {
        return;
      }
      final projects = [
        for (final job in JobsApi.rows(page['jobs']))
          if (job['stage'] != 'cancelled') job,
      ];
      if (projects.length == 1 && _expenseProject == null) {
        _selectExpenseProject(projects.first);
        return;
      }
      if (projects.length > 1 && _expenseProject == null) {
        setState(() {
          _offerExpenseProjects = true;
          _expenseProjectHint = 'Choose a project for this customer';
        });
      }
    } on LedgerException {
      // The customer stays selected. The project field can still be searched.
    }
  }

  void _selectExpenseProject(Map<String, dynamic>? project) {
    final owner = '${project?['organization_id'] ?? ''}'.trim();
    final verticalCode = '${project?['vertical_code'] ?? ''}'.trim();
    setState(() {
      _expenseProject = project;
      final id = project?['id'];
      _expenseJobId = id == null ? null : '$id';
      _offerExpenseProjects = false;
      _expenseProjectHint = null;
      _fieldErrors.remove('job_id');
      if (project != null && owner.isNotEmpty) {
        _expenseCustomerId = owner;
        _expenseCustomer = {
          'id': owner,
          'name': '${project['customer_name'] ?? ''}',
          'is_customer': true,
        };
        _expensePartyEpoch++;
      }
      if (project != null) {
        _expenseActivityId = projectSuppliedValue(
          explicit: _expenseActivityExplicit,
          current: _expenseActivityId,
          projectDefault: blankId(project['default_activity_id']),
        );
        _expenseCategoryId = projectSuppliedValue(
          explicit: _expenseCategoryExplicit,
          current: _expenseCategoryId,
          projectDefault: blankId(project['default_expense_category_id']),
        );
        if (_openExpense == null) {
          _expenseActivityOpen = false;
        }
        _applyProjectExpenseAccount();
      }
      if (verticalCode.isNotEmpty &&
          project != null &&
          widget.sales.scope.verticalId == null) {
        _expenseVerticalCode = verticalCode;
      }
    });
  }

  Future<void> _hydrateBillJob(String? jobId) async {
    if (jobId == null) {
      return;
    }
    try {
      final detail = await _jobs.job(widget.token, widget.companyId, jobId);
      if (!mounted) {
        return;
      }
      final loaded = detail['job'];
      final job = loaded is Map ? Map<String, dynamic>.from(loaded) : null;
      setState(() {
        if (job == null) {
          return;
        }
        _billProject = {
          'job': job,
          'customer_organization_id': job['organization_id'],
          'customer_name': '${job['customer_name'] ?? ''}',
        };
        if (!_billActivityTouched) {
          _billActivityExplicit = projectValueWasChosen(
            _billActivityId,
            blankId(job['default_activity_id']),
          );
        }
        if (!_billCategoryTouched) {
          _billCategoryExplicit = projectValueWasChosen(
            _billCategoryId,
            blankId(job['default_expense_category_id']),
          );
        }
        if (_billActivityId != null || _billCategoryId != null) {
          _billActivityOpen = true;
        }
        _billAccountExplicit = _accountId != null;
      });
    } on LedgerException {
      // Keep the compact project fallback already hydrated from the bill.
    }
  }

  Future<void> _createBillProject() async {
    final created = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (context) => JobEditDialog(
        jobs: _jobs,
        records: _records,
        ledger: widget.ledger,
        token: widget.token,
        companyId: widget.companyId,
        label: 'project',
        initial: {
          'stage': 'in_progress',
          if (_companyCode.isNotEmpty) 'vertical_code': _companyCode,
          'group_numbering': _companyCode == 'ZGC',
        },
      ),
    );
    if (created == null || created['id'] == null || !mounted) {
      return;
    }
    _selectBillProject(created);
  }

  void _selectBillProject(
    Map<String, dynamic>? project, {
    Object? customerId,
    String? customerName,
  }) {
    setState(() {
      if (project == null) {
        _billProject = null;
        return;
      }
      final owner = blankId(project['organization_id']) ?? blankId(customerId);
      _billProject = {
        'job': project,
        'customer_organization_id': owner,
        'customer_name': customerName ?? '${project['customer_name'] ?? ''}',
      };
      _billActivityId = projectSuppliedValue(
        explicit: _billActivityExplicit,
        current: _billActivityId,
        projectDefault: blankId(project['default_activity_id']),
      );
      _billCategoryId = projectSuppliedValue(
        explicit: _billCategoryExplicit,
        current: _billCategoryId,
        projectDefault: blankId(project['default_expense_category_id']),
      );
      if (_openBill == null) {
        _billActivityOpen = false;
      }
      _applyProjectBillAccount();
      final verticalCode = '${project['vertical_code'] ?? ''}'.trim();
      if (verticalCode.isNotEmpty && widget.sales.scope.verticalId == null) {
        _companyCode = verticalCode;
      }
    });
  }

  Future<void> _hydrateExpenseProject(String id, int lookup) async {
    try {
      final detail = await _jobs.job(widget.token, widget.companyId, id);
      if (!mounted || lookup != _expenseProjectLookup || _expenseJobId != id) {
        return;
      }
      final loaded = detail['job'];
      final job = loaded is Map ? Map<String, dynamic>.from(loaded) : null;
      setState(() {
        _expenseProject = job;
        if (job != null && !_expenseActivityTouched) {
          _expenseActivityExplicit = projectValueWasChosen(
            _expenseActivityId,
            blankId(job['default_activity_id']),
          );
        }
        if (job != null && !_expenseCategoryTouched) {
          _expenseCategoryExplicit = projectValueWasChosen(
            _expenseCategoryId,
            blankId(job['default_expense_category_id']),
          );
        }
        if (_expenseActivityId != null || _expenseCategoryId != null) {
          _expenseActivityOpen = true;
        }
        _expenseAccountExplicit = _expenseAccountWasChosen();
      });
    } on LedgerException {
      if (!mounted || lookup != _expenseProjectLookup) {
        return;
      }
    }
  }

  Future<void> _createExpenseProject() async {
    final code = _expenseVerticalCode;
    final cr = '${_expenseCustomer?['cr_number'] ?? ''}'.trim();
    final created = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (context) => JobEditDialog(
        jobs: _jobs,
        records: _records,
        ledger: widget.ledger,
        token: widget.token,
        companyId: widget.companyId,
        label: 'project',
        initial: {
          'organization_id': _expenseCustomerId,
          'stage': 'in_progress',
          if (code != null && code.isNotEmpty) 'vertical_code': code,
          'group_numbering': code == 'ZGC',
          if (cr.isNotEmpty) 'cr_number': cr,
        },
      ),
    );
    if (created == null || created['id'] == null || !mounted) {
      return;
    }
    _selectExpenseProject(created);
    final number = '${created['code'] ?? ''}'.trim();
    final name = '${created['name'] ?? ''}'.trim();
    setState(() {
      _notice = number.isEmpty
          ? 'Project assigned.'
          : 'Project $number${name.isEmpty ? '' : ' · $name'} assigned.';
    });
  }

  Widget _expenseProjectField(bool locked) {
    final project = _expenseProject;
    final noCustomer =
        project != null && '${project['organization_id'] ?? ''}'.trim().isEmpty;
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          partyField(
            field: ProjectSearchField(
              jobs: _jobs,
              token: widget.token,
              companyId: widget.companyId,
              selected: project,
              organizationId: _expenseCustomerId,
              helperText: _expenseProjectHint,
              expanded: _offerExpenseProjects,
              enabled: !locked && !_busy && _canWrite,
              onSelected: _selectExpenseProject,
            ),
            canAdd: !locked && _canWrite,
            label: 'Project',
            onAdd: _busy ? null : _createExpenseProject,
          ),
          if (noCustomer)
            const Padding(
              padding: EdgeInsets.only(top: 4),
              child: Text(
                'This project has no customer. Choose a customer for the expense. Editing the project is what changes its own customer.',
                style: ZoomType.muted,
              ),
            ),
        ],
      ),
    );
  }

  Widget _expenseSheet(bool locked) {
    final phone = zoomPhone(context);
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: ZoomColors.surface,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: ZoomColors.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!phone) const _ExpenseLineHeader(),
          for (var index = 0; index < _expenseLines.length; index++)
            _expenseRow(index, locked),
          if (!locked)
            Align(
              alignment: Alignment.centerLeft,
              child: ZoomPlusButton(
                onPressed: _busy || _expenseLines.length >= 40
                    ? null
                    : () {
                        final line = _ExpenseLine();
                        line.accountId = _sharedExpenseAccount();
                        final previous = _expenseLines.isEmpty
                            ? null
                            : _expenseLines.last.taxCodeId;
                        line.taxCodeId = previous ?? _zeroTaxId();
                        line.recoverable = _expenseRecovers(
                          _taxById(line.taxCodeId),
                        );
                        setState(() {
                          _expenseLines.add(line);
                          _expenseTotalsFromServer = false;
                        });
                      },
              ),
            ),
        ],
      ),
    );
  }

  Widget _expenseRow(int index, bool locked) {
    final line = _expenseLines[index];
    final priced = _pricedExpenseLine(line);
    void edited() {
      _expenseTotalsFromServer = false;
      setState(() {});
    }

    Widget box(
      String field,
      TextEditingController controller,
      String hint, {
      bool numeric = false,
      bool money = false,
    }) {
      final error = _fieldErrors['lines[$index].$field'];
      return KeyedSubtree(
        key: _keyFor('lines[$index].$field'),
        child: TextField(
          controller: controller,
          enabled: !locked,
          inputFormatters: money ? amountInputFormatters : null,
          textAlign: numeric ? TextAlign.right : TextAlign.start,
          decoration: _field(hint, invalid: error != null).copyWith(
            labelText: null,
            hintText: hint,
            floatingLabelBehavior: FloatingLabelBehavior.never,
          ),
          onChanged: (_) {
            _clearField('lines[$index].$field');
            edited();
          },
        ),
      );
    }

    final number = SizedBox(
      width: 36,
      child: Text('${line.lineNumber ?? index + 1}', style: ZoomType.tableCell),
    );
    final item = box('description', line.description, 'Item');
    final quantity = box('quantity', line.quantity, 'Qty', numeric: true);
    final price = box(
      'unit_price',
      line.price,
      'Price',
      numeric: true,
      money: true,
    );
    final tax = _expenseLineTax(index, line, locked, compact: true);
    final amount = Text(
      priced == null ? '—' : displayBhd(priced.total),
      textAlign: TextAlign.right,
    );
    final remove = SizedBox(
      width: 40,
      child: !locked && _expenseLines.length > 1
          ? IconButton(
              tooltip: 'Remove row',
              onPressed: () {
                final removed = _expenseLines.removeAt(index);
                setState(() => _expenseTotalsFromServer = false);
                WidgetsBinding.instance.addPostFrameCallback(
                  (_) => removed.dispose(),
                );
              },
              icon: const Icon(Icons.delete_outline),
            )
          : const SizedBox.shrink(),
    );
    final phone = zoomPhone(context);
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (phone)
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    number,
                    const SizedBox(width: 8),
                    Expanded(child: item),
                  ],
                ),
                const SizedBox(height: 8),
                quantity,
                const SizedBox(height: 8),
                price,
                const SizedBox(height: 8),
                tax,
                const SizedBox(height: 8),
                amount,
                remove,
              ],
            )
          else
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                number,
                Expanded(flex: 3, child: item),
                const SizedBox(width: 8),
                Expanded(flex: 1, child: quantity),
                const SizedBox(width: 8),
                Expanded(flex: 2, child: price),
                const SizedBox(width: 8),
                Expanded(flex: 2, child: tax),
                const SizedBox(width: 8),
                Expanded(flex: 2, child: amount),
                remove,
              ],
            ),
          _expenseLineMessage(index),
        ],
      ),
    );
  }

  Widget _expenseLineMessage(int index) {
    const names = [
      'description',
      'quantity',
      'unit_price',
      'discount_value',
      'tax_code_id',
    ];
    final messages = [
      for (final name in names)
        if ((_fieldErrors['lines[$index].$name'] ?? '').isNotEmpty)
          _fieldErrors['lines[$index].$name']!,
    ];
    if (messages.isEmpty) {
      return const SizedBox.shrink();
    }
    return Padding(
      padding: const EdgeInsets.only(left: 44, top: 4),
      child: Text(
        messages.join(' '),
        style: const TextStyle(
          color: fieldErrorColor,
          fontSize: 13,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }

  Widget _expenseLineTax(
    int index,
    _ExpenseLine line,
    bool locked, {
    bool compact = false,
  }) {
    final selected = _taxes.any((row) => row['id'] == line.taxCodeId)
        ? line.taxCodeId
        : null;
    final error = _fieldErrors['lines[$index].tax_code_id'];
    return KeyedSubtree(
      key: _keyFor('lines[$index].tax_code_id'),
      child: DropdownButtonFormField<String>(
        key: ValueKey('expense-line-tax-$index-$selected-${_taxes.length}'),
        initialValue: selected,
        isExpanded: true,
        decoration: compact
            ? _field('Tax', invalid: error != null).copyWith(
                labelText: null,
                hintText: 'Tax',
                floatingLabelBehavior: FloatingLabelBehavior.never,
              )
            : _field('Tax', invalid: error != null),
        items: [
          for (final row in _taxes)
            DropdownMenuItem(
              value: '${row['id']}',
              child: Text(
                _expenseTaxLabel(row),
                overflow: TextOverflow.ellipsis,
              ),
            ),
        ],
        onChanged: locked || _busy
            ? null
            : (value) => setState(() {
                line.taxCodeId = value;
                line.recoverable = _expenseRecovers(_taxById(value));
                _expenseTotalsFromServer = false;
                _fieldErrors.remove('lines[$index].tax_code_id');
              }),
      ),
    );
  }

  String _expenseTaxLabel(Map<String, dynamic> tax) {
    final rate = num.tryParse('${tax['rate'] ?? ''}') ?? 0;
    final name = '${tax['name'] ?? tax['code'] ?? ''}'.trim();
    if (rate == 0) {
      return name.isEmpty ? 'No tax' : name;
    }
    if (name.contains('%')) {
      return name;
    }
    final percent = rate == rate.roundToDouble() ? '${rate.round()}' : '$rate';
    return name.isEmpty ? '$percent%' : '$name $percent%';
  }

  Widget _expenseDescriptionAndFiles(bool locked) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final sideBySide = constraints.maxWidth >= 760;
        final description = _expenseDescription(locked, fill: sideBySide);
        final drop = _expenseDrop(locked);
        final files = _expenseAttachmentFiles();
        if (!sideBySide) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [description, const SizedBox(height: 8), drop, files],
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              height: 176,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(child: description),
                  const SizedBox(width: 12),
                  Expanded(child: drop),
                ],
              ),
            ),
            files,
          ],
        );
      },
    );
  }

  Widget _expenseDescription(bool locked, {required bool fill}) {
    return KeyedSubtree(
      key: _keyFor('description'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          FieldErrorText(_fieldErrors['description']),
          if (fill)
            Expanded(
              child: TextField(
                controller: _expenseNotes,
                enabled: !locked && !_busy,
                expands: true,
                maxLines: null,
                textAlignVertical: TextAlignVertical.top,
                decoration: _field('Description')
                    .copyWith(alignLabelWithHint: true),
                onChanged: (_) => _clearField('description'),
              ),
            )
          else
            TextField(
              controller: _expenseNotes,
              enabled: !locked && !_busy,
              minLines: 3,
              maxLines: 4,
              decoration: _field('Description'),
              onChanged: (_) => _clearField('description'),
            ),
        ],
      ),
    );
  }

  Widget _expenseDrop(bool locked) {
    final id = _openExpense?['id'] as String?;
    return ZoomFileDrop(
      key: const Key('expense-attachments'),
      dense: true,
      enabled: !_busy && !(locked && id == null),
      multiple: true,
      detail: 'Optional. Any document. You can save this expense with no file. A program is not stored.',
      onRejected: (message) => setState(() => _actionError = message),
      onFiles: (files) async {
        for (final file in files) {
          await _storeExpenseFile(file);
        }
      },
      child: ZoomOutlineButton(
        key: const Key('expense-add-attachment'),
        label: 'Add attachment',
        onPressed: _busy || (locked && id == null)
            ? null
            : _pickExpenseAttachment,
      ),
    );
  }

  Widget _expenseAttachmentFiles() {
    final id = _openExpense?['id'] as String?;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var index = 0; index < _expensePendingFiles.length; index++)
          Row(
            children: [
              const Icon(Icons.attach_file, size: 18),
              const SizedBox(width: 8),
              Expanded(child: Text(_expensePendingFiles[index].name)),
              IconButton(
                tooltip: 'Remove attachment',
                onPressed: _busy
                    ? null
                    : () =>
                          setState(() => _expensePendingFiles.removeAt(index)),
                icon: const Icon(Icons.close, size: 18),
              ),
            ],
          ),
        if (id != null)
          KeyedSubtree(
            key: ValueKey('expense-files-$id-$_expenseAttachmentEpoch'),
            child: _files('expenses', id, showUploader: false),
          ),
      ],
    );
  }

  SalesLineAmounts? _pricedExpenseLine(_ExpenseLine line) {
    if (line.quantity.text.trim().isEmpty || line.price.text.trim().isEmpty) {
      return null;
    }
    try {
      final discountText = line.discount.text.trim();
      return priceSalesLine(
        quantity: parseQuantity(line.quantity.text.trim()),
        unitPrice: parseBhd(line.price.text.trim()),
        discountKind: line.discountKind,
        discountValue: discountText.isEmpty
            ? BigInt.zero
            : line.discountKind == 'percent'
            ? parsePercent(discountText)
            : parseBhd(discountText),
        taxRate: parseTaxRate('${_taxById(line.taxCodeId)?['rate'] ?? '0'}'),
      );
    } on MoneyException {
      return null;
    }
  }

  Widget _expenseTotals() {
    final saved = _openExpense;
    if (_expenseTotalsFromServer && saved != null) {
      final subtotal = _moneyText(saved['subtotal']);
      final discount = _moneyText(saved['discount_total']);
      final tax = _moneyText(saved['tax_total']);
      final total = _moneyText(saved['total']);
      String net = '—';
      try {
        final netAmount =
            parseBhd('${saved['subtotal']}') -
            parseBhd('${saved['discount_total']}');
        net = formatBhd(netAmount);
      } on MoneyException {
        net = '—';
      }
      return Column(
        children: [
          _expenseAmountRow('Subtotal', subtotal),
          _expenseAmountRow('Discount', discount),
          _expenseAmountRow('Net', net),
          _expenseAmountRow('Tax', tax),
          _expenseAmountRow('Grand total', total, strong: true),
        ],
      );
    }
    var subtotal = BigInt.zero;
    var discount = BigInt.zero;
    var tax = BigInt.zero;
    var total = BigInt.zero;
    var complete = _expenseLines.isNotEmpty;
    for (final line in _expenseLines) {
      final priced = _pricedExpenseLine(line);
      if (priced == null) {
        complete = false;
        continue;
      }
      subtotal += priced.extended;
      discount += priced.discount;
      tax += priced.tax;
      total += priced.total;
    }
    String show(BigInt amount) => complete ? formatBhd(amount) : '—';
    return Column(
      children: [
        _expenseAmountRow('Subtotal', show(subtotal)),
        _expenseAmountRow('Discount', show(discount)),
        _expenseAmountRow('Net', show(subtotal - discount)),
        _expenseAmountRow('Tax', show(tax)),
        _expenseAmountRow('Grand total', show(total), strong: true),
      ],
    );
  }

  String _moneyText(Object? value) {
    final text = '${value ?? ''}'.trim();
    if (text.isEmpty) {
      return '—';
    }
    try {
      return formatBhd(parseBhd(text));
    } on MoneyException {
      return text;
    }
  }

  Widget _expenseAmountRow(String label, String amount, {bool strong = false}) {
    return ZoomAmountRow(label, amount, strong: strong);
  }

  Map<String, String> _paymentErrors() {
    final errors = <String, String>{};
    if (_supplierId == null) {
      errors['organization_id'] = 'Choose a supplier.';
    }
    if (_moneyAccounts.isEmpty) {
      errors['cash_account_id'] = 'Add a bank under Banking. Accounts receivable cannot pay a supplier.';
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
            errors['amount'] =
                'This is more than the bill still owes, $outstanding.';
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
        if (_canWrite && ZoomNav.maybeOf(context) != null)
          Align(
            alignment: Alignment.centerLeft,
            child: ZoomQuietButton(
              key: const Key('purchases-import-payments'),
              label: 'Import records',
              onPressed: () => ZoomNav.maybeOf(context)?.open(
                'import-centre',
                const ZoomOpenArgs(filters: {'type': 'supplier_payments'}),
              ),
            ),
          ),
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
                  inputFormatters: amountInputFormatters,
                  decoration: _field('Amount'),
                  onChanged: (_) => _clearField('amount'),
                ),
              ),
            ),
          ],
        ),
        TextField(
          controller: _foreignSettled,
          inputFormatters: amountInputFormatters,
          decoration: const InputDecoration(
            labelText: 'Foreign amount settled',
            helperText: 'Leave blank for a BHD bill. A foreign bill needs this amount and a documented rate. A dollar sign is not a currency.',
          ),
        ),
        TextField(
          controller: _settlementRate,
          inputFormatters: amountInputFormatters,
          decoration: const InputDecoration(
            labelText: '1 foreign unit = … BHD',
          ),
        ),
        TextField(
          controller: _settlementDate,
          decoration: const InputDecoration(labelText: 'Settlement rate date'),
        ),
        TextField(
          controller: _settlementSource,
          decoration: const InputDecoration(labelText: 'Rate source'),
        ),
        TextField(
          controller: _settlementNote,
          decoration: const InputDecoration(
            labelText: 'What this rate covers',
            helperText: 'Bank fees stay on their own expense. They are not added to this payment.',
          ),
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
                  '${bill['document_number']} still owes ${groupAmount('${bill['outstanding']}')}',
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
        if (_openPayment?['id'] != null) ...[
          if (_canWrite && _openPayment!['state'] == 'posted')
            Align(
              alignment: Alignment.centerLeft,
              child: ZoomDangerButton(
                key: const Key('payment-delete'),
                label: 'Delete',
                onPressed: _busy ? null : _deletePayment,
              ),
            ),
          _files('supplier-payments', _openPayment!['id'] as String),
        ],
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
            _partyMenu('Supplier', false, keyName: 'statement', canAdd: false),
            _dateRow([
              (_from, 'Start Date'),
              (_to, 'End Date'),
              (_asOf, 'As of Date'),
            ]),
            ZoomButtonRow(
              children: [
                ZoomToolbarButton(
                  label: 'Show statement and aging',
                  onPressed: _busy ? null : _loadStatement,
                ),
                ZoomOutlineButton(
                  key: const Key('purchase-statement-excel'),
                  label: 'Download Excel',
                  onPressed: _busy || statement == null
                      ? null
                      : _downloadStatement,
                ),
                ZoomOutlineButton(
                  key: const Key('purchase-statement-pdf'),
                  label: 'Download PDF',
                  onPressed: _busy || statement == null
                      ? null
                      : _downloadStatementPdf,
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
            if (_canWrite && ZoomNav.maybeOf(context) != null)
              Align(
                alignment: Alignment.centerLeft,
                child: ZoomQuietButton(
                  key: const Key('purchases-import-openings'),
                  label: 'Import records',
                  onPressed: () => ZoomNav.maybeOf(context)?.open(
                    'import-centre',
                    const ZoomOpenArgs(filters: {'type': 'party_openings'}),
                  ),
                ),
              ),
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
            TextField(
              controller: _openingAmount,
              inputFormatters: amountInputFormatters,
              decoration: _field('Amount'),
            ),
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

  Widget _expenseNumberField() {
    final number = '${_openExpense?['document_number'] ?? ''}'.trim();
    final assigned = number.isNotEmpty;
    return InputDecorator(
      key: const Key('expense-document-number'),
      decoration: _field('Expense No'),
      child: Text(
        assigned ? number : 'Assigned automatically',
        style: assigned ? null : ZoomType.muted,
      ),
    );
  }

  Widget _files(
    String sourceKind,
    String sourceId, {
    bool showUploader = true,
  }) {
    return AttachmentsPanel(
      sales: widget.sales,
      token: widget.token,
      companyId: widget.companyId,
      sourceKind: sourceKind,
      sourceId: sourceId,
      canWrite: _canWrite,
      canManage: _canManage,
      showUploader: showUploader,
    );
  }

  Widget _lineFields() {
    final phone = zoomPhone(context);
    final priced = _pricedBill();
    Widget box(
      String field,
      TextEditingController controller,
      FocusNode focus,
      String hint, {
      bool numeric = false,
      bool money = false,
    }) {
      final error = _fieldErrors[field];
      return KeyedSubtree(
        key: _keyFor(field),
        child: TextField(
          controller: controller,
          focusNode: focus,
          inputFormatters: money ? amountInputFormatters : null,
          textAlign: numeric ? TextAlign.right : TextAlign.start,
          decoration: _field(hint, invalid: error != null).copyWith(
            labelText: null,
            hintText: hint,
            floatingLabelBehavior: FloatingLabelBehavior.never,
          ),
          onChanged: (_) {
            _clearField(field);
            setState(() {});
          },
        ),
      );
    }

    final item = box('description', _description, _descriptionFocus, 'Item');
    final quantity = box(
      'lines[0].quantity',
      _quantity,
      _quantityFocus,
      'Qty',
      numeric: true,
    );
    final price = box(
      'lines[0].unit_price',
      _price,
      _priceFocus,
      'Price',
      numeric: true,
      money: true,
    );
    final discount = box(
      'lines[0].discount_value',
      _discount,
      _discountFocus,
      'Discount',
      numeric: true,
      money: true,
    );
    final tax = _taxMenu(compact: true);
    final amount = Text(
      priced == null ? '—' : displayBhd(priced.total),
      textAlign: TextAlign.right,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: ZoomColors.surface,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: ZoomColors.line),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (!phone) const _BillLineHeader(),
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: phone
                    ? Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          item,
                          const SizedBox(height: 8),
                          quantity,
                          const SizedBox(height: 8),
                          price,
                          const SizedBox(height: 8),
                          discount,
                          const SizedBox(height: 8),
                          tax,
                          const SizedBox(height: 8),
                          amount,
                        ],
                      )
                    : Row(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          Expanded(flex: 3, child: item),
                          const SizedBox(width: 8),
                          Expanded(flex: 1, child: quantity),
                          const SizedBox(width: 8),
                          Expanded(flex: 2, child: price),
                          const SizedBox(width: 8),
                          Expanded(flex: 2, child: discount),
                          const SizedBox(width: 8),
                          Expanded(flex: 2, child: tax),
                          const SizedBox(width: 8),
                          Expanded(flex: 2, child: amount),
                        ],
                      ),
              ),
            ],
          ),
        ),
        if (_billProject == null || _classification != 'expense') ...[
          const SizedBox(height: 12),
          _classificationMenu(),
          const SizedBox(height: 12),
          _accountMenu(),
        ] else if (_billAccountNeeded) ...[
          const SizedBox(height: 12),
          _accountMenu(),
        ],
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

  SalesLineAmounts? _pricedBill() {
    try {
      return priceSalesLine(
        quantity: parseQuantity(
          _quantity.text.trim().isEmpty ? '0' : _quantity.text,
        ),
        unitPrice: parseBhd(_price.text.trim().isEmpty ? '0.000' : _price.text),
        discountKind: 'amount',
        discountValue: parseBhd(
          _discount.text.trim().isEmpty ? '0.000' : _discount.text,
        ),
        taxRate: parseTaxRate('${_selectedTax()?['rate'] ?? '0'}'),
      );
    } on MoneyException {
      return null;
    }
  }

  List<LedgerAccount> _accountChoices() {
    return [
      for (final account in _accounts)
        if (_accountEligible(account)) account,
    ];
  }

  List<LedgerAccount> _accountsFor(String classification) {
    return [
      for (final account in _accounts)
        if (_accountEligible(account, classification)) account,
    ];
  }

  bool _accountEligible(LedgerAccount account, [String? classification]) {
    if (!account.active ||
        account.cashEquivalent ||
        _blockedAccounts.contains(account.id)) {
      return false;
    }
    return switch (classification ?? _classification) {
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

  List<LedgerAccount> _payableChoices() {
    return [
      for (final account in _liabilityAccounts())
        if (!_blockedAccounts.contains(account.id)) account,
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
              _fieldErrors['lines[0].account_id'] =
                  _accountId == null && _classification != 'expense'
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
        hint: Text(
          _classification == 'expense'
              ? 'From the expense category'
              : _accountPrompt(),
        ),
        items: [
          for (final account in accounts)
            DropdownMenuItem(value: account.id, child: Text(account.name)),
        ],
        onChanged: (value) => setState(() {
          _accountId = value;
          _billAccountExplicit = true;
          _fieldErrors.remove('lines[0].account_id');
        }),
      ),
    );
  }

  Widget _taxMenu({bool compact = false}) {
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
    final menu = DropdownButtonFormField<String>(
      key: ValueKey('tax-$selected'),
      initialValue: selected,
      focusNode: _taxFocus,
      isExpanded: true,
      menuMaxHeight: 280,
      decoration: compact
          ? _field('Tax', invalid: error != null).copyWith(
              labelText: null,
              hintText: 'Tax',
              floatingLabelBehavior: FloatingLabelBehavior.never,
            )
          : labeledDecoration('Tax', error: error),
      items: [
        for (final tax in _taxes)
          DropdownMenuItem(
            value: tax['id'] as String,
            child: Text('${tax['code']} — ${tax['name']}'),
          ),
      ],
      onChanged: (value) => setState(() {
        _taxCodeId = value;
        // Like an expense line: 10% VAT on a code with an input VAT account
        // is recovered unless the user switches it off.
        _recoverable = _expenseRecovers(_selectedTax());
        _fieldErrors.remove('lines[0].tax_code_id');
      }),
    );
    if (compact) {
      return KeyedSubtree(key: _keyFor('lines[0].tax_code_id'), child: menu);
    }
    return LabeledField(
      fieldKey: _keyFor('lines[0].tax_code_id'),
      error: error,
      child: menu,
    );
  }

  Widget _payablePrompt() {
    if (!_canManage) {
      return const Text(
        'An administrator needs to map Accounts payable before a bill can be posted. In Setup, open Business details, set Control account role to Accounts payable, and save.',
      );
    }
    final accounts = _payableChoices();
    if (accounts.isEmpty) {
      return const Text(
        'Add a liability account named Accounts Payable in Setup. Output VAT and the other control accounts cannot be used here.',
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
            DropdownMenuItem(value: account.id, child: Text(account.name)),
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
        initialValue:
            tradingVerticals.any((company) => company.code == _companyCode)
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
      adoptExisting: _canManage
          ? (existing, requested) => widget.ledger.updateOrganization(
              widget.token,
              widget.companyId,
              '${existing['id']}',
              adoptedPartyRequest(existing, requested),
            )
          : null,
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
    Map<String, dynamic>? selectedParty;
    for (final party in _parties) {
      if (party['id'] == _supplierId) {
        selectedParty = party;
      }
    }
    final menu = PartySearchField(
      key: ValueKey('$keyName-$_supplierId-$_partyMenuEpoch'),
      ledger: widget.ledger,
      token: widget.token,
      companyId: widget.companyId,
      role: customers ? 'customer' : 'supplier',
      label: label,
      selectedId: _supplierId,
      selectedParty: selectedParty,
      enabled: !_busy,
      focusNode: keyName == 'party' ? _supplierFocus : null,
      onSelected: (party) {
        setState(() {
          _supplierId = party?['id'] as String?;
          _fieldErrors.remove('organization_id');
        });
      },
    );
    return LabeledField(
      fieldKey: _keyFor(
        keyName == 'party' ? 'organization_id' : 'party-$keyName',
      ),
      error: error,
      child: partyField(
        field: menu,
        canAdd: canAdd && _canWrite,
        label: label,
        onAdd: _busy ? null : () => _createParty(customers),
      ),
    );
  }

  Future<void> _saveMarks(String id) async {
    if (_marks.usingLegacy) {
      return;
    }
    try {
      await widget.ledger.saveDocumentMarkUse(
        widget.token,
        widget.companyId,
        sourceKind: 'bills',
        sourceId: id,
        stampVersionId: _marks.stampVersionId,
        signatureVersionId: _marks.signatureVersionId,
      );
    } on LedgerException catch (error) {
      if (!mounted || error.code == 'document_issued') {
        return;
      }
      setState(() => _error = error.message);
    }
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
      return account.name;
    }
    return '$bank — ${account.name}';
  }

  List<LedgerAccount> get _moneyAccounts => moneyAccountChoices(
    _accounts,
    bankLedgerIds: _bankLabels.keys.toSet(),
    excludedIds: _notMoneyIds,
    mappedIds: _preferredMoneyIds,
  );

  void _selectMoneyAccount() {
    final choices = _moneyAccounts;
    if (_cashAccountId != null &&
        (choices.any((account) => account.id == _cashAccountId) ||
            _openExpense?['cash_account_id'] == _cashAccountId)) {
      _syncPayMethod();
      return;
    }
    _cashAccountId = choices.length == 1 ? choices.first.id : null;
    _syncPayMethod();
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

  InputDecoration _field(String label, {bool invalid = false}) {
    final side = BorderSide(
      color: invalid ? fieldErrorColor : const Color(0xFFD0D7DC),
      width: invalid ? 1.5 : 1,
    );
    return InputDecoration(
      labelText: label,
      isDense: true,
      filled: true,
      fillColor: Colors.white,
      contentPadding: const EdgeInsets.fromLTRB(12, 16, 12, 12),
      border: OutlineInputBorder(borderSide: side),
      enabledBorder: OutlineInputBorder(borderSide: side),
      focusedBorder: OutlineInputBorder(
        borderSide: BorderSide(
          color: invalid ? fieldErrorColor : zoomLightBlue,
          width: 1.5,
        ),
      ),
    );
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

  Future<void> _enableRecurring(String documentKind, String documentId) async {
    if (documentId.isEmpty) {
      return;
    }
    try {
      await widget.sales.command(
        widget.token,
        widget.companyId,
        'recurring-accounts/link',
        {
          'document_kind': documentKind,
          'document_id': documentId,
          'kind': _remindKind,
          'title': _remindTitle.text.trim().isEmpty
              ? _remindReference.text.trim()
              : _remindTitle.text.trim(),
          'account_reference': _remindReference.text.trim(),
          'check_month_end': _remindMonthEnd,
          if (!_remindMonthEnd)
            'check_day': int.tryParse(_remindCheckDay.text.trim()) ?? 1,
          'payment_rule': _remindPayment,
        },
      );
      _notice = 'Reminders are on for this account. Nothing was posted.';
    } on LedgerException catch (error) {
      _actionError = error.message;
    }
  }

  Widget _remindAccountFields() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 8),
        CheckboxListTile(
          key: const Key('enable-account-reminders'),
          contentPadding: EdgeInsets.zero,
          title: const Text('Enable reminders for this account'),
          value: _remindAccount,
          onChanged: _busy
              ? null
              : (value) => setState(() => _remindAccount = value ?? false),
        ),
        if (_remindAccount)
          Wrap(
            spacing: 12,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.end,
            children: [
              SizedBox(
                width: 220,
                child: TextField(
                  controller: _remindTitle,
                  decoration: const InputDecoration(labelText: 'Account name'),
                ),
              ),
              SizedBox(
                width: 180,
                child: TextField(
                  controller: _remindReference,
                  decoration: const InputDecoration(
                    labelText: 'Account or CR reference',
                  ),
                ),
              ),
              SizedBox(
                width: 140,
                child: DropdownButtonFormField<String>(
                  key: ValueKey('bill-remind-kind-$_remindKind'),
                  initialValue: _remindKind,
                  decoration: const InputDecoration(labelText: 'Kind'),
                  items: const [
                    DropdownMenuItem(value: 'ewa', child: Text('EWA')),
                    DropdownMenuItem(value: 'lmra', child: Text('LMRA')),
                    DropdownMenuItem(value: 'gosi', child: Text('SIO/GOSI')),
                    DropdownMenuItem(value: 'other', child: Text('Custom')),
                  ],
                  onChanged: (value) {
                    if (value != null) {
                      setState(() => _remindKind = value);
                    }
                  },
                ),
              ),
              if (!_remindMonthEnd)
                SizedBox(
                  width: 100,
                  child: TextField(
                    controller: _remindCheckDay,
                    decoration: const InputDecoration(labelText: 'Check day'),
                  ),
                ),
              FilterChip(
                label: const Text('Month-end check'),
                selected: _remindMonthEnd,
                onSelected: (value) => setState(() => _remindMonthEnd = value),
              ),
            ],
          ),
      ],
    );
  }

  Widget _billDates() {
    Widget date(TextEditingController controller, String label, String field) {
      return KeyedSubtree(
        key: _keyFor(field),
        child: AccountingDateField(
          controller: controller,
          label: label,
          error: _fieldErrors[field],
          onEdited: () {
            if (field == 'bill_date' && _dueFollowsBill) {
              final next = dateAfterDays(_billDate.text, 30);
              if (dateFromApi(next) != null) {
                _dueDate.text = next;
              }
            }
            if (field == 'due_date') {
              _dueFollowsBill =
                  _dueDate.text.trim() == dateAfterDays(_billDate.text, 30);
            }
            _clearField(field);
          },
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

  Widget _totals() {
    final priced = _pricedBill();
    if (priced == null) {
      return const Column(
        children: [
          ZoomAmountRow('Subtotal', '—'),
          ZoomAmountRow('Discount', '—'),
          ZoomAmountRow('Net', '—'),
          ZoomAmountRow('Tax', '—'),
          ZoomAmountRow('Grand total', '—', strong: true),
        ],
      );
    }
    final posted = purchaseLineCost(
      priced,
      recoverable: _recoverable && _taxAllowsRecovery(),
    );
    return Column(
      children: [
        ZoomAmountRow('Subtotal', formatBhd(priced.extended)),
        ZoomAmountRow('Discount', formatBhd(priced.discount)),
        ZoomAmountRow('Net', formatBhd(priced.net)),
        ZoomAmountRow('Tax', formatBhd(priced.tax)),
        ZoomAmountRow('Grand total', formatBhd(priced.total), strong: true),
        if (_recoverable && _taxAllowsRecovery()) ...[
          ZoomAmountRow('Cost', formatBhd(posted.cost)),
          ZoomAmountRow('Recoverable VAT', formatBhd(posted.inputVat)),
        ],
      ],
    );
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
    return ZoomFormCard(title: title, note: note, children: children);
  }

  Widget _recordCard({
    required String title,
    required String detail,
    required List<Widget> children,
  }) {
    return ZoomRecordCard(title: title, detail: detail, children: children);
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

  String _partyIdFor(String? id) {
    for (final party in _parties) {
      if (party['id'] == id) {
        return partyReferenceLabel(party);
      }
    }
    return '';
  }

  String _billNumber(Map<String, dynamic> bill) {
    final number = '${bill['document_number'] ?? ''}'.trim();
    if (number.isNotEmpty) {
      return number;
    }
    if (bill['state'] == 'posted') {
      return 'Not assigned.';
    }
    return 'Draft — official number assigned when posted.';
  }

  String _showDate(Object? value) {
    final text = '${value ?? ''}'.trim();
    final parsed = dateFromApi(text);
    if (parsed == null) {
      return text;
    }
    return dateToDisplay(parsed);
  }

  Map<String, dynamic> _expensePrintMap() {
    var subtotal = BigInt.zero;
    var discount = BigInt.zero;
    var tax = BigInt.zero;
    var total = BigInt.zero;
    final lines = <Map<String, String>>[];
    for (final line in _expenseLines) {
      final priced = _pricedExpenseLine(line);
      if (priced != null) {
        subtotal += priced.extended;
        discount += priced.discount;
        tax += priced.tax;
        total += priced.total;
      }
      lines.add({
        'description': line.description.text.trim(),
        'quantity': line.quantity.text.trim(),
        'unit_price': groupMoneyLabel(line.price.text.trim()),
        'tax_amount': priced == null ? '' : displayBhd(priced.tax),
        'line_total': priced == null ? '' : displayBhd(priced.total),
      });
    }
    final saved = _openExpense;
    final number = '${saved?['document_number'] ?? ''}'.trim();
    String party = '';
    for (final record in [_expensePayee, _expenseCustomer]) {
      final name = '${record?['name'] ?? ''}'.trim();
      if (name.isNotEmpty) {
        party = name;
        break;
      }
    }
    String category = '';
    for (final row in _expenseCategories) {
      if (row['id'] == _expenseCategoryId) {
        category = '${row['name'] ?? ''}'.trim();
      }
    }
    return {
      'state': saved?['state'] ?? 'draft',
      'document_number': number,
      'expense_date': _expenseDate.text.trim(),
      'description': _expenseNotes.text.trim(),
      'reference': '',
      'payment_method': _expensePayMethod,
      'payee_name': party,
      'category_name': category,
      'subtotal': formatBhd(subtotal),
      'discount_total': formatBhd(discount),
      'tax_total': formatBhd(tax),
      'total': formatBhd(total),
      'lines': lines,
    };
  }

  String _expenseFileName() {
    final number = '${_openExpense?['document_number'] ?? ''}'.trim();
    return '${number.isEmpty ? 'expense' : number}.pdf';
  }

  Map<String, dynamic> _issuedExpensePrint(Map<String, dynamic> document) {
    final form = _expensePrintMap();
    String text(Object? value) {
      final raw = '${value ?? ''}'.trim();
      return raw == 'null' ? '' : raw;
    }

    final payee = text(document['payee_name']);
    final customer = text(document['customer_name']);
    final category = text(document['category_name']);
    final number = text(document['document_number']);
    final lines = document['lines'];
    return {
      ...form,
      'state': text(document['state']).isEmpty
          ? form['state']
          : document['state'],
      'document_number': number.isEmpty ? form['document_number'] : number,
      'expense_date': text(document['expense_date']).isEmpty
          ? form['expense_date']
          : document['expense_date'],
      'description': text(document['description']).isEmpty
          ? form['description']
          : document['description'],
      'reference': text(document['reference']),
      'payee_name': payee.isNotEmpty
          ? payee
          : (customer.isNotEmpty ? customer : form['payee_name']),
      'customer_name': customer,
      'category_name': category.isNotEmpty ? category : form['category_name'],
      'subtotal': text(document['subtotal']).isEmpty
          ? form['subtotal']
          : document['subtotal'],
      'discount_total': text(document['discount_total']).isEmpty
          ? form['discount_total']
          : document['discount_total'],
      'tax_total': text(document['tax_total']).isEmpty
          ? form['tax_total']
          : document['tax_total'],
      'total': text(document['total']).isEmpty
          ? form['total']
          : document['total'],
      if (lines is List && lines.isNotEmpty) 'lines': lines,
    };
  }

  Future<Uint8List> _expensePdf() async {
    var printMap = _expensePrintMap();
    final savedId = _openExpense?['id'] as String?;
    if (savedId != null) {
      try {
        final document = await widget.sales.document(
          widget.token,
          widget.companyId,
          'expenses',
          savedId,
        );
        printMap = _issuedExpensePrint(document);
      } on LedgerException {
        // The form copy is used when the saved expense cannot be read.
      }
    }
    return buildExpensePdf(
      printMap,
      companyName: widget.companyName,
      ledger: widget.ledger,
      token: widget.token,
      companyId: widget.companyId,
    );
  }

  Future<void> _downloadExpensePdf() async {
    if (_busy) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final saved = await saveToDownloads(
        _expenseFileName(),
        await _expensePdf(),
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _notice = saved;
      });
    } on LocalFileException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = error.message;
      });
    }
  }

  Future<void> _shareExpense() async {
    if (_busy) {
      return;
    }
    setState(() => _busy = true);
    try {
      final number = '${_openExpense?['document_number'] ?? ''}'.trim();
      final label = number.isEmpty ? 'this expense' : number;
      final saved = await sharePreparedPdf(
        filename: _expenseFileName(),
        bytes: await _expensePdf(),
        message: 'Expense $label, total ${_expensePrintMap()['total']} BHD.',
      );
      if (mounted) {
        setState(() {
          _busy = false;
          _notice = saved;
        });
      }
    } on LocalFileException catch (error) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = error.message;
        });
      }
    }
  }

  Future<void> _shareBill(Map<String, dynamic> row) async {
    final id = row['id'] as String?;
    if (id == null) {
      return;
    }
    setState(() => _busy = true);
    try {
      final bill = await widget.sales.document(
        widget.token,
        widget.companyId,
        'bills',
        id,
      );
      final number = '${bill['document_number'] ?? 'bill'}'.trim();
      final bytes = await buildBillPdf(
        bill,
        companyName: widget.companyName,
        ledger: widget.ledger,
        token: widget.token,
        companyId: widget.companyId,
      );
      final saved = await sharePreparedPdf(
        filename: '${number.isEmpty ? 'bill' : number}.pdf',
        bytes: bytes,
        recipient: '${bill['supplier_name'] ?? ''}',
        message: 'Supplier bill ${number.isEmpty ? '' : number}.',
      );
      if (mounted) {
        setState(() {
          _busy = false;
          _notice = saved;
        });
      }
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = error.message;
        });
      }
    }
  }

  Future<void> _downloadBill(Map<String, dynamic> row) async {
    final id = row['id'];
    if (id is! String || _busy) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final bill = await widget.sales.document(
        widget.token,
        widget.companyId,
        'bills',
        id,
      );
      final number =
          '${bill['document_number'] ?? row['document_number'] ?? 'bill'}'
              .trim();
      final saved = await saveToDownloads(
        '${number.isEmpty ? 'bill' : number}.pdf',
        await buildBillPdf(
          bill,
          companyName: widget.companyName,
          ledger: widget.ledger,
          token: widget.token,
          companyId: widget.companyId,
        ),
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _notice = saved;
      });
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = error.message;
      });
    } on LocalFileException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = error.message;
      });
    }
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
              decoration: const InputDecoration(
                labelText: 'Reporting category',
              ),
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

class _BillLineHeader extends StatelessWidget {
  const _BillLineHeader();

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 40,
      color: ZoomColors.heading,
      child: const Row(
        children: [
          Expanded(flex: 3, child: Text('Item', style: ZoomType.tableHeader)),
          SizedBox(width: 8),
          Expanded(flex: 1, child: Text('Qty', style: ZoomType.tableHeader)),
          SizedBox(width: 8),
          Expanded(flex: 2, child: Text('Price', style: ZoomType.tableHeader)),
          SizedBox(width: 8),
          Expanded(
            flex: 2,
            child: Text('Discount', style: ZoomType.tableHeader),
          ),
          SizedBox(width: 8),
          Expanded(flex: 2, child: Text('Tax', style: ZoomType.tableHeader)),
          SizedBox(width: 8),
          Expanded(
            flex: 2,
            child: Text(
              'Amount',
              textAlign: TextAlign.right,
              style: ZoomType.tableHeader,
            ),
          ),
        ],
      ),
    );
  }
}

class _ExpenseLineHeader extends StatelessWidget {
  const _ExpenseLineHeader();

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 40,
      color: ZoomColors.heading,
      child: const Row(
        children: [
          SizedBox(width: 36, child: Text('#', style: ZoomType.tableHeader)),
          Expanded(flex: 3, child: Text('Item', style: ZoomType.tableHeader)),
          SizedBox(width: 8),
          Expanded(flex: 1, child: Text('Qty', style: ZoomType.tableHeader)),
          SizedBox(width: 8),
          Expanded(flex: 2, child: Text('Price', style: ZoomType.tableHeader)),
          SizedBox(width: 8),
          Expanded(flex: 2, child: Text('Tax', style: ZoomType.tableHeader)),
          SizedBox(width: 8),
          Expanded(
            flex: 2,
            child: Text(
              'Amount',
              textAlign: TextAlign.right,
              style: ZoomType.tableHeader,
            ),
          ),
          SizedBox(width: 40),
        ],
      ),
    );
  }
}

int? _storedLineNumber(Object? value) {
  if (value is int) {
    return value;
  }
  if (value is num) {
    return value.toInt();
  }
  final text = '${value ?? ''}'.trim();
  if (text.isEmpty) {
    return null;
  }
  return int.tryParse(text);
}

class _ExpenseLine {
  _ExpenseLine()
    : lineNumber = null,
      description = TextEditingController(),
      quantity = TextEditingController(text: '1'),
      price = TextEditingController(),
      discount = TextEditingController(text: '0.000');

  _ExpenseLine.fromMap(Map<String, dynamic> line)
    : lineNumber = _storedLineNumber(line['line_number']),
      description = TextEditingController(text: '${line['description'] ?? ''}'),
      quantity = TextEditingController(text: '${line['quantity'] ?? '1'}'),
      price = TextEditingController(
        text: groupAmount('${line['unit_price'] ?? ''}'),
      ),
      discount = TextEditingController(
        text: groupAmount('${line['discount_value'] ?? '0.000'}'),
      ),
      discountKind = line['discount_kind'] == 'percent' ? 'percent' : 'amount',
      taxCodeId = line['tax_code_id'] as String?,
      accountId = line['account_id'] as String?,
      classification =
          line['classification'] == 'inventory' ||
              line['classification'] == 'asset'
          ? line['classification'] as String
          : 'expense',
      recoverable = line['recoverable'] == true;

  final int? lineNumber;
  final TextEditingController description;
  final TextEditingController quantity;
  final TextEditingController price;
  final TextEditingController discount;
  String discountKind = 'amount';
  String? taxCodeId;
  String? accountId;
  String classification = 'expense';
  var recoverable = false;
  var details = false;
  var _disposed = false;

  Map<String, Object?> toJson() {
    return {
      'description': description.text.trim(),
      'quantity': quantity.text.trim(),
      'unit_price': plainAmount(price.text),
      'discount_kind': discountKind,
      'discount_value': discount.text.trim().isEmpty
          ? '0.000'
          : plainAmount(discount.text),
      'tax_code_id': taxCodeId,
      'account_id': accountId,
      'classification': classification,
      'recoverable': recoverable,
    };
  }

  void dispose() {
    if (_disposed) {
      return;
    }
    _disposed = true;
    description.dispose();
    quantity.dispose();
    price.dispose();
    discount.dispose();
  }
}

class _ChoiceSearch extends StatefulWidget {
  const _ChoiceSearch({
    required this.label,
    required this.options,
    required this.value,
    required this.onChanged,
    this.enabled = true,
    this.emptyLabel,
    this.emptyResults = 'No matching record.',
    this.hintText,
    this.fieldKey,
  });

  final String label;
  final List<({String id, String label})> options;
  final String? value;
  final ValueChanged<String?> onChanged;
  final bool enabled;
  final String? emptyLabel;
  final String emptyResults;
  final String? hintText;
  final Key? fieldKey;

  @override
  State<_ChoiceSearch> createState() => _ChoiceSearchState();
}

String _categoryKey(String name) {
  final compact = name.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
  return switch (compact) {
    'edamah' => 'edama',
    'other exp' => 'other expenses',
    _ => compact,
  };
}

bool _isCategoryAlias(String name) {
  final plain = name.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
  return _categoryKey(name) != plain;
}

class _ChoiceSearchState extends State<_ChoiceSearch> {
  final _text = TextEditingController();
  final _focus = FocusNode();
  Timer? _closeTimer;
  var _open = false;
  var _highlight = -1;

  @override
  void initState() {
    super.initState();
    _text.text = _selectedLabel;
    _focus.addListener(_onFocus);
    _focus.onKeyEvent = _onKey;
  }

  @override
  void didUpdateWidget(_ChoiceSearch oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_focus.hasFocus && _text.text != _selectedLabel) {
      _text.text = _selectedLabel;
    }
  }

  @override
  void dispose() {
    _closeTimer?.cancel();
    _focus.removeListener(_onFocus);
    _focus.dispose();
    _text.dispose();
    super.dispose();
  }

  String get _selectedLabel {
    for (final option in widget.options) {
      if (option.id == widget.value) {
        return option.label;
      }
    }
    return '';
  }

  List<({String id, String label})> get _matches {
    final query = _text.text.trim().toLowerCase();
    final showingSelection =
        widget.value != null && _text.text == _selectedLabel;
    if (query.isEmpty || showingSelection) {
      return widget.options;
    }
    return [
      for (final option in widget.options)
        if (option.label.toLowerCase().contains(query)) option,
    ];
  }

  void _onFocus() {
    if (_focus.hasFocus) {
      _closeTimer?.cancel();
      setState(() {
        _open = true;
        _highlight = -1;
      });
      _text.selection = TextSelection(
        baseOffset: 0,
        extentOffset: _text.text.length,
      );
      return;
    }
    _closeTimer?.cancel();
    _closeTimer = Timer(const Duration(milliseconds: 200), () {
      if (!mounted || _focus.hasFocus) {
        return;
      }
      setState(() {
        _open = false;
        _text.text = _selectedLabel;
        _highlight = -1;
      });
    });
  }

  void _choose(String? id) {
    _closeTimer?.cancel();
    var label = '';
    if (id != null) {
      for (final option in widget.options) {
        if (option.id == id) {
          label = option.label;
          break;
        }
      }
    }
    setState(() {
      _open = false;
      _highlight = -1;
      _text.text = label;
    });
    _focus.unfocus();
    widget.onChanged(id);
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent || !_open) {
      return KeyEventResult.ignored;
    }
    final matches = _matches;
    if (event.logicalKey == LogicalKeyboardKey.arrowDown) {
      setState(() {
        if (matches.isEmpty) {
          return;
        }
        _highlight = (_highlight + 1).clamp(0, matches.length - 1);
      });
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
      setState(() {
        if (matches.isEmpty) {
          return;
        }
        _highlight = (_highlight - 1).clamp(0, matches.length - 1);
      });
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.enter) {
      if (_highlight >= 0 && _highlight < matches.length) {
        _choose(matches[_highlight].id);
      }
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.escape) {
      _focus.unfocus();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final matches = _matches;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          key: widget.fieldKey,
          controller: _text,
          focusNode: _focus,
          enabled: widget.enabled,
          decoration: InputDecoration(
            labelText: widget.label,
            hintText: widget.hintText,
            suffixIcon: IconButton(
              tooltip: 'Clear',
              onPressed: widget.enabled ? () => _choose(null) : null,
              icon: const Icon(Icons.close),
            ),
          ),
          onChanged: (_) => setState(() {
            _open = true;
            _highlight = -1;
          }),
        ),
        if (_open)
          Material(
            elevation: 2,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 240),
              child: ListView(
                shrinkWrap: true,
                children: [
                  if (widget.emptyLabel != null)
                    ListTile(
                      dense: true,
                      title: Text(widget.emptyLabel!),
                      onTap: () => _choose(null),
                    ),
                  if (matches.isEmpty)
                    ListTile(dense: true, title: Text(widget.emptyResults)),
                  for (var index = 0; index < matches.length; index++)
                    ListTile(
                      key: Key('choice-${matches[index].id}'),
                      dense: true,
                      selected:
                          index == _highlight ||
                          matches[index].id == widget.value,
                      title: Text(
                        matches[index].label,
                        overflow: TextOverflow.ellipsis,
                      ),
                      onTap: () => _choose(matches[index].id),
                    ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}
