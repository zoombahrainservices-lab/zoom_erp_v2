import 'dart:typed_data';

import 'package:flutter/material.dart';

import 'amount_input.dart';
import 'commercial_pdf.dart';
import 'date_fields.dart';
import 'ledger_api.dart';
import 'local_files.dart';
import 'party_search_field.dart';
import 'proof_pdf_view.dart';
import 'sales_api.dart';
import 'shell/zoom_nav.dart';
import 'ui/zoom_control_panel.dart';
import 'verticals.dart';
import 'zoom_design.dart';

class CommercialScreen extends StatefulWidget {
  const CommercialScreen({
    required this.section,
    required this.ledger,
    required this.sales,
    required this.token,
    required this.companyId,
    required this.companyName,
    required this.canWrite,
    this.openEditor = false,
    this.initialDocumentId,
    this.initialInvoiceId,
    super.key,
  });

  final String section;
  final LedgerApi ledger;
  final SalesApi sales;
  final String token;
  final String companyId;
  final String companyName;
  final bool canWrite;
  final bool openEditor;
  final String? initialDocumentId;
  final String? initialInvoiceId;

  @override
  State<CommercialScreen> createState() => _CommercialScreenState();
}

class _LineBox {
  _LineBox({this.orderLineId, String quantity = '1', String price = ''})
    : description = TextEditingController(),
      quantity = TextEditingController(text: quantity),
      price = TextEditingController(text: price);

  final String? orderLineId;
  final TextEditingController description;
  final TextEditingController quantity;
  final TextEditingController price;
  String? taxCodeId;

  void dispose() {
    description.dispose();
    quantity.dispose();
    price.dispose();
  }
}

class _CommercialScreenState extends State<CommercialScreen> {
  final _date = TextEditingController();
  final _due = TextEditingController();
  final _reference = TextEditingController();
  final _description = TextEditingController();
  final _amount = TextEditingController();
  final _notes = TextEditingController();
  final _lines = <_LineBox>[_LineBox()];
  List<Map<String, dynamic>> _rows = const [];
  List<Map<String, dynamic>> _taxCodes = const [];
  List<LedgerAccount> _accounts = const [];
  List<Map<String, dynamic>> _assets = const [];
  List<Map<String, dynamic>> _orders = const [];
  Map<String, dynamic>? _open;
  Map<String, dynamic>? _gap;
  String? _customerId;
  String? _customerName;
  String? _revenueId;
  String? _incomeId;
  String? _cashId;
  String? _assetId;
  String? _orderId;
  String? _invoiceId;
  String _verticalId = 'group';
  var _fromOrder = true;
  var _settlesInvoice = false;
  var _loading = true;
  var _busy = false;
  var _editing = false;
  String? _error;
  String? _notice;
  String? _convertKey;
  String? _incomeKey;
  var _launchHandled = false;

  bool get _delivery => widget.section == 'delivery-notes';
  bool get _asset => widget.section == 'asset-sales';
  bool get _income => widget.section == 'other-income';
  bool get _priced =>
      widget.section == 'proformas' || widget.section == 'sales-orders';

  String get _collection => switch (widget.section) {
    'sales-orders' => 'sales-orders',
    'delivery-notes' => 'delivery-notes',
    'asset-sales' => 'asset-sales',
    'other-income' => 'other-income',
    _ => 'proformas',
  };

  String get _title => switch (widget.section) {
    'sales-orders' => 'Sales Orders',
    'delivery-notes' => 'Delivery Notes',
    'asset-sales' => 'Fixed Asset Sales',
    'other-income' => 'Other Income',
    _ => 'Proforma Invoices',
  };

  @override
  void initState() {
    super.initState();
    _verticalId = verticalForCompany(widget.companyName).id;
    _date.text = dateToApi(DateTime.now());
    _due.text = dateAfterDays(_date.text, 30);
    _load();
  }

  @override
  void dispose() {
    _date.dispose();
    _due.dispose();
    _reference.dispose();
    _description.dispose();
    _amount.dispose();
    _notes.dispose();
    for (final line in _lines) {
      line.dispose();
    }
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final listed = await widget.sales.get(
        widget.token,
        'companies/${widget.companyId}/$_collection',
      );
      final accounts = await widget.ledger.accounts(
        widget.token,
        widget.companyId,
      );
      final taxes = _priced || widget.section == 'sales-orders'
          ? await widget.sales.taxCodes(widget.token, widget.companyId)
          : <Map<String, dynamic>>[];
      List<Map<String, dynamic>> assets = const [];
      if (_asset) {
        final payload = await widget.sales.get(
          widget.token,
          'companies/${widget.companyId}/assets',
        );
        assets = [
          for (final row in payload['assets'] as List<dynamic>? ?? const [])
            if (row is Map<String, dynamic>) row,
        ];
      }
      if (!mounted) {
        return;
      }
      setState(() {
        _rows = [
          for (final row in listed['rows'] as List<dynamic>? ?? const [])
            if (row is Map<String, dynamic>) row,
        ];
        _accounts = accounts.where((account) => account.active).toList();
        _taxCodes = taxes;
        _assets = assets;
        _gap = _asset ? listed : null;
        _incomeId ??= _accounts
            .where(
              (account) =>
                  account.accountType == 'income' &&
                  account.reportingCategory == 'other_income',
            )
            .map((account) => account.id)
            .firstOrNull;
        _cashId ??= _accounts
            .where(
              (account) =>
                  account.accountType == 'asset' && account.cashEquivalent,
            )
            .map((account) => account.id)
            .firstOrNull;
        _revenueId ??= _accounts
            .where((account) => account.accountType == 'income')
            .map((account) => account.id)
            .firstOrNull;
        _loading = false;
      });
      if (_delivery) {
        final orders = await widget.sales.get(
          widget.token,
          'companies/${widget.companyId}/sales-orders',
        );
        if (mounted) {
          setState(() {
            _orders = [
              for (final row in orders['rows'] as List<dynamic>? ?? const [])
                if (row is Map<String, dynamic> && row['state'] == 'confirmed')
                  row,
            ];
          });
        }
      }
      if (!_launchHandled) {
        _launchHandled = true;
        final documentId = widget.initialDocumentId;
        if (documentId != null && documentId.isNotEmpty) {
          await _loadDocument(documentId);
        } else if (_delivery &&
            widget.initialInvoiceId != null &&
            widget.initialInvoiceId!.isNotEmpty &&
            widget.canWrite) {
          await _startFromInvoice(widget.initialInvoiceId!);
        } else if (widget.openEditor && widget.canWrite) {
          _startNew();
        }
      }
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _loading = false;
        _error = error.message;
      });
    }
  }

  void _startNew() {
    _open = null;
    _customerId = null;
    _customerName = null;
    _orderId = null;
    _invoiceId = null;
    _assetId = null;
    _settlesInvoice = false;
    _convertKey = null;
    _incomeKey = null;
    _reference.clear();
    _description.clear();
    _amount.clear();
    _notes.clear();
    for (final line in _lines) {
      line.dispose();
    }
    _lines
      ..clear()
      ..add(_LineBox());
    setState(() {
      _editing = true;
      _error = null;
      _notice = null;
    });
  }

  Future<void> _startFromInvoice(String invoiceId) async {
    _startNew();
    try {
      final invoice = await widget.sales.document(
        widget.token,
        widget.companyId,
        'invoices',
        invoiceId,
      );
      if (!mounted) {
        return;
      }
      for (final line in _lines) {
        line.dispose();
      }
      _lines.clear();
      for (final raw in invoice['lines'] as List<dynamic>? ?? const []) {
        if (raw is! Map<String, dynamic>) {
          continue;
        }
        final box = _LineBox(quantity: '');
        box.description.text = '${raw['description'] ?? ''}';
        _lines.add(box);
      }
      if (_lines.isEmpty) {
        _lines.add(_LineBox(quantity: ''));
      }
      final address = '${invoice['customer_address'] ?? ''}'.trim();
      setState(() {
        _invoiceId = invoiceId;
        _fromOrder = false;
        _customerId = invoice['organization_id'] as String?;
        _customerName = '${invoice['customer_name'] ?? ''}';
        _reference.text = '${invoice['document_number'] ?? ''}'.trim();
        _description.text = address.length > 200
            ? address.substring(0, 200)
            : address;
        _editing = true;
        _notice = 'Enter the quantity actually delivered and the delivery date. Saving links this note to the invoice and does not post a journal.';
      });
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
    }
  }

  Future<void> _loadDocument(String id) async {
    if (_income || _asset) {
      return;
    }
    setState(() => _busy = true);
    try {
      final document = await widget.sales.document(
        widget.token,
        widget.companyId,
        _collection,
        id,
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _open = document;
        _editing = document['state'] == 'draft' && widget.canWrite;
        _busy = false;
        _customerId = document['organization_id'] as String?;
        _customerName = '${document['customer_name'] ?? ''}';
        _date.text = '${document['document_date'] ?? _date.text}';
        _reference.text = '${document['reference'] ?? ''}';
        _description.text = '${document['description'] ?? ''}';
        _orderId = document['sales_order_id'] as String?;
        _invoiceId = document['invoice_id'] as String?;
        _fromOrder = _orderId != null;
      });
      if (_editing) {
        _fillLines(document);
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

  void _fillLines(Map<String, dynamic> document) {
    for (final line in _lines) {
      line.dispose();
    }
    _lines.clear();
    final source = document['lines'] as List<dynamic>? ?? const [];
    for (final raw in source) {
      if (raw is! Map<String, dynamic>) {
        continue;
      }
      final box = _LineBox(
        orderLineId:
            raw['line_id'] as String? ?? raw['order_line_id'] as String?,
        quantity: '${raw['quantity'] ?? '1'}',
        price: '${raw['unit_price'] ?? ''}',
      );
      box.description.text = '${raw['description'] ?? ''}';
      box.taxCodeId = raw['tax_code_id'] as String?;
      _revenueId ??= raw['revenue_account_id'] as String?;
      _lines.add(box);
    }
    if (_lines.isEmpty) {
      _lines.add(_LineBox());
    }
    setState(() {});
  }

  Map<String, Object?> _context() {
    final code = verticalById(_verticalId).code;
    return {
      'vertical_code': code == 'ZGC' ? null : code,
      'group_numbering': code == 'ZGC',
    };
  }

  Future<void> _save() async {
    if (_income) {
      await _postIncome();
      return;
    }
    if (_asset) {
      await _saveAsset();
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (_delivery) {
        final missing = _lines.any(
          (line) => (double.tryParse(line.quantity.text.trim()) ?? 0) <= 0,
        );
        if (_lines.isEmpty || missing) {
          setState(() {
            _busy = false;
            _error = 'Enter the quantity actually delivered on each line.';
          });
          return;
        }
      }
      final id = _open?['id'] as String?;
      final body = _delivery ? _deliveryBody() : _pricedBody();
      final saved = await widget.sales.saveDocument(
        widget.token,
        widget.companyId,
        _collection,
        body,
        id: id,
        version: _open?['version'] as int?,
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _open = saved;
        _busy = false;
        _notice = 'Saved. This document has not posted a journal.';
      });
      await _loadListOnly();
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

  Map<String, Object?> _pricedBody() {
    return {
      ..._context(),
      'organization_id': _customerId,
      'document_date': _date.text.trim(),
      'secondary_date': _due.text.trim(),
      'reference': _reference.text.trim(),
      'description': _description.text.trim(),
      'revenue_account_id': _revenueId,
      if (_open != null) 'version': _open!['version'],
      'lines': [
        for (final line in _lines)
          {
            'description': line.description.text.trim(),
            'quantity': line.quantity.text.trim(),
            'unit_price': plainAmount(line.price.text),
            'tax_code_id': line.taxCodeId ?? _defaultTax(),
            'revenue_account_id': _revenueId,
          },
      ],
    };
  }

  Map<String, Object?> _deliveryBody() {
    return {
      ..._context(),
      if (_fromOrder) 'sales_order_id': _orderId,
      if (!_fromOrder) 'organization_id': _customerId,
      if (_invoiceId != null) 'invoice_id': _invoiceId,
      'document_date': _date.text.trim(),
      'reference': _reference.text.trim(),
      'description': _description.text.trim(),
      if (_open != null) 'version': _open!['version'],
      'lines': [
        for (final line in _lines)
          {
            'order_line_id': line.orderLineId,
            'description': line.description.text.trim(),
            'quantity': line.quantity.text.trim(),
          },
      ],
    };
  }

  String? _defaultTax() {
    for (final code in _taxCodes) {
      if (code['treatment'] == 'out_of_scope') {
        return code['id'] as String?;
      }
    }
    return _taxCodes.isEmpty ? null : _taxCodes.first['id'] as String?;
  }

  Future<void> _command(String path, Map<String, Object?> body) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final result = await widget.sales.command(
        widget.token,
        widget.companyId,
        path,
        body,
      );
      if (!mounted) {
        return;
      }
      final invoiceId = result['invoice_id'] as String?;
      if (invoiceId != null) {
        ZoomNav.maybeOf(context)
            ?.open('invoices', ZoomOpenArgs(recordId: invoiceId));
        return;
      }
      setState(() {
        _open = result.containsKey('lines') ? result : _open;
        _busy = false;
        _notice = result['document_number'] == null
            ? 'Saved.'
            : '${result['document_number']} recorded. No journal was posted by this step.';
      });
      if (result['id'] != null && result.containsKey('lines')) {
        await _loadDocument('${result['id']}');
      } else {
        await _loadListOnly();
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

  Future<void> _loadListOnly() async {
    try {
      final listed = await widget.sales.get(
        widget.token,
        'companies/${widget.companyId}/$_collection',
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _rows = [
          for (final row in listed['rows'] as List<dynamic>? ?? const [])
            if (row is Map<String, dynamic>) row,
        ];
        if (_asset) {
          _gap = listed;
        }
      });
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
    }
  }

  Future<void> _issue() async {
    final id = _open?['id'];
    final version = _open?['version'];
    if (id is! String || version is! int) {
      _error = 'Save the draft first.';
      setState(() {});
      return;
    }
    final action = _delivery
        ? 'delivery-notes/$id/issue'
        : widget.section == 'sales-orders'
        ? 'sales-orders/$id/confirm'
        : 'proformas/$id/issue';
    await _command(action, {'version': version});
  }

  Future<void> _convert() async {
    final id = _open?['id'];
    if (id is! String) {
      return;
    }
    _convertKey ??= 'conv${DateTime.now().microsecondsSinceEpoch}';
    final path = widget.section == 'sales-orders'
        ? 'sales-orders/$id/invoice'
        : 'proformas/$id/convert';
    await _command(path, {
      'idempotency_key': _convertKey,
      'invoice_date': _date.text.trim(),
      'due_date': _due.text.trim(),
      'revenue_account_id': _revenueId,
    });
  }

  Future<void> _saveAsset() async {
    final asset = _assetId;
    if (asset == null) {
      setState(() => _error = 'Choose the asset or vehicle.');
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
        'asset-sales',
        {
          'asset_id': asset,
          if (_customerId != null) 'organization_id': _customerId,
          'sale_date': _date.text.trim(),
          'proposed_amount': _amount.text.trim().isEmpty
              ? '0.000'
              : _amount.text.trim(),
          'notes': _notes.text.trim(),
        },
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _gap = saved;
        _busy = false;
        _editing = false;
        _notice = 'The link was saved. Posting is still off.';
      });
      await _loadListOnly();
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

  Future<void> _postIncome() async {
    if (_settlesInvoice) {
      ZoomNav.maybeOf(context)
          ?.open('payments-received', const ZoomOpenArgs(editor: true));
      return;
    }
    _incomeKey ??= 'income${DateTime.now().microsecondsSinceEpoch}';
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final saved = await widget.sales.command(
        widget.token,
        widget.companyId,
        'other-income',
        {
          ..._context(),
          'income_account_id': _incomeId,
          'cash_account_id': _cashId,
          if (_customerId != null) 'organization_id': _customerId,
          'settles_invoice': false,
          'receipt_date': _date.text.trim(),
          'amount': plainAmount(_amount.text),
          'description': _description.text.trim(),
          'idempotency_key': _incomeKey,
        },
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _editing = false;
        _notice =
            '${saved['document_number']} posted once to cash and other income.';
      });
      await _loadListOnly();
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

  Future<Uint8List?> _pdfBytes(Map<String, dynamic> document) {
    final proforma = widget.section == 'proformas';
    final lines = document['lines'] as List<dynamic>? ?? const [];
    return buildCommercialPdf(
      heading: proforma ? 'PROFORMA INVOICE' : 'DELIVERY NOTE',
      notice: proforma
          ? 'PROFORMA INVOICE. This is not a tax invoice. It does not create a receivable or a journal.'
          : 'DELIVERY NOTE. Quantities below were delivered. This document does not create a receivable or a journal.',
      number: '${document['document_number'] ?? ''}',
      date: '${document['document_date'] ?? ''}',
      customer: '${document['customer_name'] ?? ''}',
      address: '${document['description'] ?? ''}',
      reference: '${document['reference'] ?? ''}',
      total: '${document['total'] ?? ''}',
      lines: [
        for (final line in lines)
          if (line is Map<String, dynamic>)
            CommercialPdfLine(
              description: '${line['description'] ?? ''}',
              quantity: '${line['quantity'] ?? ''}',
              amount: '${line['line_total'] ?? ''}',
            ),
      ],
    );
  }

  Future<void> _previewDocument(Map<String, dynamic> document) async {
    final bytes = await _pdfBytes(document);
    if (bytes == null || !mounted) {
      return;
    }
    final number = '${document['document_number'] ?? 'draft'}';
    final filename = '$number.pdf';
    await showDialog<void>(
      context: context,
      builder: (dialogContext) {
        final height = MediaQuery.sizeOf(dialogContext).height;
        return Dialog(
          key: const Key('delivery-note-preview'),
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
                        child: Text(
                          'Delivery note $number',
                          style: ZoomType.sectionTitle,
                        ),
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
                    alignment: WrapAlignment.end,
                    children: [
                      OutlinedButton(
                        onPressed: () => Navigator.pop(dialogContext),
                        child: const Text('Close'),
                      ),
                      FilledButton(
                        onPressed: () async {
                          final saved = await openForPrint(filename, bytes);
                          if (mounted) {
                            setState(() => _notice = saved);
                          }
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

  Future<void> _previewId(String id) async {
    if (_open?['id'] == id) {
      final document = _open;
      if (document != null) {
        await _previewDocument(document);
      }
      return;
    }
    setState(() => _busy = true);
    try {
      final document = await widget.sales.document(
        widget.token,
        widget.companyId,
        _collection,
        id,
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _open = document;
        _busy = false;
      });
      await _previewDocument(document);
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = error.message;
        });
      }
    }
  }

  Future<void> _printDocument(Map<String, dynamic> document) async {
    final bytes = await _pdfBytes(document);
    if (bytes == null || !mounted) {
      return;
    }
    final number = '${document['document_number'] ?? 'draft'}';
    final saved = await openForPrint('$number.pdf', bytes);
    if (mounted) {
      setState(() => _notice = saved);
    }
  }

  Future<void> _useOrder(String? id) async {
    setState(() => _orderId = id);
    if (id == null) {
      return;
    }
    try {
      final order = await widget.sales.document(
        widget.token,
        widget.companyId,
        'sales-orders',
        id,
      );
      if (!mounted) {
        return;
      }
      for (final line in _lines) {
        line.dispose();
      }
      _lines.clear();
      for (final raw in order['lines'] as List<dynamic>? ?? const []) {
        if (raw is! Map<String, dynamic>) {
          continue;
        }
        final ordered =
            num.tryParse('${raw['ordered'] ?? raw['quantity']}') ?? 0;
        final delivered = num.tryParse('${raw['delivered'] ?? 0}') ?? 0;
        final open = ordered - delivered;
        if (open <= 0) {
          continue;
        }
        final box = _LineBox(
          orderLineId: raw['line_id'] as String?,
          quantity: '$open',
        );
        box.description.text = '${raw['description'] ?? ''}';
        _lines.add(box);
      }
      if (_lines.isEmpty) {
        _lines.add(_LineBox());
      }
      setState(() {
        _customerId = order['organization_id'] as String?;
        _customerName = '${order['customer_name'] ?? ''}';
      });
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final nav = ZoomNav.maybeOf(context);
    if (_loading) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (nav != null) ZoomBreadcrumbs(nav.crumbs()),
          const LinearProgressIndicator(minHeight: 2),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (nav != null)
          ZoomBreadcrumbs(
            nav.crumbs(
              record: _editing || _open != null
                  ? '${_open?['document_number'] ?? 'New'}'
                  : null,
              onBack: () => setState(() {
                _editing = false;
                _open = null;
              }),
            ),
          ),
        const SizedBox(height: 8),
        Text(_title, style: ZoomType.sectionTitle),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              _error!,
              style: const TextStyle(color: Color(0xFF8A1F1F)),
            ),
          ),
        if (_notice != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(_notice!),
          ),
        const SizedBox(height: 12),
        if (_editing) _form() else _list(),
      ],
    );
  }

  Widget _list() {
    final blocked = _gap?['blocked'] as List<dynamic>? ?? const [];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_asset)
          _banner(
            blocked.isEmpty
                ? 'Posting is off until disposal accounting can post and reconcile.'
                : blocked.map((line) => '$line').join('\n'),
          ),
        if (_delivery)
          _banner(
            'Delivery notes record quantities delivered. They do not post a journal or change stock. No stock-quantity service is available.',
          ),
        if (widget.section == 'proformas' || widget.section == 'sales-orders')
          _banner(
            'Saving, issuing, or confirming this document does not create a receivable or a journal.',
          ),
        if (_income)
          const Text(
            'Other income debits cash or bank and credits an other-income account. Money that settles a customer invoice belongs in Payments Received.',
          ),
        const SizedBox(height: 8),
        if (_rows.isEmpty)
          const Text('No records yet.')
        else
          for (final row in _rows)
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(
                '${row['document_number'] ?? row['asset_name'] ?? 'Draft'}  ${row['customer_name'] ?? row['description'] ?? ''}',
              ),
              subtitle: Text(
                '${row['document_date'] ?? ''}  ${row['state'] ?? ''}  ${row['total'] ?? row['amount'] ?? row['proposed_amount'] ?? ''}',
              ),
              onTap: row['id'] is String && !_asset && !_income
                  ? () => _loadDocument(row['id'] as String)
                  : null,
              trailing: _delivery && row['id'] is String
                  ? Wrap(
                      spacing: 4,
                      children: [
                        TextButton(
                          onPressed: () => _previewId(row['id'] as String),
                          child: const Text('Preview'),
                        ),
                        TextButton(
                          onPressed: () async {
                            await _loadDocument(row['id'] as String);
                            final document = _open;
                            if (document != null) {
                              await _printDocument(document);
                            }
                          },
                          child: const Text('Print'),
                        ),
                      ],
                    )
                  : null,
            ),
        if (_open != null && !_editing) ...[
          const Divider(),
          Text(
            '${_open!['document_number'] ?? 'Draft'}  ${_open!['state'] ?? ''}',
            style: ZoomType.sectionTitle,
          ),
          if (_open!['posts_journal'] == false)
            const Text('This document has no journal.'),
          if (widget.section == 'sales-orders')
            for (final line in _open!['lines'] as List<dynamic>? ?? const [])
              if (line is Map<String, dynamic>)
                Text(
                  '${line['description']}: ordered ${line['ordered'] ?? line['quantity']}  delivered ${line['delivered'] ?? '0'}  invoiced ${line['invoiced'] ?? '0'}',
                ),
          Wrap(
            spacing: 8,
            children: [
              if (widget.canWrite && _open!['state'] == 'draft')
                ZoomPrimaryButton(
                  label: 'Edit',
                  onPressed: () => setState(() => _editing = true),
                ),
              if (widget.canWrite && _open!['state'] == 'draft')
                ZoomPrimaryButton(
                  label: widget.section == 'sales-orders' ? 'Confirm' : 'Issue',
                  onPressed: _busy ? null : _issue,
                ),
              if (widget.canWrite &&
                  ((widget.section == 'proformas' &&
                          _open!['state'] == 'issued') ||
                      (widget.section == 'sales-orders' &&
                          _open!['state'] == 'confirmed')))
                ZoomPrimaryButton(
                  label: 'Create draft invoice',
                  onPressed: _busy ? null : _convert,
                ),
              if (_delivery ||
                  _open!['state'] == 'issued' ||
                  _open!['state'] == 'confirmed') ...[
                ZoomOutlineButton(
                  label: 'Preview',
                  onPressed: _busy ? null : () => _previewDocument(_open!),
                ),
                ZoomOutlineButton(
                  label: 'Print',
                  onPressed: _busy ? null : () => _printDocument(_open!),
                ),
              ],
            ],
          ),
        ],
      ],
    );
  }

  Widget _form() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DropdownButtonFormField<String>(
          initialValue: _verticalId,
          decoration: const InputDecoration(labelText: 'Company'),
          items: [
            for (final choice in tradingVerticals)
              DropdownMenuItem(value: choice.id, child: Text(choice.name)),
          ],
          onChanged: _busy
              ? null
              : (value) {
                  if (value != null) {
                    setState(() => _verticalId = value);
                  }
                },
        ),
        const SizedBox(height: 8),
        if (_delivery && _fromOrder && _customerName != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text('Customer $_customerName'),
          ),
        if (!_delivery || !_fromOrder)
          PartySearchField(
            ledger: widget.ledger,
            token: widget.token,
            companyId: widget.companyId,
            role: 'customer',
            label: 'Customer',
            selectedId: _customerId,
            enabled: _invoiceId == null,
            onSelected: (party) => setState(() {
              _customerId = party?['id'] as String?;
              _customerName = party?['name'] as String?;
            }),
          ),
        if (_delivery && _invoiceId != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              'Invoice ${_reference.text}. Enter the quantity actually delivered. A later note can cover what is still to deliver. Saving does not post a journal.',
            ),
          ),
        if (_delivery && _invoiceId == null)
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('From a sales order'),
            value: _fromOrder,
            onChanged: _busy
                ? null
                : (value) => setState(() => _fromOrder = value),
          ),
        if (_delivery && _fromOrder)
          DropdownButtonFormField<String>(
            initialValue: _orders.any((row) => row['id'] == _orderId)
                ? _orderId
                : null,
            decoration: const InputDecoration(labelText: 'Sales order'),
            items: [
              for (final order in _orders)
                DropdownMenuItem(
                  value: order['id'] as String,
                  child: Text(
                    '${order['document_number'] ?? 'Order'}  ${order['customer_name'] ?? ''}',
                  ),
                ),
            ],
            onChanged: _busy ? null : _useOrder,
          ),
        AccountingDateField(
          controller: _date,
          label: _delivery ? 'Delivery date' : 'Date',
        ),
        if (_priced)
          AccountingDateField(
            controller: _due,
            label: widget.section == 'proformas'
                ? 'Valid until'
                : 'Invoice due date',
          ),
        TextField(
          controller: _reference,
          decoration: InputDecoration(
            labelText: _delivery ? 'Invoice reference' : 'Reference',
          ),
        ),
        TextField(
          controller: _description,
          decoration: InputDecoration(
            labelText: _delivery ? 'Delivery address' : 'Description',
          ),
        ),
        if (_priced)
          _accountPicker('Revenue account', _revenueId, _incomeAccounts, (id) {
            setState(() => _revenueId = id);
          }),
        if (_priced) _taxHint(),
        if (_priced || _delivery) ...[
          for (var index = 0; index < _lines.length; index++)
            _lineEditor(index),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              onPressed: _busy
                  ? null
                  : () => setState(() => _lines.add(_LineBox())),
              child: const Text('Add line'),
            ),
          ),
        ],
        if (_asset) ...[
          _banner(
            ((_gap?['blocked'] as List<dynamic>?) ?? const [])
                .map((line) => '$line')
                .join('\n'),
          ),
          DropdownButtonFormField<String>(
            initialValue: _assets.any((row) => row['id'] == _assetId)
                ? _assetId
                : null,
            decoration: const InputDecoration(labelText: 'Asset or vehicle'),
            items: [
              for (final asset in _assets)
                DropdownMenuItem(
                  value: asset['id'] as String,
                  child: Text(
                    '${asset['reference'] ?? ''}  ${asset['name'] ?? ''}',
                  ),
                ),
            ],
            onChanged: _busy
                ? null
                : (value) => setState(() => _assetId = value),
          ),
          TextField(
            controller: _amount,
            inputFormatters: amountInputFormatters,
            decoration: const InputDecoration(labelText: 'Proposed proceeds'),
          ),
          TextField(
            controller: _notes,
            decoration: const InputDecoration(labelText: 'Notes'),
          ),
        ],
        if (_income) ...[
          _accountPicker(
            'Other income account',
            _incomeId,
            _otherIncomeAccounts,
            (id) {
              setState(() => _incomeId = id);
            },
          ),
          _accountPicker('Cash or bank', _cashId, _cashAccounts, (id) {
            setState(() => _cashId = id);
          }),
          TextField(
            controller: _amount,
            inputFormatters: amountInputFormatters,
            decoration: const InputDecoration(labelText: 'Amount'),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('This settles a customer invoice'),
            subtitle: const Text(
              'Payments Received allocates it to the invoice so it is counted once.',
            ),
            value: _settlesInvoice,
            onChanged: _busy
                ? null
                : (value) => setState(() => _settlesInvoice = value),
          ),
        ],
        const SizedBox(height: 12),
        Align(
          alignment: Alignment.centerLeft,
          child: ZoomPrimaryButton(
            label: _income
                ? (_settlesInvoice
                      ? 'Open Payments Received'
                      : 'Post other income')
                : _asset
                ? 'Save link'
                : 'Save draft',
            onPressed: _busy || !widget.canWrite ? null : _save,
          ),
        ),
      ],
    );
  }

  Widget _lineEditor(int index) {
    final line = _lines[index];
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        children: [
          TextField(
            controller: line.description,
            decoration: InputDecoration(labelText: 'Line ${index + 1}'),
          ),
          TextField(
            controller: line.quantity,
            decoration: InputDecoration(
              labelText: _delivery ? 'Delivered quantity' : 'Quantity',
            ),
          ),
          if (_priced)
            TextField(
              controller: line.price,
              inputFormatters: amountInputFormatters,
              decoration: const InputDecoration(labelText: 'Price'),
            ),
        ],
      ),
    );
  }

  Widget _taxHint() {
    final code = _taxCodes.cast<Map<String, dynamic>?>().firstWhere(
      (code) => code?['id'] == _defaultTax(),
      orElse: () => null,
    );
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Text('Tax code: ${code?['code'] ?? 'not loaded'}'),
    );
  }

  List<LedgerAccount> get _incomeAccounts => [
    for (final account in _accounts)
      if (account.accountType == 'income') account,
  ];

  List<LedgerAccount> get _otherIncomeAccounts => [
    for (final account in _accounts)
      if (account.accountType == 'income' &&
          account.reportingCategory == 'other_income')
        account,
  ];

  List<LedgerAccount> get _cashAccounts => [
    for (final account in _accounts)
      if (account.accountType == 'asset' && account.cashEquivalent) account,
  ];

  Widget _accountPicker(
    String label,
    String? value,
    List<LedgerAccount> accounts,
    ValueChanged<String?> onChanged,
  ) {
    final selected = accounts.any((account) => account.id == value)
        ? value
        : null;
    return DropdownButtonFormField<String>(
      initialValue: selected,
      decoration: InputDecoration(labelText: label),
      items: [
        for (final account in accounts)
          DropdownMenuItem(
            value: account.id,
            child: Text('${account.code} ${account.name}'),
          ),
      ],
      onChanged: _busy ? null : onChanged,
    );
  }

  Widget _banner(String text) {
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(12),
      color: const Color(0xFFF4F7FA),
      child: Text(text),
    );
  }
}
