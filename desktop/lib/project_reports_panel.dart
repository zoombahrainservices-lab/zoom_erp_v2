import 'package:flutter/material.dart';

import 'date_fields.dart';
import 'document_images.dart';
import 'field_error.dart';
import 'jobs_api.dart';
import 'ledger_api.dart';
import 'local_files.dart';
import 'project_reports_export.dart';
import 'proof_pdf_view.dart';
import 'zoom_design.dart';

const _fullProject = 'Full project';
const _customPeriod = 'Custom period';

/// Dates carried from All Projects Summary into one project's financial report.
class ProjectReportRequest {
  const ProjectReportRequest({this.from, required this.to});

  final String? from;
  final String to;
}

/// The Reports tab of a project. Nothing is requested until a View, Preview
/// or Download button is pressed; the server works out every figure.
class ProjectReportsPanel extends StatefulWidget {
  const ProjectReportsPanel({
    required this.jobs,
    required this.ledger,
    required this.token,
    required this.companyId,
    required this.jobId,
    required this.costsVisible,
    this.initialFrom,
    this.initialTo,
    this.autoView = false,
    this.saveFile = saveToDownloads,
    this.pdfView = pdfProofView,
    super.key,
  });

  final JobsApi jobs;
  final LedgerApi? ledger;
  final String token;
  final String companyId;
  final String jobId;
  final bool costsVisible;

  /// When set together with [autoView], opening the tab loads the internal
  /// financial report for these dates. A normal visit leaves both unset.
  final String? initialFrom;
  final String? initialTo;
  final bool autoView;
  final Future<String> Function(String filename, List<int> bytes) saveFile;
  final Widget Function(List<int> bytes, {String sourceName}) pdfView;

  @override
  State<ProjectReportsPanel> createState() => _ProjectReportsPanelState();
}

class _ProjectReportsPanelState extends State<ProjectReportsPanel> {
  late var _basis = widget.initialFrom == null ? _fullProject : _customPeriod;
  late final _from = TextEditingController(text: widget.initialFrom ?? '');
  late final _to = TextEditingController(
    text: (widget.initialTo == null || widget.initialTo!.isEmpty)
        ? dateToApi(DateTime.now())
        : widget.initialTo!,
  );
  String? _periodError;
  String? _error;
  String? _notice;
  var _busy = false;
  var _epoch = 0;

  Map<String, dynamic>? _internal;
  Map<String, dynamic>? _complete;
  List<Map<String, dynamic>> _documents = const [];
  final _pages = <String, List<Map<String, dynamic>>>{};

  List<Map<String, dynamic>>? _clients;
  String? _clientId;
  Map<String, dynamic>? _statement;

  @override
  void initState() {
    super.initState();
    if (widget.autoView && widget.costsVisible) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _viewInternal();
        }
      });
    }
  }

  @override
  void dispose() {
    _from.dispose();
    _to.dispose();
    super.dispose();
  }

  String? get _fromValue => _basis == _customPeriod ? _from.text.trim() : null;
  String get _toValue => _to.text.trim();

  bool _periodValid() {
    final error = _basis == _customPeriod
        ? validateReportRange(_from.text, _to.text)
        : validateReportRange('', _to.text, asOf: true);
    setState(() => _periodError = error);
    return error == null;
  }

  void _periodChanged() {
    _epoch += 1;
    setState(() {
      _internal = null;
      _complete = null;
      _documents = const [];
      _statement = null;
      _pages.clear();
      _periodError = null;
      _error = null;
      _notice = null;
      _busy = false;
    });
  }

  Future<T?> _run<T>(Future<T> Function() action) async {
    final epoch = _epoch;
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      final value = await action();
      if (!mounted || epoch != _epoch) {
        return null;
      }
      return value;
    } on LedgerException catch (error) {
      if (mounted && epoch == _epoch) {
        setState(() => _error = error.message);
      }
      return null;
    } catch (_) {
      if (mounted && epoch == _epoch) {
        setState(() => _error = 'The report could not be loaded.');
      }
      return null;
    } finally {
      if (mounted && epoch == _epoch) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _viewInternal() async {
    if (!_periodValid()) {
      return;
    }
    final report = await _run(
      () => widget.jobs.projectInternalReport(
        widget.token,
        widget.companyId,
        widget.jobId,
        from: _fromValue,
        to: _toValue,
      ),
    );
    if (report != null && mounted) {
      final sections = report['sections'] is Map
          ? report['sections'] as Map
          : const {};
      setState(() {
        _internal = report;
        _complete = null;
        _statement = null;
        _pages
          ..clear()
          ..addAll({
            for (final (section, _) in internalReportSections)
              section: JobsApi.rows(
                sections[section] is Map
                    ? (sections[section] as Map)['rows']
                    : null,
              ),
          });
      });
    }
  }

  Future<void> _moreRows(String section) async {
    final shown = _pages[section]?.length ?? 0;
    final page = await _run(
      () => widget.jobs.projectReportSection(
        widget.token,
        widget.companyId,
        widget.jobId,
        section,
        from: _fromValue,
        to: _toValue,
        offset: shown,
      ),
    );
    if (page != null && mounted) {
      setState(
        () => _pages[section] = [
          ...?_pages[section],
          ...JobsApi.rows(page['rows']),
        ],
      );
    }
  }

  Future<Map<String, dynamic>?> _fullInternal() => _run(
    () => widget.jobs.projectInternalReport(
      widget.token,
      widget.companyId,
      widget.jobId,
      from: _fromValue,
      to: _toValue,
      export: true,
    ),
  );

  Future<void> _save(String filename, List<int> bytes) async {
    final saved = await widget.saveFile(filename, bytes);
    if (mounted) {
      setState(() => _notice = saved);
    }
  }

  Future<(String, List<int>)?> _internalPdf() async {
    if (!_periodValid()) {
      return null;
    }
    final epoch = _epoch;
    final report = await _fullInternal();
    if (report == null || !mounted || epoch != _epoch) {
      return null;
    }
    final logo = await companyLogoPng(
      widget.ledger,
      widget.token,
      widget.companyId,
    );
    final bytes = await buildInternalReportPdf(report, logoPng: logo);
    if (!mounted || epoch != _epoch) {
      return null;
    }
    return (internalReportFilename(report, 'pdf'), bytes);
  }

  Future<void> _downloadInternalPdf() async {
    if (await _internalPdf() case (final filename, final bytes)) {
      await _save(filename, bytes);
    }
  }

  Future<void> _previewInternalPdf() async {
    if (await _internalPdf() case (final filename, final bytes)) {
      await _showPdf('Internal Project Financial Report', filename, bytes);
    }
  }

  Future<void> _showPdf(String title, String filename, List<int> bytes) async {
    if (!mounted) {
      return;
    }
    await showDialog<void>(
      context: context,
      builder: (dialogContext) {
        final height = MediaQuery.sizeOf(dialogContext).height;
        return Dialog(
          key: const Key('project-report-pdf-preview'),
          insetPadding: const EdgeInsets.all(24),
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
                Expanded(child: widget.pdfView(bytes, sourceName: filename)),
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
                      FilledButton(
                        key: const Key('project-report-pdf-download'),
                        onPressed: () {
                          Navigator.pop(dialogContext);
                          _save(filename, bytes);
                        },
                        child: const Text('Download PDF'),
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

  Future<Map<String, dynamic>?> _loadComplete({bool export = false}) {
    if (!_periodValid()) {
      return Future.value();
    }
    return _run(
      () => widget.jobs.completeProjectReport(
        widget.token,
        widget.companyId,
        widget.jobId,
        from: _fromValue,
        to: _toValue,
        export: export,
      ),
    );
  }

  Future<void> _viewComplete() async {
    final report = await _loadComplete();
    if (report != null && mounted) {
      final sections = report['sections'] is Map
          ? report['sections'] as Map
          : const {};
      setState(() {
        _complete = report;
        _documents = JobsApi.rows(
          report['documents'] is Map
              ? (report['documents'] as Map)['rows']
              : null,
        );
        _internal = null;
        _statement = null;
        _pages
          ..clear()
          ..addAll({
            for (final (section, _) in internalReportSections)
              section: JobsApi.rows(
                sections[section] is Map
                    ? (sections[section] as Map)['rows']
                    : null,
              ),
          });
      });
    }
  }

  Future<void> _moreDocuments() async {
    final page = await _run(
      () => widget.jobs.completeProjectReport(
        widget.token,
        widget.companyId,
        widget.jobId,
        from: _fromValue,
        to: _toValue,
        section: 'documents',
        offset: _documents.length,
      ),
    );
    if (page != null && mounted) {
      setState(() => _documents = [..._documents, ...JobsApi.rows(page['rows'])]);
    }
  }

  Future<void> _downloadComplete() async {
    final epoch = _epoch;
    final report = await _loadComplete(export: true);
    if (report == null || !mounted || epoch != _epoch) {
      return;
    }
    final logo = await companyLogoPng(
      widget.ledger,
      widget.token,
      widget.companyId,
    );
    final bytes = await buildCompleteReportPdf(report, logoPng: logo);
    if (!mounted || epoch != _epoch) {
      return;
    }
    await _save(completeReportFilename(report), bytes);
  }

  Future<void> _downloadInternalExcel() async {
    if (!_periodValid()) {
      return;
    }
    final epoch = _epoch;
    final report = await _fullInternal();
    if (report == null || !mounted || epoch != _epoch) {
      return;
    }
    await _save(
      internalReportFilename(report, 'xlsx'),
      buildInternalReportXlsx(report),
    );
  }

  /// Loads the project's clients once. Returns the chosen client, choosing the
  /// only one automatically; null asks staff to pick.
  Future<String?> _chosenClient() async {
    if (_clients == null) {
      final body = await _run(
        () => widget.jobs.projectClients(
          widget.token,
          widget.companyId,
          widget.jobId,
        ),
      );
      if (body == null || !mounted) {
        return null;
      }
      setState(() {
        _clients = JobsApi.rows(body['clients']);
        _clientId ??= body['default_organization_id'] as String?;
      });
    }
    if (_clients!.isEmpty) {
      setState(
        () => _error = 'This project has no client yet. Add the customer to the project or link an invoice first.',
      );
      return null;
    }
    if (_clientId == null) {
      setState(() => _error = 'Choose the client for this statement first.');
      return null;
    }
    if (_review(_clientId).isNotEmpty) {
      setState(
        () => _error =
            'This statement needs internal review before it can be issued.',
      );
      return null;
    }
    return _clientId;
  }

  List<Map<String, dynamic>> _review(String? clientId) {
    for (final client in _clients ?? const <Map<String, dynamic>>[]) {
      if (client['organization_id'] == clientId) {
        return JobsApi.rows(client['review']);
      }
    }
    return const [];
  }

  Future<Map<String, dynamic>?> _loadStatement() async {
    if (!_periodValid()) {
      return null;
    }
    final client = await _chosenClient();
    if (client == null) {
      return null;
    }
    return _run(
      () => widget.jobs.clientProjectStatement(
        widget.token,
        widget.companyId,
        widget.jobId,
        organizationId: client,
        from: _fromValue,
        to: _toValue,
      ),
    );
  }

  Future<void> _viewStatement() async {
    final statement = await _loadStatement();
    if (statement != null && mounted) {
      setState(() {
        _statement = statement;
        _internal = null;
        _complete = null;
      });
    }
  }

  Future<(String, List<int>)?> _statementPdf() async {
    final epoch = _epoch;
    final statement = await _loadStatement();
    if (statement == null || !mounted || epoch != _epoch) {
      return null;
    }
    final logo = await companyLogoPng(
      widget.ledger,
      widget.token,
      widget.companyId,
    );
    final bytes = await buildClientStatementPdf(statement, logoPng: logo);
    if (!mounted || epoch != _epoch) {
      return null;
    }
    return (clientStatementFilename(statement), bytes);
  }

  Future<void> _downloadStatement() async {
    if (await _statementPdf() case (final filename, final bytes)) {
      await _save(filename, bytes);
    }
  }

  Future<void> _previewStatement() async {
    if (await _statementPdf() case (final filename, final bytes)) {
      await _showPdf('Client Project Statement', filename, bytes);
    }
  }

  @override
  Widget build(BuildContext context) {
    final clients = _clients;
    final review = _review(_clientId);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 12,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.end,
          children: [
            ZoomChoiceBar(
              key: const Key('project-report-basis'),
              options: const [_fullProject, _customPeriod],
              selected: _basis,
              onSelected: _busy
                  ? null
                  : (option) {
                      _basis = option;
                      _periodChanged();
                    },
            ),
            if (_basis == _customPeriod)
              SizedBox(
                width: 180,
                child: AccountingDateField(
                  key: const Key('project-report-from'),
                  controller: _from,
                  label: 'From',
                  onEdited: _periodChanged,
                ),
              ),
            SizedBox(
              width: 180,
              child: AccountingDateField(
                key: const Key('project-report-to'),
                controller: _to,
                label: _basis == _customPeriod ? 'To' : 'Up to',
                onEdited: _periodChanged,
              ),
            ),
          ],
        ),
        FieldErrorText(_periodError),
        const SizedBox(height: 12),
        if (_error case final error?)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: ZoomNotice(
              error,
              key: const Key('project-report-error'),
              tone: ZoomTone.warning,
            ),
          ),
        if (_notice case final notice?)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: ZoomNotice(notice, key: const Key('project-report-saved')),
          ),
        if (widget.costsVisible)
          ZoomSection(
            title: 'Complete Project Report',
            note: 'One internal file: what happened, what was earned and spent, and what is still outstanding.',
            child: ZoomButtonRow(
              children: [
                ZoomPrimaryButton(
                  key: const Key('project-complete-view'),
                  label: 'View',
                  onPressed: _busy ? null : _viewComplete,
                ),
                ZoomOutlineButton(
                  key: const Key('project-complete-pdf'),
                  label: 'Download PDF',
                  onPressed: _busy ? null : _downloadComplete,
                ),
              ],
            ),
          ),
        if (widget.costsVisible) const SizedBox(height: 12),
        if (widget.costsVisible)
          ZoomSection(
            title: 'Internal Project Financial Report',
            note: 'Income, operating expenses, profit, capital purchases, cash and outstanding balances. Internal use only.',
            child: ZoomButtonRow(
              children: [
                ZoomPrimaryButton(
                  key: const Key('project-internal-view'),
                  label: 'View',
                  onPressed: _busy ? null : _viewInternal,
                ),
                ZoomOutlineButton(
                  key: const Key('project-internal-preview-pdf'),
                  label: 'Preview PDF',
                  onPressed: _busy ? null : _previewInternalPdf,
                ),
                ZoomOutlineButton(
                  key: const Key('project-internal-pdf'),
                  label: 'Download PDF',
                  onPressed: _busy ? null : _downloadInternalPdf,
                ),
                ZoomOutlineButton(
                  key: const Key('project-internal-excel'),
                  label: 'Download Excel',
                  onPressed: _busy ? null : _downloadInternalExcel,
                ),
              ],
            ),
          ),
        const SizedBox(height: 12),
        ZoomSection(
          title: 'Client Project Statement',
          note: 'What this client was charged and paid on this project. Downloading does not send it.',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (clients != null && clients.length > 1)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: DropdownButtonFormField<String>(
                    key: const Key('project-statement-client'),
                    initialValue: _clientId,
                    decoration: const InputDecoration(labelText: 'Client'),
                    items: [
                      for (final client in clients)
                        DropdownMenuItem(
                          value: client['organization_id'] as String,
                          child: Text('${client['name'] ?? ''}'),
                        ),
                    ],
                    onChanged: _busy
                        ? null
                        : (value) => setState(() {
                            _clientId = value;
                            _statement = null;
                            _error = null;
                          }),
                  ),
                )
              else if (clients != null && clients.length == 1)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text('Client: ${clients.first['name'] ?? ''}'),
                ),
              if (review.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: ZoomNotice(
                    'Needs internal review before issuing: ${[for (final issue in review) '${issue['document_number']} (${issue['reason']})'].join('; ')}',
                    key: const Key('project-statement-review'),
                    tone: ZoomTone.warning,
                  ),
                ),
              ZoomButtonRow(
                children: [
                  ZoomPrimaryButton(
                    key: const Key('project-statement-view'),
                    label: 'View',
                    onPressed: _busy ? null : _viewStatement,
                  ),
                  ZoomOutlineButton(
                    key: const Key('project-statement-preview-pdf'),
                    label: 'Preview PDF',
                    onPressed: _busy ? null : _previewStatement,
                  ),
                  ZoomOutlineButton(
                    key: const Key('project-statement-pdf'),
                    label: 'Download PDF',
                    onPressed: _busy ? null : _downloadStatement,
                  ),
                ],
              ),
            ],
          ),
        ),
        if (_busy)
          const Padding(
            padding: EdgeInsets.all(16),
            child: Center(child: CircularProgressIndicator()),
          ),
        if (_complete case final report?) ...[
          const SizedBox(height: 16),
          _completePreview(report),
        ],
        if (_internal case final report?) ...[
          const SizedBox(height: 16),
          _internalPreview(report),
        ],
        if (_statement case final statement?) ...[
          const SizedBox(height: 16),
          _statementPreview(statement),
        ],
      ],
    );
  }

  Widget _completePreview(Map<String, dynamic> report) {
    final profile = report['profile'] is Map ? report['profile'] as Map : const {};
    final period = report['period'] is Map ? report['period'] as Map : const {};
    final clients = JobsApi.rows(report['clients']);
    final history = JobsApi.rows(report['status_history']);
    final documentTotal = report['documents'] is Map
        ? ((report['documents'] as Map)['total_rows'] as num?)?.toInt() ??
              _documents.length
        : _documents.length;
    final names = [
      for (final client in clients) '${client['name'] ?? ''}',
    ].where((name) => name.isNotEmpty).join(', ');
    return Column(
      key: const Key('project-complete-preview'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ZoomSection(
          title: '${report['project'] is Map ? (report['project'] as Map)['code'] ?? '' : ''} · ${profile['status'] ?? ''}',
          note:
              'Clients: ${names.isEmpty ? 'none recorded' : names} · Created ${profile['created_on'] ?? 'not recorded'} · ${period['label'] ?? ''}',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (report['allocation_flag'] == true)
                const Padding(
                  padding: EdgeInsets.only(bottom: 8),
                  child: ZoomNotice(
                    'An allocation on this project needs internal review. The figures still follow the posted project rules.',
                    tone: ZoomTone.warning,
                  ),
                ),
              for (final (label, amount) in internalSummaryLines(report))
                ZoomAmountRow(
                  label,
                  amount,
                  strong: label == 'Operating profit',
                ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        ZoomSection(
          title: 'Milestones and status history',
          note: '${report['milestones_note'] ?? ''}',
          child: ZoomTable(
            headers: const ['Date', 'Event', 'Record'],
            rows: [
              for (final row in history)
                [
                  '${row['happened_on'] ?? ''}',
                  '${row['event_type'] ?? ''}'.replaceAll('_', ' '),
                  '${row['detail'] ?? ''}',
                ],
            ],
            empty: 'No milestones or status changes are recorded.',
          ),
        ),
        const SizedBox(height: 12),
        ZoomSection(
          title: 'Linked documents',
          note: 'Only documents you are allowed to see are listed.',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ZoomTable(
                headers: const [
                  'Date',
                  'Reference',
                  'Type',
                  'State',
                  'Party',
                  'Currency',
                ],
                rows: [
                  for (final row in _documents)
                    [
                      '${row['document_date'] ?? ''}',
                      '${row['document_number'] ?? ''}',
                      documentKindLabel('${row['document_kind'] ?? ''}'),
                      '${row['state'] ?? ''}',
                      '${row['party_name'] ?? ''}',
                      row['currency_code'] == null ||
                              row['currency_code'] == 'BHD'
                          ? 'BHD'
                          : '${row['currency_code']} ${row['foreign_total'] ?? ''}',
                    ],
                ],
                empty: 'No linked documents in this period.',
              ),
              if (_documents.length < documentTotal)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Row(
                    children: [
                      Text('Showing ${_documents.length} of $documentTotal'),
                      const SizedBox(width: 12),
                      ZoomOutlineButton(
                        key: const Key('project-complete-more-documents'),
                        label: 'Show more',
                        onPressed: _busy ? null : _moreDocuments,
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        for (final (section, title) in internalReportSections)
          _sectionTile(section, title, report, (report['sections'] as Map?)?[section]),
      ],
    );
  }

  Widget _internalPreview(Map<String, dynamic> report) {
    final period = report['period'] is Map ? report['period'] as Map : const {};
    final sections = report['sections'] is Map
        ? report['sections'] as Map
        : const {};
    final categories = JobsApi.rows(report['expense_categories']);
    return Column(
      key: const Key('project-internal-preview'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ZoomSection(
          title: 'Summary · ${period['label'] ?? ''}',
          note: '${reportScopeText(report)} · Amounts in BHD',
          child: Column(
            children: [
              if (report['allocation_flag'] == true)
                const Padding(
                  padding: EdgeInsets.only(bottom: 8),
                  child: ZoomNotice(
                    'An allocation on this project needs internal review. The figures still follow the posted project rules.',
                    tone: ZoomTone.warning,
                  ),
                ),
              for (final (label, amount) in internalSummaryLines(report))
                ZoomAmountRow(
                  label,
                  amount,
                  strong: label == 'Operating profit',
                ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        ZoomSection(
          title: 'Operating expenses by category',
          child: ZoomTable(
            headers: const ['Category', 'Lines', 'Amount (BHD)'],
            rows: [
              for (final row in categories)
                [
                  '${row['category'] ?? ''}',
                  '${row['lines'] ?? ''}',
                  '${row['amount'] ?? ''}',
                ],
            ],
            amountFrom: 1,
            empty: 'No operating expenses in this period.',
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Text(
            '${report['basis'] ?? ''}\n${report['project_note'] ?? ''}',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ),
        for (final (section, title) in internalReportSections)
          _sectionTile(section, title, report, sections[section]),
      ],
    );
  }

  Widget _sectionTile(
    String section,
    String title,
    Map<String, dynamic> report,
    Object? body,
  ) {
    final total = body is Map ? (body['total_rows'] as num?)?.toInt() ?? 0 : 0;
    final rows = _pages[section] ?? const [];
    return ExpansionTile(
      key: Key('project-internal-section-$section'),
      title: Text('$title · $total lines'),
      subtitle: Text(internalSectionTotal(section, report)),
      children: [
        ZoomTable(
          headers: internalSectionHeaders(section),
          rows: internalSectionRows(section, rows),
          amountFrom: internalSectionHeaders(section).length - 1,
          empty: 'No lines in this period.',
          fitWidth: true,
        ),
        if (rows.length < total)
          Padding(
            padding: const EdgeInsets.all(8),
            child: Row(
              children: [
                Text('Showing ${rows.length} of $total'),
                const SizedBox(width: 12),
                ZoomOutlineButton(
                  key: Key('project-internal-more-$section'),
                  label: 'Show more',
                  onPressed: _busy ? null : () => _moreRows(section),
                ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _statementPreview(Map<String, dynamic> statement) {
    final client = statement['client'] is Map
        ? statement['client'] as Map
        : const {};
    final project = statement['project'] is Map
        ? statement['project'] as Map
        : const {};
    final period = statement['period'] is Map
        ? statement['period'] as Map
        : const {};
    final issuer = statement['issuer'] is Map
        ? statement['issuer'] as Map
        : const {};
    final lines = JobsApi.rows(statement['lines']);
    return ZoomSection(
      key: const Key('project-statement-preview'),
      title: 'Client Project Statement · ${client['name'] ?? ''}',
      note:
          '${issuer['legal_name'] ?? ''} · Project ${project['code'] ?? ''} ${project['name'] ?? ''} · ${period['label'] ?? ''} · BHD',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ZoomAmountRow(
            'Opening balance',
            '${statement['opening_balance'] ?? ''}',
          ),
          ZoomTable(
            headers: const [
              'Date',
              'Reference',
              'Description',
              'Charge',
              'Credit / payment',
              'Balance',
            ],
            rows: [
              for (final line in lines)
                [
                  '${line['date'] ?? ''}',
                  '${line['reference'] ?? ''}',
                  line['original_currency'] == null
                      ? '${line['description'] ?? ''}'
                      : '${line['description'] ?? ''} (original ${line['original_currency']} ${line['original_amount']})',
                  '${line['charge'] ?? ''}',
                  '${line['credit'] ?? ''}',
                  '${line['balance'] ?? ''}',
                ],
            ],
            amountFrom: 3,
            empty: 'No movements in this period.',
            fitWidth: true,
          ),
          ZoomAmountRow('Charges', '${statement['total_charges'] ?? ''}'),
          ZoomAmountRow(
            'Credits and payments',
            '${statement['total_credits'] ?? ''}',
          ),
          ZoomAmountRow(
            '${statement['closing_label'] ?? 'Closing balance'}',
            '${statement['closing_amount'] ?? ''}',
            strong: true,
          ),
        ],
      ),
    );
  }
}
