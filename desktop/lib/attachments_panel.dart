import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import 'connection_screen.dart';
import 'file_drop.dart';
import 'local_files.dart';
import 'date_fields.dart';
import 'ledger_api.dart';
import 'ledger_page.dart';
import 'proof_pdf_view.dart';
import 'sales_api.dart';

class PickedProof {
  const PickedProof({required this.name, required this.bytes});

  final String name;
  final Uint8List bytes;
}

class AttachmentsPanel extends StatefulWidget {
  const AttachmentsPanel({
    required this.sales,
    required this.token,
    required this.companyId,
    required this.sourceKind,
    required this.sourceId,
    required this.canWrite,
    required this.canManage,
    this.customerId,
    this.receipts = const [],
    this.cashAccounts = const [],
    this.onPaymentRecorded,
    this.pickFile,
    this.previewBuilder,
    this.showUploader = true,
    super.key,
  });

  final SalesApi sales;
  final String token;
  final String companyId;
  final String sourceKind;
  final String sourceId;
  final bool canWrite;
  final bool canManage;
  final String? customerId;
  final List<Map<String, dynamic>> receipts;
  final List<LedgerAccount> cashAccounts;
  final Future<void> Function()? onPaymentRecorded;
  final Future<PickedProof?> Function()? pickFile;
  final Widget Function(Uint8List bytes, String contentType)? previewBuilder;
  final bool showUploader;

  @override
  State<AttachmentsPanel> createState() => _AttachmentsPanelState();
}

class _AttachmentsPanelState extends State<AttachmentsPanel> {
  final _description = TextEditingController();
  final _reviewNote = TextEditingController();
  final _paymentAmount = TextEditingController();
  final _paymentDate = TextEditingController();
  final _paymentReference = TextEditingController();
  String _category = 'supporting';
  String? _cashAccountId;
  String? _receiptId;
  List<Map<String, dynamic>> _rows = const [];
  String? _error;
  String? _notice;
  bool _busy = false;
  bool _cancel = false;
  int _sent = 0;
  int _total = 0;
  PickedProof? _pending;
  String? _paymentKey;

  bool get _invoice => widget.sourceKind == 'customer-invoices';

  bool get _assetRecord =>
      widget.sourceKind == 'assets' ||
      widget.sourceKind == 'asset-documents' ||
      widget.sourceKind == 'asset-maintenance';

  @override
  void initState() {
    super.initState();
    _paymentDate.text = dateToApi(DateTime.now());
    if (_invoice) {
      _category = 'payment_proof';
    } else if (_assetRecord) {
      _category = 'supporting';
    } else if (widget.sourceKind != 'customer-receipts') {
      _category = 'supplier_receipt';
    }
    _load();
  }

  @override
  void dispose() {
    _description.dispose();
    _reviewNote.dispose();
    _paymentAmount.dispose();
    _paymentDate.dispose();
    _paymentReference.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final rows = await widget.sales.attachments(
        widget.token,
        widget.companyId,
        widget.sourceKind,
        widget.sourceId,
      );
      if (!mounted) {
        return;
      }
      setState(() => _rows = rows);
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() => _error = error.message);
    }
  }

  Future<void> _upload({
    String? replacementId,
    PickedProof? replacement,
  }) async {
    final picked = replacement ?? await (widget.pickFile ?? _pickFile)();
    if (picked == null) {
      return;
    }
    setState(() {
      _busy = true;
      _cancel = false;
      _error = null;
      _notice = null;
      _pending = picked;
      _sent = 0;
      _total = picked.bytes.length;
    });
    try {
      final saved = await widget.sales.uploadAttachment(
        widget.token,
        widget.companyId,
        sourceKind: widget.sourceKind,
        sourceId: widget.sourceId,
        fileName: picked.name,
        bytes: picked.bytes,
        contentType: _contentType(picked.name),
        category: _category,
        description: _description.text,
        replacementId: replacementId,
        cancelled: () => _cancel,
        onProgress: (sent, total) {
          if (mounted) {
            setState(() {
              _sent = sent;
              _total = total;
            });
          }
        },
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _pending = null;
        _notice = saved['duplicate'] == true
            ? 'This file is already attached to this document.'
            : _assetRecord
            ? 'File saved on this record. No accounting entry was posted.'
            : 'Attachment saved. The invoice and the ledger were not changed.';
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

  Future<PickedProof?> _pickFile() async {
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

  Future<void> _preview(Map<String, dynamic> row) async {
    try {
      final bytes = await widget.sales.attachmentBytes(
        widget.token,
        widget.companyId,
        row['id'] as String,
        inline: true,
      );
      if (!mounted) {
        return;
      }
      final type = row['content_type'] as String? ?? '';
      final data = Uint8List.fromList(bytes);
      await showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(row['file_name'] as String? ?? 'Attachment'),
          content: SizedBox(
            width: (MediaQuery.sizeOf(context).width - 48)
                .clamp(160, 640)
                .toDouble(),
            height: (MediaQuery.sizeOf(context).height * 0.55)
                .clamp(160, 420)
                .toDouble(),
            child:
                widget.previewBuilder?.call(data, type) ??
                (type == 'application/pdf'
                    ? pdfProofView(data)
                    : InteractiveViewer(
                        minScale: 1,
                        maxScale: 4,
                        child: Image.memory(data, fit: BoxFit.contain),
                      )),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Close'),
            ),
          ],
        ),
      );
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
    }
  }

  Future<void> _download(Map<String, dynamic> row) async {
    try {
      final bytes = await widget.sales.attachmentBytes(
        widget.token,
        widget.companyId,
        row['id'] as String,
        inline: false,
      );
      final name = row['file_name'] as String? ?? 'attachment';
      final saved = await saveChosenCopy(name, bytes);
      if (saved == null || !mounted) {
        return;
      }
      setState(
        () => _notice = 'Saved a copy. The original file was not changed.',
      );
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
    }
  }

  Future<void> _command(
    String path,
    Map<String, Object?> body,
    String notice,
  ) async {
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      await widget.sales.command(widget.token, widget.companyId, path, body);
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _notice = notice;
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

  @override
  Widget build(BuildContext context) {
    if (!widget.showUploader &&
        _rows.isEmpty &&
        _error == null &&
        _notice == null) {
      return const SizedBox.shrink();
    }
    return Column(
      key: const Key('attachments-panel'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 16),
        const Text(
          'Attachments',
          style: TextStyle(
            color: zoomDarkBlue,
            fontSize: 18,
            fontWeight: FontWeight.w700,
          ),
        ),
        if (widget.showUploader)
          const Text(
            'Upload attachment stores this file on the open record. It does not import rows or create a transaction.',
          ),
        if (_invoice)
          const Text(
            'Payment proof is evidence only. It does not mark the invoice paid, create a receipt, or post a journal.',
          ),
        LedgerErrorText(_error),
        if (_notice != null) Text(_notice!),
        if (_busy && _total > 0)
          Text(
            'Uploading $_sent of $_total',
            key: const Key('attachment-progress'),
          ),
        if (_error != null && _pending != null)
          TextButton(
            key: const Key('attachment-retry'),
            onPressed: _busy ? null : () => _upload(replacement: _pending),
            child: const Text('Retry upload'),
          ),
        if (widget.canWrite && widget.showUploader) ...[
          DropdownButtonFormField<String>(
            key: const Key('attachment-category'),
            initialValue: _category,
            decoration: const InputDecoration(labelText: 'Category'),
            items: [
              if (_invoice)
                const DropdownMenuItem(
                  value: 'payment_proof',
                  child: Text('Payment proof'),
                ),
              if (!_invoice &&
                  !_assetRecord &&
                  widget.sourceKind != 'customer-receipts')
                const DropdownMenuItem(
                  value: 'supplier_receipt',
                  child: Text('Supplier receipt'),
                ),
              const DropdownMenuItem(
                value: 'supporting',
                child: Text('Supporting document'),
              ),
              const DropdownMenuItem(value: 'other', child: Text('Other')),
              if (_assetRecord)
                const DropdownMenuItem(value: 'photo', child: Text('Photo')),
            ],
            onChanged: _busy
                ? null
                : (value) => setState(() => _category = value ?? _category),
          ),
          TextField(
            controller: _description,
            decoration: const InputDecoration(labelText: 'Description'),
          ),
          ZoomFileDrop(
            enabled: !_busy,
            detail: 'Any document. A program is not stored.',
            onRejected: (message) => setState(() => _error = message),
            onFiles: (files) {
              final file = files.first;
              _upload(
                replacement: PickedProof(name: file.name, bytes: file.bytes),
              );
            },
            child: FilledButton(
              key: const Key('attach-document'),
              onPressed: _busy ? null : () => _upload(),
              style: ledgerButtonStyle(),
              child: const Text('Attach document'),
            ),
          ),
          TextButton(
            onPressed: _busy ? null : () => setState(() => _cancel = true),
            child: const Text('Cancel upload'),
          ),
        ],
        for (final row in _rows) _row(row),
      ],
    );
  }

  Widget _row(Map<String, dynamic> row) {
    final id = row['id'] as String;
    final available = row['availability'] == 'available';
    final proof = row['category'] == 'payment_proof';
    final linked = row['linked_receipt_number'] as String?;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 8),
        Text(row['file_name'] as String? ?? 'Attachment'),
        Text(
          '${_label(row['category'] as String?)}  ${_size(row['byte_size'])}  ${row['content_type'] ?? ''}  ${row['availability'] ?? ''}',
        ),
        Text('${row['created_at'] ?? ''}  ${row['uploader'] ?? 'Unknown'}'),
        if (row['description'] != null) Text(row['description'] as String),
        if (proof)
          Text(
            'Review ${row['review_status'] ?? ''}${row['review_note'] == null ? '' : '  ${row['review_note']}'}',
          ),
        if (linked != null) Text('Linked receipt $linked'),
        Wrap(
          spacing: 8,
          children: [
            TextButton(
              key: Key('preview-$id'),
              onPressed: () => _preview(row),
              child: const Text('Preview'),
            ),
            TextButton(
              onPressed: () => _download(row),
              child: const Text('Download'),
            ),
            if (widget.canWrite && row['storage_mode'] == 'database')
              TextButton(
                onPressed: _busy
                    ? null
                    : () => _command(
                        'attachments/$id/import-stored',
                        {},
                        'Stored copy moved into managed files. The original bytes stayed until the copy was checked.',
                      ),
                child: const Text('Copy into managed files'),
              ),
            if (widget.canManage && available) ...[
              TextButton(
                onPressed: _busy
                    ? null
                    : () => _command(
                        'attachments/$id/archive',
                        {},
                        'Attachment archived. The file is still recoverable.',
                      ),
                child: const Text('Archive'),
              ),
              ZoomFileDrop(
                enabled: !_busy,
                compact: true,
                onRejected: (message) => setState(() => _error = message),
                onFiles: (files) {
                  final file = files.first;
                  _upload(
                    replacementId: id,
                    replacement: PickedProof(name: file.name, bytes: file.bytes),
                  );
                },
                child: TextButton(
                  onPressed: _busy ? null : () => _upload(replacementId: id),
                  child: const Text('Replace'),
                ),
              ),
            ],
          ],
        ),
        if (widget.canWrite && proof && available) ...[
          TextField(
            controller: _reviewNote,
            decoration: const InputDecoration(labelText: 'Review note'),
          ),
          Wrap(
            spacing: 8,
            children: [
              TextButton(
                onPressed: _busy
                    ? null
                    : () => _command('attachments/$id/review', {
                        'decision': 'reviewed',
                        'note': _reviewNote.text.trim(),
                      }, 'Proof marked reviewed. No journal was posted.'),
                child: const Text('Mark reviewed'),
              ),
              TextButton(
                onPressed: _busy
                    ? null
                    : () => _command('attachments/$id/review', {
                        'decision': 'rejected',
                        'note': _reviewNote.text.trim(),
                      }, 'Proof marked rejected. No journal was posted.'),
                child: const Text('Reject'),
              ),
            ],
          ),
          if (linked == null) ...[
            _receiptMenu(),
            FilledButton(
              key: const Key('proof-link'),
              onPressed: _busy || _receiptId == null
                  ? null
                  : () => _command(
                      'attachments/$id/link',
                      {'receipt_id': _receiptId},
                      'Proof linked to the existing receipt. No second payment was posted.',
                    ),
              style: ledgerButtonStyle(),
              child: const Text('Link existing receipt'),
            ),
            TextField(
              key: const Key('proof-payment-amount'),
              controller: _paymentAmount,
              decoration: const InputDecoration(labelText: 'Payment amount'),
            ),
            AccountingDateField(
              controller: _paymentDate,
              label: 'Receipt date',
            ),
            TextField(
              controller: _paymentReference,
              decoration: const InputDecoration(labelText: 'Receipt reference'),
            ),
            _cashMenu(),
            FilledButton(
              key: const Key('record-payment'),
              onPressed: _busy ? null : () => _record(id),
              style: ledgerButtonStyle(),
              child: const Text('Record payment'),
            ),
          ],
        ],
      ],
    );
  }

  Future<void> _record(String attachmentId) async {
    _paymentKey ??= _key();
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      final saved = await widget.sales.command(
        widget.token,
        widget.companyId,
        'attachments/$attachmentId/record-payment',
        {
          'idempotency_key': _paymentKey,
          'receipt_date': _paymentDate.text.trim(),
          'cash_account_id': _cashAccountId,
          'amount': _paymentAmount.text.trim(),
          'reference': _paymentReference.text.trim(),
          'description': 'Payment recorded from proof',
          if (widget.customerId != null) 'organization_id': widget.customerId,
          'allocations': [
            {
              'invoice_id': widget.sourceId,
              'amount': _paymentAmount.text.trim(),
            },
          ],
        },
      );
      if (!mounted) {
        return;
      }
      final receipt = saved['receipt'];
      final number = receipt is Map ? receipt['document_number'] ?? '' : '';
      setState(() {
        _busy = false;
        _paymentKey = null;
        _notice =
            'Receipt $number posted through the existing receipt workflow.';
      });
      await _load();
      await widget.onPaymentRecorded?.call();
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

  Widget _receiptMenu() {
    final choices = widget.receipts.where((row) {
      final sameCustomer =
          widget.customerId == null ||
          row['organization_id'] == widget.customerId;
      return sameCustomer && row['state'] == 'posted';
    }).toList();
    if (choices.isEmpty) {
      return const Text('No posted receipt to link yet.');
    }
    return DropdownButtonFormField<String?>(
      key: const Key('proof-receipt'),
      initialValue: choices.any((row) => row['id'] == _receiptId)
          ? _receiptId
          : null,
      decoration: const InputDecoration(labelText: 'Existing receipt'),
      items: [
        const DropdownMenuItem(value: null, child: Text('Choose a receipt')),
        for (final receipt in choices)
          DropdownMenuItem(
            value: receipt['id'] as String,
            child: Text('${receipt['document_number']} ${receipt['amount']}'),
          ),
      ],
      onChanged: (value) => setState(() => _receiptId = value),
    );
  }

  Widget _cashMenu() {
    final accounts = widget.cashAccounts
        .where((account) => account.accountType == 'asset')
        .toList();
    if (accounts.isEmpty) {
      return const Text('No cash or bank account yet.');
    }
    return DropdownButtonFormField<String?>(
      initialValue: accounts.any((account) => account.id == _cashAccountId)
          ? _cashAccountId
          : null,
      decoration: const InputDecoration(labelText: 'Cash or bank account'),
      items: [
        const DropdownMenuItem(value: null, child: Text('Choose an account')),
        for (final account in accounts)
          DropdownMenuItem(
            value: account.id,
            child: Text('${account.code} ${account.name}'),
          ),
      ],
      onChanged: (value) => setState(() => _cashAccountId = value),
    );
  }

  String _key() {
    final random = Random.secure();
    return List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }
}

String _contentType(String name) => uploadContentType(name);

String _label(String? category) {
  return switch (category) {
    'payment_proof' => 'Payment proof',
    'supplier_receipt' => 'Supplier receipt',
    'photo' => 'Photo',
    'other' => 'Other',
    _ => 'Supporting document',
  };
}

String _size(Object? value) {
  final bytes = value is int ? value : int.tryParse('$value') ?? 0;
  if (bytes < 1024) {
    return '$bytes B';
  }
  if (bytes < 1024 * 1024) {
    return '${(bytes / 1024).toStringAsFixed(1)} KB';
  }
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}
