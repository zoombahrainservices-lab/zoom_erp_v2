import 'package:flutter/material.dart';

import 'bill_pdf.dart';
import 'date_fields.dart';
import 'document_files.dart';
import 'field_error.dart';
import 'ledger_api.dart';
import 'local_files.dart';
import 'ledger_page.dart';
import 'party_form.dart';
import 'record_removal.dart';
import 'sales_api.dart';
import 'zoom_design.dart';
import 'zoom_layout.dart';

class PartyDetailScreen extends StatefulWidget {
  const PartyDetailScreen({
    required this.api,
    this.sales,
    required this.token,
    required this.companyId,
    required this.companyName,
    required this.role,
    required this.organizationId,
    this.initialParty,
    this.onBack,
    this.onSignedOut,
    this.onOpenSale,
    this.onOpenPurchase,
    super.key,
  });

  final LedgerApi api;
  final SalesApi? sales;
  final String token;
  final String companyId;
  final String companyName;
  final String role;
  final String organizationId;
  final Map<String, dynamic>? initialParty;
  final VoidCallback? onBack;
  final VoidCallback? onSignedOut;
  final void Function(String area, String partyId, {required bool editor})?
  onOpenSale;
  final void Function(String area, String partyId)? onOpenPurchase;

  @override
  State<PartyDetailScreen> createState() => _PartyDetailScreenState();
}

class _PartyDetailScreenState extends State<PartyDetailScreen> {
  final _contactName = TextEditingController();
  Map<String, dynamic>? _party;
  List<Map<String, dynamic>> _contacts = const [];
  Map<String, dynamic>? _balance;
  String? _balanceError;
  String? _invoicedTotal;
  String? _receivedTotal;
  int? _invoiceCount;
  String? _totalsError;
  var _documentsTruncated = false;
  List<_PartyDocument> _documents = const [];
  var _documentsLoaded = false;
  _PartyDocument? _selectedDocument;
  Map<String, dynamic>? _opened;
  String? _documentError;
  String? _downloadNotice;
  var _documentBusy = false;
  String? _asOf;
  String? _scopeNote;
  var _editing = false;
  var _addingContact = false;
  var _loading = true;
  String? _error;
  var _generation = 0;

  bool get _canManage => widget.role == 'company_administrator';

  bool get _canWrite =>
      widget.role == 'company_administrator' || widget.role == 'accountant';

  @override
  void initState() {
    super.initState();
    final initial = widget.initialParty;
    if (initial != null && initial['id'] == widget.organizationId) {
      _party = Map<String, dynamic>.from(initial);
    }
    _load();
  }

  @override
  void dispose() {
    _contactName.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final generation = ++_generation;
    setState(() {
      _loading = true;
      _error = null;
    });
    Map<String, dynamic>? party = _party;
    String? loadError;
    try {
      party = await widget.api.organization(
        widget.token,
        widget.companyId,
        widget.organizationId,
      );
    } on LedgerException catch (error) {
      if (!mounted || generation != _generation) {
        return;
      }
      if (error.statusCode == 401) {
        _fail(error);
        return;
      }
      loadError = error.message;
    }
    var contacts = _contacts;
    try {
      contacts = await widget.api.organizationContacts(
        widget.token,
        widget.companyId,
        widget.organizationId,
      );
    } on LedgerException catch (error) {
      if (!mounted || generation != _generation) {
        return;
      }
      if (error.statusCode == 401) {
        _fail(error);
        return;
      }
      contacts = const [];
    }
    if (!mounted || generation != _generation) {
      return;
    }
    if (party == null) {
      setState(() {
        _loading = false;
        _error = loadError ?? 'The party could not be loaded.';
      });
      return;
    }
    setState(() {
      _party = party;
      _contacts = contacts;
      _loading = false;
      _error = null;
    });
    await _loadBalance(generation);
    await _loadCustomerTotals(generation);
    await _loadDocuments();
  }

  Future<void> _loadCustomerTotals(int generation) async {
    final sales = widget.sales;
    final party = _party;
    if (sales == null || party == null || party['is_customer'] != true) {
      return;
    }
    try {
      final invoices = await sales.listDocuments(
        widget.token,
        widget.companyId,
        'invoices',
        organizationId: widget.organizationId,
        state: 'issued',
        limit: 1,
      );
      final receipts = await sales.listDocuments(
        widget.token,
        widget.companyId,
        'receipts',
        organizationId: widget.organizationId,
        state: 'posted',
        limit: 1,
      );
      if (!mounted || generation != _generation) {
        return;
      }
      final count = invoices['total_count'];
      setState(() {
        _invoicedTotal = '${invoices['total_amount'] ?? '0.000'}';
        _invoiceCount = count is num ? count.toInt() : int.tryParse('$count');
        _receivedTotal = '${receipts['total_amount'] ?? '0.000'}';
        _totalsError = null;
      });
    } on LedgerException catch (error) {
      if (!mounted || generation != _generation) {
        return;
      }
      if (error.statusCode == 401) {
        _fail(error);
        return;
      }
      setState(() => _totalsError = 'Customer totals could not be loaded.');
    }
  }

  Future<void> _loadBalance(int generation) async {
    try {
      final now = DateTime.now();
      final asOf =
          '${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}';
      setState(() => _balanceError = null);
      final summary = await widget.api.organizationBalances(
        widget.token,
        widget.companyId,
        asOf: asOf,
        ids: [widget.organizationId],
      );
      if (!mounted || generation != _generation) {
        return;
      }
      final rows = summary['balances'];
      Map<String, dynamic>? balance;
      if (rows is List) {
        for (final row in rows) {
          if (row is Map && row['organization_id'] == widget.organizationId) {
            balance = row.cast<String, dynamic>();
          }
        }
      }
      final scope = summary['scope'];
      setState(() {
        _balance = balance;
        _asOf = '${summary['as_of'] ?? asOf}';
        _scopeNote = scope is Map ? '${scope['note'] ?? ''}' : null;
      });
    } on LedgerException catch (error) {
      if (!mounted || generation != _generation) {
        return;
      }
      if (error.statusCode == 401) {
        _fail(error);
      } else {
        setState(() => _balanceError = 'Balances could not be loaded.');
      }
    }
  }

  Future<void> _addContact() async {
    final name = _contactName.text.trim();
    if (name.isEmpty) {
      setState(() => _error = 'Enter the contact name.');
      return;
    }
    setState(() => _error = null);
    try {
      await widget.api.createContact(
        widget.token,
        widget.companyId,
        widget.organizationId,
        name: name,
        email: '',
      );
      if (!mounted) {
        return;
      }
      _contactName.clear();
      setState(() => _addingContact = false);
      await _load();
    } on LedgerException catch (error) {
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
      _loading = false;
      _error = error.message;
    });
  }

  void _openSale(String area, {required bool editor}) {
    final open = widget.onOpenSale;
    if (open == null) {
      return;
    }
    open(area, widget.organizationId, editor: editor);
  }

  void _openPurchase(String area) {
    final open = widget.onOpenPurchase;
    if (open == null) {
      return;
    }
    open(area, widget.organizationId);
  }

  void _back() {
    final back = widget.onBack;
    if (back != null) {
      back();
      return;
    }
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final party = _party;
    return LedgerPage(
      title: party == null ? 'Party' : '${party['name'] ?? 'Party'}',
      embedded: true,
      children: [
        Row(
          children: [
            ZoomQuietButton(
              key: const Key('party-back'),
              label: 'Back to parties',
              onPressed: _back,
            ),
            const Spacer(),
            if (party != null && _canManage && !_editing)
              ZoomPrimaryButton(
                key: const Key('party-edit'),
                label: 'Edit party',
                onPressed: () => setState(() => _editing = true),
              ),
          ],
        ),
        LedgerErrorText(_error),
        if (_loading && party == null)
          const Text('Loading party...', style: ZoomType.body)
        else if (party != null) ...[
          const SizedBox(height: ZoomSpace.page),
          if (_editing)
            ZoomFormCard(
              title: 'Edit party',
              children: [
                PartyEditor(
                  key: ValueKey(
                    'edit-${party['id']}-${party['billing_address']}',
                  ),
                  existing: party,
                  save: (body) => widget.api.updateOrganization(
                    widget.token,
                    widget.companyId,
                    widget.organizationId,
                    body,
                  ),
                  onCancel: () => setState(() => _editing = false),
                  onSaved: (_) {
                    setState(() => _editing = false);
                    _load();
                  },
                  saveLabel: 'Save changes',
                ),
              ],
            )
          else ...[
            ZoomFormCard(
              title: 'Party details',
              children: [
                ZoomFields(
                  spacing: ZoomSpace.field,
                  children: [
                    _ReadField(label: 'Role', value: partyRoleLabel(party)),
                    _ReadField(
                      label: 'Party ID',
                      value: partyReferenceLabel(party).isEmpty
                          ? '—'
                          : partyReferenceLabel(party),
                    ),
                  ],
                ),
                const Text(
                  'Party ID identifies this customer or supplier. Customer, supplier, and both use the same ID.',
                  style: ZoomType.muted,
                ),
                ZoomFields(
                  spacing: ZoomSpace.field,
                  children: [
                    _ReadField(label: 'Email', value: partyEmailLabel(party)),
                    _ReadField(label: 'Phone', value: partyPhoneLabel(party)),
                    _ReadField(
                      label: 'Website',
                      value: _orDash(party['website']),
                    ),
                    _ReadField(
                      label: 'Social media',
                      value: _orDash(party['social_media']),
                    ),
                  ],
                ),
                if (party['is_customer'] == true)
                  ZoomFields(
                    spacing: ZoomSpace.field,
                    children: [
                      _ReadField(
                        label: 'Tax identifier',
                        value: _orDash(party['tax_identifier']),
                      ),
                      _creditLimit(party),
                    ],
                  )
                else
                  _ReadField(
                    label: 'Tax identifier',
                    value: _orDash(party['tax_identifier']),
                  ),
              ],
            ),
            const SizedBox(height: ZoomSpace.page),
            ZoomFields(
              spacing: ZoomSpace.field,
              children: [
                ZoomFormCard(
                  title: 'Billing address',
                  children: [_billing(party)],
                ),
                ZoomFormCard(
                  title: 'Shipping address',
                  children: [_shipping(party)],
                ),
              ],
            ),
          ],
          const SizedBox(height: ZoomSpace.page),
          ZoomFormCard(
            title: 'Contacts',
            children: [
              if (_contacts.isEmpty)
                const Text('No contacts yet.', style: ZoomType.body)
              else
                for (final contact in _contacts)
                  ZoomFields(
                    spacing: ZoomSpace.field,
                    children: [
                      _ReadField(
                        label: 'Name',
                        value: _orDash(contact['name']),
                      ),
                      _ReadField(
                        label: 'Email',
                        value: _orDash(contact['email']),
                      ),
                      _ReadField(
                        label: 'Phone',
                        value: _orDash(contact['phone']),
                      ),
                    ],
                  ),
              if (_canManage && !_addingContact)
                Align(
                  alignment: Alignment.centerLeft,
                  child: ZoomOutlineButton(
                    label: 'Add contact',
                    onPressed: () => setState(() => _addingContact = true),
                  ),
                ),
              if (_canManage && _addingContact) ...[
                TextField(
                  controller: _contactName,
                  decoration: labeledDecoration('Contact name'),
                ),
                ZoomButtonRow(
                  expand: true,
                  children: [
                    ZoomQuietButton(
                      label: 'Close',
                      onPressed: () => setState(() => _addingContact = false),
                    ),
                    ZoomPrimaryButton(
                      label: 'Add contact',
                      onPressed: _addContact,
                    ),
                  ],
                ),
              ],
            ],
          ),
          const SizedBox(height: ZoomSpace.page),
          ZoomFormCard(
            key: const Key('party-detail-scope'),
            title: 'Financial overview',
            note: _overviewNote(party),
            children: [
              if (_balanceError != null)
                Text(_balanceError!, style: ZoomType.muted),
              _money(party),
            ],
          ),
          const SizedBox(height: ZoomSpace.page),
          Wrap(
            spacing: ZoomSpace.field,
            runSpacing: ZoomSpace.field,
            children: [
              if (_canWrite)
                ZoomOutlineButton(
                  key: const Key('party-remove'),
                  label: party['archived'] == true ? 'Restore' : 'Archive or delete',
                  onPressed: () => confirmRecordRemoval(
                    context: context,
                    post: (path, body) => widget.api.recordAction(
                      widget.token,
                      widget.companyId,
                      path,
                      body,
                    ),
                    kind: 'organization',
                    ids: [widget.organizationId],
                    preferredAction: party['archived'] == true ? 'restore' : null,
                    onFinished: _load,
                  ),
                ),
              if (party['is_customer'] == true) ...[
                if (_canWrite && widget.onOpenSale != null)
                  ZoomPrimaryButton(
                    label: 'New invoice',
                    onPressed: () => _openSale('invoices', editor: true),
                  ),
                if (_canWrite && widget.onOpenSale != null)
                  ZoomOutlineButton(
                    label: 'Record receipt',
                    onPressed: () => _openSale('receipts', editor: true),
                  ),
                if (widget.onOpenSale != null)
                  ZoomOutlineButton(
                    label: 'Customer statement',
                    onPressed: () => _openSale('statement', editor: false),
                  ),
              ],
              if (party['is_supplier'] == true) ...[
                if (_canWrite && widget.onOpenPurchase != null)
                  ZoomPrimaryButton(
                    label: 'New bill',
                    onPressed: () => _openPurchase('bills'),
                  ),
                if (_canWrite && widget.onOpenPurchase != null)
                  ZoomOutlineButton(
                    label: 'Record payment',
                    onPressed: () => _openPurchase('payments'),
                  ),
                if (widget.onOpenPurchase != null)
                  ZoomOutlineButton(
                    label: 'Supplier statement',
                    onPressed: () => _openPurchase('statement'),
                  ),
              ],
            ],
          ),
          const SizedBox(height: ZoomSpace.page),
          ZoomFormCard(
            title: 'Documents',
            note: 'Invoices, quotations, receipts, and bills for this party.',
            children: [_documentsTable()],
          ),
        ],
      ],
    );
  }

  Future<void> _loadDocuments() async {
    final sales = widget.sales;
    final party = _party;
    if (sales == null || party == null) {
      if (mounted) {
        setState(() => _documentsLoaded = true);
      }
      return;
    }
    final customer = party['is_customer'] == true;
    final supplier = party['is_supplier'] == true;
    final loaded = <_PartyDocument>[];
    var truncated = false;
    Future<void> collect(
      String collection,
      String key,
      String type,
      bool include,
    ) async {
      if (!include) {
        return;
      }
      String? cursor;
      for (var pageNumber = 0; pageNumber < 50; pageNumber += 1) {
        try {
          final page = await sales.listDocuments(
            widget.token,
            widget.companyId,
            collection,
            organizationId: widget.organizationId,
            cursor: cursor,
            limit: 100,
          );
          final rows = page[key];
          if (rows is List) {
            for (final row in rows) {
              if (row is! Map) {
                continue;
              }
              final document = _PartyDocument.from(
                collection,
                type,
                row.cast<String, dynamic>(),
                widget.organizationId,
              );
              if (document != null) {
                loaded.add(document);
              }
            }
          }
          final next = page['next_cursor'];
          if (next is! String || next.isEmpty) {
            return;
          }
          cursor = next;
        } on LedgerException {
          return;
        }
      }
      truncated = true;
    }

    await collect('invoices', 'invoices', 'Invoice', customer);
    await collect('quotations', 'quotations', 'Quotation', customer);
    await collect('receipts', 'receipts', 'Receipt', customer);
    await collect('bills', 'bills', 'Bill', supplier);
    loaded.sort((a, b) => b.sortDate.compareTo(a.sortDate));
    if (!mounted) {
      return;
    }
    setState(() {
      _documents = loaded;
      _documentsTruncated = truncated;
      _documentsLoaded = true;
    });
  }

  Widget _documentsTable() {
    if (!_documentsLoaded) {
      return const Text('Loading documents...', style: ZoomType.body);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_downloadNotice != null) ...[
          Text(_downloadNotice!, style: ZoomType.muted),
          const SizedBox(height: ZoomSpace.field),
        ],
        if (_documentsTruncated)
          const Padding(
            padding: EdgeInsets.only(bottom: ZoomSpace.field),
            child: Text(
              'The newest documents are shown. Older ones are not on this page.',
              style: ZoomType.muted,
            ),
          ),
        _openedDocument(),
        ZoomTable(
          key: const Key('party-documents'),
          headers: const [
            'Document',
            'Number',
            'Date',
            'Status',
            'Amount',
            'Open',
          ],
          amountFrom: 4,
          empty: 'No invoices, bills, or other documents yet.',
          emptyKey: const Key('party-documents-empty'),
          onRowTap: (index) => _openDocument(_documents[index]),
          trailing: [
            for (final document in _documents)
              documentFileActions(
                word: document.collection != 'bills',
                busy: _documentBusy,
                onPdf: () => _download(document, word: false),
                onWord: () => _download(document, word: true),
                onShare: () => _download(document, word: false, share: true),
              ),
          ],
          rows: [
            for (final document in _documents)
              [
                document.type,
                document.number,
                document.date,
                document.status,
                document.amount,
                document.open,
              ],
          ],
        ),
      ],
    );
  }

  Future<void> _openDocument(_PartyDocument document) async {
    final sales = widget.sales;
    if (sales == null) {
      setState(() => _documentError = 'This document could not be opened.');
      return;
    }
    setState(() {
      _selectedDocument = document;
      _opened = null;
      _documentBusy = true;
      _documentError = null;
      _downloadNotice = null;
    });
    try {
      final opened = await sales.document(
        widget.token,
        widget.companyId,
        document.collection,
        document.id,
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _opened = opened;
        _documentBusy = false;
      });
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      if (error.statusCode == 401) {
        _fail(error);
        return;
      }
      setState(() {
        _documentBusy = false;
        _documentError = error.message;
      });
    }
  }

  Future<void> _download(
    _PartyDocument document, {
    required bool word,
    bool share = false,
  }) async {
    final sales = widget.sales;
    if (sales == null ||
        _documentBusy ||
        (word && document.collection == 'bills')) {
      return;
    }
    setState(() {
      _documentBusy = true;
      _documentError = null;
      _downloadNotice = null;
    });
    try {
      final String filename;
      final List<int> bytes;
      if (document.collection == 'bills') {
        final bill = await sales.document(
          widget.token,
          widget.companyId,
          'bills',
          document.id,
        );
        filename = '${document.number}.pdf';
        bytes = await buildBillPdf(
          bill,
          companyName: widget.companyName,
          ledger: widget.api,
          token: widget.token,
          companyId: widget.companyId,
        );
      } else {
        final file = await customerDocumentFile(
          sales: sales,
          token: widget.token,
          companyId: widget.companyId,
          companyName: widget.companyName,
          collection: document.collection,
          id: document.id,
          number: document.number,
          word: share ? false : word,
          ledger: widget.api,
        );
        filename = file.name;
        bytes = file.bytes;
      }
      final saved = share
          ? await sharePreparedPdf(
              filename: filename,
              bytes: bytes,
              recipient: '${_party?['name'] ?? ''}',
              message:
                  'Please find ${document.type} ${document.number} attached.',
            )
          : await saveToDownloads(filename, bytes);
      if (!mounted) {
        return;
      }
      setState(() {
        _documentBusy = false;
        _downloadNotice = saved;
      });
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      if (error.statusCode == 401) {
        _fail(error);
        return;
      }
      setState(() {
        _documentBusy = false;
        _documentError = error.message;
      });
    } on LocalFileException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _documentBusy = false;
        _documentError = error.message;
      });
    }
  }

  Widget _openedDocument() {
    final selected = _selectedDocument;
    if (selected == null) {
      return const SizedBox.shrink();
    }
    final opened = _opened;
    return Padding(
      padding: const EdgeInsets.only(bottom: ZoomSpace.page),
      child: ZoomFormCard(
        key: const Key('party-open-document'),
        title: '${selected.type} ${selected.number}',
        note: 'Shown here for this party.',
        children: [
          if (_documentError != null)
            Text(_documentError!, style: ZoomType.body),
          if (opened == null)
            Text(
              _documentBusy ? 'Loading ${selected.type.toLowerCase()}...' : '—',
              style: ZoomType.body,
            )
          else ...[
            ZoomFields(
              spacing: ZoomSpace.field,
              children: [
                _ReadField(label: 'Date', value: _documentDate(opened)),
                _ReadField(
                  label: 'Status',
                  value: _documentStatus(opened, selected),
                ),
              ],
            ),
            ZoomFields(
              spacing: ZoomSpace.field,
              children: [
                _ReadField(label: 'Party', value: _documentParty(opened)),
                _ReadField(
                  label: 'Amount',
                  value: '${opened['total'] ?? opened['amount'] ?? '—'}',
                ),
                _ReadField(
                  label: 'Open',
                  value:
                      '${opened['outstanding'] ?? opened['unallocated_amount'] ?? '—'}',
                ),
              ],
            ),
            _documentLines(opened),
            documentFileActions(
              word: selected.collection != 'bills',
              busy: _documentBusy,
              onPdf: () => _download(selected, word: false),
              onWord: () => _download(selected, word: true),
              onShare: () => _download(selected, word: false, share: true),
            ),
            ZoomButtonRow(
              children: [
                ZoomQuietButton(
                  label: 'Close',
                  onPressed: () => setState(() {
                    _selectedDocument = null;
                    _opened = null;
                    _documentError = null;
                  }),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  String _documentDate(Map<String, dynamic> opened) {
    final raw =
        '${opened['invoice_date'] ?? opened['quotation_date'] ?? opened['receipt_date'] ?? opened['bill_date'] ?? opened['allocation_date'] ?? ''}';
    final parsed = dateFromApi(raw);
    return parsed == null ? _orDash(raw) : dateToDisplay(parsed);
  }

  String _documentStatus(Map<String, dynamic> opened, _PartyDocument selected) {
    final state = '${opened['state'] ?? ''}'.trim();
    if (state.isEmpty) {
      return selected.status;
    }
    return '${state[0].toUpperCase()}${state.substring(1)}';
  }

  String _documentParty(Map<String, dynamic> opened) {
    return _orDash(opened['customer_name'] ?? opened['supplier_name']);
  }

  Widget _documentLines(Map<String, dynamic> opened) {
    final lines = opened['lines'];
    if (lines is List && lines.isNotEmpty) {
      return ZoomTable(
        headers: const ['Description', 'Qty', 'Price', 'Amount'],
        amountFrom: 1,
        rows: [
          for (final line in lines)
            if (line is Map)
              [
                _orDash(line['description']),
                _orDash(line['quantity']),
                _orDash(line['unit_price']),
                _orDash(line['line_total'] ?? line['net_amount']),
              ],
        ],
      );
    }
    final allocations = opened['allocations'];
    if (allocations is List && allocations.isNotEmpty) {
      return ZoomTable(
        headers: const ['Invoice', 'Date', 'Amount'],
        amountFrom: 2,
        rows: [
          for (final allocation in allocations)
            if (allocation is Map)
              [
                _orDash(
                  allocation['invoice_number'] ?? allocation['document_number'],
                ),
                _documentDate(allocation.cast<String, dynamic>()),
                _orDash(allocation['amount']),
              ],
        ],
      );
    }
    return const SizedBox.shrink();
  }

  Widget _billing(Map<String, dynamic> party) {
    final address = _addressMap(party['billing']);
    if (partyAddressHasLocation(address)) {
      return _lines(address);
    }
    final legacy = '${party['billing_address'] ?? ''}'.trim();
    return _ReadField(
      label: 'Address',
      value: legacy.isEmpty ? 'No billing address recorded.' : legacy,
    );
  }

  Widget _shipping(Map<String, dynamic> party) {
    if (party['shipping_same_as_billing'] == true) {
      return const _ReadField(
        label: 'Address',
        value: 'Same as billing address.',
      );
    }
    final address = _addressMap(party['shipping']);
    if (!partyAddressHasLocation(address) &&
        '${address?['country'] ?? ''}'.trim().isEmpty &&
        '${address?['postal_code'] ?? ''}'.trim().isEmpty) {
      return const _ReadField(
        key: Key('party-shipping-empty'),
        label: 'Address',
        value: 'No separate shipping address.',
      );
    }
    return _lines(address);
  }

  Map<String, dynamic>? _addressMap(Object? value) {
    if (value is Map<String, dynamic>) {
      return value;
    }
    if (value is Map) {
      return value.cast<String, dynamic>();
    }
    return null;
  }

  Widget _lines(Map<String, dynamic>? address) {
    final rows = [
      ('Building / unit', address?['building']),
      ('Street / road', address?['street']),
      ('Block / area', address?['block']),
      ('City', address?['city']),
      ('Country', address?['country']),
      ('Postal code', address?['postal_code']),
    ];
    final fields = [
      for (final row in rows)
        if ('${row.$2 ?? ''}'.trim().isNotEmpty)
          _ReadField(label: row.$1, value: '${row.$2}'.trim()),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var index = 0; index < fields.length; index += 1) ...[
          if (index > 0) const SizedBox(height: ZoomSpace.field),
          fields[index],
        ],
      ],
    );
  }

  String _invoiceHelper(int? count) {
    if (_invoicedTotal == null) {
      return 'Loading issued invoices.';
    }
    if (count == null) {
      return 'Issued invoices. Credit notes are not subtracted.';
    }
    final label = count == 1 ? 'invoice' : 'invoices';
    return '$count issued $label. Credit notes are not subtracted.';
  }

  String? _overviewNote(Map<String, dynamic> party) {
    final scope = (_scopeNote ?? '').trim();
    final scopeText = scope.isEmpty ? '' : ' $scope';
    if (party['is_customer'] == true) {
      final asOf = _asOf == null ? '' : ' Outstanding is as of $_asOf.';
      return 'Total invoiced and total received cover every issued invoice and posted receipt.$asOf$scopeText';
    }
    if (_asOf == null) {
      return scope.isEmpty ? null : scope;
    }
    return 'As of $_asOf.$scopeText';
  }

  Widget _creditLimit(Map<String, dynamic> party) {
    final credit = party['credit_limit'];
    final text = credit == null ? '' : '$credit'.trim();
    return _ReadField(
      label: 'Credit limit',
      value: text.isEmpty ? 'No credit limit.' : '$text BHD',
      fieldKey: const Key('party-credit-limit-value'),
      helper: 'Assigned by an administrator. This is not the amount owed.',
    );
  }

  Widget _money(Map<String, dynamic> party) {
    final balance = _balance;
    if (balance == null) {
      if (_balanceError != null) {
        return const SizedBox.shrink();
      }
      return const Text('Loading balances...', style: ZoomType.body);
    }
    final lines = <(String, String, String?)>[];
    if (party['is_customer'] == true) {
      final count = _invoiceCount;
      final invoiceHelper = _totalsError ?? _invoiceHelper(count);
      lines.add((
        'Total invoiced',
        _invoicedTotal ?? '—',
        invoiceHelper,
      ));
      lines.add((
        'Total received',
        _receivedTotal ?? '—',
        'Posted receipts. A reversed receipt is not included.',
      ));
      lines.add((
        'Outstanding',
        '${balance['customer_receivable'] ?? '0.000'}',
        'Still unpaid: open invoices, extra charges, and openings.',
      ));
      lines.add((
        'Customer advance',
        '${balance['customer_advances'] ?? '0.000'}',
        null,
      ));
      lines.add((
        'Available posted credit',
        '${balance['customer_credits'] ?? '0.000'}',
        null,
      ));
    }
    if (party['is_supplier'] == true) {
      lines.add((
        'Supplier payable',
        '${balance['supplier_payable'] ?? '0.000'}',
        null,
      ));
      lines.add((
        'Supplier advance',
        '${balance['supplier_advances'] ?? '0.000'}',
        null,
      ));
      lines.add((
        'Available posted credit',
        '${balance['supplier_credits'] ?? '0.000'}',
        null,
      ));
    }
    return ZoomFields(
      spacing: ZoomSpace.field,
      children: [
        for (final line in lines)
          _ReadField(
            label: line.$1,
            value: line.$2 == '—' ? '—' : '${line.$2} BHD',
            helper: line.$3,
          ),
      ],
    );
  }
}

String _orDash(Object? value) {
  final text = '${value ?? ''}'.trim();
  return text.isEmpty ? '—' : text;
}

class _ReadField extends StatelessWidget {
  const _ReadField({
    required this.label,
    required this.value,
    this.helper,
    this.fieldKey,
    super.key,
  });

  final String label;
  final String value;
  final String? helper;
  final Key? fieldKey;

  @override
  Widget build(BuildContext context) {
    return InputDecorator(
      decoration: labeledDecoration(label, helper: helper),
      child: Text(value, key: fieldKey, style: ZoomType.body),
    );
  }
}

class _PartyDocument {
  const _PartyDocument({
    required this.collection,
    required this.id,
    required this.type,
    required this.number,
    required this.date,
    required this.sortDate,
    required this.status,
    required this.amount,
    required this.open,
  });

  final String collection;
  final String id;
  final String type;
  final String number;
  final String date;
  final String sortDate;
  final String status;
  final String amount;
  final String open;

  static _PartyDocument? from(
    String collection,
    String type,
    Map<String, dynamic> row,
    String organizationId,
  ) {
    final id = row['id'];
    if (id is! String || id.isEmpty) {
      return null;
    }
    final owner = row['organization_id'];
    if (owner != null && '$owner' != organizationId) {
      return null;
    }
    final rawDate =
        '${row['invoice_date'] ?? row['quotation_date'] ?? row['receipt_date'] ?? row['bill_date'] ?? row['payment_date'] ?? ''}';
    final parsed = dateFromApi(rawDate);
    final number = '${row['document_number'] ?? ''}'.trim();
    final state = '${row['state'] ?? ''}'.trim();
    return _PartyDocument(
      collection: collection,
      id: id,
      type: type,
      number: number.isEmpty ? 'Draft' : number,
      date: parsed == null ? rawDate : dateToDisplay(parsed),
      sortDate: rawDate,
      status: state.isEmpty
          ? '—'
          : '${state[0].toUpperCase()}${state.substring(1)}',
      amount: '${row['total'] ?? row['amount'] ?? '—'}',
      open: '${row['outstanding'] ?? row['unallocated_amount'] ?? '—'}',
    );
  }
}
