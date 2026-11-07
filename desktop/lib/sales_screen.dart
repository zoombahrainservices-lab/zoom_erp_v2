import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart';

import 'attachments_panel.dart';
import 'banking_api.dart';
import 'connection_screen.dart';
import 'corrections_screen.dart';
import 'date_fields.dart';
import 'field_error.dart';
import 'invoice_stamps.dart';
import 'invoice_word.dart';
import 'ledger_api.dart';
import 'local_files.dart';
import 'ledger_page.dart';
import 'operation_recovery.dart';
import 'zoom_layout.dart';
import 'zoom_design.dart';
import 'logo_png.dart';
import 'money.dart';
import 'party_prompt.dart';
import 'quotation_pdf.dart';
import 'sales_activity_panel.dart';
import 'sales_api.dart';
import 'sales_math.dart';
import 'tax_invoice_docx.dart';
import 'tax_invoice_pdf.dart';
import 'verticals.dart';

const _vatOptions = <(String, String)>[
  ('out_of_scope', 'No VAT'),
  ('standard', 'VAT 10%'),
  ('zero_rated', 'Zero-rated'),
  ('exempt', 'Exempt'),
];

class SalesScreen extends StatefulWidget {
  const SalesScreen({
    required this.ledger,
    required this.sales,
    required this.token,
    required this.companyId,
    required this.companyName,
    required this.role,
    this.initialArea = 'invoices',
    this.openEditor = false,
    this.username = '',
    this.serverIdentity = '',
    super.key,
  });

  final LedgerApi ledger;
  final SalesApi sales;
  final String token;
  final String companyId;
  final String companyName;
  final String role;
  final String initialArea;
  final bool openEditor;
  final String username;
  final String serverIdentity;

  @override
  State<SalesScreen> createState() => _SalesScreenState();
}

class _LineDraft {
  _LineDraft()
    : description = TextEditingController(),
      quantity = TextEditingController(text: '1'),
      price = TextEditingController(),
      discount = TextEditingController(text: '0');

  String? taxCodeId;
  String vat = 'out_of_scope';
  String? revenueAccountId;
  String discountKind = 'amount';
  final TextEditingController description;
  final TextEditingController quantity;
  final TextEditingController price;
  final TextEditingController discount;

  void dispose() {
    description.dispose();
    quantity.dispose();
    price.dispose();
    discount.dispose();
  }
}

class _SalesScreenState extends State<SalesScreen> {
  final _date = TextEditingController();
  final _secondary = TextEditingController();
  final _reference = TextEditingController();
  final _description = TextEditingController();
  final _operation = TextEditingController();
  final _amount = TextEditingController();
  final _allocateAmount = TextEditingController();
  final _reason = TextEditingController();
  final _from = TextEditingController();
  final _to = TextEditingController();
  final _asOf = TextEditingController();
  final _taxCode = TextEditingController();
  final _taxName = TextEditingController();
  final List<_LineDraft> _lines = [_LineDraft()];
  List<Map<String, dynamic>> _customers = const [];
  List<LedgerAccount> _accounts = const [];
  Map<String, String> _bankLabels = const {};
  List<Map<String, dynamic>> _taxCodes = const [];
  List<Map<String, dynamic>> _contacts = const [];
  List<Map<String, dynamic>> _invoices = const [];
  List<Map<String, dynamic>> _quotations = const [];
  List<Map<String, dynamic>> _receipts = const [];
  Map<String, dynamic>? _open;
  String _area = 'invoices';
  String? _customerId;
  String? _contactId;
  String? _cashAccountId;
  String? _receivableAccountId;
  String? _allocateInvoiceId;
  String? _revenueAccountId;
  String? _error;
  final _invoiceErrors = <String, String>{};
  String? _notice;
  final _operations = OperationStore();
  bool _busy = false;
  bool _loaded = false;
  bool _editing = false;
  bool _launchHandled = false;
  var _customerMenuEpoch = 0;
  int _paymentDays = 30;
  String _verticalId = 'group';
  String _stampId = 'template';
  String? _correctionInvoiceId;
  String? _statementCustomerId;

  bool get _canWrite =>
      widget.role == 'company_administrator' || widget.role == 'accountant';

  bool get _canManage => widget.role == 'company_administrator';

  @override
  void initState() {
    super.initState();
    _verticalId = verticalForCompany(widget.companyName).id;
    final today = dateToApi(DateTime.now());
    _date.text = today;
    _secondary.text = today;
    _from.text = '${DateTime.now().year}-01-01';
    _to.text = today;
    _asOf.text = today;
    _area = widget.initialArea;
    _load();
    _restoreOperations();
  }

  Future<String?> _stableKey(String action, String fingerprint) async {
    _operations.use(_recoveryScope);
    await _operations.load();
    final hashed = operationFingerprint(fingerprint);
    final pending = _operations
        .pending(widget.companyId, verticalId: widget.sales.scope.verticalId)
        .where((item) => item.action == action);
    final attempt = pending.isEmpty
        ? OperationAttempt(
            companyId: widget.companyId,
            action: action,
            verticalId: widget.sales.scope.verticalId,
          )
        : pending.first;
    if (!attempt.prepare(hashed)) {
      return null;
    }
    attempt.uncertain = true;
    await _operations.save(attempt);
    return attempt.key;
  }

  Future<void> _clearAction(String action) async {
    _operations.use(_recoveryScope);
    await _operations.clear(widget.companyId, action);
  }

  Future<void> _restoreOperations() async {
    _operations.use(_recoveryScope);
    await _operations.load();
    if (!mounted) {
      return;
    }
    final pending = _operations.pending(widget.companyId);
    if (pending.isEmpty) {
      return;
    }
    setState(() {
      _notice =
          'A previous ${pending.first.action.replaceAll('_', ' ')} is still unchecked. Use Check status before posting it again.';
    });
  }

  @override
  void dispose() {
    for (final line in _lines) {
      line.dispose();
    }
    for (final controller in [
      _date,
      _secondary,
      _reference,
      _description,
      _operation,
      _amount,
      _allocateAmount,
      _reason,
      _from,
      _to,
      _asOf,
      _taxCode,
      _taxName,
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
      final customers = await widget.ledger.organizations(
        widget.token,
        widget.companyId,
      );
      final accounts = await widget.ledger.accounts(
        widget.token,
        widget.companyId,
      );
      final receivableId = await _receivableControl();
      final taxCodes = await widget.sales.taxCodes(
        widget.token,
        widget.companyId,
      );
      final invoices = await widget.sales.listDocuments(
        widget.token,
        widget.companyId,
        'invoices',
      );
      final quotations = await widget.sales.listDocuments(
        widget.token,
        widget.companyId,
        'quotations',
      );
      final receipts = await widget.sales.listDocuments(
        widget.token,
        widget.companyId,
        'receipts',
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _customers = customers
            .where((party) => party['is_customer'] == true)
            .toList();
        _accounts = accounts.where((account) => account.active).toList();
        _receivableAccountId = receivableId;
        if (_cashAccountId == receivableId) {
          _cashAccountId = null;
        }
        _taxCodes = taxCodes;
        _invoices = _rows(invoices['invoices']);
        _quotations = _rows(quotations['quotations']);
        _receipts = _rows(receipts['receipts']);
        _loaded = true;
        _busy = false;
      });
      _loadBankLabels();
      if (widget.openEditor && !_launchHandled) {
        _launchHandled = true;
        _area = widget.initialArea;
        _startDocument();
      }
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _loaded = false;
        _error = error.message;
        _invoices = const [];
        _quotations = const [];
        _receipts = const [];
      });
    }
  }

  List<Map<String, dynamic>> _rows(Object? value) {
    if (value is! List<dynamic>) {
      return const [];
    }
    return value.cast<Map<String, dynamic>>();
  }

  Future<void> _contactsFor(String? customerId) async {
    _contactId = null;
    if (customerId == null) {
      setState(() => _contacts = const []);
      return;
    }
    try {
      final contacts = await widget.sales.contacts(
        widget.token,
        widget.companyId,
        customerId,
      );
      if (!mounted) {
        return;
      }
      setState(() => _contacts = contacts);
    } on LedgerException {
      if (!mounted) {
        return;
      }
      setState(() => _contacts = const []);
    }
  }

  void _startDocument() {
    _open = null;
    _customerId = null;
    _reference.clear();
    _description.clear();
    _operation.clear();
    _notice = null;
    _paymentDays = 30;
    _date.text = dateToApi(DateTime.now());
    _applyTerms();
    _revenueAccountId = _singleIncomeAccount();
    for (final line in _lines) {
      line.dispose();
    }
    final line = _LineDraft();
    _applyLineDefaults(line);
    _lines
      ..clear()
      ..add(line);
    setState(() => _editing = true);
    _contactsFor(_customerId);
  }

  void _applyTerms() {
    final issued = dateFromApi(_date.text.trim());
    if (issued == null) {
      return;
    }
    _secondary.text = dateToApi(
      DateTime(issued.year, issued.month, issued.day + _paymentDays),
    );
  }

  void _applyLineDefaults(_LineDraft line) {
    line.revenueAccountId ??= _revenueAccountId;
    if (line.quantity.text.trim().isEmpty) {
      line.quantity.text = '1';
    }
    if (line.discount.text.trim().isEmpty) {
      line.discount.text = '0';
    }
  }

  String? _idForVat(String treatment) {
    for (final code in _taxCodes) {
      if (code['treatment'] == treatment && code['active'] != false) {
        return code['id'] as String;
      }
    }
    return null;
  }

  Future<void> _attachVatCodes() async {
    for (final line in _lines) {
      line.taxCodeId = _idForVat(line.vat) ?? await _createVat(line.vat);
    }
  }

  Future<String> _createVat(String treatment) async {
    final output = treatment == 'standard' ? await _outputVatAccount() : null;
    final (code, name, rate) = switch (treatment) {
      'standard' => ('VAT10', 'VAT 10%', '10.000'),
      'zero_rated' => ('ZERO', 'Zero-rated', '0.000'),
      'exempt' => ('EXEMPT', 'Exempt', '0.000'),
      _ => ('NOTAX', 'No VAT', '0.000'),
    };
    try {
      final created = await widget.sales.createTaxCode(
        widget.token,
        widget.companyId,
        {
          'code': code,
          'name': name,
          'treatment': treatment,
          'rate': rate,
          'output_account_id': output,
        },
      );
      final id = created['id'] as String?;
      if (id != null) {
        _taxCodes = [..._taxCodes, created];
        return id;
      }
    } on LedgerException catch (error) {
      if (!error.message.toLowerCase().contains('already exists')) {
        rethrow;
      }
    }
    final taxCodes = await widget.sales.taxCodes(
      widget.token,
      widget.companyId,
    );
    _taxCodes = taxCodes;
    final id = _idForVat(treatment);
    if (id == null) {
      throw const LedgerException('Choose VAT again. It could not be saved.');
    }
    return id;
  }

  String _vatRate(String vat) => vat == 'standard' ? '10.000' : '0.000';

  Future<String> _outputVatAccount() async {
    for (final account in _accounts) {
      final name = account.name.toLowerCase();
      if (account.accountType == 'liability' &&
          (account.code == '2100' || name.contains('output vat'))) {
        return account.id;
      }
    }
    try {
      await widget.ledger.createAccount(
        widget.token,
        widget.companyId,
        code: '2100',
        name: 'Output VAT',
        accountType: 'liability',
        reportingCategory: 'liability',
      );
    } on LedgerException catch (error) {
      if (!error.message.toLowerCase().contains('already exists')) {
        rethrow;
      }
    }
    final accounts = await widget.ledger.accounts(
      widget.token,
      widget.companyId,
    );
    if (!mounted) {
      throw const LedgerException('VAT choices could not be saved.');
    }
    LedgerAccount? match;
    for (final account in accounts) {
      if (account.code == '2100' && account.accountType == 'liability') {
        match = account;
        break;
      }
    }
    if (match == null) {
      throw const LedgerException(
        'Add a liability account named Output VAT before using 10% VAT.',
      );
    }
    _accounts = accounts.where((account) => account.active).toList();
    _loadBankLabels();
    return match.id;
  }

  String? _singleIncomeAccount() {
    final income = [
      for (final account in _accounts)
        if (account.accountType == 'income' && account.active) account,
    ];
    if (income.length == 1) {
      return income.single.id;
    }
    return null;
  }

  String? _choice(String? value, Iterable<String> ids) {
    if (value != null && ids.contains(value)) {
      return value;
    }
    return null;
  }

  Map<String, Object?> _documentBody() {
    return {
      'organization_id': _customerId,
      'contact_id': _contactId,
      'vertical_code': verticalById(_verticalId).code == 'ZGC'
          ? null
          : verticalById(_verticalId).code,
      'group_numbering': verticalById(_verticalId).code == 'ZGC',
      'document_date': _date.text.trim(),
      'secondary_date': _secondary.text.trim(),
      'reference': _reference.text.trim(),
      'description': _description.text.trim(),
      'operation_reference': _operation.text.trim(),
      'lines': _lines
          .map(
            (line) => {
              'description': line.description.text.trim().isEmpty
                  ? (_description.text.trim().isEmpty
                        ? 'Item'
                        : _description.text.trim())
                  : line.description.text.trim(),
              'quantity': line.quantity.text.trim(),
              'unit_price': line.price.text.trim(),
              'discount_kind': line.discountKind,
              'discount_value': line.discount.text.trim(),
              'tax_code_id': line.taxCodeId,
              'revenue_account_id': _area == 'invoices'
                  ? (line.revenueAccountId ?? _revenueAccountId)
                  : null,
            },
          )
          .toList(),
    };
  }

  String _fingerprint() {
    return operationFingerprint('$_area|${_documentBody()}');
  }

  RecoveryScope get _recoveryScope {
    return RecoveryScope(
      server: widget.serverIdentity.isEmpty
          ? widget.sales.baseUri.origin
          : widget.serverIdentity,
      username: widget.username,
    );
  }

  String _salesAction(String path) {
    if (path.endsWith('/issue')) {
      return path.contains('quotation') ? 'issue_quotation' : 'issue_invoice';
    }
    if (path.endsWith('/convert')) {
      return 'convert_quotation';
    }
    if (path.endsWith('/allocations')) {
      return 'allocate_receipt';
    }
    if (path.endsWith('/reverse')) {
      return 'reverse_receipt';
    }
    if (path == 'receipts') {
      return 'post_receipt';
    }
    return 'create_${_area == 'quotations' ? 'quotation' : 'invoice'}';
  }

  Future<bool> _saveDraft({bool closeEditor = true}) async {
    final problem = _invoiceProblem();
    if (problem != null) {
      setState(() {
        _error = null;
        _notice = null;
      });
      return false;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await _attachVatCodes();
      final creating = _open?['id'] == null;
      final action = _area == 'quotations' ? 'create_quotation' : 'create_invoice';
      final key = creating ? await _stableKey(action, _fingerprint()) : null;
      if (creating && key == null) {
        setState(() {
          _busy = false;
          _error = 'Check the previous draft before changing it.';
        });
        return false;
      }
      final saved = await widget.sales.saveDocument(
        widget.token,
        widget.companyId,
        _area,
        {
          ..._documentBody(),
          if (key != null) 'idempotency_key': key,
        },
        id: _open?['id'] as String?,
        version: _open?['version'] as int?,
      );
      if (key != null) {
        await _clearAction(action);
      }
      if (!mounted) {
        return false;
      }
      setState(() {
        _open = saved;
        _busy = false;
        _notice = 'Draft saved.';
        if (closeEditor) {
          _editing = false;
        }
      });
      await _load();
      return true;
    } on LedgerException catch (error) {
      if (!mounted) {
        return false;
      }
      setState(() {
        _busy = false;
        if (error.uncertain) {
          _error = 'The result is uncertain. Retry this action.';
        } else if (error.field != null) {
          _invoiceErrors[error.field!] = error.message;
          _error = null;
        } else {
          _error = error.message;
        }
      });
      return false;
    } on MoneyException catch (error) {
      setState(() {
        _busy = false;
        _error = error.message;
      });
      return false;
    }
  }

  String? _invoiceProblem() {
    _invoiceErrors.clear();
    if (_area == 'receipts') {
      return null;
    }
    if (_customerId == null) {
      _invoiceErrors['organization_id'] = 'Choose a customer.';
    }
    if (dateFromApi(_date.text.trim()) == null) {
      _invoiceErrors['document_date'] = _area == 'quotations'
          ? 'Choose a quotation date.'
          : 'Enter the invoice date.';
    }
    if (dateFromApi(_secondary.text.trim()) == null) {
      _invoiceErrors['secondary_date'] = _area == 'quotations'
          ? 'Choose a valid-until date.'
          : 'Enter the due date.';
    }
    if (_area == 'invoices' && _revenueAccountId == null) {
      _invoiceErrors['revenue_account_id'] = 'Choose a revenue account.';
    }
    if (_lines.isEmpty) {
      _invoiceErrors['lines'] = _area == 'quotations'
          ? 'Add a line to the quotation.'
          : 'Add a line to the invoice.';
    }
    for (var index = 0; index < _lines.length; index++) {
      final line = _lines[index];
      if (line.quantity.text.trim().isEmpty) {
        _invoiceErrors['lines[$index].quantity'] =
            'Quantity must be greater than zero.';
      }
      if (line.price.text.trim().isEmpty) {
        _invoiceErrors['lines[$index].unit_price'] = 'Enter the unit price.';
      }
      if (_area == 'invoices' &&
          (line.revenueAccountId ?? _revenueAccountId) == null) {
        _invoiceErrors['lines[$index].revenue_account_id'] =
            'Choose a revenue account.';
      }
    }
    return _invoiceErrors.isEmpty ? null : _invoiceErrors.values.first;
  }

  Future<void> _versionCommand(String title, String path, int? version) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: const Text('This changes the document state.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Back'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Continue'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final saved = await widget.sales.command(
        widget.token,
        widget.companyId,
        path,
        version == null ? {} : {'version': version},
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _open = saved;
        _busy = false;
      });
      await _load();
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

  Future<void> _confirmedCommand(
    String title,
    String path,
    Map<String, Object?> body,
    String fingerprint,
  ) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: const Text(
          'This posts the stored amounts. Review the document before continuing.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Back'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Continue'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) {
      return;
    }
    final action = _salesAction(path);
    final key = await _stableKey(action, fingerprint);
    if (key == null) {
      setState(() {
        _error = 'Check the previous ${action.replaceAll('_', ' ')} before changing it.';
      });
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final saved = await widget.sales.command(
        widget.token,
        widget.companyId,
        path,
        {...body, 'idempotency_key': key},
      );
      await _clearAction(action);
      if (!mounted) {
        return;
      }
      setState(() {
        _open = saved;
        _busy = false;
        _editing = false;
      });
      await _load();
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      if (!error.uncertain) {
        await _clearAction(action);
      }
      setState(() {
        _busy = false;
        _error = error.message;
      });
    }
  }

  Future<void> _openActivityDocument(
    String area,
    String id,
    String? customerId,
  ) async {
    if (area == 'corrections') {
      setState(() {
        _correctionInvoiceId = id;
        _area = 'corrections';
        _open = null;
        _editing = false;
        _notice =
            'Nothing is posted until you save the correction.';
      });
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final document = await widget.sales.document(
        widget.token,
        widget.companyId,
        area,
        id,
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _open = document;
        _editing = false;
        _busy = false;
        if (customerId != null && customerId.isNotEmpty) {
          _statementCustomerId = customerId;
        }
      });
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

  Future<void> _openLinked(String area, String id) async {
    await _openActivityDocument(area, id, null);
    if (mounted && area == 'receipts') {
      setState(() => _area = 'receipts');
    }
  }

  Future<void> _printServerPdf(
    String collection,
    String id,
    String filename, {
    required bool print,
  }) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final bytes = await widget.sales.pdf(
        widget.token,
        widget.companyId,
        collection,
        id,
      );
      final saved = print
          ? await openForPrint(filename, bytes)
          : await saveToDownloads(filename, bytes);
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

  String _preview() {
    try {
      final priced = _lines.map((line) {
        return priceSalesLine(
          quantity: parseQuantity(line.quantity.text),
          unitPrice: parseBhd(line.price.text),
          discountKind: line.discountKind,
          discountValue: line.discountKind == 'percent'
              ? parsePercent(line.discount.text)
              : parseBhd(line.discount.text),
          taxRate: parseTaxRate(_vatRate(line.vat)),
        );
      }).toList();
      final totals = sumSalesLines(priced);
      return 'Subtotal ${formatBhd(totals.subtotal)}  Discount ${formatBhd(totals.discount)}  Tax ${formatBhd(totals.tax)}  Total ${formatBhd(totals.total)}';
    } on MoneyException catch (error) {
      return error.message;
    }
  }

  @override
  Widget build(BuildContext context) {
    return LedgerPage(
      title: 'Sale',
      embedded: true,
      children: [
        ZoomChoiceBar(
          options: const [
            'Quotations',
            'Invoices',
            'Payments in',
            'Corrections',
            'Statements',
          ],
          selected: _editing
              ? ''
              : switch (_area) {
                  'quotations' => 'Quotations',
                  'invoices' => 'Invoices',
                  'receipts' => 'Payments in',
                  'corrections' => 'Corrections',
                  _ => 'Statements',
                },
          onSelected: _busy
              ? null
              : (value) => setState(() {
                  _area = switch (value) {
                    'Quotations' => 'quotations',
                    'Invoices' => 'invoices',
                    'Payments in' => 'receipts',
                    'Corrections' => 'corrections',
                    _ => 'statement',
                  };
                  _editing = false;
                  _open = null;
                }),
        ),
        const SizedBox(height: 12),
        if (!(_editing && (_area == 'invoices' || _area == 'quotations')))
          LedgerErrorText(_error),
        if (_notice != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(_notice!),
          ),
        if (!_loaded)
          _busy
              ? const LinearProgressIndicator()
              : FilledButton(
                  key: const Key('sales-retry'),
                  onPressed: _load,
                  style: ledgerButtonStyle(),
                  child: const Text('Retry'),
                )
        else if (_area == 'corrections')
          CorrectionsScreen(
            key: ValueKey('corrections-$_correctionInvoiceId'),
            ledger: widget.ledger,
            sales: widget.sales,
            token: widget.token,
            companyId: widget.companyId,
            customer: true,
            canWrite: _canWrite,
            initialSourceId: _correctionInvoiceId,
            username: widget.username,
            serverIdentity: widget.serverIdentity,
          )
        else if (_area == 'statement')
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Visibility(
                visible: _open == null,
                maintainState: true,
                maintainAnimation: true,
                child: SalesActivityPanel(
                  sales: widget.sales,
                  ledger: widget.ledger,
                  token: widget.token,
                  companyId: widget.companyId,
                  companyName: widget.companyName,
                  customers: _customers,
                  canWrite: _canWrite,
                  active: _open == null,
                  initialCustomerId: _statementCustomerId,
                  onOpen: _openActivityDocument,
                ),
              ),
              if (_open != null) _detail(),
            ],
          )
        else if (_editing)
          _area == 'invoices'
              ? _invoiceEditor()
              : _area == 'quotations'
              ? _quotationEditor()
              : _editor()
        else if (_open != null)
          _detail()
        else
          _list(),
      ],
    );
  }

  Widget _list() {
    final rows = switch (_area) {
      'quotations' => _quotations,
      'receipts' => _receipts,
      'statement' => const <Map<String, dynamic>>[],
      _ => _invoices,
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_canWrite)
            FilledButton(
              onPressed: _busy ? null : _startDocument,
              style: ledgerButtonStyle(),
              child: Text(
                _area == 'receipts'
                    ? 'New payment in'
                    : 'New ${_area.substring(0, _area.length - 1)}',
              ),
            ),
          const SizedBox(height: 12),
          if (rows.isEmpty)
            Text(
              _area == 'receipts' ? 'No payments yet.' : 'Nothing to show.',
              key: const Key('sales-empty'),
            )
          else
            for (final row in rows) _documentTile(row),
      ],
    );
  }

  Widget _documentTile(Map<String, dynamic> row) {
    final outstanding = '${row['outstanding'] ?? ''}'.trim();
    final canPay = _canMarkPaid(row);
    return ListTile(
      title: Text(
        '${row['document_number'] ?? 'Assigned automatically when issued.'}  ${row['customer_name'] ?? ''}',
      ),
      subtitle: Text(
        [
          '${row['total'] ?? row['amount'] ?? ''}',
          if (_area == 'receipts')
            'unallocated ${row['unallocated_amount'] ?? ''}'
          else if (outstanding.isNotEmpty)
            'outstanding $outstanding',
          settlementLabel('${row['settlement'] ?? row['state'] ?? ''}'),
          if (row['overdue'] == true) 'Overdue',
        ].join('  '),
      ),
      trailing: canPay
          ? FilledButton(
              onPressed: _busy ? null : () => _markPaid(row),
              style: statementActionStyle(),
              child: const Text('Mark as paid'),
            )
          : null,
      onTap: () => _openDocument(row),
    );
  }

  bool _canMarkPaid(Map<String, dynamic> row) {
    if (!_canWrite || _area != 'invoices') {
      return false;
    }
    final settlement = '${row['settlement'] ?? ''}'.toLowerCase();
    if (settlement == 'unpaid' || settlement == 'part_paid') {
      return true;
    }
    return '${row['state'] ?? ''}'.toLowerCase() == 'issued' &&
        _stillOpen('${row['outstanding'] ?? row['total'] ?? ''}'.trim());
  }

  bool _stillOpen(String outstanding) {
    return outstanding.isNotEmpty &&
        outstanding != '0' &&
        outstanding != '0.0' &&
        outstanding != '0.00' &&
        outstanding != '0.000';
  }

  String _proofType(String name) {
    final lower = name.toLowerCase();
    if (lower.endsWith('.pdf')) {
      return 'application/pdf';
    }
    if (lower.endsWith('.png')) {
      return 'image/png';
    }
    return 'image/jpeg';
  }

  Future<PickedProof?> _pickProof() async {
    try {
      final picked = await pickAttachment();
      if (picked == null) {
        return null;
      }
      return PickedProof(name: picked.name, bytes: picked.bytes);
    } on LocalFileException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
      return null;
    }
  }

  Future<void> _markPaid(Map<String, dynamic> row) async {
    final invoiceId = row['id'] as String?;
    if (invoiceId == null) {
      return;
    }
    final owed = '${row['outstanding'] ?? ''}'.trim();
    final amount = TextEditingController(
      text: owed.isEmpty ? '${row['total'] ?? ''}'.trim() : owed,
    );
    final accounts = [
      for (final account in _accounts)
        if (account.accountType == 'asset' &&
            account.id != _receivableAccountId)
          account,
    ];
    var cashId = accounts.any((account) => account.id == _cashAccountId)
        ? _cashAccountId
        : accounts.length == 1
        ? accounts.first.id
        : null;
    PickedProof? proof;
    String? problem;
    var confirmWithoutFile = false;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) {
        return StatefulBuilder(
          builder: (context, setLocal) {
            final fields = confirmWithoutFile
                ? <Widget>[
                    Text(
                      'You have not selected a receipt file.',
                      style: ZoomType.body,
                    ),
                    const SizedBox(height: ZoomSpace.field),
                    Text(
                      'Are you sure you want to mark this invoice as paid?',
                      style: ZoomType.body,
                    ),
                  ]
                : <Widget>[
                    Text(
                      '${row['document_number'] ?? ''}  ${row['customer_name'] ?? ''}',
                      style: ZoomType.body,
                    ),
                    const SizedBox(height: ZoomSpace.chip),
                    const Text(
                      'The receipt uses this invoice’s company. No other company is required.',
                      style: ZoomType.muted,
                    ),
                    const SizedBox(height: ZoomSpace.field),
                    const Text('Amount', style: ZoomType.tableHeader),
                    const SizedBox(height: ZoomSpace.chip),
                    TextField(
                      controller: amount,
                      style: ZoomType.body,
                      decoration: _plainFieldDecoration(),
                    ),
                    const SizedBox(height: ZoomSpace.field),
                    const Text(
                      'Cash or bank account',
                      style: ZoomType.tableHeader,
                    ),
                    const SizedBox(height: ZoomSpace.chip),
                    if (accounts.isEmpty)
                      const Text(
                        'No cash or bank account yet.',
                        style: ZoomType.body,
                      )
                    else
                      DropdownButtonFormField<String>(
                        initialValue: cashId,
                        isExpanded: true,
                        style: ZoomType.body,
                        decoration: _plainFieldDecoration(),
                        items: [
                          for (final account in accounts)
                            DropdownMenuItem(
                              value: account.id,
                              child: Text(
                                '${account.code} ${account.name}',
                                style: ZoomType.body,
                              ),
                            ),
                        ],
                        onChanged: (value) => setLocal(() => cashId = value),
                      ),
                    const SizedBox(height: ZoomSpace.field),
                    ZoomOutlineButton(
                      label: proof == null ? 'Attach file' : proof!.name,
                      onPressed: () async {
                        final picked = await _pickProof();
                        if (picked == null) {
                          return;
                        }
                        setLocal(() {
                          proof = picked;
                          problem = null;
                        });
                      },
                    ),
                    if (problem != null) ...[
                      const SizedBox(height: ZoomSpace.chip),
                      FieldErrorText(problem),
                    ],
                  ];
            return Dialog(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 480),
                child: Padding(
                  padding: const EdgeInsets.all(ZoomSpace.page),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const Text('Mark as paid', style: ZoomType.pageTitle),
                      const SizedBox(height: ZoomSpace.field),
                      ...fields,
                      const SizedBox(height: ZoomSpace.section),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.end,
                        children: confirmWithoutFile
                            ? [
                                ZoomQuietButton(
                                  label: 'Go back',
                                  onPressed: () => setLocal(
                                    () => confirmWithoutFile = false,
                                  ),
                                ),
                                const SizedBox(width: ZoomSpace.button),
                                ZoomPrimaryButton(
                                  label: 'Mark as paid',
                                  onPressed: () => Navigator.pop(context, true),
                                ),
                              ]
                            : [
                                ZoomQuietButton(
                                  label: 'Cancel',
                                  onPressed: () =>
                                      Navigator.pop(context, false),
                                ),
                                const SizedBox(width: ZoomSpace.button),
                                ZoomPrimaryButton(
                                  label: 'Mark as paid',
                                  onPressed: () {
                                    if (amount.text.trim().isEmpty) {
                                      setLocal(
                                        () => problem = 'Enter the amount.',
                                      );
                                      return;
                                    }
                                    if (cashId == null) {
                                      setLocal(
                                        () => problem =
                                            'Choose the cash or bank account.',
                                      );
                                      return;
                                    }
                                    if (proof == null) {
                                      setLocal(() {
                                        problem = null;
                                        confirmWithoutFile = true;
                                      });
                                      return;
                                    }
                                    Navigator.pop(context, true);
                                  },
                                ),
                              ],
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
    if (confirmed != true || !mounted) {
      amount.dispose();
      return;
    }
    final paidAmount = amount.text.trim();
    final accountId = cashId;
    final file = proof;
    amount.dispose();
    if (accountId == null) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      final payKey = await _stableKey(
        'post_receipt',
        '$invoiceId|$paidAmount|$accountId',
      );
      if (payKey == null) {
        setState(() {
          _busy = false;
          _error = 'Check the previous receipt before changing it.';
        });
        return;
      }
      final payload = <String, Object?>{
        'idempotency_key': payKey,
        'receipt_date': dateToApi(DateTime.now()),
        'cash_account_id': accountId,
        'amount': paidAmount,
        'reference': '',
        'description': 'Payment recorded from the invoice',
        if (row['organization_id'] != null)
          'organization_id': row['organization_id'],
        'allocations': [
          {'invoice_id': invoiceId, 'amount': paidAmount},
        ],
      };
      final Map<String, dynamic> recorded;
      if (file == null) {
        recorded = await widget.sales.command(
          widget.token,
          widget.companyId,
          'invoices/$invoiceId/record-payment',
          payload,
        );
      } else {
        final saved = await widget.sales.uploadAttachment(
          widget.token,
          widget.companyId,
          sourceKind: 'customer-invoices',
          sourceId: invoiceId,
          fileName: file.name,
          bytes: file.bytes,
          contentType: _proofType(file.name),
          category: 'payment_proof',
          description: 'Payment proof',
        );
        final attachmentId = saved['id'] as String?;
        if (attachmentId == null) {
          throw const LedgerException('The payment file was not saved.');
        }
        recorded = await widget.sales.command(
          widget.token,
          widget.companyId,
          'attachments/$attachmentId/record-payment',
          payload,
        );
      }
      await _clearAction('post_receipt');
      if (!mounted) {
        return;
      }
      final receipt = recorded['receipt'] is Map
          ? recorded['receipt'] as Map
          : recorded;
      final number = receipt['document_number'] ?? '';
      setState(() {
        _busy = false;
        _notice = 'Invoice marked as paid. Receipt $number.';
      });
      await _load();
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

  String _journalReferenceLabel() {
    final reference = _open?['journal_reference'] as String?;
    if (reference != null && reference.trim().isNotEmpty) {
      return reference;
    }
    final state = _open?['state'];
    if (state == 'issued' || state == 'posted') {
      return 'Not assigned.';
    }
    return 'Assigned automatically when posted.';
  }

  Widget _invoiceEditor() {
    final customer = _selectedCustomer();
    final number =
        _open?['document_number'] as String? ??
        'Assigned automatically when issued.';
    final issued = _open?['state'] == 'issued';
    final totals = _invoiceTotals();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            TextButton(
              onPressed: _busy
                  ? null
                  : () => setState(() {
                      _editing = false;
                      _open = null;
                    }),
              child: const Text('Back to invoices'),
            ),
            const Spacer(),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              decoration: BoxDecoration(
                color: const Color(0xFFE7F4FA),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Text(
                issued ? 'Issued' : 'Draft',
                style: const TextStyle(color: zoomDarkBlue),
              ),
            ),
          ],
        ),
        const Text(
          'Invoice',
          style: TextStyle(
            color: zoomDarkBlue,
            fontSize: 28,
            fontWeight: FontWeight.w700,
          ),
        ),
        Text('Invoice reference  $number'),
        Text('Journal reference  ${_journalReferenceLabel()}'),
        Text(customer?['name'] as String? ?? ''),
        const SizedBox(height: 12),
        DropdownButtonFormField<String>(
          key: ValueKey('vertical-$_verticalId'),
          initialValue: _verticalId,
          isExpanded: true,
          decoration: _fieldDecoration('Company'),
          items: [
            for (final company in tradingVerticals)
              DropdownMenuItem(value: company.id, child: Text(company.name)),
          ],
          onChanged: issued || _busy
              ? null
              : (value) {
                  if (value == null) {
                    return;
                  }
                  setState(() => _verticalId = value);
                },
        ),
        const SizedBox(height: 8),
        _stampPicker(),
        const SizedBox(height: 8),
        const Text(
          'Enter the lines, save the draft, then issue it. Issue is the step that posts the invoice.',
        ),
        const SizedBox(height: 12),
        Text(
          'Bill to ${customer?['name'] ?? '—'}'
          '${(customer?['billing_address'] as String?)?.isNotEmpty == true ? ' · ${customer?['billing_address']}' : ''}',
        ),
        const SizedBox(height: 16),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: AccountingDateField(
                controller: _date,
                label: 'Issue date',
                enabled: !issued && !_busy,
                error: _invoiceErrors['document_date'],
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: AccountingDateField(
                controller: _secondary,
                label: 'Due date',
                enabled: !issued && !_busy,
                error: _invoiceErrors['secondary_date'],
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: DropdownButtonFormField<int>(
                key: ValueKey('terms-$_paymentDays'),
                initialValue: _paymentDays,
                isExpanded: true,
                decoration: _fieldDecoration('Payment terms'),
                items: const [
                  DropdownMenuItem(value: 0, child: Text('Due on receipt')),
                  DropdownMenuItem(value: 7, child: Text('7 days')),
                  DropdownMenuItem(value: 15, child: Text('15 days')),
                  DropdownMenuItem(value: 30, child: Text('30 days')),
                  DropdownMenuItem(value: 60, child: Text('60 days')),
                ],
                onChanged: issued || _busy
                    ? null
                    : (value) {
                        setState(() {
                          _paymentDays = value ?? 30;
                          _applyTerms();
                        });
                      },
              ),
            ),
          ],
        ),
        TextField(
          controller: _description,
          enabled: !issued && !_busy,
          decoration: _fieldDecoration('Invoice description'),
        ),
        const SizedBox(height: 8),
        FieldErrorText(_invoiceErrors['organization_id']),
        _customerMenu(),
        FieldErrorText(
          _invoiceErrors['revenue_account_id'] ??
              _invoiceErrors['lines[0].revenue_account_id'],
        ),
        if (_accounts.any((account) => account.accountType == 'income'))
          _accountMenu(
            'Sales account',
            _revenueAccountId,
            'income',
            (value) => _revenueAccountId = value,
          )
        else
          const Text('No revenue accounts available.'),
        const SizedBox(height: 12),
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: ZoomColors.surface,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: ZoomColors.line),
          ),
          child: Column(
            children: [
              const _LineHeader(),
              for (var index = 0; index < _lines.length; index++)
                _invoiceLine(index, issued),
              if (!issued)
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton(
                    onPressed: () {
                      final line = _LineDraft();
                      _applyLineDefaults(line);
                      setState(() => _lines.add(line));
                    },
                    child: const Text('+ Add line'),
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        Text('Subtotal BHD ${totals.$1}    VAT BHD ${totals.$2}'),
        Text(
          'Total BHD ${totals.$3}',
          style: const TextStyle(
            color: zoomDarkBlue,
            fontSize: 20,
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(height: 12),
        FieldErrorText(_error ?? _invoiceErrors['lines']),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            if (!issued)
              _invoiceButton(
                'Save draft',
                () => _saveDraft(closeEditor: false),
              ),
            if (!issued && _canWrite)
              _invoiceButton(
                'Issue invoice',
                _issueEditorInvoice,
                filled: true,
              ),
            _invoiceButton('Download Word', _downloadEditorWord),
            _invoiceButton('Download PDF', _downloadEditorPdf),
          ],
        ),
        const SizedBox(height: 8),
        const Text(
          'Word and PDF use the saved invoice and are written to Downloads. They are not emailed.',
        ),
      ],
    );
  }

  Widget _quotationEditor() {
    final customer = _selectedCustomer();
    final number =
        _open?['document_number'] as String? ??
        'Assigned automatically when issued.';
    final locked = _open != null && _open!['state'] != 'draft';
    final totals = _invoiceTotals();
    final company = verticalById(_verticalId);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            TextButton(
              onPressed: _busy
                  ? null
                  : () => setState(() {
                      _editing = false;
                      _open = null;
                    }),
              child: const Text('Back to quotations'),
            ),
            const Spacer(),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              decoration: BoxDecoration(
                color: const Color(0xFFE7F4FA),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Text(
                locked ? 'Issued' : 'Draft',
                style: const TextStyle(color: zoomDarkBlue),
              ),
            ),
          ],
        ),
        const Text(
          'Quotation',
          style: TextStyle(
            color: zoomDarkBlue,
            fontSize: 28,
            fontWeight: FontWeight.w700,
          ),
        ),
        Text('$number  ·  ${customer?['name'] ?? widget.companyName}'),
        const SizedBox(height: 12),
        DropdownButtonFormField<String>(
          key: ValueKey('quote-vertical-$_verticalId'),
          initialValue: _verticalId,
          isExpanded: true,
          decoration: _fieldDecoration('Company'),
          items: [
            for (final choice in tradingVerticals)
              DropdownMenuItem(value: choice.id, child: Text(choice.name)),
          ],
          onChanged: locked || _busy
              ? null
              : (value) {
                  if (value == null) {
                    return;
                  }
                  setState(() => _verticalId = value);
                },
        ),
        const SizedBox(height: 8),
        Align(
          alignment: Alignment.centerLeft,
          child: SizedBox(
            height: 36,
            width: 168,
            child: SvgPicture.asset(
              company.logoAsset,
              fit: BoxFit.contain,
              alignment: Alignment.centerLeft,
            ),
          ),
        ),
        const SizedBox(height: 8),
        const Text(
          'Enter the lines, save the draft, then issue it. Issue locks the quotation.',
        ),
        const SizedBox(height: 12),
        Text(
          'Bill to ${customer?['name'] ?? '—'}'
          '${(customer?['billing_address'] as String?)?.isNotEmpty == true ? ' · ${customer?['billing_address']}' : ''}',
        ),
        const SizedBox(height: 16),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: AccountingDateField(
                controller: _date,
                label: 'Quotation date',
                enabled: !locked && !_busy,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: AccountingDateField(
                controller: _secondary,
                label: 'Valid until',
                enabled: !locked && !_busy,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: DropdownButtonFormField<int>(
                key: ValueKey(
                  'valid-for-${const [7, 15, 30, 60].contains(_paymentDays) ? _paymentDays : 30}',
                ),
                initialValue: const [7, 15, 30, 60].contains(_paymentDays)
                    ? _paymentDays
                    : 30,
                isExpanded: true,
                decoration: _fieldDecoration('Valid for'),
                items: const [
                  DropdownMenuItem(value: 7, child: Text('7 days')),
                  DropdownMenuItem(value: 15, child: Text('15 days')),
                  DropdownMenuItem(value: 30, child: Text('30 days')),
                  DropdownMenuItem(value: 60, child: Text('60 days')),
                ],
                onChanged: locked || _busy
                    ? null
                    : (value) {
                        setState(() {
                          _paymentDays = value ?? 30;
                          _applyTerms();
                        });
                      },
              ),
            ),
          ],
        ),
        TextField(
          controller: _description,
          enabled: !locked && !_busy,
          minLines: 2,
          maxLines: 4,
          decoration: _fieldDecoration('Quotation scope'),
        ),
        const SizedBox(height: 8),
        TextField(
          controller: _reference,
          enabled: !locked && !_busy,
          decoration: _fieldDecoration('Reference'),
        ),
        const SizedBox(height: 8),
        _customerMenu(),
        const SizedBox(height: 8),
        DropdownButtonFormField<String?>(
          key: ValueKey(
            'quote-contact-${_contacts.any((contact) => contact['id'] == _contactId) ? _contactId : ''}',
          ),
          initialValue: _contacts.any((contact) => contact['id'] == _contactId)
              ? _contactId
              : null,
          isExpanded: true,
          decoration: _fieldDecoration('Contact'),
          items: [
            const DropdownMenuItem(value: null, child: Text('No contact')),
            for (final contact in _contacts)
              DropdownMenuItem(
                value: contact['id'] as String,
                child: Text(contact['name'] as String? ?? ''),
              ),
          ],
          onChanged: locked || _busy
              ? null
              : (value) => setState(() => _contactId = value),
        ),
        const SizedBox(height: 12),
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: ZoomColors.surface,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: ZoomColors.line),
          ),
          child: Column(
            children: [
              const _LineHeader(),
              for (var index = 0; index < _lines.length; index++)
                _invoiceLine(index, locked),
              if (!locked)
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton(
                    onPressed: () {
                      final line = _LineDraft();
                      _applyLineDefaults(line);
                      setState(() => _lines.add(line));
                    },
                    child: const Text('+ Add line'),
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        Text('Subtotal BHD ${totals.$1}    VAT BHD ${totals.$2}'),
        Text(
          'Total BHD ${totals.$3}',
          style: const TextStyle(
            color: zoomDarkBlue,
            fontSize: 20,
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            if (!locked)
              _invoiceButton(
                'Save draft',
                () => _saveDraft(closeEditor: false),
              ),
            if (!locked && _canWrite)
              _invoiceButton(
                'Issue quotation',
                _issueEditorQuotation,
                filled: true,
              ),
            _invoiceButton('Download PDF', _downloadEditorQuotation),
          ],
        ),
        const SizedBox(height: 8),
        const Text(
          'PDF uses the saved quotation and is written to Downloads. It is not emailed.',
        ),
      ],
    );
  }

  Widget _stampPicker() {
    final stamp = stampById(_stampId);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DropdownButtonFormField<String>(
          key: ValueKey('stamp-$_stampId'),
          initialValue: _stampId,
          isExpanded: true,
          decoration: _fieldDecoration('Stamp and signature'),
          items: [
            for (final choice in invoiceStamps)
              DropdownMenuItem(value: choice.id, child: Text(choice.label)),
          ],
          onChanged: _busy
              ? null
              : (value) {
                  if (value == null) {
                    return;
                  }
                  setState(() => _stampId = value);
                },
        ),
        const SizedBox(height: 8),
        Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Image.asset(stamp.asset, height: 72),
            const SizedBox(width: 16),
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Signature'),
                Image.asset(invoiceSignatureAsset, height: 36),
              ],
            ),
          ],
        ),
      ],
    );
  }

  InputDecoration _plainFieldDecoration() {
    return const InputDecoration(
      isDense: true,
      filled: true,
      fillColor: ZoomColors.surface,
      floatingLabelBehavior: FloatingLabelBehavior.never,
      contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 14),
      border: OutlineInputBorder(
        borderSide: BorderSide(color: ZoomColors.line),
      ),
      enabledBorder: OutlineInputBorder(
        borderSide: BorderSide(color: ZoomColors.line),
      ),
      focusedBorder: OutlineInputBorder(
        borderSide: BorderSide(color: ZoomColors.action, width: 1.5),
      ),
    );
  }

  InputDecoration _fieldDecoration(String? label, {String? hint}) {
    return InputDecoration(
      labelText: label,
      hintText: hint,
      isDense: true,
      filled: true,
      fillColor: Colors.white,
      contentPadding: const EdgeInsets.fromLTRB(12, 14, 12, 14),
      border: const OutlineInputBorder(),
      enabledBorder: const OutlineInputBorder(
        borderSide: BorderSide(color: Color(0xFFD0D7DC)),
      ),
    );
  }

  Widget _invoiceButton(
    String label,
    VoidCallback action, {
    bool filled = false,
  }) {
    final child = Text(label);
    if (filled) {
      return FilledButton(
        onPressed: _busy ? null : action,
        style: ledgerButtonStyle(),
        child: child,
      );
    }
    return OutlinedButton(
      onPressed: _busy ? null : action,
      style: zoomOutlineButtonStyle(),
      child: child,
    );
  }

  Widget _invoiceLine(int index, bool issued) {
    final line = _lines[index];
    final item = TextField(
              controller: line.description,
              enabled: !issued && !_busy,
              onChanged: issued || _busy ? null : (_) => setState(() {}),
              decoration: _fieldDecoration(null, hint: 'Item'),
            );
    final quantity = Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                FieldErrorText(_invoiceErrors['lines[$index].quantity']),
                TextField(
                  controller: line.quantity,
                  enabled: !issued && !_busy,
                  onChanged: issued || _busy
                      ? null
                      : (_) => setState(
                          () => _invoiceErrors.remove('lines[$index].quantity'),
                        ),
                  decoration: _fieldDecoration(null),
                ),
              ],
            );
    final price = Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                FieldErrorText(_invoiceErrors['lines[$index].unit_price']),
                TextField(
                  controller: line.price,
                  enabled: !issued && !_busy,
                  onChanged: issued || _busy
                      ? null
                      : (_) => setState(
                          () =>
                              _invoiceErrors.remove('lines[$index].unit_price'),
                        ),
                  decoration: _fieldDecoration(null, hint: '0.000'),
                ),
              ],
            );
    final vat = DropdownButtonFormField<String>(
              key: ValueKey('vat-$index-${line.vat}'),
              initialValue: line.vat,
              isExpanded: true,
              decoration: _fieldDecoration(null),
              items: [
                for (final option in _vatOptions)
                  DropdownMenuItem(value: option.$1, child: Text(option.$2)),
              ],
              onChanged: issued || _busy
                  ? null
                  : (value) => setState(() => line.vat = value ?? line.vat),
            );
    final amount = Text(_lineAmount(line), textAlign: TextAlign.right);
    final remove = SizedBox(
            width: 40,
            child: !issued && _lines.length > 1
                ? IconButton(
                    onPressed: _busy
                        ? null
                        : () {
                            line.dispose();
                            setState(() => _lines.removeAt(index));
                          },
                    icon: const Icon(Icons.delete_outline),
                  )
                : const SizedBox.shrink(),
          );
    final fields = [item, quantity, price, vat, amount];
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: zoomPhone(context)
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final field in fields) ...[
                  field,
                  const SizedBox(height: 8),
                ],
                remove,
              ],
            )
          : Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Expanded(flex: 4, child: item),
                const SizedBox(width: 8),
                Expanded(flex: 2, child: quantity),
                const SizedBox(width: 8),
                Expanded(flex: 2, child: price),
                const SizedBox(width: 8),
                Expanded(flex: 3, child: vat),
                const SizedBox(width: 8),
                Expanded(flex: 2, child: amount),
                remove,
              ],
            ),
    );
  }

  Map<String, dynamic>? _selectedCustomer() {
    for (final customer in _customers) {
      if (customer['id'] == _customerId) {
        return customer;
      }
    }
    return null;
  }

  String _selectedContactName() {
    for (final contact in _contacts) {
      if (contact['id'] == _contactId) {
        return contact['name'] as String? ?? '';
      }
    }
    return '';
  }

  String _lineVat(_LineDraft line) {
    try {
      final priced = priceSalesLine(
        quantity: parseQuantity(
          line.quantity.text.trim().isEmpty ? '1' : line.quantity.text,
        ),
        unitPrice: parseBhd(
          line.price.text.trim().isEmpty ? '0.000' : line.price.text,
        ),
        discountKind: line.discountKind,
        discountValue: line.discountKind == 'percent'
            ? parsePercent(
                line.discount.text.trim().isEmpty ? '0' : line.discount.text,
              )
            : parseBhd(
                line.discount.text.trim().isEmpty ? '0' : line.discount.text,
              ),
        taxRate: parseTaxRate(_vatRate(line.vat)),
      );
      return formatBhd(priced.tax);
    } on MoneyException {
      return '0.000';
    }
  }

  String _lineAmount(_LineDraft line) {
    try {
      final priced = priceSalesLine(
        quantity: parseQuantity(
          line.quantity.text.trim().isEmpty ? '1' : line.quantity.text,
        ),
        unitPrice: parseBhd(
          line.price.text.trim().isEmpty ? '0.000' : line.price.text,
        ),
        discountKind: line.discountKind,
        discountValue: line.discountKind == 'percent'
            ? parsePercent(
                line.discount.text.trim().isEmpty ? '0' : line.discount.text,
              )
            : parseBhd(
                line.discount.text.trim().isEmpty ? '0' : line.discount.text,
              ),
        taxRate: parseTaxRate(_vatRate(line.vat)),
      );
      return formatBhd(priced.total);
    } on MoneyException {
      return '—';
    }
  }

  (String, String, String) _invoiceTotals() {
    try {
      final priced = [
        for (final line in _lines)
          () {
            return priceSalesLine(
              quantity: parseQuantity(
                line.quantity.text.trim().isEmpty ? '1' : line.quantity.text,
              ),
              unitPrice: parseBhd(
                line.price.text.trim().isEmpty ? '0.000' : line.price.text,
              ),
              discountKind: line.discountKind,
              discountValue: line.discountKind == 'percent'
                  ? parsePercent(
                      line.discount.text.trim().isEmpty
                          ? '0'
                          : line.discount.text,
                    )
                  : parseBhd(
                      line.discount.text.trim().isEmpty
                          ? '0'
                          : line.discount.text,
                    ),
              taxRate: parseTaxRate(_vatRate(line.vat)),
            );
          }(),
      ];
      final totals = sumSalesLines(priced);
      return (
        formatBhd(totals.subtotal),
        formatBhd(totals.tax),
        formatBhd(totals.total),
      );
    } on MoneyException {
      return ('0.000', '0.000', '0.000');
    }
  }

  Future<void> _issueEditorInvoice() async {
    final saved = await _saveDraft(closeEditor: false);
    if (!saved || !mounted) {
      return;
    }
    final id = _open?['id'] as String?;
    final version = _open?['version'] as int?;
    if (id == null || version == null) {
      setState(() => _error = 'Save the draft before issuing it.');
      return;
    }
    await _confirmedCommand('Issue invoice', 'invoices/$id/issue', {
      'version': version,
    }, 'issue|$id|$version');
  }

  Future<void> _issueEditorQuotation() async {
    final saved = await _saveDraft(closeEditor: false);
    if (!saved || !mounted) {
      return;
    }
    final id = _open?['id'] as String?;
    final version = _open?['version'] as int?;
    if (id == null || version == null) {
      setState(() => _error = 'Save the draft before issuing it.');
      return;
    }
    await _confirmedCommand('Issue quotation', 'quotations/$id/issue', {
      'version': version,
    }, 'issue|$id|$version');
  }

  Future<void> _downloadEditorQuotation() async {
    if (_open == null) {
      final saved = await _saveDraft(closeEditor: false);
      if (!saved || !mounted) {
        return;
      }
    }
    await _writeQuotation(_editorQuotation());
  }

  Future<void> _writeQuotation(QuotationPrint quotation) async {
    try {
      final logo = await verticalLogoPng(verticalById(_verticalId).logoAsset);
      final bytes = await buildQuotationPdf(quotation, logoPng: logo);
      await _writeDownload('${quotation.number}.pdf', bytes);
    } on FormatException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = error.message;
      });
    }
  }

  QuotationPrint _editorQuotation() {
    final customer = _selectedCustomer();
    final company = verticalById(_verticalId);
    final lines = <QuotationPrintLine>[];
    var quoted = BigInt.zero;
    for (final line in _lines) {
      final amount = _quotedLineAmount(line);
      try {
        quoted += parseBhd(amount);
      } on MoneyException {
        quoted += BigInt.zero;
      }
      lines.add(
        QuotationPrintLine(
          description: line.description.text.trim().isEmpty
              ? 'Item'
              : line.description.text.trim(),
          quantity: line.quantity.text.trim().isEmpty
              ? '1'
              : line.quantity.text.trim(),
          rate: _moneyText(line.price.text),
          amount: amount,
        ),
      );
    }
    return QuotationPrint(
      number: invoiceDisplayNumber(
        _open?['document_number'] as String?,
        company.code,
      ),
      date: writtenDate(_date.text.trim()),
      validUntil: _secondary.text.trim().isEmpty
          ? '-'
          : writtenDate(_secondary.text.trim()),
      accountId: 'ZGC-${company.code}',
      clientName: customer?['name'] as String? ?? '',
      address: customer?['billing_address'] as String? ?? '',
      contact: _selectedContactName(),
      reference: _reference.text.trim(),
      scope: _description.text.trim(),
      lines: lines,
      total: formatBhd(quoted),
    );
  }

  QuotationPrint _savedQuotation(Map<String, dynamic> document) {
    final company = verticalById(_verticalId);
    final rows = _rows(document['lines']);
    final lines = <QuotationPrintLine>[];
    var quoted = BigInt.zero;
    for (final line in rows) {
      final amount = _quotedAmount(line);
      try {
        quoted += parseBhd(amount);
      } on MoneyException {
        quoted += BigInt.zero;
      }
      lines.add(
        QuotationPrintLine(
          description: line['description'] as String? ?? '',
          quantity: line['quantity'] as String? ?? '',
          rate: _moneyText(line['unit_price'] as String? ?? ''),
          amount: amount,
        ),
      );
    }
    final validUntil = document['valid_until'] as String? ?? '';
    return QuotationPrint(
      number: invoiceDisplayNumber(
        document['document_number'] as String?,
        company.code,
      ),
      date: writtenDate((document['quotation_date'] ?? '') as String),
      validUntil: validUntil.trim().isEmpty ? '-' : writtenDate(validUntil),
      accountId: 'ZGC-${company.code}',
      clientName: document['customer_name'] as String? ?? '',
      address: document['customer_address'] as String? ?? '',
      contact: document['contact_name'] as String? ?? '',
      reference: document['reference'] as String? ?? '',
      scope: document['description'] as String? ?? '',
      lines: lines,
      total: formatBhd(quoted),
    );
  }

  String _quotedLineAmount(_LineDraft line) {
    try {
      final priced = priceSalesLine(
        quantity: parseQuantity(
          line.quantity.text.trim().isEmpty ? '1' : line.quantity.text,
        ),
        unitPrice: parseBhd(
          line.price.text.trim().isEmpty ? '0.000' : line.price.text,
        ),
        discountKind: line.discountKind,
        discountValue: line.discountKind == 'percent'
            ? parsePercent(
                line.discount.text.trim().isEmpty ? '0' : line.discount.text,
              )
            : parseBhd(
                line.discount.text.trim().isEmpty ? '0' : line.discount.text,
              ),
        taxRate: parseTaxRate(_vatRate(line.vat)),
      );
      return formatBhd(priced.net);
    } on MoneyException {
      return '0.000';
    }
  }

  String _quotedAmount(Map<String, dynamic> line) {
    final net = line['net_amount'] as String?;
    if (net != null && net.trim().isNotEmpty) {
      return net;
    }
    return line['line_total'] as String? ?? '0.000';
  }

  String _moneyText(String value) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) {
      return '0.000';
    }
    try {
      return formatBhd(parseBhd(trimmed));
    } on MoneyException {
      return trimmed;
    }
  }

  Future<void> _downloadEditorPdf() async {
    if (_open == null) {
      final saved = await _saveDraft(closeEditor: false);
      if (!saved || !mounted) {
        return;
      }
    }
    await _writeTaxInvoice(_editorInvoice(), pdf: true);
  }

  Future<void> _downloadEditorWord() async {
    if (_open == null) {
      final saved = await _saveDraft(closeEditor: false);
      if (!saved || !mounted) {
        return;
      }
    }
    await _writeTaxInvoice(_editorInvoice(), pdf: false);
  }

  TaxInvoicePrint _editorInvoice() {
    final totals = _invoiceTotals();
    final customer = _selectedCustomer();
    final company = verticalById(_verticalId);
    return TaxInvoicePrint(
      number: invoiceDisplayNumber(
        _open?['document_number'] as String?,
        company.code,
      ),
      date: writtenDate(_date.text.trim()),
      accountId: 'ZGC-${company.code}',
      sellerName: company.name,
      clientName: customer?['name'] as String? ?? '',
      address: customer?['billing_address'] as String? ?? '',
      contact: _selectedContactName(),
      reference: _description.text.trim(),
      customerVat: customer?['tax_identifier'] as String? ?? '',
      description: _description.text.trim(),
      lines: [
        for (final line in _lines)
          InvoiceWordLine(
            item: line.description.text.trim().isEmpty
                ? 'Item'
                : line.description.text.trim(),
            quantity: line.quantity.text.trim(),
            price: line.price.text.trim().isEmpty
                ? '0.000'
                : line.price.text.trim(),
            vat: _lineVat(line),
            amount: _lineAmount(line),
          ),
      ],
      subtotal: totals.$1,
      vat: totals.$2,
      total: totals.$3,
    );
  }

  Future<void> _writeTaxInvoice(
    TaxInvoicePrint invoice, {
    required bool pdf,
  }) async {
    try {
      final logo = await verticalLogoPng(verticalById(_verticalId).logoAsset);
      final stamp = (await rootBundle.load(stampById(_stampId).asset)).buffer
          .asUint8List();
      final signature = (await rootBundle.load(invoiceSignatureAsset)).buffer
          .asUint8List();
      final bytes = pdf
          ? await buildTaxInvoicePdf(
              invoice,
              logoPng: logo,
              stampPng: stamp,
              signaturePng: signature,
            )
          : await buildTaxInvoiceDocx(invoice, logoPng: logo, stampPng: stamp);
      await _writeDownload(
        pdf ? '${invoice.number}.pdf' : '${invoice.number}.docx',
        bytes,
      );
    } on FormatException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = error.message;
      });
    }
  }

  Future<void> _writeDownload(String filename, List<int> bytes) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final saved = await saveToDownloads(filename, bytes);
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
        _error = 'The file could not be saved. Close it if it is already open.';
      });
    }
  }

  Future<String?> _receivableControl() async {
    try {
      final controls = await widget.sales.get(
        widget.token,
        'companies/${widget.companyId}/control-accounts',
      );
      final rows = controls['control_accounts'];
      if (rows is! List) {
        return null;
      }
      for (final row in rows) {
        if (row is Map && row['role'] == 'accounts_receivable') {
          return row['account_id'] as String?;
        }
      }
    } on LedgerException {
      return null;
    }
    return null;
  }

  Widget _fieldGap(Widget child) {
    return Padding(padding: const EdgeInsets.only(bottom: 16), child: child);
  }

  Widget _editor() {
    if (_area == 'receipts') {
      return _receiptEditor();
    }
    final invoice = _area == 'invoices';
    return ZoomFormCard(
      title: invoice ? 'Invoice' : 'Quotation',
      note: invoice
          ? 'Save this draft before attaching payment proof. An attachment does not mark the invoice paid.'
          : null,
      children: [
        _customerMenu(),
        _contactMenu(),
        AccountingDateField(
          controller: _date,
          label: invoice ? 'Invoice date' : 'Quotation date',
        ),
        AccountingDateField(
          controller: _secondary,
          label: invoice ? 'Due date' : 'Valid until',
        ),
        TextField(
          controller: _reference,
          decoration: const InputDecoration(labelText: 'Reference'),
        ),
        TextField(
          controller: _description,
          decoration: const InputDecoration(labelText: 'Description'),
        ),
        TextField(
          controller: _operation,
          decoration: const InputDecoration(
            labelText: 'External job reference',
          ),
        ),
        Text(_preview(), style: ZoomType.body),
        for (var index = 0; index < _lines.length; index++) _lineEditor(index),
        Align(
          alignment: Alignment.centerLeft,
          child: ZoomOutlineButton(
            label: 'Add line',
            onPressed: () => setState(() => _lines.add(_LineDraft())),
          ),
        ),
        ZoomButtonRow(
          expand: true,
          children: [
            ZoomQuietButton(
              label: 'Back',
              onPressed: _busy ? null : () => setState(() => _editing = false),
            ),
            ZoomPrimaryButton(
              label: 'Save draft',
              onPressed: _busy ? null : () => _saveDraft(),
            ),
          ],
        ),
      ],
    );
  }

  Widget _receiptEditor() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _fieldGap(_customerMenu(outlined: true)),
        _fieldGap(_contactMenu(outlined: true)),
        _fieldGap(
          AccountingDateField(controller: _date, label: 'Receipt date'),
        ),
        _fieldGap(
          TextField(
            controller: _reference,
            decoration: _fieldDecoration(
              'Reference',
              hint: 'Cheque, transfer, or your own note',
            ),
          ),
        ),
        _fieldGap(
          TextField(
            controller: _description,
            decoration: _fieldDecoration('Description'),
          ),
        ),
        _fieldGap(
          _accountMenu(
            'Cash or bank account',
            _cashAccountId,
            'asset',
            (value) => _cashAccountId = value,
            excludeId: _receivableAccountId,
            moneyOnly: true,
            helper: 'This is the bank or cash account the money went into. Accounts receivable is not listed.',
          ),
        ),
        _fieldGap(
          TextField(
            controller: _amount,
            decoration: _fieldDecoration(
              'Amount',
              hint: 'Total received, such as 1222.100',
            ),
          ),
        ),
        _fieldGap(_invoiceMenu(outlined: true)),
        _fieldGap(
          TextField(
            controller: _allocateAmount,
            decoration: _fieldDecoration(
              'Amount to allocate now',
              hint: 'Can be less than the amount received',
            ),
          ),
        ),
        ZoomButtonRow(
          expand: true,
          children: [
            ZoomQuietButton(
              label: 'Back',
              onPressed: _busy ? null : () => setState(() => _editing = false),
            ),
            ZoomPrimaryButton(
              label: 'Post receipt',
              onPressed: _busy ? null : _postReceipt,
            ),
          ],
        ),
      ],
    );
  }

  Widget _contactMenu({bool outlined = false}) {
    return DropdownButtonFormField<String?>(
      initialValue: _contactId,
      isExpanded: true,
      decoration: outlined
          ? _fieldDecoration('Contact')
          : const InputDecoration(labelText: 'Contact'),
      items: [
        const DropdownMenuItem(value: null, child: Text('No contact')),
        for (final contact in _contacts)
          DropdownMenuItem(
            value: contact['id'] as String,
            child: Text(contact['name'] as String? ?? ''),
          ),
      ],
      onChanged: (value) => setState(() => _contactId = value),
    );
  }

  Widget _lineEditor(int index) {
    final line = _lines[index];
    return Column(
      children: [
        TextField(
          controller: line.description,
          decoration: const InputDecoration(labelText: 'Line description'),
        ),
        TextField(
          controller: line.quantity,
          decoration: const InputDecoration(labelText: 'Quantity'),
        ),
        TextField(
          controller: line.price,
          decoration: const InputDecoration(labelText: 'Unit price'),
        ),
        DropdownButtonFormField<String>(
          initialValue: line.discountKind,
          decoration: const InputDecoration(labelText: 'Discount'),
          items: const [
            DropdownMenuItem(value: 'amount', child: Text('Amount')),
            DropdownMenuItem(value: 'percent', child: Text('Percent')),
          ],
          onChanged: (value) =>
              setState(() => line.discountKind = value ?? 'amount'),
        ),
        TextField(
          controller: line.discount,
          decoration: const InputDecoration(labelText: 'Discount value'),
        ),
        DropdownButtonFormField<String>(
          key: ValueKey('line-vat-$index-${line.vat}'),
          initialValue: line.vat,
          isExpanded: true,
          decoration: const InputDecoration(labelText: 'VAT'),
          items: [
            for (final option in _vatOptions)
              DropdownMenuItem(value: option.$1, child: Text(option.$2)),
          ],
          onChanged: (value) => setState(() => line.vat = value ?? line.vat),
        ),
        if (_area == 'invoices')
          _accountMenu(
            'Revenue account',
            line.revenueAccountId ?? _revenueAccountId,
            'income',
            (value) => line.revenueAccountId = value,
          ),
      ],
    );
  }

  Widget _detail() {
    final document = _open!;
    final number =
        document['document_number'] as String? ??
        'Assigned automatically when issued.';
    final taxable = _rows(document['lines'])
        .any((line) => line['tax_treatment'] != 'out_of_scope');
    final heading = _area == 'quotations'
        ? 'Quotation'
        : _area == 'receipts'
        ? 'Receipt'
        : taxable
        ? 'فاتورة ضريبية'
        : 'فاتورة';
    final id = document['id'] as String;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(heading, style: ZoomType.sectionTitle),
        Text(document['company_legal_name'] as String? ?? widget.companyName),
        Text('$number  ${document['customer_name'] ?? ''}'),
        Text('Total ${document['total'] ?? document['amount'] ?? ''}'),
        Text(
          _area == 'receipts'
              ? 'Unallocated ${document['unallocated_amount'] ?? ''}'
              : 'Outstanding ${document['outstanding'] ?? ''} · ${settlementLabel('${document['settlement'] ?? document['state'] ?? ''}')}${document['overdue'] == true ? ' · Overdue' : ''}',
        ),
        if (_area == 'invoices')
          Text(
            'Receipts ${document['allocated_receipts'] ?? '0.000'} · credits ${document['applied_credits'] ?? '0.000'}',
          ),
        if (_area == 'invoices' || _area == 'receipts')
          AttachmentsPanel(
            sales: widget.sales,
            token: widget.token,
            companyId: widget.companyId,
            sourceKind: _area == 'invoices'
                ? 'customer-invoices'
                : 'customer-receipts',
            sourceId: id,
            canWrite: _canWrite,
            canManage: _canManage,
            customerId: document['organization_id'] as String?,
            receipts: _receipts,
            cashAccounts: _accounts,
            onPaymentRecorded: () => _openDocument(document),
          ),
        if (document['journal_id'] != null)
          Text(
            'Journal ${document['journal_number'] ?? document['journal_id']}',
          ),
        if (_area == 'invoices') ...[
          const SizedBox(height: 12),
          _stampPicker(),
          const SizedBox(height: 12),
        ],
        ZoomButtonRow(
          children: [
            ZoomOutlineButton(
              label: _area == 'invoices' && document['state'] == 'draft'
                  ? 'Download draft PDF'
                  : 'Download PDF',
              onPressed: _busy
                  ? null
                  : () {
                      if (_area == 'invoices' && document['state'] == 'draft') {
                        _writeTaxInvoice(_savedInvoice(document), pdf: true);
                      } else if (_area == 'quotations') {
                        _writeQuotation(_savedQuotation(document));
                      } else {
                        _printServerPdf(_area, id, '$number.pdf', print: false);
                      }
                    },
            ),
            if (_area == 'invoices' || _area == 'receipts')
              ZoomOutlineButton(
                label: _area == 'invoices' && document['state'] == 'draft'
                    ? 'Print draft'
                    : 'Print',
                onPressed: _busy
                    ? null
                    : () => _printServerPdf(
                        _area,
                        id,
                        '$number.pdf',
                        print: true,
                      ),
              ),
            if (_area == 'invoices')
              ZoomOutlineButton(
                label: 'Download Word',
                onPressed: _busy
                    ? null
                    : () => _writeTaxInvoice(_savedInvoice(document), pdf: false),
              ),
            if (_canWrite &&
                _area == 'invoices' &&
                document['state'] == 'issued' &&
                _stillOpen('${document['outstanding'] ?? ''}'.trim()))
              ZoomPrimaryButton(
                label: 'Record payment',
                onPressed: _busy ? null : () => _markPaid(document),
              ),
          ],
        ),
        if (_canWrite && document['state'] == 'issued' && _area == 'invoices')
          PopupMenuButton<String>(
            onSelected: (value) {
              if (value == 'statement') {
                setState(() {
                  _statementCustomerId = document['organization_id'] as String?;
                  _area = 'statement';
                  _open = null;
                });
              } else if (value == 'correct') {
                setState(() {
                  _correctionInvoiceId = id;
                  _area = 'corrections';
                  _open = null;
                  _notice =
                      'The invoice is selected for a credit or extra charge. Nothing is posted until you save the correction.';
                });
              }
            },
            itemBuilder: (context) => const [
              PopupMenuItem(
                value: 'statement',
                child: Text('Open customer statement'),
              ),
              PopupMenuItem(
                value: 'correct',
                child: Text('Correct invoice'),
              ),
            ],
            child: const Padding(
              padding: EdgeInsets.symmetric(vertical: 12),
              child: Text('More actions'),
            ),
          ),
        if (_area == 'invoices')
          for (final linked in _rows(document['linked_receipts']))
            TextButton(
              onPressed: () => _openLinked('receipts', '${linked['id']}'),
              child: Text(
                'Receipt ${linked['document_number']} ${linked['amount']}',
              ),
            ),
        if (_area == 'invoices')
          for (final linked in _rows(document['linked_corrections']))
            TextButton(
              onPressed: () {
                setState(() {
                  _correctionInvoiceId = id;
                  _area = 'corrections';
                  _open = null;
                });
              },
              child: Text(
                '${linked['document_type']} ${linked['document_number']} ${linked['amount']} ${linked['state']}',
              ),
            ),
        if (_canWrite && document['state'] == 'draft' && _area != 'receipts')
          ZoomButtonRow(
            children: [
              ZoomOutlineButton(
                label: 'Edit draft',
                onPressed: _busy ? null : () => _editOpen(document),
              ),
              ZoomQuietButton(
                label: 'Cancel draft',
                onPressed: _busy
                    ? null
                    : () => _versionCommand(
                        'Cancel draft',
                        '$_area/$id/cancel',
                        document['version'] as int,
                      ),
              ),
              ZoomPrimaryButton(
                label: 'Issue',
                onPressed: _busy
                    ? null
                    : () => _confirmedCommand(
                        'Issue $number',
                        '$_area/$id/issue',
                        {'version': document['version']},
                        'issue|$id|${document['version']}',
                      ),
              ),
            ],
          ),
        if (_canWrite && _area == 'quotations' && document['state'] == 'issued')
          Align(
            alignment: Alignment.centerLeft,
            child: ZoomPrimaryButton(
              label: 'Accept',
              onPressed: _busy
                  ? null
                  : () => _versionCommand(
                      'Accept quotation',
                      'quotations/$id/accept',
                      null,
                    ),
            ),
          ),
        if (_canWrite &&
            _area == 'quotations' &&
            (document['state'] == 'issued' || document['state'] == 'accepted'))
          Align(
            alignment: Alignment.centerLeft,
            child: ZoomQuietButton(
              label: 'Cancel quotation',
              onPressed: _busy
                  ? null
                  : () => _versionCommand(
                      'Cancel quotation',
                      'quotations/$id/cancel',
                      document['version'] as int,
                    ),
            ),
          ),
        if (_canWrite &&
            _area == 'quotations' &&
            (document['state'] == 'issued' ||
                document['state'] == 'accepted')) ...[
          _accountMenu(
            'Revenue account for the invoice',
            _revenueAccountId,
            'income',
            (value) => _revenueAccountId = value,
          ),
          Align(
            alignment: Alignment.centerLeft,
            child: ZoomPrimaryButton(
              label: 'Convert to invoice',
              onPressed: _busy
                  ? null
                  : () => _confirmedCommand(
                      'Convert to invoice',
                      'quotations/$id/convert',
                      {
                        'invoice_date': _date.text.trim(),
                        'due_date': _secondary.text.trim(),
                        'revenue_account_id': _revenueAccountId,
                      },
                      'convert|$id|${_date.text}|${_secondary.text}|$_revenueAccountId',
                    ),
            ),
          ),
        ],
        if (_canWrite &&
            _area == 'receipts' &&
            document['state'] == 'posted' &&
            document['unallocated_amount'] != '0.000') ...[
          _invoiceMenu(),
          TextField(
            controller: _allocateAmount,
            decoration: const InputDecoration(labelText: 'Allocation amount'),
          ),
          Align(
            alignment: Alignment.centerLeft,
            child: ZoomPrimaryButton(
              label: 'Allocate to invoice',
              onPressed: _busy ? null : () => _allocate(id),
            ),
          ),
        ],
        if (_canWrite && _area == 'receipts' && document['state'] == 'posted')
          Align(
            alignment: Alignment.centerLeft,
            child: ZoomDangerButton(
              label: 'Reverse receipt',
              onPressed: _busy
                  ? null
                  : () => _confirmedCommand(
                      'Reverse receipt',
                      'receipts/$id/reverse',
                      {
                        'reversal_date': _date.text.trim(),
                        'reason': _reason.text.trim().isEmpty
                            ? 'Reversed from the sales screen'
                            : _reason.text.trim(),
                      },
                      'reverse|$id|${_date.text}|${_reason.text}',
                    ),
            ),
          ),
        Align(
          alignment: Alignment.centerLeft,
          child: ZoomQuietButton(
            label: 'Back to the list',
            onPressed: () => setState(() => _open = null),
          ),
        ),
      ],
    );
  }

  void _editOpen(Map<String, dynamic> document) {
    _customerId = document['organization_id'] as String?;
    _contactId = document['contact_id'] as String?;
    _date.text =
        (document['invoice_date'] ?? document['quotation_date'] ?? _date.text)
            as String;
    _secondary.text =
        (document['due_date'] ?? document['valid_until'] ?? _secondary.text)
            as String;
    _reference.text = document['reference'] as String? ?? '';
    _description.text = document['description'] as String? ?? '';
    _operation.text = document['operation_reference'] as String? ?? '';
    for (final line in _lines) {
      line.dispose();
    }
    _lines.clear();
    for (final row in _rows(document['lines'])) {
      final line = _LineDraft();
      line.description.text = row['description'] as String? ?? '';
      line.quantity.text = row['quantity'] as String? ?? '1';
      line.price.text = row['unit_price'] as String? ?? '';
      line.discountKind = row['discount_kind'] as String? ?? 'amount';
      line.discount.text = row['discount_value'] as String? ?? '0';
      line.taxCodeId = row['tax_code_id'] as String?;
      final treatment = row['tax_treatment'] as String?;
      if (_vatOptions.any((option) => option.$1 == treatment)) {
        line.vat = treatment!;
      }
      line.revenueAccountId = row['revenue_account_id'] as String?;
      _lines.add(line);
    }
    if (_lines.isEmpty) {
      _lines.add(_LineDraft());
    }
    setState(() => _editing = true);
    _contactsFor(_customerId);
  }

  Future<void> _openDocument(Map<String, dynamic> row) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final document = await widget.sales.document(
        widget.token,
        widget.companyId,
        _area,
        row['id'] as String,
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _open = document;
        _busy = false;
      });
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

  Future<void> _allocate(String receiptId) async {
    await _confirmedCommand(
      'Allocate receipt',
      'receipts/$receiptId/allocations',
      {
        'allocation_date': _date.text.trim(),
        'allocations': [
          {
            'invoice_id': _allocateInvoiceId,
            'amount': _allocateAmount.text.trim(),
          },
        ],
      },
      'allocate|$receiptId|$_allocateInvoiceId|${_allocateAmount.text}|${_date.text}',
    );
  }

  Future<void> _postReceipt() async {
    final allocations = _allocateInvoiceId == null
        ? <Map<String, String>>[]
        : [
            {
              'invoice_id': _allocateInvoiceId!,
              'amount': _allocateAmount.text.trim().isEmpty
                  ? _amount.text.trim()
                  : _allocateAmount.text.trim(),
            },
          ];
    await _confirmedCommand('Post receipt', 'receipts', {
      'organization_id': _customerId,
      'receipt_date': _date.text.trim(),
      'cash_account_id': _cashAccountId,
      'amount': _amount.text.trim(),
      'reference': _reference.text.trim(),
      'description': _description.text.trim(),
      'allocations': allocations,
    }, _fingerprint());
  }

  Widget _invoiceMenu({bool outlined = false}) {
    final open = _invoices.where((invoice) {
      final sameCustomer =
          _customerId == null || invoice['organization_id'] == _customerId;
      final outstanding = invoice['outstanding'];
      return sameCustomer &&
          outstanding != '0.000' &&
          invoice['state'] == 'issued';
    });
    final choices = open.toList();
    if (choices.isEmpty) {
      return const Text(
        'No unpaid invoice for this customer yet. The receipt can still be posted and kept on account.',
      );
    }
    return DropdownButtonFormField<String>(
      key: ValueKey('allocate-$_allocateInvoiceId'),
      initialValue: _choice(
        _allocateInvoiceId,
        choices.map((invoice) => invoice['id'] as String),
      ),
      isExpanded: true,
      decoration: outlined
          ? _fieldDecoration(
              'Invoice to allocate',
              hint: 'Optional. Same customer, still outstanding',
            )
          : const InputDecoration(labelText: 'Invoice to allocate'),
      items: [
        for (final invoice in open)
          DropdownMenuItem(
            value: invoice['id'] as String,
            child: Text(
              '${invoice['document_number'] ?? 'Assigned automatically when issued.'} ${invoice['outstanding']}',
            ),
          ),
      ],
      onChanged: (value) => setState(() => _allocateInvoiceId = value),
    );
  }

  TaxInvoicePrint _savedInvoice(Map<String, dynamic> document) {
    final company = verticalById(_verticalId);
    final lines = _rows(document['lines']);
    return TaxInvoicePrint(
      number: invoiceDisplayNumber(
        document['document_number'] as String?,
        company.code,
      ),
      date: writtenDate(
        (document['invoice_date'] ?? document['document_date'] ?? '') as String,
      ),
      accountId: 'ZGC-${company.code}',
      sellerName: company.name,
      clientName: document['customer_name'] as String? ?? '',
      address: document['customer_address'] as String? ?? '',
      contact: document['contact_name'] as String? ?? '',
      reference: document['reference'] as String? ?? '',
      customerVat: document['customer_tax_identifier'] as String? ?? '',
      description: document['description'] as String? ?? '',
      lines: [
        for (final line in lines)
          InvoiceWordLine(
            item: line['description'] as String? ?? '',
            quantity: line['quantity'] as String? ?? '',
            price: line['unit_price'] as String? ?? '',
            vat: line['tax_amount'] as String? ?? '0.000',
            amount: line['line_total'] as String? ?? '',
          ),
      ],
      subtotal: document['subtotal'] as String? ?? '0.000',
      vat: document['tax_total'] as String? ?? '0.000',
      total: document['total'] as String? ?? '0.000',
    );
  }

  Future<void> _createCustomer() async {
    final created = await showNewPartyDialog(
      context,
      title: 'New customer',
      customer: true,
      supplier: false,
      companyCode: verticalById(_verticalId).code,
      create: (party) => widget.ledger.createOrganization(
        widget.token,
        widget.companyId,
        party,
      ),
    );
    if (created == null || !mounted) {
      return;
    }
    final id = created['id'] as String;
    setState(() {
      if (created['is_customer'] == true) {
        _customers = [..._customers, created];
      }
      _customerId = id;
      _customerMenuEpoch++;
      _error = null;
    });
    _contactsFor(id);
  }

  Widget _customerMenu({bool outlined = false, bool canAdd = true}) {
    if (_customers.isEmpty && !(canAdd && _canWrite)) {
      return const Text('Add a customer in Parties first.');
    }
    final selected = _choice(
      _customerId,
      _customers.map((customer) => customer['id'] as String),
    );
    final menu = DropdownButtonFormField<String>(
      key: ValueKey('customer-$selected-$_customerMenuEpoch'),
      initialValue: selected,
      isExpanded: true,
      menuMaxHeight: 280,
      decoration: outlined
          ? _fieldDecoration('Customer')
          : const InputDecoration(labelText: 'Customer'),
      items: [
        if (canAdd && _canWrite) newPartyMenuItem('Customer'),
        for (final customer in _customers)
          DropdownMenuItem(
            value: customer['id'] as String,
            child: Text(customer['name'] as String? ?? ''),
          ),
      ],
      onChanged: (value) {
        if (value == newPartyValue) {
          setState(() => _customerMenuEpoch++);
          _createCustomer();
          return;
        }
        setState(() => _customerId = value);
        _contactsFor(value);
      },
    );
    return partyField(
      field: menu,
      canAdd: canAdd && _canWrite,
      label: 'Customer',
      onAdd: _busy ? null : _createCustomer,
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
        setState(() => _bankLabels = labels);
      }
    } on LedgerException {
      // The receipt still posts to the selected ledger account.
    }
  }

  String _cashLabel(LedgerAccount account) {
    final bank = _bankLabels[account.id];
    if (bank == null) {
      return '${account.code} ${account.name}';
    }
    return '$bank — ${account.code} ${account.name}';
  }

  Widget _accountMenu(
    String label,
    String? value,
    String type,
    void Function(String? value) assign, {
    String? excludeId,
    String? helper,
    bool moneyOnly = false,
  }) {
    final accounts = _accounts
        .where(
          (account) =>
              account.accountType == type &&
              account.id != excludeId &&
              (!moneyOnly ||
                  account.cashEquivalent ||
                  _bankLabels.containsKey(account.id)),
        )
        .toList();
    if (accounts.isEmpty) {
      return Text('No $label yet. Add one in Setup.');
    }
    return DropdownButtonFormField<String>(
      key: ValueKey('$label-$value'),
      initialValue: _choice(value, accounts.map((account) => account.id)),
      isExpanded: true,
      menuMaxHeight: 280,
      decoration: helper == null
          ? InputDecoration(labelText: label)
          : _fieldDecoration(label)
                .copyWith(helperText: helper, helperMaxLines: 3),
      items: [
        for (final account in accounts)
          DropdownMenuItem(
            value: account.id,
            child: Text(_cashLabel(account)),
          ),
      ],
      onChanged: (selected) => setState(() => assign(selected)),
    );
  }
}

class _LineHeader extends StatelessWidget {
  const _LineHeader();

  @override
  Widget build(BuildContext context) {
    if (zoomPhone(context)) {
      return const SizedBox.shrink();
    }
    return Container(
      height: 40,
      color: ZoomColors.heading,
      padding: const EdgeInsets.symmetric(horizontal: ZoomSpace.chip),
      child: const Row(
        children: [
          Expanded(flex: 4, child: Text('Item', style: ZoomType.tableHeader)),
          SizedBox(width: ZoomSpace.chip),
          Expanded(flex: 2, child: Text('Qty', style: ZoomType.tableHeader)),
          SizedBox(width: ZoomSpace.chip),
          Expanded(flex: 2, child: Text('Price', style: ZoomType.tableHeader)),
          SizedBox(width: ZoomSpace.chip),
          Expanded(flex: 3, child: Text('VAT', style: ZoomType.tableHeader)),
          SizedBox(width: ZoomSpace.chip),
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
