import 'package:flutter/material.dart';

import 'amount_input.dart';
import 'connection_screen.dart';
import 'money.dart';
import 'document_files.dart';
import 'document_marks_panel.dart';
import 'local_files.dart';
import 'party_search_field.dart';
import 'date_fields.dart';
import 'ledger_api.dart';
import 'ledger_page.dart';
import 'shell/zoom_nav.dart';
import 'operation_recovery.dart';
import 'sales_api.dart';
import 'ui/zoom_list_view.dart';
import 'zoom_design.dart';

class CorrectionsScreen extends StatefulWidget {
  const CorrectionsScreen({
    required this.ledger,
    required this.sales,
    required this.token,
    required this.companyId,
    required this.customer,
    required this.canWrite,
    this.initialSourceId,
    this.prefillReturn = false,
    this.cancelInvoice = false,
    this.username = '',
    this.serverIdentity = '',
    super.key,
  });

  final LedgerApi ledger;
  final SalesApi sales;
  final String token;
  final String companyId;
  final bool customer;
  final bool canWrite;
  final String? initialSourceId;

  /// Fills each open line with the invoice quantity so a return can be reviewed
  /// before it is posted.
  final bool prefillReturn;

  /// Opens this screen from Cancel Invoice and explains credits and payments.
  final bool cancelInvoice;
  final String username;
  final String serverIdentity;

  @override
  State<CorrectionsScreen> createState() => _CorrectionsScreenState();
}

class _CorrectionsScreenState extends State<CorrectionsScreen> {
  final _date = TextEditingController();
  final _refundAmount = TextEditingController();
  final _quantities = <int, TextEditingController>{};
  final _physical = <int, TextEditingController>{};
  var _loading = true;
  var _busy = false;
  String? _error;
  String? _notice;
  List<Map<String, dynamic>> _documents = const [];
  List<LedgerAccount> _cash = const [];
  String? _sourceId;
  Map<String, dynamic>? _source;
  String _kind = 'credit';
  String _basis = 'quantity';
  String? _cashAccountId;
  Map<String, dynamic>? _posted;
  var _uncertain = false;
  final _operations = OperationStore();
  OperationAttempt? _postAttempt;
  OperationAttempt? _refundAttempt;
  String? _partyId;
  var _marks = const DocumentMarkSelection(recorded: false, usingLegacy: true);

  String get _collection => widget.customer ? 'invoices' : 'bills';
  String get _correctionPath =>
      widget.customer ? 'customer-corrections' : 'supplier-corrections';
  String get _refundPath =>
      widget.customer ? 'customer-refunds' : 'supplier-refunds';

  @override
  void initState() {
    super.initState();
    _date.text = dateToApi(DateTime.now());
    _load();
    _restoreOperations();
  }

  @override
  void didUpdateWidget(CorrectionsScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.companyId != widget.companyId) {
      _postAttempt = null;
      _refundAttempt = null;
      _uncertain = false;
      _posted = null;
      _restoreOperations();
    }
  }

  @override
  void dispose() {
    _date.dispose();
    _refundAmount.dispose();
    for (final controller in _quantities.values) {
      controller.dispose();
    }
    for (final controller in _physical.values) {
      controller.dispose();
    }
    super.dispose();
  }

  /// Posted documents for the chosen party, and the open one even when it is
  /// older than the loaded page.
  List<Map<String, dynamic>> get _choices {
    final party = _partyId;
    final rows = [
      for (final row in _documents)
        if (party == null || row['organization_id'] == party) row,
    ];
    final source = _source;
    if (source != null &&
        _sourceId != null &&
        !rows.any((row) => row['id'] == _sourceId)) {
      rows.insert(0, {...source, 'id': _sourceId});
    }
    return rows;
  }

  Future<void> _choosePartyDocuments(String? partyId) async {
    setState(() {
      _partyId = partyId;
      if (_source != null && _source!['organization_id'] != partyId) {
        _sourceId = null;
        _source = null;
        _posted = null;
      }
    });
    if (widget.customer) {
      await _load();
    }
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final listed = await widget.sales.listDocuments(
        widget.token,
        widget.companyId,
        _collection,
        organizationId: widget.customer ? _partyId : null,
        limit: widget.customer && _partyId != null ? 1000 : null,
      );
      final accounts = await widget.ledger.accounts(
        widget.token,
        widget.companyId,
      );
      final rows = listed[widget.customer ? 'invoices' : 'bills'];
      if (!mounted) {
        return;
      }
      setState(() {
        _documents = [
          for (final row in rows as List<dynamic>? ?? const [])
            if (row is Map<String, dynamic> &&
                (row['state'] == 'issued' || row['state'] == 'posted'))
              row,
        ];
        _cash = [
          for (final account in accounts)
            if (account.active && account.accountType == 'asset') account,
        ];
        _cashAccountId ??= _cash.isEmpty ? null : _cash.first.id;
        _loading = false;
      });
      final initial = widget.initialSourceId;
      if (initial != null && _sourceId == null && _source == null) {
        await _open(initial);
        final party = _source?['organization_id'];
        if (mounted && party is String) {
          setState(() => _partyId = party);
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

  Future<void> _open(String? id) async {
    setState(() {
      _sourceId = id;
      _source = null;
      _posted = null;
      _error = null;
    });
    if (id == null) {
      return;
    }
    try {
      final document = await widget.sales.document(
        widget.token,
        widget.companyId,
        _collection,
        id,
      );
      for (final controller in _quantities.values) {
        controller.dispose();
      }
      for (final controller in _physical.values) {
        controller.dispose();
      }
      _quantities.clear();
      _physical.clear();
      final lines = document['lines'] as List<dynamic>? ?? const [];
      var filled = 0;
      for (final line in lines) {
        if (line is Map<String, dynamic>) {
          final number = line['line_number'];
          if (number is int) {
            final controller = TextEditingController();
            if (widget.prefillReturn) {
              final quantity = '${line['quantity'] ?? ''}'.trim();
              final parsed = double.tryParse(quantity);
              if (quantity.isNotEmpty && (parsed == null || parsed > 0)) {
                controller.text = quantity;
                filled += 1;
              }
            }
            _quantities[number] = controller;
            _physical[number] = TextEditingController();
          }
        }
      }
      if (!mounted) {
        return;
      }
      setState(() {
        _source = document;
        if (widget.prefillReturn) {
          _kind = 'credit';
          _basis = 'quantity';
        }
        if (widget.cancelInvoice) {
          _kind = 'credit';
          final credited = '${document['applied_credits'] ?? '0.000'}';
          final received = '${document['allocated_receipts'] ?? '0.000'}';
          final outstanding = '${document['outstanding'] ?? '0.000'}';
          final paid = double.tryParse(received) ?? 0;
          final review = widget.prefillReturn
              ? filled == 0
                    ? ' No open quantity was found on this invoice. Enter a quantity before posting.'
                    : ' Quantities are filled from the invoice. Review them and the amounts shown on each line before posting.'
              : '';
          final step = paid > 0
              ? ' Payment received is still on this invoice. Crediting only the outstanding balance does not cancel it. Refund that payment or leave it as a customer credit, then credit the full amount, before the invoice is cancelled.'
              : ' A credit for the full invoice cancels it. It leaves the default list and stays under Cancelled, with a link to this credit note.';
          _notice =
              'Already credited: BHD $credited. Payment received: BHD $received. Outstanding: BHD $outstanding.$step$review';
        } else if (widget.prefillReturn) {
          _notice = filled == 0
              ? 'No open quantity was found on this invoice. Enter a quantity before posting.'
              : 'Quantities are filled from the invoice. Review them and the amounts shown on each line before posting.';
        }
      });
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() => _error = error.message);
    }
  }

  Future<void> _post() async {
    final source = _source;
    final id = _sourceId;
    if (source == null || id == null) {
      return;
    }
    final lines = <Map<String, Object?>>[];
    for (final entry in _quantities.entries) {
      final value = entry.value.text.trim();
      if (value.isEmpty) {
        continue;
      }
      lines.add({
        'line_number': entry.key,
        'basis': _basis,
        'quantity': _basis == 'quantity' ? value : null,
        'net_amount': _basis == 'amount' ? value : null,
      });
    }
    if (lines.isEmpty) {
      setState(
        () => _error = 'Enter a quantity or amount on at least one line.',
      );
      return;
    }
    final action = widget.customer
        ? 'post_customer_correction'
        : 'post_supplier_correction';
    _postAttempt ??= OperationAttempt(
      companyId: widget.companyId,
      action: action,
      verticalId: widget.sales.scope.verticalId,
    );
    final fingerprint = operationFingerprint(
      [
        id,
        _kind,
        _basis,
        _date.text.trim(),
        for (final line in lines)
          '${line['line_number']}:${line['quantity']}:${line['net_amount']}',
      ].join('\u0001'),
    );
    if (!_postAttempt!.prepare(fingerprint)) {
      setState(() {
        _uncertain = true;
        _error = 'Check the previous correction before changing these values.';
      });
      return;
    }
    _postAttempt!.uncertain = true;
    await _operations.save(_postAttempt!);
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      final posted = await widget.sales.command(
        widget.token,
        widget.companyId,
        _correctionPath,
        {
          'idempotency_key': _postAttempt!.key,
          'source_id': id,
          'kind': _kind,
          'correction_date': _date.text,
          'reference': '',
          'description': _kind == 'credit'
              ? 'Credit for ${source['document_number'] ?? ''}'
              : 'Additional charge for ${source['document_number'] ?? ''}',
          'lines': lines,
        },
      );
      _postAttempt!.succeed();
      await _operations.clear(widget.companyId, action);
      _postAttempt = null;
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _uncertain = false;
        _posted = posted;
        _refundAmount.text = groupAmount('${posted['unapplied'] ?? ''}');
        _notice = '${posted['document_number']} posted.';
      });
      await _savePhysical(posted);
    } on LedgerException catch (error) {
      _postAttempt?.uncertain = error.uncertain;
      if (_postAttempt != null) {
        await _operations.save(_postAttempt!);
      }
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _uncertain = error.uncertain;
        _error = error.uncertain
            ? 'The correction result is being checked. ${error.message}'
            : error.message;
      });
    } catch (_) {
      _postAttempt?.uncertain = true;
      if (_postAttempt != null) {
        await _operations.save(_postAttempt!);
      }
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _uncertain = true;
        _error = 'The correction result is being checked.';
      });
    }
  }

  Future<void> _savePhysical(Map<String, dynamic> posted) async {
    if (!widget.customer || _kind != 'credit' || _basis != 'quantity') {
      return;
    }
    final lines = <Map<String, Object?>>[];
    for (final entry in _physical.entries) {
      final value = entry.value.text.trim();
      if (value.isEmpty) {
        continue;
      }
      lines.add({'line_number': entry.key, 'quantity': value});
    }
    if (lines.isEmpty || posted['id'] is! String || _sourceId == null) {
      return;
    }
    try {
      final saved = await widget.sales.command(
        widget.token,
        widget.companyId,
        'physical-returns',
        {
          'correction_id': posted['id'],
          'invoice_id': _sourceId,
          'lines': lines,
        },
      );
      if (!mounted) {
        return;
      }
      setState(
        () => _notice = '${_notice ?? ''} ${saved['note'] ?? ''}'.trim(),
      );
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(
        () => _error =
            'The credit note posted. The physical return was not saved. ${error.message}',
      );
    }
  }

  Future<void> _refund() async {
    final posted = _posted;
    final cash = _cashAccountId;
    final party = _source?['organization_id'];
    if (posted == null || cash == null || party is! String) {
      setState(
        () => _error = 'Choose the cash or bank account that pays the refund.',
      );
      return;
    }
    final action = widget.customer
        ? 'post_customer_refund'
        : 'post_supplier_refund';
    _refundAttempt ??= OperationAttempt(
      companyId: widget.companyId,
      action: action,
      verticalId: widget.sales.scope.verticalId,
    );
    final fingerprint = operationFingerprint(
      [
        posted['id'],
        party,
        cash,
        _date.text.trim(),
        _refundAmount.text.trim(),
      ].join('\u0001'),
    );
    if (!_refundAttempt!.prepare(fingerprint)) {
      setState(() {
        _uncertain = true;
        _error = 'Check the previous refund before changing these values.';
      });
      return;
    }
    _refundAttempt!.uncertain = true;
    await _operations.save(_refundAttempt!);
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final refund = await widget.sales.command(
        widget.token,
        widget.companyId,
        _refundPath,
        {
          'idempotency_key': _refundAttempt!.key,
          'organization_id': party,
          'refund_date': _date.text,
          'cash_account_id': cash,
          'reference': '',
          'description': 'Refund of ${posted['document_number']}',
          'applications': [
            {
              'correction_id': posted['id'],
              'advance_id': null,
              'amount': plainAmount(_refundAmount.text),
            },
          ],
        },
      );
      _refundAttempt!.succeed();
      await _operations.clear(widget.companyId, action);
      _refundAttempt = null;
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _uncertain = false;
        _notice =
            '${refund['document_number']} paid ${refund['amount']}. Revenue and cost were not changed again.';
      });
    } on LedgerException catch (error) {
      _refundAttempt?.uncertain = error.uncertain;
      if (_refundAttempt != null) {
        await _operations.save(_refundAttempt!);
      }
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _uncertain = error.uncertain;
        _error = error.uncertain
            ? 'The refund result is being checked. ${error.message}'
            : error.message;
      });
    } catch (_) {
      _refundAttempt?.uncertain = true;
      if (_refundAttempt != null) {
        await _operations.save(_refundAttempt!);
      }
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _uncertain = true;
        _error = 'The refund result is being checked.';
      });
    }
  }

  Future<void> _pdf({bool print = false, bool share = false}) async {
    final posted = _posted;
    if (posted == null) {
      return;
    }
    final id = posted['id'];
    final number = posted['document_number'];
    if (id is! String || number is! String) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final bytes = await markedDocumentPdf(
        kind: _correctionPath,
        document: posted,
        companyName: '',
        ledger: widget.ledger,
        token: widget.token,
        companyId: widget.companyId,
        stampPng: _marks.stampBytes,
        signaturePng: _marks.signatureBytes,
      );
      final saved = share
          ? await sharePreparedPdf(
              filename: '$number.pdf',
              bytes: bytes,
              message: 'Please find $number attached.',
            )
          : print
          ? await openForPrint('$number.pdf', bytes)
          : await saveToDownloads('$number.pdf', bytes);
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

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const LinearProgressIndicator(minHeight: 2);
    }
    final source = _source;
    final lines = source?['lines'] as List<dynamic>? ?? const [];
    final posted = _posted;
    final lineFields = <Widget>[
      for (final line in lines)
        if (line is Map<String, dynamic> && line['line_number'] is int) ...[
          _gap(
            TextField(
              controller: _quantities[line['line_number'] as int],
              decoration: _field(
                'Credit ${_basis == 'quantity' ? 'quantity' : 'net'} for line ${line['line_number']}: ${line['description']}',
              ),
            ),
          ),
          if (widget.customer && _kind == 'credit' && _basis == 'quantity')
            _gap(
              TextField(
                controller: _physical[line['line_number'] as int],
                decoration: _field(
                  'Physical return quantity for line ${line['line_number']} (not the credit)',
                ),
              ),
            ),
        ],
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _gap(
          Text(
            widget.customer
                ? 'A credit note reduces the customer balance, sales, and output VAT. An additional charge increases them. A refund pays cash and does not change sales again.'
                : 'A supplier credit reduces the supplier balance, cost, and recoverable input VAT. An additional charge increases them. A supplier refund receives cash and does not change cost again.',
            style: ZoomType.muted,
          ),
        ),
        _gap(
          PartySearchField(
            key: ValueKey('correction-party-$_partyId'),
            ledger: widget.ledger,
            token: widget.token,
            companyId: widget.companyId,
            role: widget.customer ? 'customer' : 'supplier',
            label: widget.customer ? 'Customer' : 'Supplier',
            selectedId: _partyId,
            allowEmpty: true,
            emptySelectionLabel: widget.customer
                ? 'All customers'
                : 'All suppliers',
            enabled: !_busy,
            onSelected: (party) =>
                _choosePartyDocuments(party?['id'] as String?),
          ),
        ),
        _gap(
          DropdownButtonFormField<String>(
            key: ValueKey(
              'correction-source-$_partyId-${_documents.length}-${_source != null}',
            ),
            initialValue: _choices.any((row) => row['id'] == _sourceId)
                ? _sourceId
                : null,
            isExpanded: true,
            decoration: _field(
              widget.customer ? 'Posted invoice' : 'Posted bill',
            ),
            items: [
              for (final document in _choices)
                DropdownMenuItem(
                  value: document['id'] as String?,
                  child: Text(
                    '${document['document_number'] ?? document['supplier_document_number'] ?? 'Document'}  ${document['total'] ?? ''}',
                  ),
                ),
            ],
            onChanged: _busy ? null : _open,
          ),
        ),
        if (source != null) ...[
          _gap(
            DropdownButtonFormField<String>(
              initialValue: _kind,
              isExpanded: true,
              decoration: _field('Correction'),
              items: const [
                DropdownMenuItem(
                  value: 'credit',
                  child: Text('Credit — reduce the original charge'),
                ),
                DropdownMenuItem(
                  value: 'additional_charge',
                  child: Text('Additional charge — increase the balance'),
                ),
              ],
              onChanged: _busy
                  ? null
                  : (value) {
                      if (value != null) {
                        setState(() => _kind = value);
                      }
                    },
            ),
          ),
          _gap(
            DropdownButtonFormField<String>(
              initialValue: _basis,
              isExpanded: true,
              decoration: _field('Adjustment basis'),
              items: const [
                DropdownMenuItem(value: 'quantity', child: Text('Quantity')),
                DropdownMenuItem(value: 'amount', child: Text('Net amount')),
              ],
              onChanged: _busy
                  ? null
                  : (value) {
                      if (value != null) {
                        setState(() => _basis = value);
                      }
                    },
            ),
          ),
          _gap(
            AccountingDateField(controller: _date, label: 'Accounting date'),
          ),
          ...lineFields,
          if (widget.canWrite)
            _gap(
              Align(
                alignment: Alignment.centerLeft,
                child: ZoomPrimaryButton(
                  label: 'Post correction',
                  onPressed: _busy ? null : _post,
                ),
              ),
            ),
        ],
        if (posted != null) ...[
          _gap(Text('${posted['document_number']}  ${posted['total']}')),
          if (widget.customer && _sourceId != null)
            _gap(
              TextButton(
                onPressed: () =>
                    ZoomNav.maybeOf(context)
                        ?.open('invoices', ZoomOpenArgs(recordId: _sourceId)),
                child: Text(
                  'Open original invoice ${_source?['document_number'] ?? ''}',
                ),
              ),
            ),
          _gap(Text('${posted['meaning'] ?? ''}')),
          _gap(Text('Unapplied ${posted['unapplied'] ?? ''}')),
          _gap(
            DocumentMarkSelectors(
              key: ValueKey('correction-marks-${posted['id']}'),
              ledger: widget.ledger,
              token: widget.token,
              companyId: widget.companyId,
              sourceKind: _correctionPath,
              applyDefaults: true,
              enabled: !_busy,
              onChanged: (selection) => _marks = selection,
            ),
          ),
          _gap(
            const Text(
              'The stamp and signature are used for this PDF or print only. Credit and debit notes do not store this choice.',
              style: ZoomType.muted,
            ),
          ),
          _gap(
            ZoomButtonRow(
              children: [
                ZoomOutlineButton(
                  key: const Key('correction-pdf'),
                  label: 'Save PDF',
                  onPressed: _busy ? null : () => _pdf(),
                ),
                ZoomOutlineButton(
                  key: const Key('correction-print'),
                  label: 'Print',
                  onPressed: _busy ? null : () => _pdf(print: true),
                ),
                ZoomOutlineButton(
                  key: const Key('correction-share'),
                  label: 'WhatsApp / Share',
                  onPressed: _busy ? null : () => _pdf(share: true),
                ),
              ],
            ),
          ),
          if (widget.canWrite && posted['kind'] == 'credit') ...[
            _gap(
              DropdownButtonFormField<String>(
                initialValue: _cashAccountId,
                isExpanded: true,
                decoration: _field('Cash or bank account for a refund'),
                items: [
                  for (final account in _cash)
                    DropdownMenuItem(
                      value: account.id,
                      child: Text('${account.code} ${account.name}'),
                    ),
                ],
                onChanged: _busy
                    ? null
                    : (value) => setState(() => _cashAccountId = value),
              ),
            ),
            _gap(
              TextField(
                controller: _refundAmount,
                inputFormatters: amountInputFormatters,
                decoration: _field('Refund amount'),
              ),
            ),
            _gap(
              Align(
                alignment: Alignment.centerLeft,
                child: ZoomPrimaryButton(
                  label: widget.customer
                      ? 'Pay customer refund'
                      : 'Receive supplier refund',
                  onPressed: _busy ? null : _refund,
                ),
              ),
            ),
          ],
        ],
        if (_error != null) LedgerErrorText(_error),
        if (_uncertain)
          ZoomButtonRow(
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
        if (_notice != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(_notice!),
          ),
      ],
    );
  }

  Widget _gap(Widget child) {
    return Padding(padding: const EdgeInsets.only(bottom: 16), child: child);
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
    setState(() {
      for (final record in pending) {
        if (record.action ==
            (widget.customer
                ? 'post_customer_correction'
                : 'post_supplier_correction')) {
          _postAttempt = record;
        }
        if (record.action ==
            (widget.customer
                ? 'post_customer_refund'
                : 'post_supplier_refund')) {
          _refundAttempt = record;
        }
      }
      _uncertain =
          _postAttempt?.uncertain == true || _refundAttempt?.uncertain == true;
      if (_uncertain) {
        _error = 'A previous correction is still being checked.';
      }
    });
  }

  OperationAttempt? get _pendingAttempt {
    if (_postAttempt?.uncertain == true) {
      return _postAttempt;
    }
    if (_refundAttempt?.uncertain == true) {
      return _refundAttempt;
    }
    return null;
  }

  Future<void> _retryUncertain() async {
    if (_postAttempt?.uncertain == true) {
      await _post();
    } else if (_refundAttempt?.uncertain == true) {
      await _refund();
    }
  }

  Future<void> _checkStatus() async {
    final attempt = _pendingAttempt;
    if (attempt == null || attempt.key == null || _busy) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final status = await widget.sales.get(
        widget.token,
        'companies/${widget.companyId}/operations/${attempt.action}/${attempt.key}',
      );
      if (status['recorded'] == true) {
        final id = status['document_id'] as String?;
        final collection = attempt.action.contains('refund')
            ? _refundPath
            : _correctionPath;
        Map<String, dynamic>? document;
        if (id != null) {
          document = await widget.sales.document(
            widget.token,
            widget.companyId,
            collection,
            id,
          );
        }
        await _operations.clear(widget.companyId, attempt.action);
        if (!mounted) {
          return;
        }
        setState(() {
          if (attempt.action.contains('refund')) {
            _refundAttempt = null;
          } else {
            _postAttempt = null;
            _posted = document;
          }
          _busy = false;
          _uncertain = _pendingAttempt != null;
          _notice =
              'Recovered the original record ${status['document_number'] ?? ''}.';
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
        _error = error.message;
      });
    }
  }

  Future<void> _startFresh() async {
    final attempt = _pendingAttempt;
    if (attempt != null) {
      await _checkStatus();
      if (_pendingAttempt != null || _notice?.startsWith('Recovered') == true) {
        return;
      }
    }
    for (final action in [
      widget.customer ? 'post_customer_correction' : 'post_supplier_correction',
      widget.customer ? 'post_customer_refund' : 'post_supplier_refund',
    ]) {
      await _operations.clear(widget.companyId, action);
    }
    if (!mounted) {
      return;
    }
    setState(() {
      _postAttempt = null;
      _refundAttempt = null;
      _uncertain = false;
      _notice = 'Starting a new transaction.';
    });
  }
}

class CreditNoteList extends StatefulWidget {
  const CreditNoteList({
    required this.sales,
    required this.token,
    required this.companyId,
    super.key,
  });

  final SalesApi sales;
  final String token;
  final String companyId;

  @override
  State<CreditNoteList> createState() => _CreditNoteListState();
}

class _CreditNoteListState extends State<CreditNoteList> {
  List<Map<String, dynamic>> _rows = const [];
  String? _error;
  var _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final payload = await widget.sales.get(
        widget.token,
        'companies/${widget.companyId}/customer-corrections',
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _rows = [
          for (final row
              in payload['corrections'] as List<dynamic>? ?? const [])
            if (row is Map<String, dynamic>) row,
        ];
        _loading = false;
      });
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _error = error.message;
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return ZoomListView<Map<String, dynamic>>(
      key: const Key('credit-notes'),
      columns: [
        ZoomColumn(
          id: 'number',
          label: 'Number',
          text: (row) => '${row['document_number'] ?? ''}',
          width: 140,
        ),
        ZoomColumn(
          id: 'party',
          label: 'Party',
          text: (row) => '${row['party_name'] ?? ''}',
          width: 220,
          flex: 2,
        ),
        ZoomColumn(
          id: 'date',
          label: 'Date',
          text: (row) => '${row['correction_date'] ?? ''}',
          width: 120,
        ),
        ZoomColumn(
          id: 'total',
          label: 'Total',
          text: (row) => '${row['total'] ?? ''}',
          numeric: true,
          width: 120,
        ),
      ],
      rows: _rows,
      loading: _loading,
      error: _error,
      empty: 'No credit notes yet.',
    );
  }
}
