import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import 'amount_input.dart';
import 'date_fields.dart';
import 'money.dart';
import 'file_drop.dart';
import 'jobs_api.dart';
import 'ledger_api.dart';
import 'local_files.dart';
import 'ui/zoom_record_form.dart';
import 'zoom_design.dart';

/// Import Hub type id. The server catalogue does not include this type; the
/// hub adds it and reviews links here instead of starting an import session.
const projectAllocationImportType = 'project_allocations';

const allocationStatusLabels = {
  'ready_to_link': 'Ready to link',
  'needs_review': 'Needs review',
  'already_linked': 'Already linked',
  'no_match': 'No match',
};

const _allocationKinds = {
  'sales_invoice': 'Customer invoice',
  'supplier_bill': 'Supplier bill',
  'direct_expense': 'Expense',
};

String allocationStatusLabel(String? status) =>
    allocationStatusLabels[status] ?? (status ?? '');

/// Review proposed project links. Both the project page and Import Hub open
/// this widget. Preview never saves. Confirm sends only the links the user
/// accepted.
class ProjectAllocationImport extends StatefulWidget {
  const ProjectAllocationImport({
    required this.jobs,
    required this.token,
    required this.companyId,
    this.companyName,
    this.jobId,
    this.jobCode,
    this.jobName,
    this.customerId,
    this.customerName,
    this.invoiceId,
    this.canWrite = true,
    this.pickFiles,
    this.onConfirmed,
    super.key,
  });

  final JobsApi jobs;
  final String token;
  final String companyId;
  final String? companyName;

  /// Set when the project is already open. The widget then has no project picker.
  final String? jobId;
  final String? jobCode;
  final String? jobName;
  final String? customerId;
  final String? customerName;

  /// When the review was opened from an invoice, reload that invoice's
  /// project summary with the same call Project Summary already uses.
  final String? invoiceId;
  final bool canWrite;
  final Future<List<PickedLocalFile>> Function()? pickFiles;
  final Future<void> Function()? onConfirmed;

  @override
  State<ProjectAllocationImport> createState() => _ProjectAllocationImportState();
}

class _ProjectAllocationImportState extends State<ProjectAllocationImport> {
  final _pasted = TextEditingController();
  final _typedNumber = TextEditingController();
  final _typedDate = TextEditingController();
  final _typedAmount = TextEditingController();
  final _typedShare = TextEditingController();
  String _typedKind = 'sales_invoice';
  int _typedCount = 0;
  final Map<String, String> _typedKinds = {};
  final List<_AllocationRow> _rows = [];
  List<Map<String, dynamic>> _jobChoices = const [];
  String? _pickedJobId;
  Map<String, dynamic>? _jobDetail;
  Map<String, dynamic>? _invoiceSummary;
  bool _excludeDrafts = true;
  bool _busy = false;
  bool _confirming = false;
  bool _previewed = false;
  bool _previewWrote = false;
  String? _error;
  String? _notice;

  bool get _lockedJob => widget.jobId != null && widget.jobId!.isNotEmpty;

  String? get _jobId => _lockedJob ? widget.jobId : _pickedJobId;

  @override
  void initState() {
    super.initState();
    if (!_lockedJob) {
      _loadJobs();
    }
  }

  @override
  void dispose() {
    _pasted.dispose();
    _typedNumber.dispose();
    _typedDate.dispose();
    _typedAmount.dispose();
    _typedShare.dispose();
    for (final row in _rows) {
      row.dispose();
    }
    super.dispose();
  }

  Future<void> _loadJobs() async {
    try {
      final page = await widget.jobs.jobs(widget.token, widget.companyId);
      if (!mounted) {
        return;
      }
      setState(() => _jobChoices = JobsApi.rows(page['jobs']));
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
    }
  }

  Map<String, dynamic>? get _pickedJob {
    for (final job in _jobChoices) {
      if ('${job['id']}' == _pickedJobId) {
        return job;
      }
    }
    return null;
  }

  String get _companyLabel {
    final name = widget.companyName?.trim() ?? '';
    return name.isEmpty ? widget.companyId : name;
  }

  String get _projectLabel {
    if (_lockedJob) {
      final parts = [
        widget.jobCode?.trim() ?? '',
        widget.jobName?.trim() ?? '',
      ].where((part) => part.isNotEmpty);
      final label = parts.join(' · ');
      return label.isEmpty ? widget.jobId! : label;
    }
    final job = _pickedJob;
    if (job == null) {
      return '';
    }
    return '${job['code'] ?? ''} · ${job['name'] ?? ''}'.trim();
  }

  String get _customerLabel {
    if (_lockedJob) {
      final name = widget.customerName?.trim() ?? '';
      if (name.isNotEmpty) {
        return name;
      }
      return widget.customerId?.trim() ?? '';
    }
    return '${_pickedJob?['customer_name'] ?? ''}'.trim();
  }

  Future<void> _pickFiles() async {
    final picked = await (widget.pickFiles ?? pickImportFiles)();
    if (picked.isEmpty || !mounted) {
      return;
    }
    await _readFiles(picked);
  }

  Future<void> _readFiles(List<PickedLocalFile> files) async {
    final jobId = _jobId;
    if (jobId == null || files.isEmpty || _busy || _confirming) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    final links = <Map<String, dynamic>>[];
    var wrote = false;
    try {
      for (final file in files) {
        final body = await widget.jobs.previewAllocationImport(
          widget.token,
          widget.companyId,
          jobId,
          excludeDrafts: _excludeDrafts,
          fileName: file.name,
          fileBytes: file.bytes,
        );
        wrote = wrote || body['writes'] == true;
        links.addAll(JobsApi.rows(body['links']));
      }
      _installPreview(links, wrote: wrote, replace: true);
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = error.message;
        });
      }
    }
  }

  Future<void> _usePasted() async {
    final text = _pasted.text.replaceAll('\r\n', '\n').trim();
    if (text.isEmpty) {
      setState(
        () => _error = 'Paste the rows from Excel or Google Sheets first.',
      );
      return;
    }
    final csv = [
      for (final line in text.split('\n'))
        line.contains('\t')
            ? line.split('\t').map(_csvCell).join(',')
            : line,
    ].join('\n');
    await _readFiles([
      PickedLocalFile(
        name: 'google-sheet.csv',
        bytes: Uint8List.fromList(utf8.encode('$csv\n')),
      ),
    ]);
  }

  /// Matches one typed row (the old number, date and amount) against the
  /// documents already in Zoom. Like a file, it only previews.
  Future<void> _addTyped() async {
    final jobId = _jobId;
    if (jobId == null || _busy || _confirming) {
      return;
    }
    final number = _typedNumber.text.trim();
    final date = _typedDate.text.trim();
    final String amount;
    final String share;
    try {
      amount = plainAmount(_typedAmount.text);
      share = _typedShare.text.trim().isEmpty
          ? ''
          : plainAmount(_typedShare.text);
    } on MoneyException catch (error) {
      setState(() => _error = error.message);
      return;
    }
    if (number.isEmpty || date.isEmpty || amount.isEmpty) {
      setState(
        () => _error = 'Enter the old number, the date, and the amount.',
      );
      return;
    }
    _typedCount += 1;
    final id = 'typed-$_typedCount';
    _typedKinds[id] = _typedKind;
    final typed = <String, Object?>{
      'client_row_id': id,
      'locator': {'sheet': 'Typed', 'row': _typedCount, 'page': null},
      'document_kind': _typedKind,
      'source_reference': number,
      'source_number': '',
      'source_date': date,
      'source_currency': '',
      'source_amount': amount,
      'source_payee': '',
      'source_customer': '',
      'amount_role': share.isEmpty ? 'whole_document' : null,
      if (share.isNotEmpty) 'project_allocation': share,
    };
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      final body = await widget.jobs.previewAllocationImport(
        widget.token,
        widget.companyId,
        jobId,
        excludeDrafts: _excludeDrafts,
        rows: [for (final row in _rows) row.previewJson(), typed],
      );
      _installPreview(
        JobsApi.rows(body['links']),
        wrote: body['writes'] == true,
        replace: false,
      );
      _typedNumber.clear();
      _typedDate.clear();
      _typedAmount.clear();
      _typedShare.clear();
    } on LedgerException catch (error) {
      _typedKinds.remove(id);
      if (mounted) {
        setState(() {
          _busy = false;
          _error = error.message;
        });
      }
    } on MoneyException catch (error) {
      _typedKinds.remove(id);
      if (mounted) {
        setState(() {
          _busy = false;
          _error = error.message;
        });
      }
    }
  }

  Future<void> _repreview() async {
    final jobId = _jobId;
    if (jobId == null || _busy || _confirming) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final body = await widget.jobs.previewAllocationImport(
        widget.token,
        widget.companyId,
        jobId,
        excludeDrafts: _excludeDrafts,
        rows: [for (final row in _rows) row.previewJson()],
      );
      _installPreview(
        JobsApi.rows(body['links']),
        wrote: body['writes'] == true,
        replace: false,
      );
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = error.message;
        });
      }
    } on MoneyException catch (error) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = error.message;
        });
      }
    }
  }

  void _installPreview(
    List<Map<String, dynamic>> links, {
    required bool wrote,
    required bool replace,
  }) {
    if (!mounted) {
      return;
    }
    if (replace) {
      for (final row in _rows) {
        row.dispose();
      }
      _rows.clear();
    }
    final previous = {for (final row in _rows) row.clientRowId: row};
    final next = <_AllocationRow>[];
    for (var index = 0; index < links.length; index += 1) {
      final link = links[index];
      final id = '${link['client_row_id'] ?? 'row-${index + 1}'}';
      final existing = previous.remove(id);
      if (existing != null) {
        existing.applyServer(link);
        next.add(existing);
      } else {
        next.add(
          _AllocationRow(clientRowId: id, link: link)
            ..kindChoice = _typedKinds[id],
        );
      }
    }
    if (!replace) {
      for (final leftover in previous.values) {
        leftover.dispose();
      }
    }
    setState(() {
      _rows
        ..clear()
        ..addAll(next);
      _busy = false;
      _previewed = true;
      _previewWrote = wrote;
      _notice = wrote
          ? 'The preview reported a save. Nothing on this page was confirmed.'
          : 'Preview only. Nothing was saved.';
    });
  }

  List<_AllocationRow> get _confirmedRows => [
    for (final row in _rows)
      if (_include(row)) row,
  ];

  bool _include(_AllocationRow row) {
    final status = '${row.link['status']}';
    final reason = '${row.link['reason'] ?? ''}';
    if (status == 'already_linked') {
      return false;
    }
    if (_documentId(row) == null || _documentKind(row) == null) {
      return false;
    }
    if (status == 'no_match') {
      return row.explicitSelection && _linesReady(row);
    }
    if (status == 'ready_to_link') {
      return _linesReady(row);
    }
    if (status != 'needs_review') {
      return false;
    }
    if (reason == 'reference_conflict') {
      return row.explicitSelection && _linesReady(row);
    }
    if (reason == 'amount_role_required' && row.amountRoleChoice == null) {
      return false;
    }
    if (reason == 'share_not_specified' &&
        row.amountRoleChoice != 'whole_document') {
      return false;
    }
    if (reason == 'line_split_required' && row.chosenLineId == null) {
      return false;
    }
    if (reason == 'no_customer_attribution' && !row.explicitSelection) {
      return false;
    }
    if (reason == 'draft_excluded' ||
        reason == 'percent_not_exact' ||
        reason == 'project_has_no_client') {
      return false;
    }
    if (_needsReplace(row) && !row.replaceExisting) {
      return false;
    }
    if (row.amountRoleChoice == 'whole_document' ||
        reason == 'amount_role_required' ||
        reason == 'line_split_required' ||
        row.explicitSelection ||
        row.replaceExisting) {
      return _linesReady(row);
    }
    return false;
  }

  bool _needsReplace(_AllocationRow row) {
    if ('${row.link['status']}' != 'needs_review') {
      return false;
    }
    const specific = {
      'reference_conflict',
      'amount_role_required',
      'line_split_required',
      'no_customer_attribution',
      'draft_excluded',
      'percent_not_exact',
      'project_has_no_client',
    };
    if (specific.contains('${row.link['reason'] ?? ''}')) {
      return false;
    }
    if (row.link['shared'] == true) {
      return true;
    }
    for (final line in _candidateLines(row)) {
      if (JobsApi.rows(line['current_allocations']).isNotEmpty) {
        return true;
      }
    }
    return false;
  }

  bool _linesReady(_AllocationRow row) =>
      _mode(row) == 'whole_document' || _confirmLines(row).isNotEmpty;

  String _mode(_AllocationRow row) {
    final choice = row.amountRoleChoice;
    if (choice == 'whole_document') {
      return 'whole_document';
    }
    if (choice == 'project_allocation' || choice == 'document_total') {
      return 'lines';
    }
    final role = _source(row)['amount_role'];
    if (role == 'whole_document') {
      return 'whole_document';
    }
    if (role == 'project_allocation' || role == 'document_total') {
      return 'lines';
    }
    final partial = _candidateLines(row).any((line) {
      final percent = line['proposed_percent'];
      if (percent == null || '$percent'.isEmpty) {
        return false;
      }
      return num.tryParse('$percent') != 100;
    });
    if (partial) {
      return 'lines';
    }
    final share = _source(row)['project_allocation'];
    final amount = _source(row)['amount'];
    if (share != null && '$share'.isNotEmpty && '$share' != '$amount') {
      return 'lines';
    }
    return 'whole_document';
  }

  List<Map<String, Object?>> _confirmLines(_AllocationRow row) {
    if (_mode(row) == 'whole_document') {
      return const [];
    }
    final lines = _candidateLines(row);
    final reason = '${row.link['reason'] ?? ''}';
    Iterable<Map<String, dynamic>> chosen = lines;
    if (row.chosenLineId != null) {
      chosen = lines.where(
        (line) => '${line['source_line_id']}' == row.chosenLineId,
      );
    } else if (reason == 'line_split_required') {
      return const [];
    } else {
      final proposed = lines.where(
        (line) =>
            line['proposed_percent'] != null &&
            '${line['proposed_percent']}'.isNotEmpty,
      );
      if (proposed.isNotEmpty) {
        chosen = proposed;
      } else if (lines.length != 1) {
        return const [];
      }
    }
    final share = _shareAmount(row);
    final built = <Map<String, Object?>>[];
    for (final line in chosen) {
      final percent = _linePercent(row, line, share);
      if (percent == null) {
        continue;
      }
      built.add({
        'source_kind': '${line['source_kind'] ?? ''}',
        'source_line_id': '${line['source_line_id'] ?? ''}',
        'percent': percent,
      });
    }
    return built;
  }

  String? _linePercent(
    _AllocationRow row,
    Map<String, dynamic> line,
    String share,
  ) {
    final proposed = line['proposed_percent'];
    if (proposed != null && '$proposed'.isNotEmpty) {
      return '$proposed';
    }
    if (row.amountRoleChoice == 'document_total' &&
        _candidateLines(row).length == 1) {
      return '100';
    }
    final single =
        row.chosenLineId != null || _candidateLines(row).length == 1;
    if (!single) {
      return null;
    }
    return _exactPercent(share, '${line['base_amount'] ?? ''}');
  }

  Map<String, Object?> _confirmLink(_AllocationRow row) {
    final kind = _documentKind(row)!;
    final documentId = _documentId(row)!;
    final mode = _mode(row);
    final lines = _confirmLines(row);
    final percent = lines.isEmpty ? '100' : '${lines.first['percent']}';
    final idempotency = mode == 'whole_document'
        ? 'job:$_jobId:$kind:$documentId:whole_document:document:$percent'
        : 'job:$_jobId:$kind:$documentId:${lines.first['source_kind']}:${lines.first['source_line_id']}:$percent';
    return {
      'client_row_id': row.clientRowId,
      'idempotency_key': idempotency,
      'document_kind': kind,
      'document_id': documentId,
      'mode': mode,
      'replace_existing': row.replaceExisting,
      'lines': lines,
      if (row.amountRoleChoice != null) 'amount_role': row.amountRoleChoice,
    };
  }

  Future<void> _confirm() async {
    if (_confirming || _busy || !_previewed || !widget.canWrite) {
      return;
    }
    final jobId = _jobId;
    final ready = _confirmedRows;
    if (jobId == null || ready.isEmpty) {
      return;
    }
    final sentIds = ready.map((row) => row.clientRowId).toSet();
    final body = {
      'exclude_drafts': _excludeDrafts,
      'links': [for (final row in ready) _confirmLink(row)],
    };
    _confirming = true;
    setState(() {
      _error = null;
    });
    try {
      await widget.jobs.confirmAllocationImport(
        widget.token,
        widget.companyId,
        jobId,
        body,
      );
      if (!mounted) {
        return;
      }
      setState(() {
        for (final row in _rows.where((row) => sentIds.contains(row.clientRowId))) {
          row.dispose();
        }
        _rows.removeWhere((row) => sentIds.contains(row.clientRowId));
        _notice = ready.length == 1
            ? '1 link confirmed. Rows that still need a decision stay here.'
            : '${ready.length} links confirmed. Rows that still need a decision stay here.';
      });
      await _reloadSummary(jobId);
      if (widget.onConfirmed != null) {
        await widget.onConfirmed!();
      }
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
    } finally {
      _confirming = false;
      if (mounted) {
        setState(() {});
      }
    }
  }

  Future<void> _reloadSummary(String jobId) async {
    try {
      final detail = await widget.jobs.job(widget.token, widget.companyId, jobId);
      Map<String, dynamic>? invoice;
      final invoiceId = widget.invoiceId;
      if (invoiceId != null && invoiceId.isNotEmpty) {
        invoice = await widget.jobs.invoiceProjectSummary(
          widget.token,
          widget.companyId,
          invoiceId,
        );
      }
      if (!mounted) {
        return;
      }
      setState(() {
        _jobDetail = detail;
        _invoiceSummary = invoice;
      });
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
    }
  }

  Future<void> _chooseRole(_AllocationRow row, String role) async {
    row.amountRoleChoice = role;
    await _repreview();
  }

  Future<void> _findExisting(_AllocationRow row) async {
    final jobId = _jobId;
    if (jobId == null) {
      return;
    }
    final selected = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (context) => _FindExistingDialog(
        jobs: widget.jobs,
        token: widget.token,
        companyId: widget.companyId,
        jobId: jobId,
        initialKind: _documentKind(row) ?? _kindChoice(row),
      ),
    );
    if (selected == null || !mounted) {
      return;
    }
    setState(() {
      row.selectedCandidate = selected;
      row.explicitSelection = true;
    });
  }

  @override
  Widget build(BuildContext context) {
    final ready = _confirmedRows.length;
    final profit = _profit;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const ZoomNotice(
          'Match this file to invoices, bills, and expenses that already exist. Preview does not save. Confirm does not create an invoice, bill, expense, party, or journal.',
        ),
        const SizedBox(height: ZoomSpace.field),
        ZoomFieldGroup(
          title: 'Project',
          fields: [
            ZoomField.text(
              'Company',
              _companyLabel,
              key: const Key('allocation-company'),
            ),
            if (_lockedJob)
              ZoomField.text(
                'Project',
                _projectLabel,
                key: const Key('allocation-project'),
              )
            else
              ZoomField(
                'Project',
                KeyedSubtree(
                  key: const Key('allocation-project-picker'),
                  child: DropdownButtonFormField<String>(
                    key: ValueKey('allocation-project-value-$_pickedJobId'),
                    initialValue: _jobChoices.any(
                      (job) => '${job['id']}' == _pickedJobId,
                    )
                        ? _pickedJobId
                        : null,
                    isExpanded: true,
                    decoration: const InputDecoration(labelText: 'Project'),
                    items: [
                      for (final job in _jobChoices)
                        DropdownMenuItem(
                          value: '${job['id']}',
                          child: Text('${job['code'] ?? ''} · ${job['name'] ?? ''}'),
                        ),
                    ],
                    onChanged: _busy || _confirming
                        ? null
                        : (value) => setState(() {
                            _pickedJobId = value;
                            _clearRows();
                          }),
                  ),
                ),
              ),
            ZoomField.text(
              'Customer',
              _customerLabel.isEmpty ? '—' : _customerLabel,
              key: const Key('allocation-customer'),
            ),
          ],
        ),
        const SizedBox(height: 4),
        const Text(
          'The customer shown is this project\'s customer.',
          style: ZoomType.muted,
        ),
        if (_error != null) ...[
          const SizedBox(height: ZoomSpace.field),
          ZoomNotice(_error!, tone: ZoomTone.danger),
        ],
        if (_notice != null) ...[
          const SizedBox(height: ZoomSpace.field),
          ZoomNotice(
            _notice!,
            tone: _previewWrote ? ZoomTone.warning : ZoomTone.success,
          ),
        ],
        if (_jobId != null) ...[
          const SizedBox(height: ZoomSpace.section),
          _fileCard(),
          const SizedBox(height: ZoomSpace.section),
          _typedCard(),
          if (_rows.isNotEmpty) ...[
            const SizedBox(height: ZoomSpace.section),
            for (final row in _rows) ...[
              _rowCard(row),
              const SizedBox(height: ZoomSpace.field),
            ],
            if (widget.canWrite)
              ZoomPrimaryButton(
                key: const Key('allocation-confirm'),
                label: _confirming ? 'Confirming…' : 'Confirm ready rows',
                onPressed: _confirming || _busy || ready == 0 ? null : _confirm,
              ),
            if (!widget.canWrite)
              const ZoomNotice(
                'This role cannot confirm project links.',
                key: Key('allocation-confirm-hidden'),
              ),
          ],
          if (profit != null) ...[
            const SizedBox(height: ZoomSpace.section),
            ZoomFieldGroup(
              title: 'Job profit (posted, ex VAT)',
              fields: [
                ZoomField.text(
                  'Revenue',
                  'BHD ${profit['revenue'] ?? ''}',
                  key: const Key('allocation-revenue'),
                ),
                ZoomField.text(
                  'Cost',
                  'BHD ${profit['cost'] ?? ''}',
                  key: const Key('allocation-cost'),
                ),
                ZoomField.text(
                  'Job profit',
                  'BHD ${profit['margin'] ?? ''}',
                  key: const Key('allocation-job-profit'),
                ),
                ZoomField.text(
                  'Margin',
                  profit['margin_percent'] == null
                      ? '—'
                      : '${profit['margin_percent']}%',
                  key: const Key('allocation-margin'),
                ),
              ],
            ),
          ] else if (_jobDetail?['costs_visible'] == false)
            const Padding(
              padding: EdgeInsets.only(top: ZoomSpace.field),
              child: ZoomNotice(
                'Project costs and profit are not shown for your role.',
                key: Key('allocation-costs-hidden'),
              ),
            ),
        ],
      ],
    );
  }

  Map? get _profit {
    final jobProfit = _jobDetail?['profit'];
    if (jobProfit is Map) {
      return jobProfit;
    }
    final projects = _invoiceSummary?['projects'];
    if (projects is List && projects.isNotEmpty && projects.first is Map) {
      final profit = (projects.first as Map)['profit'];
      if (profit is Map) {
        return profit;
      }
    }
    return null;
  }

  void _clearRows() {
    for (final row in _rows) {
      row.dispose();
    }
    _rows.clear();
    _previewed = false;
    _jobDetail = null;
    _invoiceSummary = null;
  }

  Widget _fileCard() {
    return ZoomSection(
      title: 'File',
      note: 'Excel, CSV, a digital PDF, or a scan. Text and OCR are read, then checked here. Nothing is posted.',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Checkbox(
                key: const Key('allocation-exclude-drafts'),
                value: _excludeDrafts,
                onChanged: _busy || _confirming
                    ? null
                    : (value) => setState(() => _excludeDrafts = value ?? true),
              ),
              const Expanded(child: Text('Leave drafts out of profit')),
            ],
          ),
          ZoomFileDrop(
            enabled: !_busy && !_confirming,
            multiple: true,
            detail: 'Excel, CSV, PDF, a scan, or a photo. A program is not accepted.',
            onRejected: (message) => setState(() => _error = message),
            onFiles: _readFiles,
            child: ZoomOutlineButton(
              key: const Key('allocation-choose-file'),
              label: 'Choose file',
              onPressed: _busy || _confirming ? null : _pickFiles,
            ),
          ),
          const SizedBox(height: ZoomSpace.field),
          TextField(
            key: const Key('allocation-paste'),
            controller: _pasted,
            minLines: 2,
            maxLines: 6,
            enabled: !_busy && !_confirming,
            decoration: const InputDecoration(
              labelText: 'Paste from Excel or Google Sheets',
              helperText:
                  'Copy the rows, including the headings. Nothing is sent to Google.',
            ),
          ),
          Align(
            alignment: Alignment.centerLeft,
            child: ZoomOutlineButton(
              key: const Key('allocation-use-paste'),
              label: 'Use pasted rows',
              onPressed: _busy || _confirming ? null : _usePasted,
            ),
          ),
        ],
      ),
    );
  }

  Widget _typedCard() {
    final enabled = !_busy && !_confirming;
    return ZoomSection(
      title: 'Enter an old number',
      note: 'Type the old or external number, the date, and the amount. Zoom finds the matching invoice, bill, or expense already in the books. Nothing is created.',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          DropdownButtonFormField<String>(
            key: const Key('allocation-typed-kind'),
            initialValue: _typedKind,
            decoration: const InputDecoration(labelText: 'Kind'),
            items: [
              for (final entry in _allocationKinds.entries)
                DropdownMenuItem(value: entry.key, child: Text(entry.value)),
            ],
            onChanged: enabled
                ? (value) => setState(() => _typedKind = value ?? _typedKind)
                : null,
          ),
          TextField(
            key: const Key('allocation-typed-number'),
            controller: _typedNumber,
            enabled: enabled,
            decoration: const InputDecoration(
              labelText: 'Old number',
              helperText: 'The number printed on the old document.',
            ),
          ),
          AccountingDateField(
            key: const Key('allocation-typed-date'),
            controller: _typedDate,
            label: 'Date',
            enabled: enabled,
          ),
          TextField(
            key: const Key('allocation-typed-amount'),
            controller: _typedAmount,
            inputFormatters: amountInputFormatters,
            enabled: enabled,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: const InputDecoration(labelText: 'Document total'),
          ),
          TextField(
            key: const Key('allocation-typed-share'),
            controller: _typedShare,
            inputFormatters: amountInputFormatters,
            enabled: enabled,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: const InputDecoration(
              labelText: 'Amount for this project (optional)',
              helperText: 'Leave blank to put the whole document on this project.',
            ),
          ),
          const SizedBox(height: ZoomSpace.field),
          Align(
            alignment: Alignment.centerLeft,
            child: ZoomOutlineButton(
              key: const Key('allocation-typed-find'),
              label: 'Find and match',
              onPressed: enabled ? _addTyped : null,
            ),
          ),
        ],
      ),
    );
  }

  Widget _rowCard(_AllocationRow row) {
    final status = '${row.link['status']}';
    final reason = '${row.link['reason'] ?? ''}';
    final source = _source(row);
    final candidate = _shownCandidate(row);
    final id = row.clientRowId;
    final share = _shareLabel(row);
    final total = _documentTotal(row);
    return Container(
      key: Key('allocation-row-$id'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: ZoomColors.surface,
        border: Border.all(color: ZoomColors.line),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              ZoomStatusTag(
                allocationStatusLabel(status),
                key: Key('allocation-status-$id'),
                tone: switch (status) {
                  'ready_to_link' => ZoomTone.success,
                  'needs_review' => ZoomTone.warning,
                  'already_linked' => ZoomTone.info,
                  _ => ZoomTone.neutral,
                },
              ),
              Text(
                _locator(source),
                key: Key('allocation-locator-$id'),
                style: ZoomType.muted,
              ),
            ],
          ),
          if (status == 'already_linked') ...[
            const SizedBox(height: 8),
            const Text(
              'Already linked. This is not a new change.',
              style: ZoomType.muted,
            ),
          ],
          if (reason == 'reference_conflict') ...[
            const SizedBox(height: 8),
            ZoomNotice(
              'The file and the existing document disagree. Zoom will not switch to a different document.',
              key: Key('allocation-conflict-$id'),
              tone: ZoomTone.warning,
            ),
          ],
          const SizedBox(height: 8),
          ZoomTwoColumns(
            left: ZoomFieldGroup(
              key: Key('allocation-source-$id'),
              title: 'File',
              fields: [
                ZoomField.text('Reference', _dash(row.reference.text)),
                ZoomField.text('Number', _dash(row.number.text)),
                ZoomField.text(
                  'Date',
                  _dash(row.date.text),
                  key: Key('allocation-file-date-$id'),
                ),
                ZoomField.text('Currency', _dash('${source['currency'] ?? ''}')),
                ZoomField.text(
                  'Amount',
                  _dash(row.amount.text),
                  key: Key('allocation-file-amount-$id'),
                ),
                ZoomField.text(
                  'Project allocation',
                  share.isEmpty ? '—' : share,
                  key: Key('allocation-share-$id'),
                ),
                ZoomField.text('Payee', _dash(row.payee.text)),
                ZoomField.text('Customer', _dash(row.customer.text)),
              ],
            ),
            right: ZoomFieldGroup(
              key: Key('allocation-candidate-$id'),
              title: 'In Zoom',
              fields: [
                ZoomField.text(
                  'Document',
                  _dash('${candidate?['document_number'] ?? ''}'),
                ),
                ZoomField.text(
                  'Date',
                  _dash('${candidate?['date'] ?? ''}'),
                  key: Key('allocation-zoom-date-$id'),
                ),
                ZoomField.text('Payee', _party(candidate, payee: true)),
                ZoomField.text(
                  'Amount',
                  _dash(total),
                  key: Key('allocation-total-$id'),
                ),
                ZoomField.text(
                  'Customer',
                  _party(candidate, payee: false),
                  key: Key('allocation-candidate-customer-$id'),
                ),
                ZoomField.text('Document total', _dash(total)),
                ZoomField.text('Remaining', _remaining(row)),
              ],
            ),
          ),
          if (_currentAllocations(row).isNotEmpty) ...[
            const SizedBox(height: 8),
            Text('Current project allocations', style: ZoomType.sectionTitle),
            for (final alloc in _currentAllocations(row))
              Text(
                '${alloc['job_code'] ?? ''} · ${alloc['percent']}% · ${alloc['amount']}',
                key: Key(
                  'allocation-current-$id-${alloc['job_id'] ?? alloc['job_code']}',
                ),
              ),
          ],
          if (reason != 'line_split_required' && _proposedLines(row).isNotEmpty) ...[
            const SizedBox(height: 8),
            const Text('Lines receiving this allocation'),
            for (final line in _proposedLines(row))
              Text(
                'Line ${line['line_number'] ?? ''} · ${line['proposed_percent']}% · ${line['proposed_amount']} of $total',
                key: Key('allocation-proposed-$id-${line['source_line_id']}'),
              ),
          ],
          if (reason == 'amount_role_required' || reason == 'share_not_specified') ...[
            const SizedBox(height: 8),
            const Text(
              'Say what the single amount means before this row can be confirmed.',
            ),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                ZoomOutlineButton(
                  key: Key('allocation-role-total-$id'),
                  label: 'Document total',
                  onPressed: _busy || _confirming
                      ? null
                      : () => _chooseRole(row, 'document_total'),
                ),
                ZoomOutlineButton(
                  key: Key('allocation-role-share-$id'),
                  label: 'Project allocation amount',
                  onPressed: _busy || _confirming
                      ? null
                      : () => _chooseRole(row, 'project_allocation'),
                ),
                ZoomOutlineButton(
                  key: Key('allocation-role-whole-$id'),
                  label: 'Allocate whole document',
                  onPressed: _busy || _confirming
                      ? null
                      : () => _chooseRole(row, 'whole_document'),
                ),
              ],
            ),
            if (row.amountRoleChoice != null)
              Text(
                'Amount role: ${_roleLabel(row.amountRoleChoice!)}',
                key: Key('allocation-role-chosen-$id'),
              ),
          ],
          if (reason == 'line_split_required') ...[
            const SizedBox(height: 8),
            const Text(
              'Choose the line that receives this amount. The amount is not split.',
            ),
            for (final line in _candidateLines(row))
              ZoomOutlineButton(
                key: Key('allocation-line-$id-${line['source_line_id']}'),
                label: row.chosenLineId == '${line['source_line_id']}'
                    ? 'Selected line ${line['line_number'] ?? ''} · ${line['description'] ?? ''} · ${line['base_amount'] ?? ''}'
                    : 'Line ${line['line_number'] ?? ''} · ${line['description'] ?? ''} · ${line['base_amount'] ?? ''}',
                onPressed: _busy || _confirming
                    ? null
                    : () => setState(() {
                        row.chosenLineId = '${line['source_line_id']}';
                      }),
              ),
          ],
          if (_needsReplace(row))
            Row(
              children: [
                Checkbox(
                  key: Key('allocation-replace-$id'),
                  value: row.replaceExisting,
                  onChanged: _busy || _confirming
                      ? null
                      : (value) =>
                            setState(() => row.replaceExisting = value ?? false),
                ),
                const Expanded(
                  child: Text(
                    'Replace the existing allocation. The current share stays until you confirm this replacement.',
                  ),
                ),
              ],
            ),
          if (reason == 'date_amount_only' && candidate != null)
            Align(
              alignment: Alignment.centerLeft,
              child: ZoomOutlineButton(
                key: Key('allocation-use-$id'),
                label: 'Use this document',
                onPressed: _busy || _confirming
                    ? null
                    : () => setState(() {
                        row.selectedCandidate = candidate;
                        row.explicitSelection = true;
                      }),
              ),
            ),
          if (reason == 'reference_conflict' ||
              reason == 'no_customer_attribution' ||
              reason == 'select_document' ||
              reason == 'date_amount_only' ||
              status == 'no_match') ...[
            const SizedBox(height: 8),
            ZoomOutlineButton(
              key: Key('allocation-find-$id'),
              label: 'Find existing cost',
              onPressed: _busy || _confirming ? null : () => _findExisting(row),
            ),
          ],
          if (reason == 'no_customer_attribution' ||
              (row.explicitSelection && _customerBlank(candidate)))
            const Padding(
              padding: EdgeInsets.only(top: 8),
              child: Text(
                'Customer is blank on this document. Choosing it does not save the project customer onto the document.',
                style: ZoomType.muted,
              ),
            ),
          if (status == 'no_match') ...[
            const SizedBox(height: 8),
            TextField(
              key: Key('allocation-reference-$id'),
              controller: row.reference,
              keyboardType: TextInputType.text,
              decoration: const InputDecoration(labelText: 'Reference'),
              onSubmitted: (_) => _repreview(),
            ),
            TextField(
              key: Key('allocation-date-$id'),
              controller: row.date,
              keyboardType: TextInputType.text,
              decoration: const InputDecoration(labelText: 'Date'),
              onSubmitted: (_) => _repreview(),
            ),
            TextField(
              key: Key('allocation-amount-$id'),
              controller: row.amount,
              inputFormatters: amountInputFormatters,
              keyboardType: TextInputType.text,
              decoration: const InputDecoration(labelText: 'Amount'),
              onSubmitted: (_) => _repreview(),
            ),
            DropdownButtonFormField<String>(
              key: Key('allocation-kind-$id'),
              initialValue: _allocationKinds.containsKey(_kindChoice(row))
                  ? _kindChoice(row)
                  : null,
              decoration: const InputDecoration(labelText: 'Kind'),
              items: [
                for (final entry in _allocationKinds.entries)
                  DropdownMenuItem(value: entry.key, child: Text(entry.value)),
              ],
              onChanged: _busy || _confirming
                  ? null
                  : (value) {
                      row.kindChoice = value;
                      _repreview();
                    },
            ),
            Align(
              alignment: Alignment.centerLeft,
              child: ZoomOutlineButton(
                key: Key('allocation-recheck-$id'),
                label: 'Check this row',
                onPressed: _busy || _confirming ? null : _repreview,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _AllocationRow {
  _AllocationRow({required this.clientRowId, required this.link})
    : reference = TextEditingController(text: _sourceText(link, 'reference')),
      number = TextEditingController(
        text: _firstSourceText(link, const ['number', 'source_number']),
      ),
      date = TextEditingController(text: _sourceText(link, 'date')),
      amount = TextEditingController(text: _sourceText(link, 'amount')),
      payee = TextEditingController(text: _sourceText(link, 'payee')),
      customer = TextEditingController(text: _sourceText(link, 'customer'));

  final String clientRowId;
  Map<String, dynamic> link;
  final TextEditingController reference;
  final TextEditingController number;
  final TextEditingController date;
  final TextEditingController amount;
  final TextEditingController payee;
  final TextEditingController customer;
  String? amountRoleChoice;
  String? chosenLineId;
  String? kindChoice;
  bool replaceExisting = false;
  bool explicitSelection = false;
  Map<String, dynamic>? selectedCandidate;

  void applyServer(Map<String, dynamic> next) {
    link = next;
    _set(reference, _sourceText(next, 'reference'));
    final nextNumber = _firstSourceText(next, const ['number', 'source_number']);
    if (nextNumber.isNotEmpty) {
      _set(number, nextNumber);
    }
    _set(date, _sourceText(next, 'date'));
    _set(amount, _sourceText(next, 'amount'));
    _set(payee, _sourceText(next, 'payee'));
    _set(customer, _sourceText(next, 'customer'));
    final role = _sourceMap(next)['amount_role'];
    if (role is String && role.isNotEmpty) {
      amountRoleChoice = role;
    }
  }

  Map<String, Object?> previewJson() {
    final source = _sourceMap(link);
    final locator = source['locator'] is Map ? source['locator'] as Map : const {};
    final kind = kindChoice ?? source['document_kind'] ?? link['document_kind'];
    return {
      'client_row_id': clientRowId,
      'locator': {
        'sheet': locator['sheet'],
        'row': locator['row'],
        'page': locator['page'],
      },
      'document_kind': kind == null || '$kind'.isEmpty ? null : '$kind',
      'source_reference': reference.text,
      'source_number': number.text,
      'source_date': date.text,
      'source_currency': '${source['currency'] ?? ''}',
      'source_amount': plainAmount(amount.text),
      'source_payee': payee.text,
      'source_customer': customer.text,
      'amount_role': amountRoleChoice ?? source['amount_role'],
      if (source['project_allocation'] != null)
        'project_allocation': source['project_allocation'],
    };
  }

  void dispose() {
    reference.dispose();
    number.dispose();
    date.dispose();
    amount.dispose();
    payee.dispose();
    customer.dispose();
  }

  static void _set(TextEditingController controller, String value) {
    if (controller.text != value) {
      controller.text = value;
    }
  }
}

class _FindExistingDialog extends StatefulWidget {
  const _FindExistingDialog({
    required this.jobs,
    required this.token,
    required this.companyId,
    required this.jobId,
    this.initialKind,
  });

  final JobsApi jobs;
  final String token;
  final String companyId;
  final String jobId;
  final String? initialKind;

  @override
  State<_FindExistingDialog> createState() => _FindExistingDialogState();
}

class _FindExistingDialogState extends State<_FindExistingDialog> {
  final _query = TextEditingController();
  String? _kind;
  List<Map<String, dynamic>> _hits = const [];
  String? _error;
  var _busy = false;

  @override
  void initState() {
    super.initState();
    _kind = _allocationKinds.containsKey(widget.initialKind)
        ? widget.initialKind
        : null;
  }

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  Future<void> _search() async {
    if (_kind == null || _kind!.isEmpty) {
      setState(() => _error = 'Choose the document kind, then search.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final body = await widget.jobs.existingAllocationCosts(
        widget.token,
        widget.companyId,
        widget.jobId,
        kind: _kind,
        query: _query.text,
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _hits = _hitsOf(body);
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

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      key: const Key('allocation-find-dialog'),
      title: const Text('Find existing cost'),
      content: SizedBox(
        width: 520,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              'Choosing a document fills the link only. It does not change the payee or the customer.',
              style: ZoomType.body,
            ),
            const SizedBox(height: ZoomSpace.field),
            DropdownButtonFormField<String>(
              key: const Key('allocation-find-kind'),
              initialValue: _kind,
              decoration: const InputDecoration(labelText: 'Kind'),
              items: [
                for (final entry in _allocationKinds.entries)
                  DropdownMenuItem(value: entry.key, child: Text(entry.value)),
              ],
              onChanged: (value) => setState(() => _kind = value),
            ),
            TextField(
              key: const Key('allocation-find-query'),
              controller: _query,
              decoration: const InputDecoration(
                labelText: 'Number or reference',
              ),
              onSubmitted: (_) => _search(),
            ),
            const SizedBox(height: ZoomSpace.field),
            ZoomOutlineButton(
              key: const Key('allocation-find-search'),
              label: _busy ? 'Searching…' : 'Search',
              onPressed: _busy ? null : _search,
            ),
            if (_error != null) ...[
              const SizedBox(height: ZoomSpace.field),
              ZoomNotice(_error!, tone: ZoomTone.danger),
            ],
            if (_hits.isEmpty && !_busy)
              const Padding(
                padding: EdgeInsets.only(top: 8),
                child: Text('No document yet. Search to list matches.'),
              ),
            for (final hit in _hits)
              ListTile(
                key: Key('allocation-hit-${hit['document_id']}'),
                title: Text('${hit['document_number'] ?? ''}'),
                subtitle: Text(
                  'Payee ${_partyName(hit, payee: true)}. Customer ${_partyName(hit, payee: false)}.',
                ),
                onTap: () => Navigator.pop(context, hit),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Close'),
        ),
      ],
    );
  }
}

Map<String, dynamic> _source(Object row) {
  if (row is _AllocationRow) {
    return _sourceMap(row.link);
  }
  return const {};
}

Map<String, dynamic> _sourceMap(Map<String, dynamic> link) =>
    (link['source'] as Map?)?.cast<String, dynamic>() ?? const {};

String _sourceText(Map<String, dynamic> link, String key) {
  final value = _sourceMap(link)[key];
  return value == null ? '' : '$value';
}

String _firstSourceText(Map<String, dynamic> link, List<String> keys) {
  final source = _sourceMap(link);
  for (final key in keys) {
    final value = source[key];
    if (value != null && '$value'.isNotEmpty) {
      return '$value';
    }
  }
  return '';
}

List<Map<String, dynamic>> _candidateLines(_AllocationRow row) {
  final candidate = _shownCandidate(row);
  if (candidate == null) {
    return const [];
  }
  return JobsApi.rows(candidate['lines']);
}

Map<String, dynamic>? _shownCandidate(_AllocationRow row) {
  final selected = row.selectedCandidate;
  if (selected != null) {
    return selected;
  }
  final candidate = row.link['candidate'];
  if (candidate is Map<String, dynamic>) {
    return candidate;
  }
  if (candidate is Map) {
    return candidate.cast<String, dynamic>();
  }
  return null;
}

String? _documentId(_AllocationRow row) {
  final id = _shownCandidate(row)?['document_id'];
  if (id == null || '$id'.isEmpty) {
    return null;
  }
  return '$id';
}

String? _documentKind(_AllocationRow row) {
  final selected = row.kindChoice;
  if (selected != null && selected.isNotEmpty) {
    return selected;
  }
  final kind = _shownCandidate(row)?['document_kind'] ??
      _source(row)['document_kind'] ??
      row.link['document_kind'];
  if (kind == null || '$kind'.isEmpty) {
    return null;
  }
  return '$kind';
}

String? _kindChoice(_AllocationRow row) =>
    row.kindChoice ??
    _source(row)['document_kind']?.toString() ??
    row.link['document_kind']?.toString();

String _shareAmount(_AllocationRow row) {
  final source = _source(row);
  final share = source['project_allocation'];
  if (share != null && '$share'.isNotEmpty) {
    return '$share';
  }
  if (row.amountRoleChoice == 'project_allocation') {
    return row.amount.text;
  }
  return row.amount.text;
}

String _shareLabel(_AllocationRow row) {
  if ('${row.link['reason'] ?? ''}' == 'line_split_required') {
    final source = _source(row);
    final share = source['project_allocation'];
    if (share != null && '$share'.isNotEmpty) {
      return '$share';
    }
    return '';
  }
  final amounts = <String>[];
  for (final line in _candidateLines(row)) {
    final proposed = line['proposed_amount'];
    if (proposed != null && '$proposed'.isNotEmpty) {
      amounts.add('$proposed');
    }
  }
  if (amounts.isNotEmpty) {
    return amounts.join(', ');
  }
  final share = _source(row)['project_allocation'];
  if (share != null && '$share'.isNotEmpty && '$share' != row.amount.text) {
    return '$share';
  }
  return '';
}

List<Map<String, dynamic>> _proposedLines(_AllocationRow row) => [
  for (final line in _candidateLines(row))
    if (line['proposed_percent'] != null &&
        '${line['proposed_percent']}'.isNotEmpty &&
        line['proposed_amount'] != null)
      line,
];

String _documentTotal(_AllocationRow row) {
  final candidate = _shownCandidate(row);
  final total = candidate?['document_total'];
  if (total != null && '$total'.isNotEmpty) {
    return '$total';
  }
  return '';
}

String _remaining(_AllocationRow row) {
  final parts = <String>[];
  for (final line in _candidateLines(row)) {
    final remaining = line['remaining_amount'];
    if (remaining != null && '$remaining'.isNotEmpty) {
      parts.add('$remaining');
    }
  }
  return parts.isEmpty ? '' : parts.join(', ');
}

List<Map<String, dynamic>> _currentAllocations(_AllocationRow row) {
  final all = <Map<String, dynamic>>[];
  for (final line in _candidateLines(row)) {
    all.addAll(JobsApi.rows(line['current_allocations']));
  }
  return all;
}

String _party(Map<String, dynamic>? candidate, {required bool payee}) {
  if (candidate == null) {
    return '—';
  }
  return _partyName(candidate, payee: payee);
}

String _partyName(Map<String, dynamic> candidate, {required bool payee}) {
  final value = payee
      ? candidate['payee_name'] ?? candidate['payee']
      : candidate['customer_name'] ?? candidate['customer'];
  final text = value == null ? '' : '$value'.trim();
  if (!payee &&
      (text.isEmpty || candidate['customer_organization_id'] == null) &&
      (candidate['customer_name'] == null ||
          '$candidate'.contains('customer_name'))) {
    if (candidate['customer_organization_id'] == null &&
        (candidate['customer_name'] == null ||
            '${candidate['customer_name']}'.trim().isEmpty)) {
      return 'Blank';
    }
  }
  return text.isEmpty ? '—' : text;
}

bool _customerBlank(Map<String, dynamic>? candidate) {
  if (candidate == null) {
    return false;
  }
  if (candidate['customer_organization_id'] != null) {
    return false;
  }
  final name = candidate['customer_name'];
  return name == null || '$name'.trim().isEmpty;
}

String _locator(Map<String, dynamic> source) {
  final locator = source['locator'];
  if (locator is! Map) {
    return '';
  }
  final parts = <String>[];
  final sheet = locator['sheet'];
  final row = locator['row'];
  final page = locator['page'];
  if (sheet != null && '$sheet'.isNotEmpty) {
    parts.add('$sheet');
  }
  if (row != null && '$row'.isNotEmpty) {
    parts.add('Row $row');
  }
  if (page != null && '$page'.isNotEmpty) {
    parts.add('Page $page');
  }
  return parts.join(' · ');
}

String _dash(String value) => value.trim().isEmpty ? '—' : value;

String _roleLabel(String role) => switch (role) {
  'document_total' => 'Document total',
  'project_allocation' => 'Project allocation amount',
  'whole_document' => 'Allocate whole document',
  _ => role,
};

String? _exactPercent(String share, String base) {
  final amount = num.tryParse(share.trim());
  final line = num.tryParse(base.trim());
  if (amount == null || line == null || line == 0) {
    return null;
  }
  final raw = amount * 100 / line;
  final scaled = (raw * 10000).round() / 10000;
  if ((scaled - raw).abs() > 0.0000001) {
    return null;
  }
  var text = scaled.toStringAsFixed(4);
  text = text.replaceFirst(RegExp(r'0+$'), '');
  text = text.replaceFirst(RegExp(r'\.$'), '');
  return text;
}

List<Map<String, dynamic>> _hitsOf(Map<String, dynamic> body) {
  for (final key in ['hits', 'documents', 'candidates', 'results']) {
    if (body[key] is List) {
      return JobsApi.rows(body[key]);
    }
  }
  return const [];
}

String _csvCell(String value) {
  if (value.contains(',') ||
      value.contains('"') ||
      value.contains('\n') ||
      value.contains('\r')) {
    return '"${value.replaceAll('"', '""')}"';
  }
  return value;
}
