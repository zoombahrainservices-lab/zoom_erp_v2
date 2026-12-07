import 'dart:async';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter/material.dart';

import 'amount_input.dart';
import 'attachments_panel.dart';
import 'banking_api.dart';
import 'commercial_pdf.dart';
import 'connection_screen.dart';
import 'corrections_screen.dart';
import 'currency_field.dart';
import 'date_fields.dart';
import 'record_removal.dart';
import 'document_images.dart';
import 'document_marks_panel.dart';
import 'field_error.dart';
import 'file_drop.dart';
import 'import_api.dart';
import 'invoice_pack.dart';
import 'invoice_payment_form.dart';
import 'invoice_word.dart';
import 'ledger_api.dart';
import 'list_report_pdf.dart';
import 'local_files.dart';
import 'ledger_page.dart';
import 'operation_recovery.dart';
import 'zoom_layout.dart';
import 'zoom_design.dart';
import 'logo_png.dart';
import 'money.dart';
import 'money_accounts.dart';
import 'party_form.dart';
import 'party_prompt.dart';
import 'party_search_field.dart';
import 'proof_pdf_view.dart';
import 'quotation_pdf.dart';
import 'report_excel.dart';
import 'sales_activity_panel.dart';
import 'sales_api.dart';
import 'sales_math.dart';
import 'logistics_invoice_pdf.dart';
import 'tax_invoice_docx.dart';
import 'tax_invoice_pdf.dart';
import 'verticals.dart';
import 'document_files.dart';
import 'job_link_section.dart';
import 'jobs_screen.dart';
import 'project_summary_panel.dart';
import 'jobs_api.dart';
import 'journal_items_view.dart';
import 'record_api.dart';
import 'shell/zoom_nav.dart';
import 'ui/list_memory.dart';
import 'ui/record_panel.dart';
import 'ui/zoom_control_panel.dart';
import 'ui/zoom_list_view.dart';
import 'ui/zoom_record_form.dart';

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
    this.initialOrganizationId,
    this.username = '',
    this.serverIdentity = '',
    this.statementView,
    this.initialDocumentId,
    this.invoiceListPilot = false,
    super.key,
  });

  /// Sales invoices open with one bounded list request and load editor data
  /// only when Add, Edit, or a document action needs it. The server turns
  /// this on per deployment, so turning it off restores the earlier loading.
  final bool invoiceListPilot;

  /// Which statements view the shell opened: `activity`, `statement`, or `aging`.
  final String? statementView;

  /// Opens this document once the list has loaded.
  final String? initialDocumentId;

  final LedgerApi ledger;
  final SalesApi sales;
  final String token;
  final String companyId;
  final String companyName;
  final String role;
  final String initialArea;
  final bool openEditor;
  final String? initialOrganizationId;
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
  String unit = '';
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

class _SalesScreenState extends State<SalesScreen> with RefreshOnChange {
  static const _pageSize = 50;
  final _listGeneration = LoadGeneration();
  List<Map<String, dynamic>> _listRows = const [];
  Map<String, dynamic> _listPage = const {};
  final _cursors = <String?>[null];
  String? _listArea;
  var _listLoading = false;
  String? _listError;
  var _documentHandled = false;
  late final _records = RecordApi(widget.sales);
  late final _jobs = JobsApi(widget.sales);
  var _receiptMarks = const DocumentMarkSelection(
    recorded: false,
    usingLegacy: true,
  );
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
  final _listFrom = TextEditingController();
  final _listTo = TextEditingController();
  final _asOf = TextEditingController();
  final _taxCode = TextEditingController();
  final _taxName = TextEditingController();
  final _currency = CurrencyDraft();
  final List<_LineDraft> _lines = [_LineDraft()];
  List<Map<String, dynamic>> _customers = const [];
  String? _copiedFromId;
  Map<String, dynamic>? _paymentInvoice;
  List<LedgerAccount> _accounts = const [];
  Map<String, String> _bankLabels = const {};
  List<InvoiceBank> _banks = const [];
  String? _bankAccountId;
  List<Map<String, dynamic>> _taxCodes = const [];
  List<Map<String, dynamic>> _contacts = const [];
  List<Map<String, dynamic>> _invoices = const [];
  List<Map<String, dynamic>> _receipts = const [];
  Map<String, dynamic>? _open;
  String _area = 'invoices';
  String? _customerId;
  String? _contactId;
  String? _cashAccountId;
  String? _receivableAccountId;
  Set<String> _notMoneyIds = const {};
  Set<String> _mappedMoneyIds = const {};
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
  int _paymentDays = 30;
  var _dueFollowsIssue = true;
  String _verticalId = 'group';
  List<Map<String, dynamic>> _activities = const [];
  String? _activityId;
  Map<String, dynamic>? _invoiceProject;
  String? _projectHint;
  var _offerProjects = false;
  var _projectLookup = 0;
  String _logoAsset = officialGroupLogoAsset;
  DocumentMarkSelection _marks = const DocumentMarkSelection(
    recorded: false,
    usingLegacy: true,
  );
  String? _correctionInvoiceId;
  bool _returnPrefill = false;
  bool _cancellingInvoice = false;
  String? _panelTab;
  String? _statementCustomerId;
  final _invoiceFiles = <PickedLocalFile>[];
  var _invoiceFileEpoch = 0;

  /// Editor and document data the pilot loads on first use, once per visit.
  Future<bool>? _support;
  var _supportReady = false;
  var _supportLoading = false;
  Future<String?>? _appearance;
  final _customerLoads = <String, Future<void>>{};
  final _customerCache = <String, Map<String, dynamic>>{};
  final _customerTried = <String>{};
  String? _listRequest;
  var _writes = 0;

  /// Set when an edit was sent and the response was lost. Success is reported
  /// only after a later response, or a read, confirms this exact change.
  String? _unconfirmedEdit;
  Completer<void>? _listAbort;
  var _listShown = false;
  double? _listOffset;
  var _showEditorFiles = false;

  bool get _pilot => widget.invoiceListPilot && _area == 'invoices';

  bool get _canWrite =>
      widget.role == 'company_administrator' || widget.role == 'accountant';

  final _selectedRows = <String>{};
  var _selecting = false;
  final _documentArtCache =
      <
        String,
        Future<({Uint8List logo, Uint8List? stamp, Uint8List? signature})>
      >{};

  String? get _removalKind => switch (_area) {
    'invoices' => 'sales_invoice',
    'quotations' => 'sales_quotation',
    'receipts' => 'customer_receipt',
    'corrections' => 'customer_correction',
    _ => null,
  };

  String _removalLabel(Map<String, dynamic> row) {
    final state = '${row['state'] ?? ''}';
    return switch (_area) {
      'invoices' when state == 'draft' => 'Delete draft',
      'invoices' => 'Credit invoice',
      'quotations' => 'Cancel quotation',
      'receipts' => 'Reverse receipt',
      'corrections' => 'Reverse credit',
      _ => 'Review removal',
    };
  }

  Future<void> _askRemoval(List<String> ids, {String? action}) {
    final kind = _removalKind;
    if (kind == null) {
      return Future.value();
    }
    return confirmRecordRemoval(
      context: context,
      post: (path, body) =>
          widget.sales.command(widget.token, widget.companyId, path, body),
      kind: kind,
      ids: ids,
      preferredAction: action,
      onFinished: _afterWrite,
    );
  }

  List<ZoomRowAction> _invoiceRowActions(Map<String, dynamic> row) {
    final id = '${row['id']}';
    final state = '${row['state'] ?? ''}';
    ZoomRowAction action(
      String name,
      String label,
      VoidCallback onSelected, {
      String? reason,
    }) {
      final blocked = reason != null;
      return ZoomRowAction(
        key: Key('invoice-$name-$id'),
        label: label,
        enabled: !blocked,
        reason: reason,
        onSelected: blocked ? () {} : onSelected,
      );
    }

    return [
      if (_canWrite)
        action(
          'select',
          _selectedRows.contains(id) ? 'Deselect' : 'Select',
          () => _selectInvoice(id),
        ),
      action('view', 'View / Edit', () => _viewInvoice(row)),
      if (_canWrite)
        action(
          'return',
          'Convert to Return',
          () => _convertToReturn(row),
          reason: _returnReason(state),
        ),
      if (_noteCount(row) == 0 && _canWrite)
        action(
          'delivery',
          'Create Delivery Note',
          () => _createDeliveryNote(row),
        ),
      if (_noteCount(row) > 0) ...[
        action(
          'delivery',
          'Preview Delivery Note',
          () => _previewDeliveryNote(row),
        ),
        if (_canWrite)
          action(
            'delivery-create',
            'Create Delivery Note',
            () => _createDeliveryNote(row),
          ),
      ],
      action('payments', 'Payment History', () => _showPaymentHistory(row)),
      if (_canWrite && state == 'issued')
        action('cancel', 'Cancel Invoice', () => _cancelIssued(row)),
      if (_canWrite && state == 'draft')
        action(
          'delete',
          'Delete Draft',
          () => _askRemoval([id], action: 'cancel'),
        ),
      if (_canWrite)
        action('duplicate', 'Duplicate', () => _duplicateInvoice(row)),
      action('pdf', 'Open PDF', () => _pdfInvoice(row)),
      action('preview', 'Preview', () => _previewInvoice(row)),
      action('print', 'Print', () => _printInvoice(row)),
      if (_canWrite)
        action(
          'history',
          'View History',
          () => _viewInvoice(row, history: true),
        ),
    ];
  }

  void _selectInvoice(String id) {
    setState(() {
      if (_selectedRows.remove(id)) {
        if (_selectedRows.isEmpty) {
          _selecting = false;
        }
        return;
      }
      _selectedRows.add(id);
      _selecting = true;
    });
  }

  String? _returnReason(String state) {
    return switch (state) {
      'issued' => null,
      'draft' => 'Issue the invoice before converting it to a return.',
      'cancelled' => 'This invoice is cancelled, so it cannot be returned.',
      _ => 'Only an issued invoice can be returned.',
    };
  }

  Future<Map<String, dynamic>?> _fetchInvoice(String id) async {
    if (_busy) {
      return null;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final document = await widget.sales.document(
        widget.token,
        widget.companyId,
        'invoices',
        id,
      );
      if (!mounted) {
        return null;
      }
      setState(() => _busy = false);
      return document;
    } on LedgerException catch (error) {
      if (!mounted) {
        return null;
      }
      setState(() {
        _busy = false;
        _error = error.message;
      });
      return null;
    }
  }

  Future<void> _viewInvoice(
    Map<String, dynamic> row, {
    bool history = false,
  }) async {
    if (_pilot && !history && row['state'] == 'draft' && _canWrite) {
      unawaited(_ensureSupport());
    }
    final document = await _fetchInvoice('${row['id']}');
    if (document == null || !mounted) {
      return;
    }
    final draft = document['state'] == 'draft';
    final edit = !history && draft && _canWrite;
    setState(() {
      _panelTab = history ? 'History' : null;
      _returnPrefill = false;
      _cancellingInvoice = false;
      _open = document;
      _editing = false;
      _useDocumentCompany(document);
      if (!history && draft && !_canWrite) {
        _notice = 'This draft is open for viewing. Editing needs an accountant or administrator.';
      }
    });
    if (edit) {
      _editOpen(document);
    }
  }

  Future<void> _convertQuotationToOrder(String id) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final order = await widget.sales.command(
        widget.token,
        widget.companyId,
        'quotations/$id/sales-order',
        const {},
      );
      if (!mounted) {
        return;
      }
      setState(() => _busy = false);
      final orderId = order['id'];
      if (orderId is String) {
        ZoomNav.maybeOf(context)
            ?.open('sales-orders', ZoomOpenArgs(recordId: orderId));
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

  void _convertToReturn(Map<String, dynamic> row) {
    setState(() {
      _correctionInvoiceId = '${row['id']}';
      _returnPrefill = true;
      _cancellingInvoice = false;
      _panelTab = null;
      _area = 'corrections';
      _open = null;
      _editing = false;
      _notice = 'Return quantities are filled from this invoice. Review the quantities and amounts before posting. Nothing is saved until you post the correction.';
    });
  }

  Future<void> _duplicateInvoice(Map<String, dynamic> row) async {
    if (_pilot) {
      unawaited(_ensureSupport());
    }
    final document = await _fetchInvoice('${row['id']}');
    if (document == null || !mounted) {
      return;
    }
    _duplicateOpen(document);
  }

  Future<void> _pdfInvoice(Map<String, dynamic> row) async {
    final document = await _fetchInvoice('${row['id']}');
    if (document == null || !mounted) {
      return;
    }
    await _writeTaxInvoice(
      _savedInvoice(document),
      pdf: true,
      company: _companyOn(document),
    );
  }

  Future<void> _previewInvoice(Map<String, dynamic> row) async {
    final document = await _fetchInvoice('${row['id']}');
    if (document == null || !mounted) {
      return;
    }
    await _previewSaved(document);
  }

  Future<void> _printInvoice(Map<String, dynamic> row) async {
    final document = await _fetchInvoice('${row['id']}');
    if (document == null || !mounted) {
      return;
    }
    await _printTaxInvoice(
      _savedInvoice(document),
      company: _companyOn(document),
    );
  }

  int _noteCount(Map<String, dynamic> row) {
    final value = row['delivery_note_count'];
    if (value is int) {
      return value;
    }
    return int.tryParse('$value') ?? 0;
  }

  void _createDeliveryNote(Map<String, dynamic> row) {
    final nav = ZoomNav.maybeOf(context);
    if (nav == null) {
      setState(() {
        _error = 'Open Sales, then Delivery Notes, to create this note.';
      });
      return;
    }
    nav.open(
      'delivery-notes',
      ZoomOpenArgs(editor: true, filters: {'invoice': '${row['id']}'}),
    );
  }

  void _cancelIssued(Map<String, dynamic> row) {
    final receipts = double.tryParse('${row['allocated_receipts'] ?? ''}') ?? 0;
    setState(() {
      _correctionInvoiceId = '${row['id']}';
      _returnPrefill = receipts <= 0;
      _cancellingInvoice = true;
      _panelTab = null;
      _area = 'corrections';
      _open = null;
      _editing = false;
      _notice = null;
    });
  }

  Future<void> _previewDeliveryNote(Map<String, dynamic> row) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final payload = await widget.sales.get(
        widget.token,
        'companies/${widget.companyId}/invoices/${row['id']}/delivery-notes',
      );
      if (!mounted) {
        return;
      }
      final notes = [
        for (final note in payload['notes'] as List<dynamic>? ?? const [])
          if (note is Map<String, dynamic>) note,
      ];
      setState(() => _busy = false);
      if (!mounted) {
        return;
      }
      if (notes.isEmpty) {
        setState(() {
          _error = 'No delivery note is linked to this invoice yet.';
        });
        return;
      }
      var chosen = notes.first;
      if (notes.length > 1) {
        final picked = await showDialog<Map<String, dynamic>>(
          context: context,
          builder: (context) => SimpleDialog(
            key: const Key('invoice-delivery-chooser'),
            title: const Text('Choose a delivery note'),
            children: [
              for (final note in notes)
                SimpleDialogOption(
                  onPressed: () => Navigator.pop(context, note),
                  child: Text(
                    '${note['document_number'] ?? 'Draft'}  ${note['document_date'] ?? ''}',
                  ),
                ),
            ],
          ),
        );
        if (picked == null || !mounted) {
          return;
        }
        chosen = picked;
      }
      await _showDeliveryPdf(chosen);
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

  Future<void> _showDeliveryPdf(Map<String, dynamic> note) async {
    final lines = note['lines'] as List<dynamic>? ?? const [];
    final number = '${note['document_number'] ?? 'draft'}';
    final bytes = await buildCommercialPdf(
      heading: 'DELIVERY NOTE',
      notice: 'DELIVERY NOTE. Quantities below were delivered. This document does not create a receivable or a journal.',
      number: number,
      date: '${note['document_date'] ?? ''}',
      customer: '${note['customer_name'] ?? ''}',
      address: '${note['description'] ?? ''}',
      reference: '${note['reference'] ?? ''}',
      lines: [
        for (final line in lines)
          if (line is Map<String, dynamic>)
            CommercialPdfLine(
              description: '${line['description'] ?? ''}',
              quantity: '${line['quantity'] ?? ''}',
            ),
      ],
    );
    if (!mounted) {
      return;
    }
    final filename = '$number.pdf';
    await _showPdfPreview(
      title: 'Delivery note $number',
      filename: filename,
      bytes: bytes,
      onPrint: () async {
        final saved = await openForPrint(filename, bytes);
        if (mounted) {
          setState(() => _notice = saved);
        }
      },
    );
  }

  Future<void> _showPaymentHistory(Map<String, dynamic> row) async {
    final document = await _fetchInvoice('${row['id']}');
    if (document == null || !mounted) {
      return;
    }
    final events = _paymentEvents(document);
    final issued = document['state'] == 'issued';
    final outstanding = _present(document['outstanding']);
    final balance = outstanding.isEmpty ? '0.000' : outstanding;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        key: const Key('invoice-payment-history'),
        title: const Text('Payment history'),
        content: SizedBox(
          width: 460,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (events.isEmpty)
                  const Text(
                    'No payments yet',
                    key: Key('invoice-payment-empty'),
                  ),
                for (final event in events)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Text(
                      '${_paymentKind('${event['kind']}')} ${event['document_number']} · ${event['document_date']} · BHD ${event['amount']}\n${event['note']}',
                    ),
                  ),
                const SizedBox(height: 8),
                Text(
                  issued ? 'Remaining balance BHD $balance' : 'Remaining balance BHD 0.000. This draft is not issued.',
                  key: const Key('invoice-payment-balance'),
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
      ),
    );
  }

  List<Map<String, dynamic>> _paymentEvents(Map<String, dynamic> document) {
    if (document.containsKey('payment_history')) {
      return _rows(document['payment_history']);
    }
    return [
      for (final row in _rows(document['linked_receipts']))
        {
          'kind': 'receipt',
          'document_number': row['document_number'],
          'document_date': row['document_date'],
          'amount': row['amount'],
          'note': 'Allocated to this invoice',
        },
      for (final row in _rows(document['linked_corrections']))
        {
          'kind': row['document_type'] == 'credit' ? 'credit' : 'charge',
          'document_number': row['document_number'],
          'document_date': row['document_date'],
          'amount': row['amount'],
          'note': row['document_type'] == 'credit'
              ? 'Credit note on this invoice'
              : 'Additional charge on this invoice',
        },
    ];
  }

  String _paymentKind(String kind) {
    return switch (kind) {
      'receipt' => 'Receipt',
      'reversal' => 'Reversal',
      'credit' => 'Credit',
      'credit_release' => 'Credit released',
      'charge' => 'Charge',
      'charge_release' => 'Charge released',
      'refund' => 'Refund',
      'refund_reversal' => 'Refund reversed',
      _ => 'Entry',
    };
  }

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
    if (!_pilot) {
      _loadActivities();
    }
    if (widget.initialArea == 'statement') {
      _statementCustomerId = widget.initialOrganizationId;
    }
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
    _listGeneration.cancel();
    _abortList();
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
      _listFrom,
      _listTo,
      _asOf,
      _taxCode,
      _taxName,
    ]) {
      controller.dispose();
    }
    _currency.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (_pilot) {
      _openInvoiceList();
      return;
    }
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
      final receipts = await widget.sales.listDocuments(
        widget.token,
        widget.companyId,
        'receipts',
      );
      if (!mounted) {
        return;
      }
      String? logoAsset;
      try {
        logoAsset = appearanceLogoAsset(
          await widget.ledger.documentAppearance(
            widget.token,
            widget.companyId,
          ),
        );
      } on LedgerException {
        logoAsset = null;
      }
      if (!mounted) {
        return;
      }
      setState(() {
        _customers = customers
            .where((party) => party['is_customer'] == true)
            .toList();
        if (logoAsset != null) {
          _logoAsset = logoAsset;
        }
        _accounts = accounts.where((account) => account.active).toList();
        _receivableAccountId = receivableId;
        if (_cashAccountId == receivableId) {
          _cashAccountId = null;
        }
        _taxCodes = taxCodes;
        _invoices = _rows(invoices['invoices']);
        _receipts = _rows(receipts['receipts']);
        _loaded = true;
        _busy = false;
      });
      _loadBankLabels();
      _loadList();
      final documentId = widget.initialDocumentId;
      if (documentId != null && !_documentHandled) {
        _documentHandled = true;
        _openDocument({'id': documentId});
      }
      if (widget.openEditor && !_launchHandled) {
        _launchHandled = true;
        _area = widget.initialArea;
        _startDocument(organizationId: widget.initialOrganizationId);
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
        _receipts = const [];
      });
    }
  }

  /// The pilot opens the list with one bounded request. Editor data waits
  /// until Add, Edit, or a document action asks for it.
  void _openInvoiceList() {
    setState(() {
      _loaded = true;
      _busy = false;
      _error = null;
    });
    _loadList();
    final documentId = widget.initialDocumentId;
    if (documentId != null && !_documentHandled) {
      _documentHandled = true;
      _openDocument({'id': documentId});
    }
    if (widget.openEditor && !_launchHandled) {
      _launchHandled = true;
      _startDocument(organizationId: widget.initialOrganizationId);
    }
  }

  /// Accounts, control accounts, VAT codes, and the logo for the editor and
  /// for printing. Several callers share one load.
  Future<bool> _ensureSupport() {
    return _support ??= _loadSupport();
  }

  Future<bool> _loadSupport() async {
    setState(() => _supportLoading = true);
    try {
      final results = await Future.wait<Object?>([
        widget.ledger.accounts(widget.token, widget.companyId),
        _receivableControl(),
        widget.sales.taxCodes(widget.token, widget.companyId),
      ]);
      if (!mounted) {
        return false;
      }
      final accounts = results[0]! as List<LedgerAccount>;
      final receivableId = results[1] as String?;
      setState(() {
        _accounts = accounts.where((account) => account.active).toList();
        _receivableAccountId = receivableId;
        if (_cashAccountId == receivableId) {
          _cashAccountId = null;
        }
        _taxCodes = results[2]! as List<Map<String, dynamic>>;
        _supportReady = true;
        _supportLoading = false;
      });
      return true;
    } on LedgerException catch (error) {
      _support = null;
      if (mounted) {
        setState(() {
          _supportLoading = false;
          _error = error.message;
        });
      }
      return false;
    }
  }

  /// The logo used on printed invoices.
  Future<String?> _ensureAppearance() {
    return _appearance ??= () async {
      try {
        final asset = appearanceLogoAsset(
          await widget.ledger.documentAppearance(
            widget.token,
            widget.companyId,
          ),
        );
        if (mounted) {
          setState(() => _logoAsset = asset);
        }
        return asset;
      } on LedgerException {
        _appearance = null;
        return null;
      }
    }();
  }

  /// The selected customer's address and identifiers, for the editor heading
  /// and its printed invoice, instead of every party in the company.
  Future<void> _ensureCustomer(String? id) {
    if (id == null || id.isEmpty || _customerCache.containsKey(id)) {
      return Future.value();
    }
    return _customerLoads[id] ??= () async {
      try {
        final party = await widget.ledger.organization(
          widget.token,
          widget.companyId,
          id,
        );
        if (mounted) {
          setState(() => _customerCache[id] = party);
        }
      } on LedgerException {
        // The customer field looks the party up itself.
      } finally {
        _customerTried.add(id);
        _customerLoads.remove(id);
      }
    }();
  }

  bool _editorReady(String? customerId) =>
      _supportReady &&
      (customerId == null ||
          customerId.isEmpty ||
          _customerCache.containsKey(customerId) ||
          _customerTried.contains(customerId));

  /// Loads what the editor needs, then runs [open] unless the screen closed.
  void _whenEditorReady(String? customerId, VoidCallback open) {
    Future.wait<Object?>([_ensureSupport(), _ensureCustomer(customerId)])
        .then((results) {
          if (mounted && results.first == true) {
            open();
          }
        });
  }

  /// Edit fetches the draft again so the editor starts from its current
  /// version, loading the editor data at the same time.
  Future<void> _editLatest(Map<String, dynamic> document) async {
    final support = _ensureSupport();
    unawaited(_ensureCustomer(document['organization_id'] as String?));
    final fresh = await _fetchInvoice('${document['id']}');
    if (!await support || fresh == null || !mounted) {
      return;
    }
    setState(() => _open = fresh);
    if (fresh['state'] != 'draft') {
      setState(() {
        _notice = 'This invoice is no longer a draft, so it cannot be edited.';
      });
      return;
    }
    _editOpen(fresh);
  }

  void _abortList() {
    final abort = _listAbort;
    _listAbort = null;
    _listRequest = null;
    if (abort != null && !abort.isCompleted) {
      abort.complete();
    }
  }

  /// After a write, patch the row in place when only its own cells changed.
  /// Reload the page when the order, membership, or totals may have changed.
  void _refreshInvoiceRows(
    Map<String, dynamic>? saved,
    Map<String, dynamic>? before,
  ) {
    final id = saved?['id'];
    final index = id == null
        ? -1
        : _listRows.indexWhere((row) => row['id'] == id);
    final memory = _memory;
    final filtered =
        memory.search.isNotEmpty || memory.filters['state'] != null;
    if (saved != null && before != null && index >= 0) {
      final rows = [..._listRows];
      rows[index] = {
        ...rows[index],
        'document_number': saved['document_number'],
        'invoice_date': saved['invoice_date'],
        'due_date': saved['due_date'],
        'customer_name': saved['customer_name'] ?? rows[index]['customer_name'],
        'state': saved['state'],
        'settlement': saved['settlement'] ?? saved['state'],
        'overdue': saved['overdue'] ?? false,
        'total': saved['total'],
        'outstanding': saved['outstanding'] ?? rows[index]['outstanding'],
      };
      setState(() => _listRows = rows);
      final totalsSame =
          before['total'] == saved['total'] &&
          before['state'] == saved['state'];
      if (totalsSame && !filtered) {
        return;
      }
    }
    _loadList();
  }

  List<Map<String, dynamic>> _rows(Object? value) {
    if (value is! List<dynamic>) {
      return const [];
    }
    return value.cast<Map<String, dynamic>>();
  }

  @override
  void refreshData() {
    if (_editing || _busy) {
      return;
    }
    if (_pilot) {
      _writes += 1;
      _support = null;
      _supportReady = false;
      _customerCache.clear();
      _customerTried.clear();
    }
    _load();
    final open = _open;
    if (open != null && open['id'] is String) {
      _openDocument(open);
    }
  }

  /// Reloads after one of our own writes and tells other open screens.
  Future<void> _afterWrite({
    Map<String, dynamic>? saved,
    Map<String, dynamic>? before,
  }) async {
    announceChange();
    if (_pilot) {
      _writes += 1;
      _refreshInvoiceRows(saved, before);
      return;
    }
    await _load();
  }

  static const _listAreas = {'quotations', 'invoices', 'receipts'};

  ListState get _memory =>
      ListMemoryScope.of(context)
          .of('sales-$_area', newestFirst: _area == 'invoices' ? 'date' : null);

  List<(String, String)> get _stateOptions => switch (_area) {
    'quotations' => const [
      ('draft', 'Draft'),
      ('issued', 'Issued'),
      ('accepted', 'Accepted'),
      ('converted', 'Converted'),
      ('cancelled', 'Cancelled'),
    ],
    'receipts' => const [('posted', 'Posted'), ('reversed', 'Reversed')],
    _ => const [
      ('draft', 'Draft'),
      ('issued', 'Issued'),
      ('cancelled', 'Cancelled'),
    ],
  };

  Future<void> _resetImportedInvoices() async {
    setState(() {
      _busy = true;
      _error = null;
      _notice = 'Removing the imported invoices.';
    });
    final api = ImportApi(
      client: widget.sales.client,
      baseUri: widget.sales.baseUri,
      scope: widget.sales.scope,
    );
    try {
      final body = await api.resetInvoices(widget.token, widget.companyId);
      if (!mounted) {
        return;
      }
      final removed = body['removed'];
      final notes = body['notes'];
      setState(() {
        _busy = false;
        _notice = 'Removed $removed imported invoices.';
        _error = notes is List && notes.isNotEmpty ? '${notes.first}' : null;
      });
      _restartList();
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _notice = null;
        _error = error.message;
      });
    }
  }

  void _restartList() {
    _cursors
      ..clear()
      ..add(null);
    _loadList();
  }

  Future<void> _loadList() async {
    if (!_listAreas.contains(_area)) {
      return;
    }
    if (_listArea != _area) {
      _cursors
        ..clear()
        ..add(null);
      _listRows = const [];
      _listPage = const {};
    }
    final area = _area;
    _listArea = area;
    final memory = _memory;
    final parameters = <String, String>{
      'limit': '$_pageSize',
      if (memory.search.isNotEmpty) 'search': memory.search,
      if (memory.filters['state'] != null) 'state': memory.filters['state']!,
      if (_cursors.last != null) 'cursor': _cursors.last!,
      if (area == 'invoices' && _invoiceDateSortParam() != null)
        'sort': _invoiceDateSortParam()!,
      ..._listDateQuery(),
    };
    final pilot = _pilot;
    final path =
        'companies/${widget.companyId}/${pilot ? 'invoice-rows' : area}?${Uri(queryParameters: parameters).query}';
    Completer<void>? abort;
    if (pilot) {
      // A read that started before a write cannot answer for after it.
      final request = '$_writes $path';
      if (_listRequest == request) {
        return;
      }
      _abortList();
      abort = Completer<void>();
      _listAbort = abort;
      _listRequest = request;
    }
    final generation = _listGeneration.begin();
    setState(() {
      _listLoading = true;
      _listError = null;
    });
    try {
      final page = await widget.sales.get(
        widget.token,
        path,
        abortTrigger: abort?.future,
      );
      if (!mounted || !_listGeneration.current(generation)) {
        return;
      }
      if (pilot) {
        _listAbort = null;
        _listRequest = null;
      }
      setState(() {
        _listPage = page;
        _listRows = _rows(page[area]);
        _listLoading = false;
      });
    } on LedgerException catch (error) {
      if (pilot && _listGeneration.current(generation)) {
        _listAbort = null;
        _listRequest = null;
      }
      if (!mounted || !_listGeneration.current(generation)) {
        return;
      }
      setState(() {
        _listLoading = false;
        _listError = error.message;
      });
    }
  }

  /// Every row matching the list search and filters, not only this page.
  Future<List<Map<String, dynamic>>> _everyListRow([String? area]) async {
    final target = area ?? _area;
    final memory = _memory;
    final rows = <Map<String, dynamic>>[];
    final seen = <String>{};
    String? cursor;
    while (rows.length < 10000) {
      final parameters = <String, String>{
        'limit': '100',
        if (memory.search.isNotEmpty) 'search': memory.search,
        'state': ?memory.filters['state'],
        'cursor': ?cursor,
        if (target == 'invoices' && _invoiceDateSortParam() != null)
          'sort': _invoiceDateSortParam()!,
        if (target == 'invoices') ..._listDateQuery(),
      };
      final collection = target == 'invoices' && _pilot
          ? 'invoice-rows'
          : target;
      final page = await widget.sales.get(
        widget.token,
        'companies/${widget.companyId}/$collection?${Uri(queryParameters: parameters).query}',
      );
      final batch = _rows(page[target]);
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

  Future<List<Map<String, dynamic>>> _everyInvoiceRow() =>
      _everyListRow('invoices');

  String _invoiceStatus(Map<String, dynamic> row) {
    if (row['overdue'] == true) {
      return 'Overdue';
    }
    return settlementLabel('${row['settlement'] ?? row['state'] ?? ''}');
  }

  BigInt _moneyOf(Object? value) {
    try {
      return parseBhd('${value ?? '0'}');
    } on MoneyException {
      return BigInt.zero;
    }
  }

  String _listReportDetail(String label) {
    final from = _memory.filters['from'] ?? '';
    final to = _memory.filters['to'] ?? '';
    if (from.isEmpty && to.isEmpty) {
      return 'All $label';
    }
    return 'From ${from.isEmpty ? '…' : from} to ${to.isEmpty ? '…' : to}';
  }

  (
    String title,
    String fileStem,
    List<String> headers,
    int amountFrom,
    List<List<String>> Function(List<Map<String, dynamic>>) buildRows,
  )
  _listReportSpec() {
    return switch (_area) {
      'receipts' => (
        'Payments received',
        'sales-receipts',
        const [
          'Date',
          'Number',
          'Customer',
          'Reference',
          'Where received',
          'Status',
          'Received',
          'Still on account',
        ],
        6,
        _receiptReportRows,
      ),
      'quotations' => (
        'Quotations',
        'sales-quotations',
        const [
          'Date',
          'Number',
          'Reference',
          'Customer',
          'Operation ref.',
          'Status',
          'Total',
        ],
        6,
        _quotationReportRows,
      ),
      _ => (
        'Sales invoices',
        'sales-invoices',
        const [
          'Invoice date',
          'Number',
          'Customer',
          'Due date',
          'Status',
          'Total',
          'Outstanding',
        ],
        5,
        _invoiceReportRows,
      ),
    };
  }

  List<List<String>> _invoiceReportRows(List<Map<String, dynamic>> rows) {
    var total = BigInt.zero;
    var outstanding = BigInt.zero;
    final table = <List<String>>[];
    for (final row in rows) {
      total += _moneyOf(row['total']);
      outstanding += _moneyOf(row['outstanding']);
      table.add([
        _day(row['invoice_date']),
        _numberOf(row),
        '${row['customer_name'] ?? ''}',
        _day(row['due_date']),
        _invoiceStatus(row),
        '${row['total'] ?? ''}',
        '${row['outstanding'] ?? ''}',
      ]);
    }
    table.add([
      '',
      '',
      '',
      '',
      'Total of ${rows.length}',
      formatBhd(total),
      formatBhd(outstanding),
    ]);
    return table;
  }

  List<List<String>> _receiptReportRows(List<Map<String, dynamic>> rows) {
    var amount = BigInt.zero;
    var unallocated = BigInt.zero;
    final table = <List<String>>[];
    for (final row in rows) {
      amount += _moneyOf(row['amount']);
      unallocated += _moneyOf(row['unallocated_amount']);
      table.add([
        _day(row['receipt_date']),
        _numberOf(row),
        '${row['customer_name'] ?? ''}',
        '${row['reference'] ?? ''}',
        _whereReceived(row),
        _receiptStatus(row),
        '${row['amount'] ?? ''}',
        '${row['unallocated_amount'] ?? ''}',
      ]);
    }
    table.add([
      '',
      '',
      '',
      '',
      '',
      'Total of ${rows.length}',
      formatBhd(amount),
      formatBhd(unallocated),
    ]);
    return table;
  }

  List<List<String>> _quotationReportRows(List<Map<String, dynamic>> rows) {
    var total = BigInt.zero;
    final table = <List<String>>[];
    for (final row in rows) {
      total += _moneyOf(row['total']);
      table.add([
        _day(row['quotation_date']),
        _numberOf(row),
        '${row['reference'] ?? ''}',
        '${row['customer_name'] ?? ''}',
        '${row['operation_reference'] ?? ''}',
        zoomStateLabel('${row['state'] ?? ''}'),
        '${row['total'] ?? ''}',
      ]);
    }
    table.add([
      '',
      '',
      '',
      '',
      '',
      'Total of ${rows.length}',
      formatBhd(total),
    ]);
    return table;
  }

  Future<void> _downloadListReport({required bool reportPdf}) async {
    if (!_listAreas.contains(_area) || _busy) {
      return;
    }
    final area = _area;
    final spec = _listReportSpec();
    setState(() {
      _busy = true;
      _error = null;
      _notice = reportPdf
          ? 'Preparing the ${spec.$1.toLowerCase()} report...'
          : 'Preparing the ${spec.$1.toLowerCase()} list...';
    });
    try {
      final dateKey = switch (area) {
        'receipts' => 'receipt_date',
        'quotations' => 'quotation_date',
        _ => 'invoice_date',
      };
      final rows = sortRowsNewestFirst(await _everyListRow(area), dateKey);
      if (!mounted) {
        return;
      }
      if (rows.isEmpty) {
        setState(() {
          _busy = false;
          _error = 'There are no ${spec.$1.toLowerCase()} to download.';
        });
        return;
      }
      final table = spec.$5(rows);
      final detail = _listReportDetail(spec.$1.toLowerCase());
      final saved = reportPdf
          ? await saveToDownloads(
              '${spec.$2}-report.pdf',
              await buildListReportPdf(
                title: spec.$1,
                companyName: widget.companyName,
                details: [detail, 'Total of ${rows.length}'],
                headers: spec.$3,
                rows: table,
                amountFrom: spec.$4,
              ),
            )
          : await saveToDownloads(
              '${spec.$2}.xlsx',
              buildReportXlsx(
                sheetName: spec.$1,
                title: spec.$1,
                details: [detail],
                headers: spec.$3,
                amountFrom: spec.$4,
                boldRows: {table.length - 1},
                rows: table,
              ),
            );
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _notice = '$saved ${rows.length} ${spec.$1.toLowerCase()}.';
      });
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = error.message;
      });
    } catch (_) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = 'The download could not be saved.';
      });
    }
  }

  Future<void> _startInvoicePdfsZip() async {
    if (_area != 'invoices' || _busy) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _notice = 'Downloading invoice PDFs from the server...';
    });
    try {
      await _downloadInvoicePdfsZip();
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = error.message;
      });
    } catch (_) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = 'The invoice download could not be saved.';
      });
    }
  }

  /// Prefers one server zip when available; otherwise downloads each server PDF
  /// with a worker pool and zips locally.
  Future<void> _downloadInvoicePdfsZip() async {
    final memory = _memory;
    final parameters = <String, String>{
      'limit': '10000',
      if (memory.search.isNotEmpty) 'search': memory.search,
      'state': ?memory.filters['state'],
      ..._listDateQuery(),
    };
    final query = Uri(queryParameters: parameters).query;
    final bulkPath = query.isEmpty
        ? 'companies/${widget.companyId}/invoices.pdfs.zip'
        : 'companies/${widget.companyId}/invoices.pdfs.zip?$query';
    try {
      final zip = await widget.sales.download(
        widget.token,
        bulkPath,
        timeout: const Duration(seconds: 120),
      );
      final saved = await saveToDownloads('sales-invoices.zip', zip);
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _notice = saved;
      });
      return;
    } on LedgerException catch (error) {
      if (error.statusCode != 404) {
        rethrow;
      }
    }

    final listPath = query.isEmpty
        ? 'companies/${widget.companyId}/invoices?limit=10000'
        : 'companies/${widget.companyId}/invoices?$query';
    final page = await widget.sales.get(widget.token, listPath);
    final rows = _rows(page['invoices']);
    if (rows.isEmpty) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = 'There are no invoices to download.';
      });
      return;
    }

    const concurrency = 12;
    final pdfs = List<Uint8List?>.filled(rows.length, null);
    var nextIndex = 0;
    var completed = 0;

    Future<void> worker() async {
      while (mounted) {
        final index = nextIndex;
        if (index >= rows.length) {
          return;
        }
        nextIndex += 1;
        final row = rows[index];
        final id = '${row['id']}';
        try {
          final bytes = await widget.sales.download(
            widget.token,
            'companies/${widget.companyId}/invoices/$id/pdf',
            timeout: const Duration(seconds: 30),
          );
          pdfs[index] = Uint8List.fromList(bytes);
        } catch (_) {
          pdfs[index] = null;
        }
        completed += 1;
        if (mounted) {
          setState(() {
            _notice = 'Downloading invoice $completed of ${rows.length}...';
          });
        }
      }
    }

    final workers = concurrency < rows.length ? concurrency : rows.length;
    await Future.wait(List.generate(workers, (_) => worker()));
    if (!mounted) {
      return;
    }

    final archive = Archive();
    final usedNames = <String>{};
    var added = 0;
    var failed = 0;
    for (var index = 0; index < rows.length; index += 1) {
      final pdf = pdfs[index];
      if (pdf == null) {
        failed += 1;
        continue;
      }
      final row = rows[index];
      final id = '${row['id']}';
      final base = sanitizeDownloadName(
        '${_numberOf(row).trim().isEmpty ? id : _numberOf(row)}.pdf',
      );
      var name = base;
      var suffix = 2;
      while (!usedNames.add(name)) {
        final stem = base.endsWith('.pdf')
            ? base.substring(0, base.length - 4)
            : base;
        name = '$stem-$suffix.pdf';
        suffix += 1;
      }
      archive.addFile(ArchiveFile(name, pdf.length, pdf));
      added += 1;
    }
    if (added == 0) {
      setState(() {
        _busy = false;
        _error = 'None of the invoices could be prepared.';
      });
      return;
    }
    setState(() {
      _notice = 'Packing $added invoice PDFs into a zip...';
    });
    await Future<void>.delayed(Duration.zero);
    final zip = ZipEncoder().encode(archive);
    final saved = await saveToDownloads('sales-invoices.zip', zip);
    if (!mounted) {
      return;
    }
    setState(() {
      _busy = false;
      _notice = failed == 0
          ? '$saved $added invoice PDFs.'
          : '$saved $added invoice PDFs. $failed could not be included.';
    });
  }

  Future<void> _downloadSelectedPdf() async {
    if (_area != 'invoices' || _busy) {
      return;
    }
    final selected = List<String>.of(_selectedRows);
    setState(() {
      _busy = true;
      _error = null;
      _notice = 'Preparing the PDF...';
    });
    try {
      final listed = await _everyInvoiceRow();
      if (!mounted) {
        return;
      }
      final listedIds = [for (final row in listed) '${row['id']}'];
      final ids = selected.isEmpty
          ? listedIds
          : orderedSelectedIds(listedIds, selected);
      if (ids.isEmpty) {
        setState(() {
          _busy = false;
          _error = 'There are no invoices to download.';
        });
        return;
      }
      final rowsById = {for (final row in listed) '${row['id']}': row};
      final customers = ids.map((id) {
        final name = '${rowsById[id]?['customer_name'] ?? ''}'.trim();
        return name.isEmpty ? id : name;
      }).toSet();
      if (invoicePackNeedsConfirm(customers)) {
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('Download as one PDF'),
            content: Text(
              invoicePackConfirmMessage(ids.length, customers.length),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('Download'),
              ),
            ],
          ),
        );
        if (confirmed != true || !mounted) {
          if (mounted) {
            setState(() {
              _busy = false;
              _notice = null;
            });
          }
          return;
        }
      }
      final documents = <Map<String, dynamic>>[];
      for (var index = 0; index < ids.length; index += 1) {
        setState(() {
          _notice = 'Opening invoice ${index + 1} of ${ids.length}...';
        });
        documents.add(
          await widget.sales.document(
            widget.token,
            widget.companyId,
            'invoices',
            ids[index],
          ),
        );
      }
      if (!mounted) {
        return;
      }
      final items = <InvoicePackItem>[];
      for (var index = 0; index < documents.length; index += 1) {
        final document = documents[index];
        final vertical = _companyOn(document);
        final art = await _documentArt(vertical);
        setState(() {
          _notice = 'Preparing invoice ${index + 1} of ${documents.length}...';
        });
        items.add(
          InvoicePackItem(
            invoice: _savedInvoice(document),
            logistics: vertical.id == 'logistics',
            logoPng: vertical.id == 'logistics'
                ? await verticalLogoPng(vertical.logoAsset)
                : art.logo,
            stampPng: art.stamp,
            signaturePng: art.signature,
          ),
        );
      }
      final bytes = await buildInvoicePack(
        items,
        onProgress: (message) {
          if (mounted) {
            setState(() => _notice = message);
          }
        },
      );
      final filename = invoicePackFileName(
        count: items.length,
        singleNumber: items.first.invoice.number,
        utcNow: DateTime.now().toUtc(),
      );
      final saved = await saveToDownloads(filename, bytes);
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
        _error = '${error.message} Nothing was downloaded.';
      });
    } on FormatException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = '${error.message} Nothing was downloaded.';
      });
    } catch (_) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = 'The invoices could not be prepared. Nothing was downloaded.';
      });
    }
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

  void _useDocumentCompany(Map<String, dynamic> document) {
    final code = '${document['vertical_code'] ?? ''}'.trim();
    if (code.isNotEmpty) {
      for (final vertical in tradingVerticals) {
        if (vertical.code == code) {
          _verticalId = vertical.id;
          return;
        }
      }
    }
    final number = '${document['document_number'] ?? ''}'.trim();
    if (number.isNotEmpty) {
      _verticalId = verticalForDocument(number, widget.companyName).id;
    }
  }

  void _startDocument({String? organizationId}) {
    if (_pilot && !_editorReady(organizationId)) {
      _whenEditorReady(
        organizationId,
        () => _startDocument(organizationId: organizationId),
      );
      return;
    }
    _open = null;
    _invoiceFiles.clear();
    _activityId = null;
    _invoiceProject = null;
    _projectHint = null;
    _offerProjects = false;
    _projectLookup++;
    _customerId = organizationId;
    _reference.clear();
    _description.clear();
    _operation.clear();
    _notice = null;
    _paymentInvoice = null;
    _paymentDays = 30;
    _date.text = dateToApi(DateTime.now());
    _applyTerms();
    _revenueAccountId = _singleIncomeAccount();
    _bankAccountId = _banks.isEmpty ? null : _banks.first.id;
    if (_banks.isEmpty) {
      _loadEditorBanks();
    }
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
    _secondary.text = dateAfterDays(_date.text, _paymentDays);
    _dueFollowsIssue = true;
  }

  void _onIssueDateEdited() {
    if (_dueFollowsIssue) {
      _applyTerms();
    }
  }

  void _onDueDateEdited() {
    _dueFollowsIssue =
        _secondary.text.trim() == dateAfterDays(_date.text, _paymentDays);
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
      if (code['treatment'] != treatment || code['active'] == false) {
        continue;
      }
      if (treatment == 'standard' && !_rateIs(code['rate'], 10)) {
        continue;
      }
      return code['id'] as String;
    }
    return null;
  }

  bool _rateIs(Object? rate, num expected) {
    final numeric = double.tryParse('$rate'.trim());
    if (numeric == null) {
      return false;
    }
    return (numeric - expected).abs() < 0.001;
  }

  Future<void> _attachVatCodes() async {
    for (final line in _lines) {
      // A saved line keeps its own tax code while its VAT choice still
      // matches it, so two zero-rated codes are not merged into the first.
      if (_codeFitsVat(line.taxCodeId, line.vat)) {
        continue;
      }
      line.taxCodeId = _idForVat(line.vat) ?? await _createVat(line.vat);
    }
  }

  bool _codeFitsVat(String? id, String treatment) {
    if (id == null) {
      return false;
    }
    for (final code in _taxCodes) {
      if (code['id'] != id) {
        continue;
      }
      return code['treatment'] == treatment &&
          code['active'] != false &&
          (treatment != 'standard' || _rateIs(code['rate'], 10));
    }
    return false;
  }

  Future<String> _createVat(String treatment) async {
    final output = treatment == 'standard' ? await _outputVatAccount() : null;
    // Without an input VAT account no purchase on this code can recover VAT,
    // and the VAT would be added to expense cost.
    final input = treatment == 'standard' ? await _inputVatAccount() : null;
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
          'input_account_id': input,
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

  String _vatRate(String vat) => switch (vat) {
    'standard' => '10.000',
    _ => '0.000',
  };

  Future<String> _outputVatAccount() =>
      _vatAccount(code: '2100', name: 'Output VAT', type: 'liability');

  Future<String> _inputVatAccount() =>
      _vatAccount(code: '1300', name: 'Input VAT', type: 'asset');

  /// Finds the VAT account by code or name, or adds it to the chart.
  Future<String> _vatAccount({
    required String code,
    required String name,
    required String type,
  }) async {
    for (final account in _accounts) {
      if (account.accountType == type &&
          (account.code == code ||
              account.name.toLowerCase().contains(name.toLowerCase()))) {
        return account.id;
      }
    }
    try {
      await widget.ledger.createAccount(
        widget.token,
        widget.companyId,
        code: code,
        name: name,
        accountType: type,
        reportingCategory: type,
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
      if (account.code == code && account.accountType == type) {
        match = account;
        break;
      }
    }
    if (match == null) {
      throw LedgerException(
        'Add an $type account named $name before using VAT.',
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
    if (income.isEmpty) {
      return null;
    }
    for (final account in income) {
      final name = account.name.toLowerCase();
      if (name.contains('sales') || name.contains('revenue')) {
        return account.id;
      }
    }
    return income.first.id;
  }

  void _useSalesAccount() {
    _revenueAccountId ??= _singleIncomeAccount();
    for (final line in _lines) {
      line.revenueAccountId ??= _revenueAccountId;
    }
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
      if (_area == 'invoices') 'bank_account_id': _bankAccountId,
      if (_area == 'invoices') 'link_job': true,
      if (_area == 'invoices') 'job_id': _invoiceProject?['id'],
      ..._currency.fields(),
      'lines': _lines
          .map(
            (line) => {
              'description': line.description.text.trim().isEmpty
                  ? (_description.text.trim().isEmpty
                        ? 'Item'
                        : _description.text.trim())
                  : line.description.text.trim(),
              'quantity': line.quantity.text.trim(),
              'unit': line.unit,
              'unit_price': plainAmount(line.price.text),
              'discount_kind': line.discountKind,
              'discount_value': line.discountKind == 'percent'
                  ? line.discount.text.trim()
                  : plainAmount(line.discount.text),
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
    var editingExisting = false;
    String? sentFingerprint;
    Map<String, dynamic>? before;
    try {
      await _attachVatCodes();
      before = _open;
      final creating = _open?['id'] == null;
      editingExisting = !creating;
      final action = _area == 'quotations'
          ? 'create_quotation'
          : 'create_invoice';
      final key = creating ? await _stableKey(action, _fingerprint()) : null;
      if (creating && key == null) {
        setState(() {
          _busy = false;
          _error = 'Check the previous draft before changing it.';
        });
        return false;
      }
      final sent = _documentBody();
      sentFingerprint = _fingerprint();
      final saved = await widget.sales.saveDocument(
        widget.token,
        widget.companyId,
        _area,
        {...sent, 'idempotency_key': ?key},
        id: _open?['id'] as String?,
        version: _open?['version'] as int?,
      );
      _unconfirmedEdit = null;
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
      if (saved['id'] is String) {
        await _saveMarks('${saved['id']}', _area);
        final activityId = _activityId;
        if (activityId != null) {
          try {
            await _jobs.saveActivity(
              widget.token,
              widget.companyId,
              _area == 'quotations' ? 'sales_quotation' : 'sales_invoice',
              '${saved['id']}',
              activityId,
            );
          } on LedgerException catch (error) {
            if (mounted) {
              setState(() {
                _notice =
                    'Draft saved. The activity was not stored: ${error.message}';
              });
            }
          }
        }
        if (_area == 'invoices' && mounted) {
          setState(() => _projectHint = null);
        }
        await _flushInvoiceFiles('${saved['id']}');
        final copied = _copiedFromId;
        if (creating && _area == 'invoices' && copied != null) {
          try {
            await widget.sales.command(
              widget.token,
              widget.companyId,
              'invoice-copies',
              {'invoice_id': saved['id'], 'copied_from_id': copied},
            );
          } on LedgerException catch (error) {
            if (mounted) {
              setState(
                () => _notice =
                    'Draft saved. The copied-from link was not stored: ${error.message}',
              );
            }
          }
          _copiedFromId = null;
        }
      }
      await _afterWrite(saved: saved, before: before);
      return true;
    } on LedgerException catch (error) {
      if (!mounted) {
        return false;
      }
      if (error.uncertain && editingExisting) {
        _unconfirmedEdit = sentFingerprint;
      }
      if (error.code == 'stale_version' &&
          _unconfirmedEdit != null &&
          _open?['id'] is String) {
        final confirmed = await _confirmOwnEdit(_unconfirmedEdit!);
        if (confirmed != null) {
          _unconfirmedEdit = null;
          if (!mounted) {
            return false;
          }
          setState(() {
            _open = confirmed;
            _busy = false;
            _notice = 'Draft saved.';
            _error = null;
            if (closeEditor) {
              _editing = false;
            }
          });
          await _afterWrite(saved: confirmed, before: before);
          return true;
        }
      }
      if (!mounted) {
        return false;
      }
      setState(() {
        _busy = false;
        if (error.uncertain) {
          _error = 'The result is uncertain. Retry this action. What you typed is still here.';
        } else if (error.code == 'stale_version' && _unconfirmedEdit != null) {
          _error = 'This draft changed after your last attempt. What you typed is still here. Reload the draft before saving again.';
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

  /// A lost edit response is this user's save when the draft now stored is the
  /// one they sent and they have not typed anything since.
  Future<Map<String, dynamic>?> _confirmOwnEdit(String sentFingerprint) async {
    if (_fingerprint() != sentFingerprint) {
      return null;
    }
    final id = _open?['id'];
    if (id is! String) {
      return null;
    }
    try {
      final current = await widget.sales.document(
        widget.token,
        widget.companyId,
        _area,
        id,
      );
      if (!mounted || _fingerprint() != sentFingerprint) {
        return null;
      }
      return _documentMatches(current, _documentBody()) ? current : null;
    } on LedgerException {
      return null;
    }
  }

  bool _documentMatches(Map<String, dynamic> saved, Map<String, Object?> sent) {
    final date = saved['invoice_date'] ?? saved['quotation_date'];
    final due = saved['due_date'] ?? saved['valid_until'];
    if (saved['organization_id'] != sent['organization_id']) {
      return false;
    }
    if (date != sent['document_date'] || due != sent['secondary_date']) {
      return false;
    }
    if ('${saved['description'] ?? ''}' != '${sent['description'] ?? ''}') {
      return false;
    }
    if ('${saved['reference'] ?? ''}' != '${sent['reference'] ?? ''}') {
      return false;
    }
    final got = _rows(saved['lines']);
    final want = sent['lines'];
    if (want is! List || got.length != want.length) {
      return false;
    }
    for (var index = 0; index < got.length; index++) {
      final line = want[index];
      if (line is! Map) {
        return false;
      }
      if ('${got[index]['description'] ?? ''}' !=
          '${line['description'] ?? ''}') {
        return false;
      }
    }
    return true;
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
    if (_area == 'invoices') {
      _useSalesAccount();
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
      } else {
        try {
          plainAmount(line.price.text);
        } on MoneyException catch (error) {
          _invoiceErrors['lines[$index].unit_price'] = error.message;
        }
      }
      if (line.discountKind != 'percent' &&
          line.discount.text.trim().isNotEmpty) {
        try {
          plainAmount(line.discount.text);
        } on MoneyException catch (error) {
          _invoiceErrors['lines[$index].discount_value'] = error.message;
        }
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
      final openId = _open?['id'];
      if (openId is String && path.endsWith('/issue')) {
        await _saveMarks(openId, _area);
      }
      final saved = await widget.sales.command(
        widget.token,
        widget.companyId,
        path,
        version == null ? {} : {'version': version},
      );
      if (!mounted) {
        return;
      }
      final removing = path.endsWith('/cancel');
      setState(() {
        _open = removing ? null : saved;
        _busy = false;
        if (removing) {
          _notice = 'Deleted.';
        }
      });
      await _afterWrite();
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
    String fingerprint, {
    String? message,
  }) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(
          message ?? 'This posts the stored amounts. Review the document before continuing.',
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
        _error =
            'Check the previous ${action.replaceAll('_', ' ')} before changing it.';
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
      final removing = path.endsWith('/reverse');
      setState(() {
        _open = removing ? null : saved;
        _busy = false;
        _editing = false;
        if (removing) {
          _notice = 'Deleted.';
        }
      });
      await _afterWrite();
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
        _returnPrefill = false;
        _cancellingInvoice = false;
        _area = 'corrections';
        _open = null;
        _editing = false;
        _notice = 'Nothing is posted until you save the correction.';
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
        _useDocumentCompany(document);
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
    if (mounted && _open?['id'] == id) {
      setState(() => _area = area);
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
      final document = _open;
      final bytes = collection == 'receipts' && document?['id'] == id
          ? await markedDocumentPdf(
              kind: 'receipts',
              document: document!,
              companyName: widget.companyName,
              ledger: widget.ledger,
              token: widget.token,
              companyId: widget.companyId,
              stampPng: _receiptMarks.stampBytes,
              signaturePng: _receiptMarks.signatureBytes,
            )
          : await widget.sales.pdf(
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
      return 'Subtotal ${displayBhd(totals.subtotal)}  Discount ${displayBhd(totals.discount)}  Tax ${displayBhd(totals.tax)}  Total ${displayBhd(totals.total)}';
    } on MoneyException catch (error) {
      return error.message;
    }
  }

  /// Breadcrumbs for the editor, and for corrections or a statement opened
  /// from a document. The list and the record form draw their own.
  List<ZoomCrumb>? get _ownCrumbs {
    if (!_listAreas.contains(widget.initialArea)) {
      return null;
    }
    final nav = ZoomNav.maybeOf(context);
    if (nav == null) {
      return null;
    }
    if (_editing) {
      final number = '${_open?['document_number'] ?? ''}'.trim();
      return nav.crumbs(
        record: _open == null ? 'New' : (number.isEmpty ? 'Draft' : number),
        onBack: () => setState(() {
          _editing = false;
          _area = widget.initialArea;
        }),
      );
    }
    if (_listAreas.contains(_area)) {
      return null;
    }
    return nav.crumbs(
      record: _area == 'corrections'
          ? 'Credit note or charge'
          : 'Customer statement',
      onBack: () => setState(() {
        _area = widget.initialArea;
        _open = null;
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.invoiceListPilot) {
      _keepListPlace();
    }
    return LedgerPage(
      title: 'Sale',
      embedded: true,
      children: [
        if (_ownCrumbs != null)
          ZoomBreadcrumbs(_ownCrumbs!)
        else if (!_loaded && ZoomNav.maybeOf(context) != null)
          ZoomBreadcrumbs(ZoomNav.maybeOf(context)!.crumbs()),
        const SizedBox(height: 12),
        if (!(_editing && (_area == 'invoices' || _area == 'quotations')))
          LedgerErrorText(_error),
        if (_notice != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(_notice!),
          ),
        if (_supportLoading)
          const LinearProgressIndicator(key: Key('sales-editor-loading')),
        if (!_loaded)
          _busy
              ? const LinearProgressIndicator()
              : ZoomPrimaryButton(
                  key: const Key('sales-retry'),
                  label: 'Retry',
                  onPressed: _load,
                )
        else if (_area == 'corrections' &&
            !_editing &&
            _correctionInvoiceId == null &&
            !_returnPrefill)
          CreditNoteList(
            sales: widget.sales,
            token: widget.token,
            companyId: widget.companyId,
          )
        else if (_area == 'corrections') ...[
          Align(
            alignment: Alignment.centerLeft,
            child: ZoomQuietButton(
              key: const Key('corrections-back'),
              label: _correctionInvoiceId == null && !_returnPrefill
                  ? 'Back to credit notes'
                  : 'Back to invoices',
              onPressed: () => setState(() {
                if (_correctionInvoiceId == null && !_returnPrefill) {
                  _editing = false;
                  return;
                }
                _area = 'invoices';
                _returnPrefill = false;
                _cancellingInvoice = false;
                _correctionInvoiceId = null;
              }),
            ),
          ),
          CorrectionsScreen(
            key: ValueKey(
              'corrections-$_correctionInvoiceId-$_returnPrefill-$_cancellingInvoice',
            ),
            ledger: widget.ledger,
            sales: widget.sales,
            token: widget.token,
            companyId: widget.companyId,
            customer: true,
            canWrite: _canWrite,
            initialSourceId: _correctionInvoiceId,
            prefillReturn: _returnPrefill,
            cancelInvoice: _cancellingInvoice,
            username: widget.username,
            serverIdentity: widget.serverIdentity,
          ),
        ] else if (_area == 'statement')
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
                  initialView: widget.statementView,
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

  /// Back returns to the same place in the list: the offset is kept when a
  /// record opens and restored once the list is drawn again. Filters and
  /// selected rows stay in state, so they need no restoring.
  void _keepListPlace() {
    final shown =
        _loaded && _listAreas.contains(_area) && !_editing && _open == null;
    if (shown == _listShown) {
      return;
    }
    _listShown = shown;
    final position = Scrollable.maybeOf(context)?.position;
    if (position == null || !position.hasPixels) {
      return;
    }
    final offset = shown ? _listOffset : 0.0;
    if (!shown) {
      _listOffset = position.pixels;
    }
    if (offset == null) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !position.hasPixels) {
        return;
      }
      position.jumpTo(
        offset.clamp(position.minScrollExtent, position.maxScrollExtent),
      );
    });
  }

  String _newLabel() => switch (_area) {
    'receipts' => 'Add',
    'quotations' => 'New quotation',
    _ => 'New invoice',
  };

  String _day(Object? value) {
    final date = dateFromApi('${value ?? ''}');
    return date == null ? '' : dateToDisplay(date);
  }

  String _numberOf(Map<String, dynamic> row) {
    final number = '${row['document_number'] ?? ''}'.trim();
    return number.isEmpty ? 'Draft' : number;
  }

  List<ZoomColumn<Map<String, dynamic>>> _columns() {
    final number = ZoomColumn<Map<String, dynamic>>(
      id: 'number',
      label: 'Number',
      text: _numberOf,
      width: 240,
    );
    final customer = ZoomColumn<Map<String, dynamic>>(
      id: 'customer',
      label: 'Customer',
      text: (row) => _area == 'invoices'
          ? invoiceCustomerHeading('${row['customer_name'] ?? ''}')
          : '${row['customer_name'] ?? ''}',
      width: 200,
      flex: 2,
    );
    if (_area == 'receipts') {
      return [
        ZoomColumn(
          id: 'date',
          label: 'Date',
          text: (row) => _day(row['receipt_date']),
          width: 110,
        ),
        number,
        customer,
        ZoomColumn(
          id: 'reference',
          label: 'Reference',
          text: (row) => '${row['reference'] ?? ''}',
          optional: true,
        ),
        ZoomColumn(
          id: 'account',
          label: 'Where received',
          text: _whereReceived,
          optional: true,
        ),
        ZoomColumn(
          id: 'status',
          label: 'Status',
          text: _receiptStatus,
          build: (row) => ZoomStatusTag(
            _receiptStatus(row),
            tone: '${row['state']}' == 'reversed'
                ? ZoomTone.neutral
                : ZoomTone.success,
          ),
          width: 120,
        ),
        ZoomColumn(
          id: 'amount',
          label: 'Received',
          text: (row) => '${row['amount'] ?? ''}',
          numeric: true,
          width: 120,
        ),
        ZoomColumn(
          id: 'unallocated',
          label: 'Still on account',
          text: (row) => '${row['unallocated_amount'] ?? ''}',
          numeric: true,
          width: 130,
        ),
      ];
    }
    if (_area == 'quotations') {
      return [
        ZoomColumn(
          id: 'date',
          label: 'Date',
          text: (row) => _day(row['quotation_date']),
          width: 110,
        ),
        number,
        ZoomColumn(
          id: 'reference',
          label: 'Reference',
          text: (row) => '${row['reference'] ?? ''}',
          width: 180,
        ),
        customer,
        ZoomColumn(
          id: 'operation',
          label: 'Operation ref.',
          text: (row) => '${row['operation_reference'] ?? ''}',
          optional: true,
        ),
        ZoomColumn(
          id: 'status',
          label: 'Status',
          text: (row) => zoomStateLabel('${row['state'] ?? ''}'),
          build: (row) => ZoomStatusTag.state('${row['state'] ?? ''}'),
          width: 120,
        ),
        ZoomColumn(
          id: 'total',
          label: 'Total',
          text: (row) => '${row['total'] ?? ''}',
          numeric: true,
          width: 120,
        ),
      ];
    }
    return [
      ZoomColumn(
        id: 'date',
        label: 'Invoice date',
        text: (row) => _day(row['invoice_date']),
        width: 110,
        sortable: true,
      ),
      number,
      customer,
      ZoomColumn(
        id: 'due',
        label: 'Due date',
        text: (row) => _day(row['due_date']),
        width: 110,
        sortable: true,
      ),
      ZoomColumn(
        id: 'status',
        label: 'Status',
        text: (row) => row['overdue'] == true
            ? 'Overdue'
            : settlementLabel('${row['settlement'] ?? row['state'] ?? ''}'),
        build: (row) => row['overdue'] == true
            ? const ZoomStatusTag('Overdue', tone: ZoomTone.danger)
            : ZoomStatusTag.state('${row['settlement'] ?? row['state'] ?? ''}'),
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
        id: 'outstanding',
        label: 'Outstanding',
        text: (row) => '${row['outstanding'] ?? ''}',
        numeric: true,
        width: 120,
      ),
    ];
  }

  Map<String, String> _listTotals() {
    final page = _listPage;
    String amount(String key) => '${page[key] ?? ''}';
    return switch (_area) {
      'receipts' => {
        if (page['total_amount'] != null) 'amount': amount('total_amount'),
        if (page['total_unallocated'] != null)
          'unallocated': amount('total_unallocated'),
      },
      'quotations' => {
        if (page['total_amount'] != null) 'total': amount('total_amount'),
      },
      _ => {
        if (page['total_amount'] != null) 'total': amount('total_amount'),
        if (page['total_outstanding'] != null)
          'outstanding': amount('total_outstanding'),
      },
    };
  }

  Map<String, String> _listDateQuery() {
    final memory = _memory;
    final from = memory.filters['from'] ?? '';
    final to = memory.filters['to'] ?? '';
    return {if (from.isNotEmpty) 'from': from, if (to.isNotEmpty) 'to': to};
  }

  void _applyListDates() {
    final from = _listFrom.text.trim();
    final to = _listTo.text.trim();
    if (from.isNotEmpty && dateFromApi(from) == null) {
      setState(() => _listError = 'Enter the start date as a real date.');
      return;
    }
    if (to.isNotEmpty && dateFromApi(to) == null) {
      setState(() => _listError = 'Enter the end date as a real date.');
      return;
    }
    final memory = _memory;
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
    _restartList();
  }

  void _clearListDates() {
    _listFrom.clear();
    _listTo.clear();
    final memory = _memory;
    memory.filters.remove('from');
    memory.filters.remove('to');
    _restartList();
  }

  /// Invoices open sorted by invoice date, newest first. Null only when no
  /// date column is chosen; the server then lists the newest added first.
  String? _invoiceDateSortParam() {
    final column = _memory.sort;
    if (column == null) {
      return null;
    }
    final newest = !_memory.ascending;
    if (column == 'due') {
      return newest ? 'due_date' : 'due_date_asc';
    }
    return newest ? 'invoice_date' : 'invoice_date_asc';
  }

  void _sortInvoicesByDate(String column) {
    final memory = _memory;
    if (memory.sort == column) {
      memory.ascending = !memory.ascending;
    } else {
      memory.sort = column;
      memory.ascending = false;
    }
    _restartList();
  }

  void _setStateFilter(String? state) {
    final memory = _memory;
    setState(() {
      if (state == null) {
        memory.filters.remove('state');
      } else {
        memory.filters['state'] = state;
      }
    });
    _restartList();
  }

  Widget _list() {
    if (_listArea != _area && !_listLoading) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) {
          return;
        }
        final memory = _memory;
        _listFrom.text = memory.filters['from'] ?? '';
        _listTo.text = memory.filters['to'] ?? '';
        _loadList();
      });
    }
    final memory = _memory;
    final rows = _listArea == _area
        ? _listRows
        : const <Map<String, dynamic>>[];
    final page = _listPage;
    final state = memory.filters['state'];
    final stateLabel = _stateOptions
        .firstWhere((option) => option.$1 == state, orElse: () => ('', ''))
        .$2;
    final total = page['total_count'] is int
        ? page['total_count'] as int
        : null;
    final first = rows.isEmpty ? 0 : (_cursors.length - 1) * _pageSize + 1;
    final next = page['next_cursor'];
    final from = memory.filters['from'];
    final to = memory.filters['to'];
    final searching =
        memory.search.isNotEmpty || state != null || from != null || to != null;
    final empty = _area == 'receipts'
        ? (searching ? 'No payments match.' : 'No payments yet.')
        : searching
        ? 'Nothing matches.'
        : 'Nothing to show.';
    final list = ZoomListView<Map<String, dynamic>>(
      key: Key('sales-list-$_area'),
      columns: _columns(),
      rows: rows,
      rowKey: (row) => '${row['id']}',
      onOpen: _openDocument,
      loading: _listLoading && rows.isEmpty,
      error: _listError,
      onRetry: _loadList,
      empty: empty,
      emptyHint: searching
          ? 'Clear the search or filter to see everything.'
          : null,
      totals: _listTotals(),
      totalsLabel: total == null ? 'Total' : 'Total of $total',
      sortColumn: _area == 'invoices' ? _memory.sort : null,
      ascending: _memory.ascending,
      onSort: _area == 'invoices' ? _sortInvoicesByDate : null,
      bulkActions: _canWrite && _removalKind != null
          ? [
              ZoomBulkAction(
                _area == 'receipts' ? 'Reverse' : 'Delete',
                (keys) => _askRemoval(keys.toList()),
                key: const Key('sales-delete-selected'),
              ),
            ]
          : const [],
      selecting: _selecting,
      showClearSelection: false,
      selected: _selectedRows,
      onSelectionChanged: (next) => setState(() {
        _selectedRows
          ..clear()
          ..addAll(next);
        if (next.isEmpty) {
          _selecting = false;
        }
      }),
      rowActions: _area == 'invoices'
          ? _invoiceRowActions
          : _canWrite && _removalKind != null
          ? (row) => [
              ZoomRowAction(
                label: _removalLabel(row),
                onSelected: () => _askRemoval(['${row['id']}']),
              ),
            ]
          : null,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ZoomControlPanel(
          crumbs: ZoomNav.maybeOf(context)?.crumbs() ?? const [],
          primaryLabel: _canWrite ? _newLabel() : null,
          primaryKey: const Key('sales-new'),
          onPrimary: _busy ? null : _startDocument,
          secondaryLabel: _canWrite && _area == 'invoices'
              ? 'Import invoices'
              : _canWrite && _area == 'receipts'
              ? 'Import receipts'
              : null,
          secondaryKey: const Key('sales-import'),
          onSecondary: _busy || ZoomNav.maybeOf(context) == null
              ? null
              : () => ZoomNav.maybeOf(context)?.open(
                  'import-centre',
                  ZoomOpenArgs(
                    filters: {
                      'type': _area == 'receipts'
                          ? 'customer_receipts'
                          : 'customer_invoices',
                    },
                  ),
                ),
          extraLabel: _canWrite && _area == 'invoices' ? 'Reset' : null,
          extraKey: const Key('sales-reset-invoices'),
          onExtra: _busy || _area != 'invoices' ? null : _resetImportedInvoices,
          toolbarActions: [
            if (_listAreas.contains(_area)) ...[
              ZoomActionItem(
                key: Key('sales-download-excel-$_area'),
                label: 'Download Excel',
                onPressed: _busy
                    ? null
                    : () => _downloadListReport(reportPdf: false),
              ),
              ZoomActionItem(
                key: Key('sales-download-report-$_area'),
                label: 'Download report',
                onPressed: _busy
                    ? null
                    : () => _downloadListReport(reportPdf: true),
              ),
            ],
            if (_area == 'invoices') ...[
              ZoomActionItem(
                key: const Key('sales-download-pdf'),
                label: 'Download invoice PDFs',
                onPressed: _busy ? null : _startInvoicePdfsZip,
              ),
              ZoomActionItem(
                key: const Key('sales-download-one-pdf'),
                label: 'Download as one PDF',
                onPressed: _busy ? null : _downloadSelectedPdf,
              ),
            ],
          ],
          actions: [
            if (_area == 'invoices' && ZoomNav.maybeOf(context) != null)
              ZoomActionItem(
                key: const Key('sales-open-receivables'),
                label: 'Unpaid and overdue',
                onPressed: () => ZoomNav.maybeOf(context)?.open('receivables'),
              ),
          ],
          onRefresh: () {
            _load();
          },
          refreshing: _listLoading,
          search: ZoomSearchBar(
            text: memory.search,
            hint: 'Search number, customer, or reference',
            facets: [
              if (state != null)
                ZoomFacet(
                  label: 'Status',
                  value: stateLabel,
                  onRemove: () => _setStateFilter(null),
                ),
              if (from != null || to != null)
                ZoomFacet(
                  label: 'Dates',
                  value: '${from ?? '…'} to ${to ?? '…'}',
                  onRemove: _clearListDates,
                ),
            ],
            filters: [
              for (final option in _stateOptions)
                ZoomMenuOption(
                  id: option.$1,
                  label: option.$2,
                  selected: option.$1 == state,
                  group: 'Status',
                ),
            ],
            onFilter: (id) => _setStateFilter(id == state ? null : id),
            onSearch: (text) {
              memory.search = text.trim();
              _restartList();
            },
          ),
          pager: ZoomPager(
            first: first,
            last: rows.isEmpty ? 0 : first + rows.length - 1,
            total: total,
            onPrevious: _cursors.length > 1 && !_listLoading
                ? () {
                    _cursors.removeLast();
                    _loadList();
                  }
                : null,
            onNext: next is String && !_listLoading
                ? () {
                    _cursors.add(next);
                    _loadList();
                  }
                : null,
          ),
        ),
        const SizedBox(height: 12),
        AccountingDateRange(
          from: _listFrom,
          to: _listTo,
          enabled: !_busy && !_listLoading,
          startLabel: 'From',
          endLabel: 'To',
          onPreset: (_) => _applyListDates(),
        ),
        const SizedBox(height: 8),
        Align(
          alignment: Alignment.centerLeft,
          child: ZoomOutlineButton(
            key: const Key('sales-apply-dates'),
            label: 'Apply dates',
            onPressed: _busy || _listLoading ? null : _applyListDates,
          ),
        ),
        const SizedBox(height: 12),
        if (rows.isEmpty && !_listLoading && _listError == null)
          KeyedSubtree(key: const Key('sales-empty'), child: list)
        else
          list,
      ],
    );
  }

  String _whereReceived(Map<String, dynamic> row) {
    final account = '${row['cash_account_name'] ?? ''}'.trim();
    if (account.isNotEmpty) {
      return account;
    }
    final note = '${row['description'] ?? ''}'.trim();
    return note.isEmpty ? '—' : note;
  }

  String _receiptStatus(Map<String, dynamic> row) {
    final state = '${row['state'] ?? ''}'.toLowerCase();
    if (state == 'reversed') {
      return 'Reversed';
    }
    final unallocated = '${row['unallocated_amount'] ?? ''}'.trim();
    final amount = '${row['amount'] ?? ''}'.trim();
    if (unallocated.isEmpty || unallocated == '0' || unallocated == '0.000') {
      return 'Received';
    }
    if (unallocated == amount) {
      return 'On account';
    }
    return 'Part received';
  }

  bool _stillOpen(String outstanding) {
    return outstanding.isNotEmpty &&
        outstanding != '0' &&
        outstanding != '0.0' &&
        outstanding != '0.00' &&
        outstanding != '0.000';
  }

  String _proofType(String name) => uploadContentType(name);

  String _currencyLabel(Object? raw) {
    if (raw is! Map) {
      return 'BHD';
    }
    final code = '${raw['code'] ?? 'BHD'}';
    if (code == 'BHD') {
      return 'BHD';
    }
    final direction = '${raw['rate_direction'] ?? ''}';
    final equivalent = '${raw['bhd_equivalent'] ?? ''}';
    final foreign = '${raw['foreign_total'] ?? ''}';
    return '$code  $foreign   $direction   BHD $equivalent';
  }

  void _openInvoicePayment(Map<String, dynamic> row) {
    if (_pilot && (!_supportReady || (_bankLabels.isEmpty && _banks.isEmpty))) {
      Future.wait<Object?>([_ensureSupport(), _loadBankLabels()])
          .then((results) {
            if (mounted && results.first == true) {
              _openPaymentNow(row);
            }
          });
      return;
    }
    _openPaymentNow(row);
  }

  void _openPaymentNow(Map<String, dynamic> row) {
    setState(() {
      _area = 'receipts';
      _open = null;
      _editing = true;
      _paymentInvoice = Map<String, dynamic>.from(row);
      _error = null;
      _notice = null;
    });
  }

  Future<void> _paymentRecorded(
    Map<String, dynamic> receipt,
    String invoiceId,
  ) async {
    final number = '${receipt['document_number'] ?? ''}'.trim();
    announceChange();
    if (!mounted) {
      return;
    }
    final nav = ZoomNav.maybeOf(context);
    if (nav != null && invoiceId.isNotEmpty) {
      nav.open('invoices', ZoomOpenArgs(recordId: invoiceId));
      return;
    }
    setState(() {
      _area = 'invoices';
      _editing = false;
      _paymentInvoice = null;
      _notice = number.isEmpty
          ? 'Payment recorded.'
          : 'Payment recorded. Receipt $number.';
      _error = null;
    });
    await _afterWrite();
    if (!mounted || invoiceId.isEmpty) {
      return;
    }
    await _openDocument({'id': invoiceId});
  }

  List<LedgerAccount> _depositAccounts() => moneyAccountChoices(
    _accounts,
    bankLedgerIds: _bankLabels.keys.toSet(),
    excludedIds: {..._notMoneyIds, ?_receivableAccountId},
    mappedIds: _mappedMoneyIds,
  );

  Widget _invoiceEditor() {
    final customer = _selectedCustomer();
    final issued = _open?['state'] == 'issued';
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
        _storedNumber(),
        if ((customer?['name'] as String?)?.trim().isNotEmpty == true)
          Text(
            invoiceCustomerHeading(customer?['name'] as String? ?? ''),
            style: const TextStyle(
              color: zoomDarkBlue,
              fontSize: 22,
              fontWeight: FontWeight.w700,
            ),
          ),
        const SizedBox(height: 8),
        _documentColumns(
          details: _invoiceDetails(issued),
          meta: _invoiceMeta(issued),
        ),
        if (_open?['id'] is String) ...[
          const SizedBox(height: 12),
          _editorJobSection('sales_invoice'),
        ],
        const SizedBox(height: 12),
        FieldErrorText(_error ?? _invoiceErrors['lines']),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            _invoiceButton('Preview', _previewEditorInvoice),
            _invoiceButton('Download Word', _downloadEditorWord),
            _invoiceButton('Download PDF', _downloadEditorPdf),
            _invoiceButton('WhatsApp / Share', _shareEditorInvoice),
          ],
        ),
        const SizedBox(height: 12),
        Align(
          alignment: Alignment.centerRight,
          child: ZoomButtonRow(
            children: [
              if (_canWrite && _open?['id'] is String)
                ZoomDangerButton(
                  label: issued ? 'Credit invoice' : 'Delete',
                  onPressed: _busy
                      ? null
                      : () => _askRemoval([
                          '${_open!['id']}',
                        ], action: issued ? 'credit' : 'cancel'),
                ),
              if (!issued)
                ZoomOutlineButton(
                  label: 'Save draft',
                  onPressed: _busy
                      ? null
                      : () => _saveDraft(closeEditor: false),
                ),
              if (!issued && _canWrite)
                ZoomPrimaryButton(
                  label: 'Issue invoice',
                  onPressed: _busy ? null : _issueEditorInvoice,
                ),
            ],
          ),
        ),
      ],
    );
  }

  void _applyCustomer(String? id) {
    final drop = !projectCustomerMatches(_invoiceProject, id);
    final lookup = ++_projectLookup;
    setState(() {
      _customerId = id;
      _offerProjects = false;
      if (drop) {
        _invoiceProject = null;
        _invoiceErrors.remove('job_id');
        _projectHint = id == null ? null : 'Choose a project for this customer';
      }
    });
    _contactsFor(id);
    if (id != null && id.isNotEmpty) {
      _chooseCustomerProject(id, lookup);
    }
  }

  /// One project is selected. Several stay listed, because the newest project
  /// is not necessarily the one being invoiced. Invoice lines are not touched.
  Future<void> _chooseCustomerProject(String customerId, int lookup) async {
    try {
      final page = await _jobs.jobs(
        widget.token,
        widget.companyId,
        organizationId: customerId,
        stage: 'all',
      );
      if (!mounted || lookup != _projectLookup || _customerId != customerId) {
        return;
      }
      final projects = [
        for (final job in JobsApi.rows(page['jobs']))
          if (job['stage'] != 'cancelled') job,
      ];
      if (projects.length == 1 && _invoiceProject == null) {
        _selectInvoiceProject(projects.first);
        return;
      }
      if (projects.length > 1 && _invoiceProject == null) {
        setState(() {
          _offerProjects = true;
          _projectHint = 'Choose a project for this customer';
        });
      }
    } on LedgerException {
      // The customer stays selected. The project field can still be searched.
    }
  }

  void _applyVertical(String value) {
    final drop = !projectVerticalMatches(
      _invoiceProject,
      verticalById(value).code,
    );
    setState(() {
      _verticalId = value;
      if (drop) {
        _invoiceProject = null;
        _invoiceErrors.remove('job_id');
        if (_customerId != null) {
          _projectHint = 'Choose a project for this customer';
        }
      }
    });
  }

  /// Returns a customer id when the project fills an empty customer.
  /// Invoice lines are not touched.
  String? _adoptLoadedProject(Map<String, dynamic> project) {
    if (!projectVerticalMatches(project, verticalById(_verticalId).code)) {
      _invoiceProject = null;
      if (_customerId != null) {
        _projectHint = 'Choose a project for this customer';
      }
      return null;
    }
    final owner = '${project['organization_id'] ?? ''}'.trim();
    if (owner.isNotEmpty && owner != _customerId) {
      if (_customerId == null || _customerId!.isEmpty) {
        _invoiceProject = project;
        _customerId = owner;
        _projectHint = null;
        return owner;
      }
      _invoiceProject = null;
      _projectHint = 'Choose a project for this customer';
      return null;
    }
    _invoiceProject = project;
    _projectHint = null;
    return null;
  }

  void _selectInvoiceProject(Map<String, dynamic>? project) {
    final owner = '${project?['organization_id'] ?? ''}'.trim();
    final verticalCode = '${project?['vertical_code'] ?? ''}'.trim();
    setState(() {
      _invoiceProject = project;
      _offerProjects = false;
      _invoiceErrors.remove('job_id');
      _projectHint = null;
      if (owner.isNotEmpty) {
        _customerId = owner;
      }
      // The invoice vertical follows the project so a draft can be saved.
      // Invoice lines are left as they are.
      if (verticalCode.isNotEmpty) {
        for (final vertical in tradingVerticals) {
          if (vertical.code == verticalCode) {
            _verticalId = vertical.id;
            break;
          }
        }
      }
    });
    if (owner.isNotEmpty) {
      _contactsFor(owner);
    }
  }

  Future<void> _loadInvoiceProject(String id) async {
    try {
      final link = await _jobs.link(
        widget.token,
        widget.companyId,
        'sales_invoice',
        id,
      );
      final row = (link['link'] as Map?)?.cast<String, dynamic>() ?? const {};
      final jobId = row['job_id'];
      if (!mounted) {
        return;
      }
      if (jobId is! String) {
        setState(() {
          _invoiceProject = null;
          _projectHint = null;
        });
        return;
      }
      Map<String, dynamic>? job;
      try {
        final detail = await _jobs.job(widget.token, widget.companyId, jobId);
        final loaded = detail['job'];
        if (loaded is Map) {
          job = loaded.cast<String, dynamic>();
        }
      } on LedgerException {
        job = null;
      }
      if (!mounted) {
        return;
      }
      String? filledCustomer;
      setState(() {
        if (job == null) {
          _invoiceProject = null;
          if (_customerId != null) {
            _projectHint = 'Choose a project for this customer';
          }
        } else {
          filledCustomer = _adoptLoadedProject(job);
        }
      });
      if (filledCustomer != null) {
        _contactsFor(filledCustomer);
      }
    } on LedgerException {
      // The invoice still opens. The project line stays empty until chosen.
    }
  }

  Future<void> _createInvoiceProject() async {
    final vertical = verticalById(_verticalId);
    final customer = _selectedCustomer();
    final cr = '${customer?['cr_number'] ?? ''}'.trim();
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
          'organization_id': _customerId,
          'stage': 'in_progress',
          'vertical_code': vertical.code,
          'group_numbering': vertical.code == 'ZGC',
          if (cr.isNotEmpty) 'cr_number': cr,
        },
      ),
    );
    if (created == null || created['id'] == null || !mounted) {
      return;
    }
    _selectInvoiceProject(created);
    final code = '${created['code'] ?? ''}'.trim();
    final name = '${created['name'] ?? ''}'.trim();
    setState(() {
      _notice = code.isEmpty
          ? 'Project assigned.'
          : 'Project $code${name.isEmpty ? '' : ' · $name'} assigned.';
    });
  }

  Widget _invoiceProjectField(bool issued) {
    final project = _invoiceProject;
    final noCustomer =
        project != null && '${project['organization_id'] ?? ''}'.trim().isEmpty;
    return Padding(
      key: const Key('invoice-project'),
      padding: const EdgeInsets.only(top: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          FieldErrorText(_invoiceErrors['job_id']),
          partyField(
            field: ProjectSearchField(
              jobs: _jobs,
              token: widget.token,
              companyId: widget.companyId,
              selected: project,
              organizationId: _customerId,
              helperText: _projectHint,
              expanded: _offerProjects,
              enabled: !issued && !_busy && _canWrite,
              onSelected: _selectInvoiceProject,
            ),
            canAdd: !issued && _canWrite,
            label: 'Project',
            onAdd: _busy ? null : _createInvoiceProject,
          ),
          if (noCustomer)
            const Padding(
              padding: EdgeInsets.only(top: 4),
              child: Text(
                'This project has no customer. Choose a customer for the invoice. Editing the project is what changes its own customer.',
                key: Key('invoice-project-no-customer'),
                style: ZoomType.muted,
              ),
            ),
        ],
      ),
    );
  }

  Widget _invoiceMeta(bool issued) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _companyBranding(issued),
        const SizedBox(height: 16),
        AccountingDateField(
          controller: _date,
          label: 'Issue date',
          enabled: !issued && !_busy,
          error: _invoiceErrors['document_date'],
          onEdited: _onIssueDateEdited,
        ),
        const SizedBox(height: 8),
        AccountingDateField(
          controller: _secondary,
          label: 'Due date',
          enabled: !issued && !_busy,
          error: _invoiceErrors['secondary_date'],
          onEdited: _onDueDateEdited,
        ),
        const SizedBox(height: 8),
        DropdownButtonFormField<int>(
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
      ],
    );
  }

  Widget _invoiceDetails(bool issued) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        FieldErrorText(_invoiceErrors['organization_id']),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(child: _customerMenu()),
            const SizedBox(width: 8),
            SizedBox(
              width: 132,
              child: CurrencyFields(
                draft: _currency,
                enabled: !issued && !_busy,
                compact: true,
                onChanged: () => setState(() {}),
              ),
            ),
          ],
        ),
        CurrencyFields(
          draft: _currency,
          enabled: !issued && !_busy,
          ratesOnly: true,
          onChanged: () => setState(() {}),
        ),
        _invoiceProjectField(issued),
        const SizedBox(height: 8),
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
                  child: ZoomPlusButton(
                    onPressed: () {
                      final line = _LineDraft();
                      _applyLineDefaults(line);
                      setState(() => _lines.add(line));
                    },
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 8),
        _bankMenu(),
        const SizedBox(height: 12),
        _documentAmountRows(),
        const SizedBox(height: 12),
        _invoiceDescriptionAndFiles(issued),
      ],
    );
  }

  Widget _invoiceDescriptionAndFiles(bool issued) {
    const boxHeight = 128.0;
    final description = SizedBox(
      height: boxHeight,
      child: TextField(
        controller: _description,
        enabled: !issued && !_busy,
        expands: true,
        minLines: null,
        maxLines: null,
        textAlignVertical: TextAlignVertical.top,
        decoration: _fieldDecoration('Invoice description'),
      ),
    );
    final upload = _canWrite
        ? SizedBox(height: boxHeight, child: _invoiceDropBox())
        : const SizedBox.shrink();
    return LayoutBuilder(
      builder: (context, constraints) {
        final files = _invoiceAttachedFiles();
        if (constraints.maxWidth < 760) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [description, const SizedBox(height: 8), upload, files],
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(child: description),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [upload, files],
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _documentAmountRows() {
    try {
      final priced = [
        for (final line in _lines)
          priceSalesLine(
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
          ),
      ];
      final totals = sumSalesLines(priced);
      return Column(
        children: [
          ZoomAmountRow('Subtotal', formatBhd(totals.subtotal)),
          ZoomAmountRow('Discount', formatBhd(totals.discount)),
          ZoomAmountRow('Net', formatBhd(totals.subtotal - totals.discount)),
          ZoomAmountRow('Tax', formatBhd(totals.tax)),
          ZoomAmountRow('Grand total', formatBhd(totals.total), strong: true),
        ],
      );
    } on MoneyException {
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
  }

  Widget _invoiceDropBox() {
    if (!_canWrite) {
      return const SizedBox.shrink();
    }
    return ZoomFileDrop(
      key: const Key('invoice-file-upload'),
      dense: true,
      enabled: !_busy,
      multiple: true,
      onRejected: (message) => setState(() => _error = message),
      onFiles: (files) async {
        for (final file in files) {
          await _keepInvoiceFile(file);
        }
      },
      child: ZoomOutlineButton(
        label: 'Add attachment',
        onPressed: _busy ? null : _pickInvoiceFile,
      ),
    );
  }

  Widget _invoiceAttachedFiles() {
    final id = _open?['id'] as String?;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var index = 0; index < _invoiceFiles.length; index++)
          Row(
            children: [
              const Icon(Icons.attach_file, size: 18),
              const SizedBox(width: 8),
              Expanded(child: Text(_invoiceFiles[index].name)),
              IconButton(
                tooltip: 'Remove file',
                onPressed: _busy
                    ? null
                    : () => setState(() => _invoiceFiles.removeAt(index)),
                icon: const Icon(Icons.close, size: 18),
              ),
            ],
          ),
        if (id != null && _pilot && !_showEditorFiles)
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              key: const Key('editor-show-files'),
              onPressed: () => setState(() => _showEditorFiles = true),
              child: const Text('Show attached files'),
            ),
          )
        else if (id != null)
          AttachmentsPanel(
            key: ValueKey('editor-invoice-files-$id-$_invoiceFileEpoch'),
            sales: widget.sales,
            token: widget.token,
            companyId: widget.companyId,
            sourceKind: 'customer-invoices',
            sourceId: id,
            canWrite: false,
            canManage: _canManage,
            showUploader: false,
          ),
      ],
    );
  }

  Future<void> _pickInvoiceFile() async {
    try {
      final picked = await pickAttachment();
      if (picked == null || !mounted) {
        return;
      }
      await _keepInvoiceFile(picked);
    } on LocalFileException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
    }
  }

  Future<void> _keepInvoiceFile(PickedLocalFile file) async {
    final id = _open?['id'] as String?;
    if (id == null) {
      setState(() => _invoiceFiles.add(file));
      return;
    }
    await _sendInvoiceFile(id, file);
  }

  Future<void> _sendInvoiceFile(String id, PickedLocalFile file) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.sales.uploadAttachment(
        widget.token,
        widget.companyId,
        sourceKind: 'customer-invoices',
        sourceId: id,
        fileName: file.name,
        bytes: file.bytes,
        contentType: _proofType(file.name),
        category: 'supporting',
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _invoiceFileEpoch++;
        _notice = 'File saved on this invoice. The invoice and the ledger were not changed.';
      });
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = error.message;
        _invoiceFiles.add(file);
      });
    }
  }

  Future<void> _flushInvoiceFiles(String id) async {
    if (_area != 'invoices' || _invoiceFiles.isEmpty) {
      return;
    }
    final pending = List<PickedLocalFile>.from(_invoiceFiles);
    _invoiceFiles.clear();
    final failed = <PickedLocalFile>[];
    String? message;
    for (final file in pending) {
      try {
        await widget.sales.uploadAttachment(
          widget.token,
          widget.companyId,
          sourceKind: 'customer-invoices',
          sourceId: id,
          fileName: file.name,
          bytes: file.bytes,
          contentType: _proofType(file.name),
          category: 'supporting',
        );
      } on LedgerException catch (error) {
        failed.add(file);
        message = error.message;
      }
    }
    if (!mounted) {
      return;
    }
    setState(() {
      _invoiceFiles.addAll(failed);
      _invoiceFileEpoch++;
      if (failed.isNotEmpty) {
        final count = failed.length == 1
            ? 'One file'
            : '${failed.length} files';
        _notice =
            'Draft saved. $count did not upload. ${message ?? 'Try again.'}';
      }
    });
  }

  Widget _editorJobSection(String kind) {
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
          Text(
            kind == 'sales_invoice'
                ? 'Project and responsibility'
                : 'Job and responsibility',
            style: ZoomType.sectionTitle,
          ),
          const SizedBox(height: 8),
          JobLinkSection(
            jobs: _jobs,
            people: _records,
            ledger: widget.ledger,
            token: widget.token,
            companyId: widget.companyId,
            kind: kind,
            documentId: _open?['id'] as String?,
            canWrite: _canWrite,
            onSaved: announceChange,
            onActivities: (activities) {
              if (mounted) {
                setState(() => _activities = activities);
              }
            },
          ),
        ],
      ),
    );
  }

  Widget _documentColumns({required Widget details, required Widget meta}) {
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

  Widget _quotationEditor() {
    final customer = _selectedCustomer();
    final locked = _open != null && _open!['state'] != 'draft';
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
        _storedNumber(),
        if ((customer?['name'] as String?)?.trim().isNotEmpty == true)
          Text(
            customer?['name'] as String? ?? '',
            style: const TextStyle(
              color: zoomDarkBlue,
              fontSize: 22,
              fontWeight: FontWeight.w700,
            ),
          ),
        const SizedBox(height: 8),
        _documentColumns(
          details: _quotationDetails(locked),
          meta: _quotationMeta(locked),
        ),
        const SizedBox(height: 12),
        _editorJobSection('sales_quotation'),
        const SizedBox(height: 12),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            _invoiceButton('Preview', _previewEditorQuotation),
            _invoiceButton('Download PDF', _downloadEditorQuotation),
            _invoiceButton('WhatsApp / Share', _shareEditorQuotation),
          ],
        ),
        const SizedBox(height: 12),
        Align(
          alignment: Alignment.centerRight,
          child: ZoomButtonRow(
            children: [
              if (!locked)
                ZoomOutlineButton(
                  label: 'Save draft',
                  onPressed: _busy
                      ? null
                      : () => _saveDraft(closeEditor: false),
                ),
              if (!locked && _canWrite)
                ZoomPrimaryButton(
                  label: 'Issue quotation',
                  onPressed: _busy ? null : _issueEditorQuotation,
                ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _quotationMeta(bool locked) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _companyBranding(locked),
        AccountingDateField(
          controller: _date,
          label: 'Quotation date',
          enabled: !locked && !_busy,
          onEdited: _onIssueDateEdited,
        ),
        const SizedBox(height: 8),
        AccountingDateField(
          controller: _secondary,
          label: 'Valid until',
          enabled: !locked && !_busy,
          onEdited: _onDueDateEdited,
        ),
        const SizedBox(height: 8),
        DropdownButtonFormField<int>(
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
        const SizedBox(height: 8),
        CurrencyFields(
          draft: _currency,
          enabled: !locked && !_busy,
          onChanged: () => setState(() {}),
        ),
      ],
    );
  }

  Widget _quotationDetails(bool locked) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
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
        const SizedBox(height: 8),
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
                  child: ZoomPlusButton(
                    onPressed: () {
                      final line = _LineDraft();
                      _applyLineDefaults(line);
                      setState(() => _lines.add(line));
                    },
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        _documentAmountRows(),
      ],
    );
  }

  Widget _storedNumber() {
    final number = '${_open?['document_number'] ?? ''}'.trim();
    if (number.isEmpty) {
      return const SizedBox.shrink();
    }
    return SelectableText(number, style: ZoomType.sectionTitle);
  }

  Widget _companyBranding(bool locked) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text('Company', style: ZoomType.muted),
        Text(widget.companyName, style: ZoomType.sectionTitle),
        const SizedBox(height: 8),
        DropdownButtonFormField<String>(
          key: ValueKey('vertical-$_area-$_verticalId'),
          initialValue: _verticalId,
          isExpanded: true,
          decoration: _fieldDecoration('Vertical'),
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
                  _applyVertical(value);
                },
        ),
        const SizedBox(height: 8),
        ActivityMenu(
          activities: _activities,
          activityId: _activityId,
          enabled: !locked && !_busy,
          onChanged: (value) => setState(() {
            _activityId = value;
            final company = verticalIdForActivity(_activities, value);
            if (company != null) {
              _verticalId = company;
            }
          }),
        ),
        const SizedBox(height: 8),
        const Text('Stamp and signature', style: ZoomType.muted),
        const SizedBox(height: 4),
        _stampPicker(),
      ],
    );
  }

  Widget _stampPicker() {
    final id = _open?['id'] as String?;
    final state = '${_open?['state'] ?? ''}';
    final locked = state.isNotEmpty && state != 'draft';
    return DocumentMarkSelectors(
      key: ValueKey('marks-$_area-$id'),
      ledger: widget.ledger,
      token: widget.token,
      companyId: widget.companyId,
      sourceKind: _area == 'quotations' ? 'quotations' : 'customer-invoices',
      sourceId: id,
      enabled: !locked && !_busy,
      applyDefaults: id == null,
      builtinStampId: switch (verticalById(_verticalId).id) {
        'real-estate' => 'real-estate-advertising',
        'solutions' => 'solutions',
        _ => 'template',
      },
      alignEnd: _area == 'quotations',
      showPreview: _area != 'invoices' && _area != 'quotations',
      onChanged: (selection) => _marks = selection,
    );
  }

  Future<void> _saveMarks(String id, String area) async {
    if (area != 'invoices' && area != 'quotations') {
      return;
    }
    String? stored(String? value) {
      if (value == null || value.startsWith('builtin:')) {
        return null;
      }
      return value;
    }

    final stamp = stored(_marks.stampVersionId);
    final signature = stored(_marks.signatureVersionId);
    if (stamp == null && signature == null) {
      return;
    }
    try {
      await widget.ledger.saveDocumentMarkUse(
        widget.token,
        widget.companyId,
        sourceKind: area == 'quotations' ? 'quotations' : 'customer-invoices',
        sourceId: id,
        stampVersionId: stamp,
        signatureVersionId: signature,
      );
    } on LedgerException catch (error) {
      if (!mounted || error.code == 'document_issued') {
        return;
      }
      setState(() => _error = error.message);
    }
  }

  Future<({Uint8List logo, Uint8List? stamp, Uint8List? signature})>
  _documentArt(Vertical vertical) {
    return _documentArtCache[vertical.id] ??= _loadDocumentArt(vertical);
  }

  Future<({Uint8List logo, Uint8List? stamp, Uint8List? signature})>
  _loadDocumentArt(Vertical vertical) async {
    if (widget.invoiceListPilot) {
      await _ensureAppearance();
    }
    final logo = await verticalLogoPng(_logoAsset);
    if (_marks.usingLegacy) {
      final legacy = await legacyMarkImages(vertical);
      return (logo: logo, stamp: legacy.stamp, signature: legacy.signature);
    }
    return (
      logo: logo,
      stamp: _marks.stampBytes,
      signature: _marks.signatureBytes,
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
    final unit = DropdownButtonFormField<String>(
      key: ValueKey('unit-$index-${line.unit}'),
      initialValue: invoiceUnits.any((option) => option.$1 == line.unit)
          ? line.unit
          : '',
      isExpanded: true,
      decoration: _fieldDecoration(null),
      items: [
        for (final option in invoiceUnits)
          DropdownMenuItem(value: option.$1, child: Text(option.$2)),
      ],
      onChanged: issued || _busy
          ? null
          : (value) => setState(() => line.unit = value ?? ''),
    );
    final price = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        FieldErrorText(_invoiceErrors['lines[$index].unit_price']),
        TextField(
          controller: line.price,
          inputFormatters: amountInputFormatters,
          enabled: !issued && !_busy,
          onChanged: issued || _busy
              ? null
              : (_) => setState(
                  () => _invoiceErrors.remove('lines[$index].unit_price'),
                ),
          decoration: _fieldDecoration(null, hint: '0.000'),
        ),
      ],
    );
    final vatAmount = _lineVat(line);
    final showVat = line.vat == 'standard' && vatAmount != '0.000';
    final vat = DropdownButtonFormField<String>(
      key: ValueKey('vat-$index-${line.vat}'),
      initialValue: line.vat,
      isExpanded: true,
      decoration: _fieldDecoration(null),
      items: [
        for (final option in _vatOptions)
          DropdownMenuItem(
            value: option.$1,
            child: Text(option.$2, overflow: TextOverflow.ellipsis),
          ),
      ],
      onChanged: issued || _busy
          ? null
          : (value) => setState(() => line.vat = value ?? line.vat),
    );
    final vatMoney = SizedBox(
      width: 64,
      child: Text(
        showVat ? vatAmount : '',
        textAlign: TextAlign.right,
        style: ZoomType.tableCell,
      ),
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
    final phone = zoomPhone(context);
    final fields = [
      item,
      quantity,
      unit,
      price,
      vat,
      if (phone) vatMoney,
      amount,
    ];
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: phone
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
                Expanded(flex: 3, child: item),
                const SizedBox(width: 8),
                Expanded(flex: 1, child: quantity),
                const SizedBox(width: 8),
                Expanded(flex: 1, child: unit),
                const SizedBox(width: 8),
                Expanded(flex: 3, child: price),
                const SizedBox(width: 8),
                Expanded(flex: 1, child: vat),
                const SizedBox(width: 8),
                vatMoney,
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
    return _customerCache[_customerId];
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

  Future<void> _shareEditorInvoice() async {
    if (_open == null) {
      final saved = await _saveDraft(closeEditor: false);
      if (!saved || !mounted) {
        return;
      }
    }
    final invoice = _editorInvoice();
    await _sharePdf(
      filename: '${invoice.number}.pdf',
      recipient: invoice.clientName,
      message: 'Please find invoice ${invoice.number} attached.',
      bytes: () => _taxInvoicePdf(invoice),
    );
  }

  Future<Uint8List> _quotationPdf(QuotationPrint quotation) async {
    final art = await _documentArt(verticalById(_verticalId));
    return buildQuotationPdf(
      quotation,
      logoPng: art.logo,
      stampPng: art.stamp,
      signaturePng: art.signature,
    );
  }

  Future<void> _shareEditorQuotation() async {
    if (_open == null) {
      final saved = await _saveDraft(closeEditor: false);
      if (!saved || !mounted) {
        return;
      }
    }
    final quotation = _editorQuotation();
    await _sharePdf(
      filename: '${quotation.number}.pdf',
      recipient: quotation.clientName,
      message: 'Please find quotation ${quotation.number} attached.',
      bytes: () => _quotationPdf(quotation),
    );
  }

  Future<void> _writeQuotation(
    QuotationPrint quotation, {
    Vertical? company,
  }) async {
    try {
      final bytes = await _quotationPdf(quotation);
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
          quantity: invoiceQuantityLabel(line.quantity.text, line.unit),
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
    final company = _companyOn(document);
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
          quantity: invoiceQuantityLabel(
            line['quantity'] as String? ?? '',
            line['unit'] as String? ?? '',
          ),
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
      return displayBhd(parseBhd(trimmed));
    } on MoneyException {
      return groupMoneyLabel(trimmed);
    }
  }

  Future<void> _showPdfPreview({
    required String title,
    required String filename,
    required Uint8List bytes,
    Future<void> Function()? downloadWord,
    Future<void> Function()? onPrint,
  }) async {
    if (!mounted) {
      return;
    }
    await showDialog<void>(
      context: context,
      builder: (dialogContext) {
        final height = MediaQuery.sizeOf(dialogContext).height;
        return Dialog(
          insetPadding: const EdgeInsets.symmetric(
            horizontal: 24,
            vertical: 24,
          ),
          child: SizedBox(
            width: 820,
            height: height * 0.88,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(title, style: ZoomType.sectionTitle),
                      ),
                      IconButton(
                        onPressed: () => Navigator.pop(dialogContext),
                        icon: const Icon(Icons.close),
                      ),
                    ],
                  ),
                ),
                const Divider(height: 1),
                Expanded(child: pdfProofView(bytes, sourceName: filename)),
                const Divider(height: 1),
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    alignment: WrapAlignment.end,
                    children: [
                      OutlinedButton(
                        onPressed: () => Navigator.pop(dialogContext),
                        child: const Text('Close'),
                      ),
                      if (downloadWord != null)
                        OutlinedButton(
                          onPressed: () {
                            Navigator.pop(dialogContext);
                            downloadWord();
                          },
                          child: const Text('Download Word'),
                        ),
                      OutlinedButton(
                        onPressed: () => _sharePreview(filename, bytes),
                        child: const Text('WhatsApp / Share'),
                      ),
                      FilledButton(
                        onPressed: () {
                          Navigator.pop(dialogContext);
                          _writeDownload(filename, bytes);
                        },
                        child: const Text('Download PDF'),
                      ),
                      if (onPrint != null)
                        FilledButton(
                          onPressed: () {
                            Navigator.pop(dialogContext);
                            onPrint();
                          },
                          child: const Text('Print'),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Future<void> _previewSaved(Map<String, dynamic> document) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final company = _companyOn(document);
      final Uint8List bytes;
      final String filename;
      final String title;
      Future<void> Function()? downloadWord;
      if (_area == 'invoices') {
        final invoice = _savedInvoice(document);
        bytes = await _taxInvoicePdf(invoice, company: company);
        filename = '${invoice.number}.pdf';
        title = 'Invoice preview';
        downloadWord = () =>
            _writeTaxInvoice(invoice, pdf: false, company: company);
      } else {
        final quotation = _savedQuotation(document);
        bytes = await _quotationPdf(quotation);
        filename = '${quotation.number}.pdf';
        title = 'Quotation preview';
        downloadWord = null;
      }
      if (!mounted) {
        return;
      }
      setState(() => _busy = false);
      await _showPdfPreview(
        title: title,
        filename: filename,
        bytes: bytes,
        downloadWord: downloadWord,
      );
    } on FormatException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = error.message;
      });
    } catch (_) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = 'The preview could not be prepared.';
      });
    }
  }

  Future<void> _previewEditorInvoice() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final invoice = _editorInvoice();
      final bytes = await _taxInvoicePdf(invoice);
      if (!mounted) {
        return;
      }
      setState(() => _busy = false);
      await _showPdfPreview(
        title: 'Invoice preview',
        filename: '${invoice.number}.pdf',
        bytes: bytes,
        downloadWord: () => _writeTaxInvoice(invoice, pdf: false),
      );
    } on FormatException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = error.message;
      });
    } catch (_) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = 'The invoice preview could not be prepared.';
      });
    }
  }

  Future<void> _previewEditorQuotation() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final quotation = _editorQuotation();
      final bytes = await _quotationPdf(quotation);
      if (!mounted) {
        return;
      }
      setState(() => _busy = false);
      await _showPdfPreview(
        title: 'Quotation preview',
        filename: '${quotation.number}.pdf',
        bytes: bytes,
      );
    } on FormatException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = error.message;
      });
    } catch (_) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = 'The quotation preview could not be prepared.';
      });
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
      clientName: invoiceCustomerHeading(customer?['name'] as String? ?? ''),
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
            unit: line.unit,
            price: line.price.text.trim().isEmpty
                ? '0.000'
                : line.price.text.trim(),
            vat: invoiceVatCell(invoiceVatTitle(key: line.vat), _lineVat(line)),
            amount: _lineAmount(line),
          ),
      ],
      subtotal: totals.$1,
      vat: totals.$2,
      total: totals.$3,
      bank: _printBank(),
    );
  }

  Widget _bankMenu() {
    final selected = _banks.any((bank) => bank.id == _bankAccountId)
        ? _bankAccountId
        : null;
    return DropdownButtonFormField<String>(
      key: ValueKey('invoice-bank-${selected ?? 'none'}-${_banks.length}'),
      initialValue: _banks.isEmpty ? '' : selected,
      isExpanded: true,
      decoration: _fieldDecoration(
        'Bank',
        hint: _banks.isEmpty
            ? 'Add a bank under Banking'
            : 'Printed on the invoice',
      ),
      items: [
        if (_banks.isEmpty)
          const DropdownMenuItem(value: '', child: Text('No banks yet')),
        for (final bank in _banks)
          DropdownMenuItem(
            value: bank.id,
            child: Text(
              bank.bankName.isEmpty || bank.bankName == bank.title
                  ? bank.title
                  : '${bank.title} — ${bank.bankName}',
              overflow: TextOverflow.ellipsis,
            ),
          ),
      ],
      onChanged: _busy || _banks.isEmpty
          ? null
          : (value) => setState(() => _bankAccountId = value),
    );
  }

  InvoiceBank _printBank([Map<String, dynamic>? document]) {
    for (final bank in _banks) {
      if (bank.id.isNotEmpty && bank.id == _bankAccountId) {
        return bank;
      }
    }
    return invoiceBankFrom(document ?? _open);
  }

  Vertical _companyOn(Map<String, dynamic> document) {
    return verticalForDocument(
      '${document['document_number'] ?? ''}',
      '${document['company_legal_name'] ?? widget.companyName}',
    );
  }

  Future<Uint8List> _taxInvoicePdf(
    TaxInvoicePrint invoice, {
    Vertical? company,
    bool duplicateCopy = false,
  }) async {
    final vertical = company ?? verticalById(_verticalId);
    final art = await _documentArt(vertical);
    if (vertical.id == 'logistics') {
      return buildLogisticsInvoicePdf(
        invoice,
        logoPng: await verticalLogoPng(vertical.logoAsset),
        stampPng: art.stamp,
        signaturePng: art.signature,
        duplicateCopy: duplicateCopy,
      );
    }
    return buildTaxInvoicePdf(
      invoice,
      logoPng: art.logo,
      stampPng: art.stamp,
      signaturePng: art.signature,
      duplicateCopy: duplicateCopy,
    );
  }

  Future<void> _printTaxInvoice(
    TaxInvoicePrint invoice, {
    Vertical? company,
    bool duplicateCopy = false,
  }) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final saved = await openForPrint(
        '${invoice.number}.pdf',
        await _taxInvoicePdf(
          invoice,
          company: company,
          duplicateCopy: duplicateCopy,
        ),
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _notice = saved;
      });
    } catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = error is FormatException
            ? error.message
            : error is LocalFileException
            ? error.message
            : 'The invoice could not be prepared.';
      });
    }
  }

  Future<void> _writeTaxInvoice(
    TaxInvoicePrint invoice, {
    required bool pdf,
    Vertical? company,
  }) async {
    try {
      final vertical = company ?? verticalById(_verticalId);
      final Uint8List bytes;
      if (pdf) {
        bytes = await _taxInvoicePdf(invoice, company: vertical);
      } else {
        final art = await _documentArt(vertical);
        bytes = await buildTaxInvoiceDocx(
          invoice,
          logoPng: art.logo,
          stampPng: art.stamp,
        );
      }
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

  Future<void> _sharePreview(String filename, List<int> bytes) async {
    await _sharePdf(
      filename: filename,
      message: 'Please find $filename attached.',
      bytes: () async => Uint8List.fromList(bytes),
    );
  }

  Future<void> _sharePdf({
    required String filename,
    required Future<Uint8List> Function() bytes,
    String? recipient,
    String? message,
  }) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final saved = await sharePreparedPdf(
        filename: filename,
        bytes: await bytes(),
        recipient: recipient,
        message: message ?? 'Please find $filename attached.',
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
    } catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = error is FormatException
            ? error.message
            : 'The PDF could not be prepared for sharing.';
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
      _notMoneyIds = controlRoleIds(rows, notMoneyRoles);
      _mappedMoneyIds = controlRoleIds(rows, moneyRoles);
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

  Widget _editor() {
    if (_area == 'receipts') {
      return RecordInvoicePaymentForm(
        key: ValueKey('record-payment-${_paymentInvoice?['id'] ?? 'new'}'),
        sales: widget.sales,
        token: widget.token,
        companyId: widget.companyId,
        accounts: _depositAccounts(),
        accountLabel: _cashLabel,
        attemptKey: (fingerprint) => _stableKey('post_receipt', fingerprint),
        clearAttempt: () => _clearAction('post_receipt'),
        initialInvoice: _paymentInvoice,
        onBack: () => setState(() {
          _editing = false;
          _paymentInvoice = null;
        }),
        onRecorded: _paymentRecorded,
      );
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
          child: ZoomPlusButton(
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
          inputFormatters: amountInputFormatters,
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
          inputFormatters: line.discountKind == 'percent'
              ? null
              : amountInputFormatters,
          decoration: const InputDecoration(labelText: 'Discount value'),
        ),
        DropdownButtonFormField<String>(
          key: ValueKey('line-unit-$index-${line.unit}'),
          initialValue: invoiceUnits.any((option) => option.$1 == line.unit)
              ? line.unit
              : '',
          isExpanded: true,
          decoration: const InputDecoration(labelText: 'Unit'),
          items: [
            for (final option in invoiceUnits)
              DropdownMenuItem(value: option.$1, child: Text(option.$2)),
          ],
          onChanged: (value) => setState(() => line.unit = value ?? ''),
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
      ],
    );
  }

  String get _recordKind => switch (_area) {
    'quotations' => 'sales_quotation',
    'receipts' => 'customer_receipt',
    _ => 'sales_invoice',
  };

  Widget _detail() {
    final document = _open!;
    final id = document['id'] as String;
    final number = '${document['document_number'] ?? ''}'.trim();
    final title = number.isEmpty ? 'Draft' : number;
    final taxable = _rows(document['lines'])
        .any((line) => line['tax_treatment'] != 'out_of_scope');
    final kind = _area == 'quotations'
        ? 'Quotation'
        : _area == 'receipts'
        ? 'Customer receipt'
        : taxable
        ? 'Tax invoice'
        : 'Invoice';
    void back() => setState(() => _open = null);
    final crumbs =
        ZoomNav.maybeOf(context)?.crumbs(record: title, onBack: back) ??
        [ZoomCrumb('Back to the list', onTap: back), ZoomCrumb(title)];
    final journals = [
      if (document['journal_id'] is String) document['journal_id'] as String,
      if (document['reversal_journal_id'] is String)
        document['reversal_journal_id'] as String,
    ];
    Widget attachmentsPanel() => AttachmentsPanel(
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
      cashAccounts: _depositAccounts(),
      onPaymentRecorded: () => _openDocument(document),
    );
    final attachments = _area == 'invoices' || _area == 'receipts'
        ? _pilot
              ? _LoadFirst(
                  key: ValueKey('attachments-$id'),
                  load: () => _attachmentData(document),
                  builder: (_) => attachmentsPanel(),
                )
              : attachmentsPanel()
        : null;
    return ZoomRecordForm(
      key: ValueKey('sales-record-$id'),
      crumbs: crumbs,
      kind: kind,
      title: title,
      titleTag: _area == 'invoices' && document['overdue'] == true
          ? const ZoomStatusTag('Overdue', tone: ZoomTone.danger)
          : null,
      statusBar: _statusBar(document),
      actions: _detailActions(document),
      related: _relatedButtons(document),
      panel: RecordPanel(
        api: _records,
        token: widget.token,
        companyId: widget.companyId,
        kind: _recordKind,
        recordId: id,
        canWrite: _canWrite,
        canViewHistory: _canWrite,
        initialTab: _panelTab,
        attachments: attachments,
      ),
      children: _area == 'receipts'
          ? _receiptBody(document, journals)
          : _salesBody(document, journals),
    );
  }

  /// What the Attachments tab needs to record a payment from a proof: the
  /// deposit accounts and this customer's posted receipts.
  Future<void> _attachmentData(Map<String, dynamic> document) async {
    await Future.wait<Object?>([
      _ensureSupport(),
      _loadBankLabels(),
      _loadCustomerReceipts(document['organization_id'] as String?),
    ]);
  }

  Future<void> _loadCustomerReceipts(String? customerId) async {
    if (customerId == null || customerId.isEmpty) {
      return;
    }
    try {
      final page = await widget.sales.listDocuments(
        widget.token,
        widget.companyId,
        'receipts',
        organizationId: customerId,
        state: 'posted',
        limit: 50,
      );
      if (mounted) {
        setState(() => _receipts = _rows(page['receipts']));
      }
    } on LedgerException {
      // The panel still lists and opens files without the receipt choices.
    }
  }

  Widget _statusBar(Map<String, dynamic> document) {
    final state = '${document['state'] ?? ''}';
    if (_area == 'receipts') {
      return ZoomStatusBar(
        states: const [ZoomWorkflowState('posted', 'Posted')],
        current: state,
        outside: state == 'reversed'
            ? const ZoomWorkflowState('reversed', 'Reversed')
            : null,
      );
    }
    if (_area == 'quotations') {
      return ZoomStatusBar(
        states: const [
          ZoomWorkflowState('draft', 'Draft'),
          ZoomWorkflowState('issued', 'Issued'),
          ZoomWorkflowState('accepted', 'Accepted'),
          ZoomWorkflowState('converted', 'Invoiced'),
        ],
        current: state,
        outside: state == 'cancelled'
            ? const ZoomWorkflowState('cancelled', 'Cancelled')
            : null,
      );
    }
    final settlement = '${document['settlement'] ?? ''}';
    final fullyCredited = state == 'issued' && settlement == 'credited';
    final current = state != 'issued'
        ? state
        : fullyCredited
        ? 'cancelled'
        : settlement == 'paid' || settlement == 'part_paid'
        ? settlement
        : 'issued';
    return ZoomStatusBar(
      states: const [
        ZoomWorkflowState('draft', 'Draft'),
        ZoomWorkflowState('issued', 'Issued'),
        ZoomWorkflowState('part_paid', 'Partly paid'),
        ZoomWorkflowState('paid', 'Paid'),
      ],
      current: current,
      outside: state == 'cancelled' || fullyCredited
          ? const ZoomWorkflowState('cancelled', 'Cancelled')
          : null,
    );
  }

  List<Widget> _detailActions(Map<String, dynamic> document) {
    final id = document['id'] as String;
    final state = '${document['state'] ?? ''}';
    final number = '${document['document_number'] ?? ''}'.trim();
    final draft = state == 'draft';
    final quotationOpen = state == 'issued' || state == 'accepted';
    return [
      if (_canWrite && draft && _area != 'receipts')
        ZoomPrimaryButton(
          key: const Key('sales-issue'),
          label: 'Issue',
          onPressed: _busy
              ? null
              : () => _confirmedCommand(
                  'Issue ${_area == 'quotations' ? 'quotation' : 'invoice'}',
                  '$_area/$id/issue',
                  {'version': document['version']},
                  'issue|$id|${document['version']}',
                ),
        ),
      if (_canWrite && draft && _area != 'receipts')
        ZoomOutlineButton(
          label: 'Edit draft',
          onPressed: _busy
              ? null
              : () => _pilot ? _editLatest(document) : _editOpen(document),
        ),
      if (_canWrite &&
          _area == 'invoices' &&
          state == 'issued' &&
          _stillOpen('${document['outstanding'] ?? ''}'.trim()))
        ZoomPrimaryButton(
          key: const Key('sales-register-payment'),
          label: 'Receive payment',
          onPressed: _busy ? null : () => _openInvoicePayment(document),
        ),
      if (_canWrite && _area == 'invoices')
        ZoomOutlineButton(
          key: const Key('sales-duplicate'),
          label: 'Copy as new draft',
          onPressed: _busy ? null : () => _duplicateOpen(document),
        ),
      if (_area == 'invoices' && state == 'issued')
        ZoomOutlineButton(
          key: const Key('sales-reprint'),
          label: 'Reprint original',
          onPressed: _busy
              ? null
              : () => _printTaxInvoice(
                  _savedInvoice(document),
                  company: _companyOn(document),
                  duplicateCopy: true,
                ),
        ),
      if (_area == 'quotations' && !draft)
        ZoomOutlineButton(
          label: 'Reprint original',
          onPressed: _busy
              ? null
              : () => _writeQuotation(
                  _savedQuotation(document),
                  company: _companyOn(document),
                ),
        ),
      if (_canWrite && _area == 'invoices' && state == 'issued')
        ZoomOutlineButton(
          key: const Key('sales-credit-note'),
          label: 'Credit note or charge',
          onPressed: _busy
              ? null
              : () => setState(() {
                  _correctionInvoiceId = id;
                  _returnPrefill = false;
                  _cancellingInvoice = false;
                  _area = 'corrections';
                  _open = null;
                  _notice = 'The invoice is selected for a credit or extra charge. Nothing is posted until you save the correction.';
                }),
        ),
      if (_canWrite && _area == 'quotations' && state == 'issued')
        ZoomPrimaryButton(
          label: 'Accept',
          onPressed: _busy
              ? null
              : () => _versionCommand(
                  'Accept quotation',
                  'quotations/$id/accept',
                  null,
                ),
        ),
      if (_canWrite && _area == 'quotations' && state == 'accepted')
        ZoomPrimaryButton(
          key: const Key('quotation-to-order'),
          label: 'Convert to sales order',
          onPressed: _busy ? null : () => _convertQuotationToOrder(id),
        ),
      if (_canWrite && _area == 'quotations' && quotationOpen)
        ZoomPrimaryButton(
          label: 'Convert to invoice',
          onPressed: _busy
              ? null
              : () {
                  _useSalesAccount();
                  _confirmedCommand(
                    'Convert to invoice',
                    'quotations/$id/convert',
                    {
                      'invoice_date': _date.text.trim(),
                      'due_date': _secondary.text.trim(),
                      'revenue_account_id': _revenueAccountId,
                    },
                    'convert|$id|${_date.text}|${_secondary.text}|$_revenueAccountId',
                  );
                },
        ),
      if (_area == 'invoices' || _area == 'quotations')
        ZoomOutlineButton(
          label: 'Preview',
          onPressed: _busy ? null : () => _previewSaved(document),
        ),
      if (_area == 'invoices' || _area == 'receipts')
        ZoomOutlineButton(
          label: _area == 'invoices' && draft ? 'Print draft' : 'Print',
          onPressed: _busy
              ? null
              : () {
                  if (_area == 'invoices') {
                    _printTaxInvoice(
                      _savedInvoice(document),
                      company: _companyOn(document),
                    );
                  } else {
                    _printServerPdf(_area, id, '$number.pdf', print: true);
                  }
                },
        ),
      ZoomOutlineButton(
        label: _area == 'invoices' && draft
            ? 'Download draft PDF'
            : 'Download PDF',
        onPressed: _busy
            ? null
            : () {
                final company = _companyOn(document);
                if (_area == 'invoices') {
                  _writeTaxInvoice(
                    _savedInvoice(document),
                    pdf: true,
                    company: company,
                  );
                } else if (_area == 'quotations') {
                  _writeQuotation(_savedQuotation(document), company: company);
                } else {
                  _printServerPdf(_area, id, '$number.pdf', print: false);
                }
              },
      ),
      if (_area == 'invoices')
        ZoomOutlineButton(
          label: 'Download Word',
          onPressed: _busy
              ? null
              : () => _writeTaxInvoice(
                  _savedInvoice(document),
                  pdf: false,
                  company: _companyOn(document),
                ),
        ),
      if (_area == 'invoices' || _area == 'quotations' || _area == 'receipts')
        ZoomOutlineButton(
          key: const Key('sales-share'),
          label: 'WhatsApp / Share',
          onPressed: _busy ? null : () => _shareDocument(document),
        ),
      if (_area == 'invoices' && _postedReceipts(document).isNotEmpty) ...[
        ZoomOutlineButton(
          key: const Key('sales-receipt-download'),
          label: 'Download receipt',
          onPressed: _busy
              ? null
              : () => _invoiceReceipt(document, share: false),
        ),
        ZoomOutlineButton(
          key: const Key('sales-receipt-share'),
          label: 'WhatsApp / Share receipt',
          onPressed: _busy
              ? null
              : () => _invoiceReceipt(document, share: true),
        ),
      ],
      if (_area == 'invoices' && state == 'issued')
        ZoomQuietButton(
          label: 'Customer statement',
          onPressed: () => setState(() {
            _statementCustomerId = document['organization_id'] as String?;
            _area = 'statement';
            _open = null;
          }),
        ),
      if (_canWrite && _canDelete(state))
        ZoomDangerButton(
          key: const Key('document-delete'),
          label: 'Delete',
          onPressed: _busy ? null : () => _deleteDocument(document),
        ),
    ];
  }

  bool _canDelete(String state) {
    return state != 'cancelled' && state != 'reversed' && state != 'converted';
  }

  Future<void> _deleteDocument(Map<String, dynamic> document) async {
    final id = document['id'] as String;
    final state = '${document['state'] ?? ''}';
    if (_area == 'invoices' && state != 'draft') {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Delete invoice'),
          content: const Text(
            'This invoice is already issued. Deleting it opens a credit note for the amount still owed. The original invoice stays.',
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
        _correctionInvoiceId = id;
        _returnPrefill = false;
        _cancellingInvoice = false;
        _area = 'corrections';
        _open = null;
        _notice = 'The invoice is selected for a credit. Nothing is posted until you save the correction.';
      });
      return;
    }
    if (_area == 'receipts') {
      await _confirmedCommand(
        'Delete receipt',
        'receipts/$id/reverse',
        {
          'reversal_date': _date.text.trim(),
          'reason': _reason.text.trim().isEmpty
              ? 'Deleted from the receipt'
              : _reason.text.trim(),
        },
        'reverse|$id|${_date.text}|${_reason.text}',
        message: 'This reverses the receipt. The money is taken back and any invoice it paid can be paid again.',
      );
      return;
    }
    final kind = _area == 'quotations' ? 'quotation' : 'invoice';
    await _versionCommand(
      'Delete $kind',
      '$_area/$id/cancel',
      document['version'] as int,
    );
  }

  Future<void> _chooseLinked(
    String title,
    List<(String, String)> options,
    void Function(String id) open,
  ) async {
    if (options.length == 1) {
      open(options.first.$1);
      return;
    }
    final chosen = await showDialog<String>(
      context: context,
      builder: (context) => SimpleDialog(
        title: Text(title),
        children: [
          for (final option in options)
            SimpleDialogOption(
              onPressed: () => Navigator.of(context).pop(option.$1),
              child: Text(option.$2),
            ),
        ],
      ),
    );
    if (chosen != null && mounted) {
      open(chosen);
    }
  }

  List<Widget> _relatedButtons(Map<String, dynamic> document) {
    final id = document['id'] as String;
    if (_area == 'invoices') {
      final receipts = _rows(document['linked_receipts']);
      final corrections = _rows(document['linked_corrections']);
      return [
        ZoomRelatedButton(
          key: const Key('related-receipts'),
          icon: Icons.payments_outlined,
          label: 'Payments',
          count: receipts.length,
          onPressed: receipts.isEmpty
              ? null
              : () => _chooseLinked('Payments', [
                  for (final row in receipts)
                    (
                      '${row['id']}',
                      '${row['document_number']} · BHD ${row['amount']}',
                    ),
                ], (receipt) => _openLinked('receipts', receipt)),
        ),
        ZoomRelatedButton(
          key: const Key('related-corrections'),
          icon: Icons.receipt_long_outlined,
          label: corrections.isEmpty
              ? 'Credits and charges'
              : corrections.length == 1
              ? 'Credit note ${corrections.first['document_number']}'
              : 'Credit notes',
          count: corrections.length,
          onPressed: corrections.isEmpty
              ? null
              : () => setState(() {
                  _correctionInvoiceId = id;
                  _returnPrefill = false;
                  _cancellingInvoice = false;
                  _area = 'corrections';
                  _open = null;
                }),
        ),
      ];
    }
    if (_area == 'quotations') {
      final invoice = document['converted_invoice_id'];
      return [
        if (invoice is String)
          ZoomRelatedButton(
            key: const Key('related-invoice'),
            icon: Icons.description_outlined,
            label: 'Invoice',
            count: 1,
            onPressed: () => _openLinked('invoices', invoice),
          ),
      ];
    }
    final allocations = _rows(document['allocations']);
    return [
      ZoomRelatedButton(
        key: const Key('related-invoices'),
        icon: Icons.description_outlined,
        label: 'Invoices',
        count: allocations.length,
        onPressed: allocations.isEmpty
            ? null
            : () => _chooseLinked('Invoices', [
                for (final row in allocations)
                  (
                    '${row['invoice_id']}',
                    '${row['invoice_number'] ?? 'Invoice'} · BHD ${row['amount']}',
                  ),
              ], (invoice) => _openLinked('invoices', invoice)),
      ),
    ];
  }

  String _present(Object? value) {
    final text = '${value ?? ''}'.trim();
    return text == 'null' ? '' : text;
  }

  List<Widget> _salesBody(
    Map<String, dynamic> document,
    List<String> journals,
  ) {
    final quotation = _area == 'quotations';
    final lines = _rows(document['lines']);
    final customer = ZoomFieldGroup(
      fields: [
        ZoomField.text(
          'Customer',
          _area == 'invoices'
              ? invoiceCustomerHeading(_present(document['customer_name']))
              : _present(document['customer_name']),
        ),
        if (_present(document['contact_name']).isNotEmpty)
          ZoomField.text('Contact', _present(document['contact_name'])),
        if (_present(document['customer_address']).isNotEmpty)
          ZoomField.text('Address', _present(document['customer_address'])),
        if (_present(document['customer_tax_identifier']).isNotEmpty)
          ZoomField.text(
            'VAT number',
            _present(document['customer_tax_identifier']),
          ),
      ],
    );
    final dates = ZoomFieldGroup(
      fields: [
        ZoomField.text(
          quotation ? 'Quotation date' : 'Invoice date',
          _day(document[quotation ? 'quotation_date' : 'invoice_date']),
        ),
        ZoomField.text(
          quotation ? 'Valid until' : 'Due date',
          _day(document[quotation ? 'valid_until' : 'due_date']),
        ),
        ZoomField.text('Currency', _currencyLabel(document['currency'])),
        if (!quotation)
          ZoomField.text(
            'Outstanding',
            'BHD ${_present(document['outstanding'])}',
          ),
      ],
    );
    return [
      ZoomTwoColumns(left: customer, right: dates),
      const SizedBox(height: 16),
      ZoomFormTabs(
        key: ValueKey('sales-tabs-${document['id']}'),
        tabs: [
          ZoomFormTab(
            quotation ? 'Quotation lines' : 'Invoice lines',
            (_) => _linesView(document),
            count: lines.length,
          ),
          if (!quotation)
            ZoomFormTab(
              'Journal items',
              (_) => JournalItemsView(
                ledger: widget.ledger,
                token: widget.token,
                companyId: widget.companyId,
                journalIds: journals,
              ),
            ),
          ZoomFormTab('Other info', (_) => _otherInfo(document)),
        ],
      ),
    ];
  }

  Widget _linesView(Map<String, dynamic> document) {
    final lines = _rows(document['lines']);
    final discount = _present(document['discount_total']);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ZoomListView<Map<String, dynamic>>(
          key: const Key('sales-lines'),
          columns: [
            ZoomColumn(
              id: 'description',
              label: _area == 'invoices' ? 'Item' : 'Description',
              text: (line) => _present(line['description']),
              width: 240,
              flex: 3,
            ),
            ZoomColumn(
              id: 'quantity',
              label: 'Quantity',
              text: (line) => [
                _present(line['quantity']),
                _present(line['unit']),
              ].where((part) => part.isNotEmpty).join(' '),
              numeric: true,
              width: 100,
            ),
            ZoomColumn(
              id: 'price',
              label: 'Unit price',
              text: (line) => _present(line['unit_price']),
              numeric: true,
              width: 110,
            ),
            ZoomColumn(
              id: 'discount',
              label: 'Discount',
              text: (line) => _present(line['discount_amount']),
              numeric: true,
              width: 100,
              optional: true,
            ),
            ZoomColumn(
              id: 'tax',
              label: 'VAT',
              text: (line) => _present(line['tax_name']),
              width: 120,
            ),
            ZoomColumn(
              id: 'net',
              label: 'Net',
              text: (line) => _present(line['net_amount']),
              numeric: true,
              width: 110,
            ),
            ZoomColumn(
              id: 'total',
              label: 'Total',
              text: (line) => _present(line['line_total']),
              numeric: true,
              width: 110,
            ),
          ],
          rows: lines,
          empty: 'No lines.',
        ),
        const SizedBox(height: 12),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (_area == 'invoices')
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.only(right: 24, top: 4),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('Description', style: ZoomType.tableHeader),
                      const SizedBox(height: 4),
                      Text(
                        _present(document['description']).isEmpty
                            ? '—'
                            : _present(document['description']),
                        key: const Key('invoice-saved-description'),
                      ),
                    ],
                  ),
                ),
              )
            else
              const Spacer(),
            SizedBox(
              width: 320,
              child: ZoomFieldGroup(
                labelWidth: 140,
                fields: [
                  ZoomField.text(
                    'Subtotal',
                    'BHD ${_present(document['subtotal'])}',
                  ),
                  if (discount.isNotEmpty && discount != '0.000')
                    ZoomField.text('Discount', 'BHD $discount'),
                  ZoomField.text(
                    'VAT',
                    'BHD ${_present(document['tax_total'])}',
                  ),
                  ZoomField.text(
                    'Total',
                    'BHD ${_present(document['total'])}',
                    key: const Key('sales-total'),
                  ),
                ],
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _otherInfo(Map<String, dynamic> document) {
    final quotation = _area == 'quotations';
    final number = _present(document['document_number']);
    final bank = [
      _present(document['bank_display_name']),
      _present(document['bank_name']),
      _present(document['bank_iban']),
    ].where((part) => part.isNotEmpty).join(' · ');
    final journal = _present(document['journal_number']);
    return Column(
      key: const Key('sales-other-info'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ZoomTwoColumns(
          left: ZoomFieldGroup(
            title: 'Sales',
            fields: [
              ZoomField.text(
                'Customer reference',
                _present(document['reference']),
              ),
              if (!quotation)
                ZoomField.text(
                  'Payment reference',
                  number.isEmpty ? 'The invoice number, once issued' : number,
                ),
              ZoomField.text(
                'Operation reference',
                _present(document['operation_reference']),
              ),
              ZoomField.text('Description', _present(document['description'])),
              if (_present(document['source_quotation_number']).isNotEmpty)
                ZoomField.text(
                  'From quotation',
                  _present(document['source_quotation_number']),
                ),
            ],
          ),
          right: ZoomFieldGroup(
            title: 'Accounting',
            fields: [
              ZoomField.text(
                'Company',
                _present(document['company_legal_name']).isEmpty
                    ? widget.companyName
                    : _present(document['company_legal_name']),
              ),
              if (_present(document['vertical_name']).isNotEmpty)
                ZoomField.text(
                  'Business line',
                  _present(document['vertical_name']),
                ),
              if (!quotation)
                ZoomField.text(
                  'Posting journal',
                  journal.isEmpty ? 'Not posted yet' : 'Journal $journal',
                ),
              if (!quotation) ZoomField.text('Recipient bank', bank),
            ],
          ),
        ),
        const SizedBox(height: 16),
        Text(
          _recordKind == 'sales_invoice'
              ? 'Project and responsibility'
              : 'Job and responsibility',
          style: ZoomType.sectionTitle,
        ),
        const SizedBox(height: 8),
        JobLinkSection(
          jobs: _jobs,
          people: _records,
          ledger: widget.ledger,
          token: widget.token,
          companyId: widget.companyId,
          kind: _recordKind,
          documentId: document['id'] as String?,
          canWrite: _canWrite,
          onSaved: announceChange,
        ),
        if (_recordKind == 'sales_invoice' && document['id'] is String) ...[
          const SizedBox(height: 16),
          ProjectSummaryPanel(
            jobs: _jobs,
            token: widget.token,
            companyId: widget.companyId,
            invoiceId: document['id'] as String,
            canWrite: _canWrite,
          ),
        ],
        if (!quotation) ...[
          const SizedBox(height: 16),
          const Text('Document branding', style: ZoomType.sectionTitle),
          const SizedBox(height: 8),
          _stampPicker(),
        ],
      ],
    );
  }

  List<Widget> _receiptBody(
    Map<String, dynamic> document,
    List<String> journals,
  ) {
    final id = document['id'] as String;
    final allocations = _rows(document['allocations']);
    final reversed = document['state'] == 'reversed';
    return [
      ZoomTwoColumns(
        left: ZoomFieldGroup(
          fields: [
            ZoomField.text('Customer', _present(document['customer_name'])),
            ZoomField.text('Where received', _whereReceived(document)),
            ZoomField.text('Reference', _present(document['reference'])),
            ZoomField.text('Note', _present(document['description'])),
          ],
        ),
        right: ZoomFieldGroup(
          fields: [
            ZoomField.text('Date', _day(document['receipt_date'])),
            ZoomField.text('Received', 'BHD ${_present(document['amount'])}'),
            ZoomField.text(
              'Still on account',
              'BHD ${_present(document['unallocated_amount'])}',
            ),
            ZoomField.text('Status', _receiptStatus(document)),
            if (reversed) ...[
              ZoomField.text('Reversed on', _day(document['reversal_date'])),
              ZoomField.text('Reason', _present(document['reversal_reason'])),
            ],
          ],
        ),
      ),
      if (_canWrite &&
          document['state'] == 'posted' &&
          document['unallocated_amount'] != '0.000') ...[
        const SizedBox(height: 16),
        const Text('Allocate to an invoice', style: ZoomType.sectionTitle),
        const SizedBox(height: 8),
        _invoiceMenu(),
        TextField(
          controller: _allocateAmount,
          inputFormatters: amountInputFormatters,
          decoration: const InputDecoration(labelText: 'Allocation amount'),
        ),
        const SizedBox(height: 8),
        Align(
          alignment: Alignment.centerLeft,
          child: ZoomPrimaryButton(
            label: 'Allocate to invoice',
            onPressed: _busy ? null : () => _allocate(id),
          ),
        ),
      ],
      const SizedBox(height: 16),
      const Text('Document branding', style: ZoomType.sectionTitle),
      const SizedBox(height: 4),
      const Text(
        'The stamp and signature for the next PDF or print of this receipt. Receipts do not store this choice.',
        style: ZoomType.muted,
      ),
      const SizedBox(height: 8),
      DocumentMarkSelectors(
        key: ValueKey('receipt-marks-$id'),
        ledger: widget.ledger,
        token: widget.token,
        companyId: widget.companyId,
        sourceKind: 'receipts',
        applyDefaults: true,
        enabled: !_busy,
        onChanged: (selection) => _receiptMarks = selection,
      ),
      const SizedBox(height: 16),
      ZoomFormTabs(
        key: ValueKey('receipt-tabs-$id'),
        tabs: [
          ZoomFormTab(
            'Allocations',
            (_) => ZoomListView<Map<String, dynamic>>(
              key: const Key('receipt-allocations'),
              columns: [
                ZoomColumn(
                  id: 'invoice',
                  label: 'Invoice',
                  text: (row) => _present(row['invoice_number']),
                  width: 140,
                ),
                ZoomColumn(
                  id: 'date',
                  label: 'Allocated on',
                  text: (row) => _day(row['allocation_date']),
                  width: 120,
                ),
                ZoomColumn(
                  id: 'released',
                  label: 'Released on',
                  text: (row) => _day(row['release_date']),
                  width: 120,
                ),
                ZoomColumn(
                  id: 'amount',
                  label: 'Amount',
                  text: (row) => _present(row['amount']),
                  numeric: true,
                  width: 120,
                ),
              ],
              rows: allocations,
              rowKey: (row) => '${row['id']}',
              onOpen: (row) => _openLinked('invoices', '${row['invoice_id']}'),
              empty: 'Not allocated to any invoice yet.',
            ),
            count: allocations.length,
          ),
          ZoomFormTab(
            'Journal items',
            (_) => JournalItemsView(
              ledger: widget.ledger,
              token: widget.token,
              companyId: widget.companyId,
              journalIds: journals,
            ),
          ),
        ],
      ),
    ];
  }

  void _editOpen(Map<String, dynamic> document) {
    final customerId = document['organization_id'] as String?;
    if (_pilot && !_editorReady(customerId)) {
      _whenEditorReady(customerId, () => _editOpen(document));
      return;
    }
    _showEditorFiles = false;
    _invoiceFiles.clear();
    _customerId = document['organization_id'] as String?;
    _contactId = document['contact_id'] as String?;
    _date.text =
        (document['invoice_date'] ?? document['quotation_date'] ?? _date.text)
            as String;
    _secondary.text =
        (document['due_date'] ?? document['valid_until'] ?? _secondary.text)
            as String;
    _dueFollowsIssue =
        _secondary.text.trim() == dateAfterDays(_date.text, _paymentDays);
    _reference.text = document['reference'] as String? ?? '';
    _description.text = document['description'] as String? ?? '';
    _operation.text = document['operation_reference'] as String? ?? '';
    _currency.load(document['currency']);
    final savedBank = document['bank_account_id'] as String?;
    _bankAccountId = savedBank != null && savedBank.isNotEmpty
        ? savedBank
        : (_banks.isEmpty ? null : _banks.first.id);
    if (_banks.isEmpty) {
      _loadEditorBanks();
    }
    for (final line in _lines) {
      line.dispose();
    }
    _lines.clear();
    for (final row in _rows(document['lines'])) {
      final line = _LineDraft();
      line.description.text = row['description'] as String? ?? '';
      line.quantity.text = row['quantity'] as String? ?? '1';
      line.unit = row['unit'] as String? ?? '';
      line.price.text = groupAmount(
        '${row['foreign_unit_price'] ?? row['unit_price'] ?? ''}',
      );
      line.discountKind = row['discount_kind'] as String? ?? 'amount';
      final savedDiscount = row['discount_value'] as String? ?? '0';
      line.discount.text = line.discountKind == 'percent'
          ? savedDiscount
          : groupAmount(savedDiscount);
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
    final id = document['id'] as String?;
    if (_area == 'invoices' && id != null) {
      _loadInvoiceProject(id);
    }
  }

  void _duplicateOpen(Map<String, dynamic> document) {
    final customerId = document['organization_id'] as String?;
    if (_pilot && !_editorReady(customerId)) {
      _whenEditorReady(customerId, () => _duplicateOpen(document));
      return;
    }
    _editOpen(document);
    final sourceId = document['id'] as String?;
    final sourceNumber = '${document['document_number'] ?? ''}'.trim();
    final today = dateToApi(DateTime.now());
    setState(() {
      _open = null;
      _copiedFromId = sourceId;
      _operation.clear();
      _date.text = today;
      _secondary.text = dateAfterDays(today, _paymentDays);
      _dueFollowsIssue = true;
      _notice =
          'New draft copied from ${sourceNumber.isEmpty ? 'the selected invoice' : sourceNumber}. Dates use the current default. Review them before issuing. Posted status, payments, credit notes, and import identities were not copied.';
    });
  }

  Future<void> _shareDocument(Map<String, dynamic> document) async {
    final recipient = invoiceCustomerHeading(
      '${document['customer_name'] ?? document['party_name'] ?? ''}',
    );
    var name = '${document['document_number'] ?? 'document'}'.trim();
    if (name.isEmpty) {
      name = 'document';
    }
    final kind = switch (_area) {
      'invoices' => 'invoice',
      'quotations' => 'quotation',
      'receipts' => 'receipt',
      _ => 'document',
    };
    await _sharePdf(
      filename: '$name.pdf',
      recipient: recipient,
      message: 'Please find $kind $name attached.',
      bytes: () async {
        if (_area == 'invoices') {
          return _taxInvoicePdf(
            _savedInvoice(document),
            company: _companyOn(document),
          );
        }
        if (_area == 'quotations') {
          return _quotationPdf(_savedQuotation(document));
        }
        // A receipt shares the same payment receipt as its print and PDF.
        return markedDocumentPdf(
          kind: 'receipts',
          document: document,
          companyName: widget.companyName,
          ledger: widget.ledger,
          token: widget.token,
          companyId: widget.companyId,
          stampPng: _receiptMarks.stampBytes,
          signaturePng: _receiptMarks.signatureBytes,
        );
      },
    );
  }

  /// Posted receipts that pay this invoice. Reversed receipts are left out.
  List<Map<String, dynamic>> _postedReceipts(Map<String, dynamic> invoice) => [
    for (final row in _rows(invoice['linked_receipts']))
      if ('${row['state'] ?? ''}' == 'posted') row,
  ];

  /// Downloads or shares the payment receipt of a paid or partly paid
  /// invoice. With more than one payment the user picks the receipt.
  Future<void> _invoiceReceipt(
    Map<String, dynamic> invoice, {
    required bool share,
  }) async {
    final receipts = _postedReceipts(invoice);
    final numbers = {
      for (final row in receipts)
        '${row['id']}': '${row['document_number'] ?? ''}'.trim(),
    };
    await _chooseLinked(
      share ? 'Share which receipt?' : 'Download which receipt?',
      [
        for (final row in receipts)
          (
            '${row['id']}',
            '${row['document_number']} · ${_day(row['document_date'])} · BHD ${displayBhd(parseBhd('${row['amount']}'))}',
          ),
      ],
      (id) {
        final number = numbers[id] ?? '';
        final filename = '${number.isEmpty ? 'receipt' : number}.pdf';
        if (share) {
          _sharePdf(
            filename: filename,
            recipient: invoiceCustomerHeading(
              '${invoice['customer_name'] ?? ''}',
            ),
            message:
                'Please find payment receipt ${number.isEmpty ? '' : '$number '}attached.',
            bytes: () => _receiptPdf(id, number),
          );
        } else {
          _downloadReceipt(id, number, filename);
        }
      },
    );
  }

  Future<Uint8List> _receiptPdf(String id, String number) async {
    final file = await customerDocumentFile(
      sales: widget.sales,
      token: widget.token,
      companyId: widget.companyId,
      companyName: widget.companyName,
      collection: 'receipts',
      id: id,
      number: number,
      word: false,
      ledger: widget.ledger,
    );
    return Uint8List.fromList(file.bytes);
  }

  Future<void> _downloadReceipt(
    String id,
    String number,
    String filename,
  ) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final bytes = await _receiptPdf(id, number);
      if (!mounted) {
        return;
      }
      setState(() => _busy = false);
      await _writeDownload(filename, bytes);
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
        _panelTab = null;
        _useDocumentCompany(document);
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
            'amount': plainAmount(_allocateAmount.text),
          },
        ],
      },
      'allocate|$receiptId|$_allocateInvoiceId|${_allocateAmount.text}|${_date.text}',
    );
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
    final company = _companyOn(document);
    final legal = '${document['company_legal_name'] ?? ''}'.trim();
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
      sellerName: legal.isEmpty ? company.name : legal,
      clientName: invoiceCustomerHeading(
        document['customer_name'] as String? ?? '',
      ),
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
            unit: line['unit'] as String? ?? '',
            price: line['unit_price'] as String? ?? '',
            vat: invoiceVatCell(
              invoiceVatTitle(
                treatment: line['tax_treatment'] as String? ?? '',
                rate: line['tax_rate'] as String? ?? '',
                name: line['tax_name'] as String? ?? '',
              ),
              line['tax_amount'] as String? ?? '0.000',
            ),
            amount: line['line_total'] as String? ?? '',
          ),
      ],
      subtotal: document['subtotal'] as String? ?? '0.000',
      vat: document['tax_total'] as String? ?? '0.000',
      total: document['total'] as String? ?? '0.000',
      bank: _printBank(document),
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
    final id = created['id'] as String;
    setState(() {
      if (created['is_customer'] == true) {
        _customers = [..._customers, created];
      }
      _error = null;
    });
    _applyCustomer(id);
  }

  Widget _customerMenu({bool outlined = false, bool canAdd = true}) {
    final menu = PartySearchField(
      key: ValueKey('customer-search-$outlined'),
      ledger: widget.ledger,
      token: widget.token,
      companyId: widget.companyId,
      role: 'customer',
      label: 'Customer',
      selectedId: _customerId,
      selectedParty: _selectedCustomer(),
      nameOnly: _area == 'invoices',
      enabled: !_busy,
      onSelected: (party) {
        final id = party?['id'];
        if (_pilot && party != null && id is String) {
          _customerCache[id] = party;
        }
        _applyCustomer(id as String?);
      },
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        partyField(
          field: menu,
          canAdd: canAdd && _canWrite,
          label: 'Customer',
          onAdd: _busy ? null : _createCustomer,
        ),
        if (_customerId != null)
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              key: const Key('open-customer-contact'),
              onPressed: () =>
                  ZoomNav.maybeOf(context)
                      ?.open('contacts', ZoomOpenArgs(partyId: _customerId)),
              child: const Text('Open contact'),
            ),
          ),
      ],
    );
  }

  /// Invoice editing needs the bank on the document, not the receipt ledger names.
  void _loadEditorBanks() {
    if (_pilot && _area == 'invoices') {
      _loadInvoiceBanks();
      return;
    }
    _loadBankLabels();
  }

  Future<void> _loadInvoiceBanks() async {
    final api = BankingApi(
      client: widget.ledger.client,
      baseUri: widget.ledger.baseUri,
      scope: widget.ledger.scope,
    );
    try {
      final page = await api.getJson(
        widget.token,
        'companies/${widget.companyId}/bank-accounts?reveal=true',
      );
      if (!mounted) {
        return;
      }
      setState(() => _banks = _invoiceBanks(page['accounts']));
      _selectInvoiceBank();
    } on LedgerException {
      // The bank menu stays empty until the next attempt.
    }
  }

  List<InvoiceBank> _invoiceBanks(Object? rows) {
    return [
      if (rows is List)
        for (final row in rows)
          if (row is Map && '${row['id'] ?? ''}'.isNotEmpty)
            InvoiceBank(
              id: '${row['id']}',
              title: '${row['display_name'] ?? ''}'.trim().isEmpty
                  ? '${row['bank_name'] ?? ''}'
                  : '${row['display_name']}',
              accountNumber:
                  '${row['account_number'] ?? row['account_number_masked'] ?? ''}',
              bankName: '${row['bank_name'] ?? ''}',
              iban: '${row['iban'] ?? row['iban_masked'] ?? ''}',
              holder: '${row['account_holder'] ?? ''}',
            ),
    ];
  }

  void _selectInvoiceBank() {
    if ((_bankAccountId == null ||
            !_banks.any((bank) => bank.id == _bankAccountId)) &&
        _banks.isNotEmpty &&
        _editing &&
        _area == 'invoices') {
      _bankAccountId = _banks.first.id;
    }
  }

  Future<void> _loadBankLabels() async {
    final api = BankingApi(
      client: widget.ledger.client,
      baseUri: widget.ledger.baseUri,
      scope: widget.ledger.scope,
    );
    Map<String, String> labels = _bankLabels;
    try {
      labels = await api.ledgerLabels(widget.token, widget.companyId);
    } on LedgerException {
      labels = _bankLabels;
    }
    List<InvoiceBank> banks = _banks;
    try {
      final page = await api.getJson(
        widget.token,
        'companies/${widget.companyId}/bank-accounts?reveal=true',
      );
      final rows = page['accounts'];
      banks = [
        if (rows is List)
          for (final row in rows)
            if (row is Map && '${row['id'] ?? ''}'.isNotEmpty)
              InvoiceBank(
                id: '${row['id']}',
                title: '${row['display_name'] ?? ''}'.trim().isEmpty
                    ? '${row['bank_name'] ?? ''}'
                    : '${row['display_name']}',
                accountNumber:
                    '${row['account_number'] ?? row['account_number_masked'] ?? ''}',
                bankName: '${row['bank_name'] ?? ''}',
                iban: '${row['iban'] ?? row['iban_masked'] ?? ''}',
                holder: '${row['account_holder'] ?? ''}',
              ),
      ];
    } on LedgerException {
      banks = _banks;
    }
    if (!mounted) {
      return;
    }
    setState(() {
      _bankLabels = labels;
      _banks = banks;
      if ((_bankAccountId == null ||
              !banks.any((bank) => bank.id == _bankAccountId)) &&
          banks.isNotEmpty &&
          _editing &&
          _area == 'invoices') {
        _bankAccountId = banks.first.id;
      }
    });
  }

  String _cashLabel(LedgerAccount account) {
    final bank = _bankLabels[account.id];
    if (bank == null) {
      return account.name;
    }
    return '$bank — ${account.name}';
  }
}

/// Builds [builder] once [load] finishes, so a tab fetches its data only
/// when someone opens it.
class _LoadFirst extends StatefulWidget {
  const _LoadFirst({required this.load, required this.builder, super.key});

  final Future<void> Function() load;
  final WidgetBuilder builder;

  @override
  State<_LoadFirst> createState() => _LoadFirstState();
}

class _LoadFirstState extends State<_LoadFirst> {
  late final Future<void> _ready = widget.load();

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<void>(
      future: _ready,
      builder: (context, snapshot) =>
          snapshot.connectionState == ConnectionState.done
          ? widget.builder(context)
          : const LinearProgressIndicator(),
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
      child: const Row(
        children: [
          Expanded(flex: 3, child: Text('Item', style: ZoomType.tableHeader)),
          SizedBox(width: ZoomSpace.chip),
          Expanded(flex: 1, child: Text('Qty', style: ZoomType.tableHeader)),
          SizedBox(width: ZoomSpace.chip),
          Expanded(flex: 1, child: Text('Unit', style: ZoomType.tableHeader)),
          SizedBox(width: ZoomSpace.chip),
          Expanded(flex: 3, child: Text('Price', style: ZoomType.tableHeader)),
          SizedBox(width: ZoomSpace.chip),
          Expanded(flex: 1, child: Text('VAT', style: ZoomType.tableHeader)),
          SizedBox(width: ZoomSpace.chip),
          SizedBox(
            width: 64,
            child: Text(
              'VAT amt',
              textAlign: TextAlign.right,
              overflow: TextOverflow.ellipsis,
              style: ZoomType.tableHeader,
            ),
          ),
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
