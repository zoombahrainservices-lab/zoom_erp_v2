import 'package:flutter/material.dart';

import 'jobs_api.dart';
import 'jobs_screen.dart';
import 'project_allocation_import.dart';
import 'project_reports_panel.dart';
import 'project_window_bar.dart';
import 'report_chart.dart';
import 'ledger_api.dart';
import 'record_api.dart';
import 'shell/zoom_nav.dart';
import 'ui/list_memory.dart';
import 'ui/record_panel.dart';
import 'ui/zoom_control_panel.dart';
import 'ui/zoom_list_view.dart';
import 'ui/zoom_record_form.dart';
import 'zoom_design.dart';

const _kindLabels = {
  'sales_invoice': 'Customer invoice',
  'sales_quotation': 'Quotation',
  'supplier_bill': 'Supplier bill',
  'direct_expense': 'Expense',
  'customer_credit': 'Credit note',
  'customer_charge': 'Customer charge',
  'supplier_credit': 'Supplier credit',
  'supplier_charge': 'Supplier charge',
  'journal': 'Journal entry',
};

String jobDocumentKind(String kind) => _kindLabels[kind] ?? kind;

/// Kinds whose posted lines can be shared between jobs.
const _shareable = {
  'sales_invoice',
  'supplier_bill',
  'direct_expense',
  'customer_credit',
  'customer_charge',
  'supplier_credit',
  'supplier_charge',
  'journal',
};

/// Opens the page that shows a job's source document.
void openJobSource(BuildContext context, String kind, String id) {
  final nav = ZoomNav.maybeOf(context);
  if (nav == null) {
    return;
  }
  switch (kind) {
    case 'sales_invoice':
      nav.open('invoices', ZoomOpenArgs(recordId: id));
    case 'sales_quotation':
      nav.open('quotations', ZoomOpenArgs(recordId: id));
    case 'supplier_bill':
      nav.open('bills', ZoomOpenArgs(recordId: id));
    case 'direct_expense':
      nav.open('expenses');
    case 'customer_credit' || 'customer_charge':
      nav.open('customer-corrections');
    case 'supplier_credit' || 'supplier_charge':
      nav.open('supplier-corrections');
    case 'journal':
      nav.open('journal-entries');
  }
}

class JobWorkspace extends StatefulWidget {
  const JobWorkspace({
    required this.jobs,
    required this.records,
    required this.ledger,
    required this.token,
    required this.companyId,
    required this.role,
    required this.jobId,
    required this.onBack,
    this.companyName,
    this.initialWindow = const ProjectWindow.lifetime(),
    this.reportRequest,
    this.onRepeated,
    super.key,
  });

  final ProjectWindow initialWindow;
  final ProjectReportRequest? reportRequest;
  final JobsApi jobs;
  final RecordApi records;
  final LedgerApi ledger;
  final String token;
  final String companyId;
  final String? companyName;
  final String role;
  final String jobId;
  final VoidCallback onBack;
  final ValueChanged<String>? onRepeated;

  @override
  State<JobWorkspace> createState() => _JobWorkspaceState();
}

class _JobWorkspaceState extends State<JobWorkspace> with RefreshOnChange {
  final _generation = LoadGeneration();
  late var _window = widget.initialWindow;
  Map<String, dynamic>? _detail;
  List<Map<String, dynamic>> _lines = const [];
  List<Map<String, dynamic>> _documents = const [];
  List<Map<String, dynamic>> _suggestions = const [];
  String _suggestionNote = '';
  String? _error;
  String? _notice;
  var _loading = true;
  var _busy = false;
  var _importAllocations = false;

  bool get _canWrite =>
      widget.role == 'company_administrator' || widget.role == 'accountant';

  bool get _costsHidden => _detail?['costs_visible'] == false;

  Map<String, dynamic> get _job => _detail?['job'] is Map<String, dynamic>
      ? _detail!['job'] as Map<String, dynamic>
      : const {};

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void refreshData() {
    if (!_busy) {
      _load();
    }
  }

  Future<void> _load() async {
    final generation = _generation.begin();
    setState(() {
      _loading = true;
      _error = null;
    });
    final window = _window;
    try {
      final detail = await widget.jobs.job(
        widget.token,
        widget.companyId,
        widget.jobId,
        window: window,
      );
      final hidden = detail['costs_visible'] == false;
      final results = await Future.wait([
        Future.value(detail),
        hidden
            ? Future.value(const <String, dynamic>{})
            : widget.jobs
                  .lines(
                    widget.token,
                    widget.companyId,
                    widget.jobId,
                    window: window,
                  )
                  .then((lines) => {'lines': lines}),
        hidden
            ? Future.value(const <String, dynamic>{})
            : widget.jobs.documents(
                widget.token,
                widget.companyId,
                widget.jobId,
                window: window,
              ),
        widget.jobs.suggestions(widget.token, widget.companyId, widget.jobId),
      ]);
      if (!mounted || !_generation.current(generation)) {
        return;
      }
      setState(() {
        _detail = results[0];
        _lines = JobsApi.rows(results[1]['lines']);
        _documents = JobsApi.rows(results[2]['documents']);
        _suggestions = JobsApi.rows(results[3]['suggestions']);
        _suggestionNote = '${results[3]['note'] ?? ''}';
        _loading = false;
      });
    } on LedgerException catch (error) {
      if (!mounted || !_generation.current(generation)) {
        return;
      }
      setState(() {
        _loading = false;
        _error = error.message;
      });
    }
  }

  Future<void> _write(Future<void> Function() action, String done) async {
    setState(() {
      _busy = true;
      _notice = null;
      _error = null;
    });
    try {
      await action();
      announceChange();
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _notice = done;
      });
      await _load();
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = error.message;
        });
      }
    }
  }

  Future<void> _endAgreement() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('End agreement'),
        content: const Text(
          'Later rent invoices stop. Unpaid issued invoices stay open for collection.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Back'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('End agreement'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) {
      return;
    }
    await _write(
      () => widget.jobs.endAgreement(
        widget.token,
        widget.companyId,
        widget.jobId,
      ),
      'The agreement has ended. Later billing has stopped.',
    );
  }

  Widget _billingSection(Map raw) {
    final recurring = raw is Map<String, dynamic>
        ? raw
        : raw.cast<String, dynamic>();
    final history = JobsApi.rows(recurring['history']);
    final currency = '${recurring['currency_code'] ?? 'BHD'}';
    String money(Object? value) {
      final text = '${value ?? ''}'.trim();
      return text.isEmpty ? '—' : '$currency $text';
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('Billing', style: ZoomType.sectionTitle),
        const SizedBox(height: 8),
        if ('${recurring['agreement_start'] ?? ''}'.isNotEmpty)
          Text('Agreement start ${recurring['agreement_start']}'),
        if ('${recurring['first_billing_date'] ?? ''}'.isNotEmpty)
          Text('Start ERP billing from ${recurring['first_billing_date']}'),
        Text(
          'Next billing date ${recurring['next_billing_date'] ?? '—'}',
          key: const Key('job-next-billing'),
        ),
        Text(
          'Next payment due date ${recurring['next_payment_due_date'] ?? '—'}',
          key: const Key('job-next-due'),
        ),
        if ('${recurring['contract_end'] ?? ''}'.isNotEmpty)
          Text('Contract end ${recurring['contract_end']}'),
        if (_canWrite && recurring['status'] == 'active')
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              key: const Key('job-end-agreement'),
              onPressed: _busy ? null : _endAgreement,
              child: const Text('End agreement'),
            ),
          ),
        const SizedBox(height: 8),
        ZoomListView<Map<String, dynamic>>(
          key: const Key('job-billing-history'),
          columns: [
            ZoomColumn(
              id: 'period',
              label: 'Period',
              text: (row) => '${row['period_label'] ?? row['period'] ?? ''}',
              width: 140,
            ),
            ZoomColumn(
              id: 'invoice',
              label: 'Invoice',
              text: (row) => '${row['invoice_number'] ?? 'Draft'}',
              width: 180,
            ),
            ZoomColumn(
              id: 'billed',
              label: 'Billed',
              text: (row) => money(row['billed']),
              numeric: true,
              width: 120,
            ),
            ZoomColumn(
              id: 'collected',
              label: 'Collected',
              text: (row) => money(row['collected']),
              numeric: true,
              width: 120,
            ),
            ZoomColumn(
              id: 'outstanding',
              label: 'Outstanding',
              text: (row) => money(row['outstanding']),
              numeric: true,
              width: 130,
            ),
          ],
          rows: history,
          rowKey: (row) => '${row['invoice_id']}',
          onOpen: (row) => openJobSource(
            context,
            'sales_invoice',
            '${row['invoice_id']}',
          ),
          empty: 'No billing periods yet.',
        ),
      ],
    );
  }

  Future<void> _repeatShipment() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final saved = await widget.jobs.repeatShipment(
        widget.token,
        widget.companyId,
        widget.jobId,
        'repeat${DateTime.now().microsecondsSinceEpoch.toRadixString(16)}',
      );
      final job = saved['job'];
      final id = job is Map ? job['id'] as String? : null;
      if (!mounted || id == null) {
        return;
      }
      final open = widget.onRepeated;
      if (open != null) {
        open(id);
      }
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _edit() async {
    final saved = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (context) => JobEditDialog(
        jobs: widget.jobs,
        records: widget.records,
        ledger: widget.ledger,
        token: widget.token,
        companyId: widget.companyId,
        job: _job,
      ),
    );
    if (saved != null && mounted) {
      announceChange();
      setState(() => _notice = 'Job saved.');
      await _load();
    }
  }

  Future<void> _setStage(String stage) => _write(
    () => widget.jobs.saveJob(
      widget.token,
      widget.companyId,
      {...jobBody(_job), 'stage': stage},
      id: widget.jobId,
      version: _job['version'] as int?,
    ),
    'Stage changed to ${jobStageLabel(stage)}.',
  );

  Future<void> _answer(Map<String, dynamic> suggestion, bool confirm) => _write(
    () => widget.jobs.answerSuggestion(
      widget.token,
      widget.companyId,
      widget.jobId,
      kind: '${suggestion['document_kind']}',
      documentId: '${suggestion['document_id']}',
      confirm: confirm,
    ),
    confirm
        ? 'Link confirmed. It now counts toward the job.'
        : 'Suggestion dismissed.',
  );

  Future<void> _share(String kind, String documentId) async {
    final changed = await showDialog<bool>(
      context: context,
      builder: (context) => JobShareDialog(
        jobs: widget.jobs,
        token: widget.token,
        companyId: widget.companyId,
        jobId: widget.jobId,
        jobCode: '${_job['code'] ?? ''}',
        kind: kind,
        documentId: documentId,
        canWrite: _canWrite && _job['stage'] != 'cancelled',
      ),
    );
    if (changed == true && mounted) {
      announceChange();
      setState(() => _notice = 'Shares saved.');
      await _load();
    }
  }

  Future<void> _addDocument() async {
    final picked = await showDialog<(String, String)>(
      context: context,
      builder: (context) => JobDocumentPicker(
        jobs: widget.jobs,
        token: widget.token,
        companyId: widget.companyId,
      ),
    );
    if (picked != null && mounted) {
      await _share(picked.$1, picked.$2);
    }
  }

  Future<void> _selectExisting(String kind) async {
    final picked = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (context) => ProjectExistingDocumentPicker(
        jobs: widget.jobs,
        token: widget.token,
        companyId: widget.companyId,
        jobId: widget.jobId,
        kind: kind,
        customerName: '${_job['customer_name'] ?? ''}',
      ),
    );
    if (picked == null || !mounted) {
      return;
    }
    final label = jobDocumentKind(kind);
    await _write(() async {
      await widget.jobs.linkDocument(
        widget.token,
        widget.companyId,
        widget.jobId,
        kind: kind,
        documentId: '${picked['document_id']}',
      );
    }, '$label ${picked['document_number'] ?? ''} linked to this project.');
  }

  @override
  Widget build(BuildContext context) {
    final nav = ZoomNav.maybeOf(context);
    final detail = _detail;
    if (detail == null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ZoomBreadcrumbs(
            nav?.crumbs(record: 'Job', onBack: widget.onBack) ?? const [],
          ),
          const SizedBox(height: 16),
          if (_loading)
            const Center(child: CircularProgressIndicator())
          else
            ZoomNotice(
              _error ?? 'The job could not be loaded.',
              tone: ZoomTone.danger,
              action: 'Try again',
              onAction: _load,
            ),
        ],
      );
    }
    final job = _job;
    final stage = '${job['stage']}';
    final profit = detail['profit'] is Map ? detail['profit'] as Map : const {};
    final revenue = _lines.where((line) => line['side'] == 'revenue').toList();
    final costs = _lines.where((line) => line['side'] == 'cost').toList();
    final pending = _documents
        .where(
          (row) =>
              row['via'] == 'header' &&
              !const {'posted', 'reversed', 'cancelled'}.contains(row['state']),
        )
        .length;
    return ZoomRecordForm(
      key: const Key('job-workspace'),
      crumbs:
          nav?.crumbs(record: '${job['code']}', onBack: widget.onBack) ??
          const [],
      title: '${job['code']} · ${job['name']}',
      kind: 'Job',
      statusBar: ZoomStatusBar(
        states: const [
          ZoomWorkflowState('pending', 'Pending'),
          ZoomWorkflowState('planned', 'Planned'),
          ZoomWorkflowState('in_progress', 'In progress'),
          ZoomWorkflowState('done', 'Completed'),
        ],
        current: stage,
        outside: stage == 'cancelled'
            ? const ZoomWorkflowState('cancelled', 'Cancelled')
            : null,
      ),
      actions: [
        if (_canWrite) ...[
          ZoomOutlineButton(
            key: const Key('job-edit'),
            label: 'Edit',
            onPressed: _busy ? null : _edit,
          ),
          if (widget.jobs.sales.logisticsShipment && _job['kind'] != 'recurring')
            ZoomOutlineButton(
              key: const Key('job-repeat-shipment'),
              label: 'Repeat Shipment Project',
              onPressed: _busy ? null : _repeatShipment,
            ),
          if (stage == 'pending')
            ZoomOutlineButton(
              key: const Key('job-plan'),
              label: 'Plan',
              onPressed: _busy ? null : () => _setStage('planned'),
            ),
          if (stage == 'planned')
            ZoomOutlineButton(
              key: const Key('job-start'),
              label: 'Start',
              onPressed: _busy ? null : () => _setStage('in_progress'),
            ),
          if (stage == 'planned' || stage == 'in_progress')
            ZoomPrimaryButton(
              key: const Key('job-done'),
              label: 'Mark complete',
              onPressed: _busy ? null : () => _setStage('done'),
            ),
          if (stage == 'done' || stage == 'cancelled')
            ZoomOutlineButton(
              key: const Key('job-reopen'),
              label: 'Reopen',
              onPressed: _busy ? null : () => _setStage('in_progress'),
            ),
          if (stage != 'cancelled' && stage != 'done')
            ZoomQuietButton(
              key: const Key('job-cancel'),
              label: 'Cancel job',
              onPressed: _busy ? null : () => _setStage('cancelled'),
            ),
        ],
        ZoomQuietButton(
          key: const Key('job-refresh'),
          label: 'Refresh',
          onPressed: _loading ? null : _load,
        ),
      ],
      notice: _error != null
          ? ZoomNotice(_error!, tone: ZoomTone.danger)
          : _notice != null
          ? ZoomNotice(_notice!, tone: ZoomTone.success)
          : null,
      panel: RecordPanel(
        api: widget.records,
        token: widget.token,
        companyId: widget.companyId,
        kind: 'job',
        recordId: widget.jobId,
        canWrite: _canWrite,
        canViewHistory: _canWrite,
      ),
      children: [
        if (pending > 0)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: ZoomNotice(
              '$pending linked ${pending == 1 ? 'document is' : 'documents are'} not posted yet, so ${pending == 1 ? 'it does' : 'they do'} not count toward job profit.',
              key: const Key('job-coverage'),
              tone: ZoomTone.warning,
            ),
          ),
        if (_suggestions.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: ZoomNotice(
              '${_suggestions.length} suggested ${_suggestions.length == 1 ? 'link' : 'links'} from the old operation reference. They count only after you confirm them.',
              key: const Key('job-suggestions-banner'),
            ),
          ),
        if (!_costsHidden) ...[
          ProjectWindowBar(
            initial: _window,
            keyPrefix: 'job-window',
            busy: _loading,
            onShow: (window) {
              _window = window;
              _load();
            },
          ),
          const SizedBox(height: 12),
          if (_reviewNotice(detail['review']) case final notice?)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: ZoomNotice(
                notice,
                key: const Key('job-allocation-review'),
                tone: ZoomTone.warning,
              ),
            ),
        ],
        ZoomFormTabs(
          initial: widget.reportRequest != null && !_costsHidden ? 5 : 0,
          tabs: [
            ZoomFormTab('Overview', (_) => _overview(job, profit)),
            if (!_costsHidden) ...[
              ZoomFormTab(
                'Revenue',
                (_) => _linesList(
                  'revenue',
                  revenue,
                  '${profit['revenue'] ?? ''}',
                ),
                count: revenue.length,
              ),
              ZoomFormTab(
                'Costs',
                (_) => _linesList('cost', costs, '${profit['cost'] ?? ''}'),
                count: costs.length,
              ),
              ZoomFormTab('Cash and outstanding', (_) => _cash(detail)),
              ZoomFormTab(
                'Related documents',
                (_) => _related(),
                count: _documents.length,
              ),
            ],
            ZoomFormTab(
              'Reports',
              (_) => ProjectReportsPanel(
                jobs: widget.jobs,
                ledger: widget.ledger,
                token: widget.token,
                companyId: widget.companyId,
                jobId: widget.jobId,
                costsVisible: !_costsHidden,
                initialFrom: widget.reportRequest?.from,
                initialTo: widget.reportRequest?.to,
                autoView: widget.reportRequest != null,
              ),
            ),
          ],
        ),
      ],
    );
  }

  /// Lines whose older allocations Business Results cannot read the same way
  /// as this page, with the amounts this page counts for them.
  String? _reviewNotice(Object? review) {
    if (review is! Map) {
      return null;
    }
    final legacy = review['legacy'] is Map ? review['legacy'] as Map : const {};
    final joint = review['joint_differs'] is Map
        ? review['joint_differs'] as Map
        : const {};
    final parts = [
      if ((legacy['lines'] as num? ?? 0) > 0)
        '${legacy['lines']} ${legacy['lines'] == 1 ? 'line is' : 'lines are'} split by project and also by activity or customer without a combined allocation (revenue BHD ${legacy['revenue']}, cost BHD ${legacy['cost']}).',
      if ((joint['lines'] as num? ?? 0) > 0)
        '${joint['lines']} ${joint['lines'] == 1 ? 'line has' : 'lines have'} a combined allocation that gives this project revenue BHD ${joint['joint_revenue']} and cost BHD ${joint['joint_cost']}; the project split counted here gives revenue BHD ${joint['revenue']} and cost BHD ${joint['cost']}.',
    ];
    if (parts.isEmpty) {
      return null;
    }
    return '${parts.join(' ')} Business Results lists these for review until the allocation is confirmed.';
  }

  Widget _overview(Map<String, dynamic> job, Map profit) {
    String text(Object? value) =>
        value == null || '$value'.isEmpty ? '—' : '$value';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ZoomTwoColumns(
          left: ZoomFieldGroup(
            title: 'Job',
            fields: [
              ZoomField.text('Code', text(job['code'])),
              ZoomField.text('Name', text(job['name'])),
              ZoomField.text('Customer', text(job['customer_name'])),
              if (widget.jobs.sales.logisticsShipment ||
                  '${job['origin'] ?? ''}'.isNotEmpty ||
                  '${job['destination'] ?? ''}'.isNotEmpty)
                ZoomField.text(
                  'Origin',
                  text(job['origin']),
                  key: const Key('job-origin-value'),
                ),
              if (widget.jobs.sales.logisticsShipment ||
                  '${job['origin'] ?? ''}'.isNotEmpty ||
                  '${job['destination'] ?? ''}'.isNotEmpty)
                ZoomField.text(
                  'Destination',
                  text(job['destination']),
                  key: const Key('job-destination-value'),
                ),
              if (widget.jobs.sales.logisticsShipment ||
                  '${job['tracking_reference'] ?? ''}'.isNotEmpty)
                ZoomField.text(
                  'Tracking reference',
                  text(job['tracking_reference']),
                  key: const Key('job-tracking-value'),
                ),
              ZoomField.text('Responsible', text(job['responsible'])),
              ZoomField.text('Business line', text(job['vertical_code'])),
              ZoomField.text('Start date', text(job['start_date'])),
              ZoomField.text('End date', text(job['end_date'])),
            ],
          ),
          right: _costsHidden
              ? const ZoomNotice(
                  projectCostsHiddenNotice,
                  key: Key('job-costs-hidden'),
                )
              : ZoomFieldGroup(
                  title: 'Job profit (posted)',
                  fields: [
                    ZoomField.text(
                      'Dates',
                      '${_detail?['window']?['label'] ?? _window.label}',
                      key: const Key('job-window-label'),
                    ),
                    ZoomField.text(
                      'Revenue',
                      'BHD ${profit['revenue'] ?? '0.000'}',
                      key: const Key('job-revenue'),
                    ),
                    ZoomField.text(
                      'Posted cost',
                      'BHD ${profit['cost'] ?? '0.000'}',
                      key: const Key('job-cost'),
                    ),
                    ZoomField.text(
                      'Profit',
                      'BHD ${profit['margin'] ?? '0.000'}',
                      key: const Key('job-profit'),
                    ),
                    ZoomField.text(
                      'Profit plan',
                      job['budget_revenue'] == null &&
                              job['budget_cost'] == null
                          ? '—'
                          : reportBhdDifference(
                              job['budget_revenue'],
                              job['budget_cost'],
                            ),
                      key: const Key('job-profit-plan'),
                    ),
                    ZoomField.text(
                      'Margin',
                      profit['margin_percent'] == null
                          ? '—'
                          : '${profit['margin_percent']}%',
                      key: const Key('job-margin-percent'),
                    ),
                    ZoomField.text(
                      'Budget revenue',
                      job['budget_revenue'] == null
                          ? '—'
                          : 'BHD ${job['budget_revenue']}',
                    ),
                    ZoomField.text(
                      'Budget cost',
                      job['budget_cost'] == null
                          ? '—'
                          : 'BHD ${job['budget_cost']}',
                    ),
                    ZoomField.text(
                      'Documents counted',
                      text(profit['documents']),
                    ),
                  ],
                ),
        ),
        if ('${job['end_date'] ?? ''}'.trim().isNotEmpty &&
            job['stage'] != 'done' &&
            job['stage'] != 'cancelled')
          const Padding(
            padding: EdgeInsets.only(top: 8),
            child: Text(
              'The end date is a plan. This project stays active until it is marked complete.',
              style: ZoomType.muted,
            ),
          ),
        if ('${job['notes'] ?? ''}'.trim().isNotEmpty) ...[
          const SizedBox(height: 12),
          Text('Notes', style: ZoomType.sectionTitle),
          const SizedBox(height: 4),
          Text('${job['notes']}', style: ZoomType.body),
        ],
        if (_detail?['recurring'] is Map) ...[
          const SizedBox(height: 16),
          _billingSection(_detail!['recurring'] as Map),
        ],
        const SizedBox(height: 16),
        Text('Suggested links', style: ZoomType.sectionTitle),
        const SizedBox(height: 4),
        Text(_suggestionNote, style: ZoomType.muted),
        const SizedBox(height: 8),
        ZoomListView<Map<String, dynamic>>(
          key: const Key('job-suggestions'),
          columns: [
            ZoomColumn(
              id: 'kind',
              label: 'Type',
              text: (row) => jobDocumentKind('${row['document_kind']}'),
              width: 130,
            ),
            ZoomColumn(
              id: 'number',
              label: 'Number',
              text: (row) => '${row['document_number'] ?? 'Draft'}',
              width: 120,
            ),
            ZoomColumn(
              id: 'date',
              label: 'Date',
              text: (row) => '${row['document_date']}',
              width: 100,
            ),
            ZoomColumn(
              id: 'party',
              label: 'Party',
              text: (row) => '${row['party'] ?? ''}',
              width: 150,
              optional: true,
            ),
            ZoomColumn(
              id: 'reference',
              label: 'Operation reference',
              text: (row) => '${row['operation_reference']}',
              width: 150,
              optional: true,
            ),
            ZoomColumn(
              id: 'total',
              label: 'Total',
              text: (row) => '${row['total']}',
              numeric: true,
              width: 100,
            ),
            ZoomColumn(
              id: 'answer',
              label: '',
              text: (_) => '',
              width: 190,
              build: (row) => _canWrite
                  ? Wrap(
                      children: [
                        TextButton(
                          key: Key('suggestion-confirm-${row['document_id']}'),
                          onPressed: _busy ? null : () => _answer(row, true),
                          child: const Text('Confirm'),
                        ),
                        TextButton(
                          key: Key('suggestion-dismiss-${row['document_id']}'),
                          onPressed: _busy ? null : () => _answer(row, false),
                          child: const Text('Dismiss'),
                        ),
                      ],
                    )
                  : const SizedBox.shrink(),
            ),
          ],
          rows: _suggestions,
          rowKey: (row) => '${row['document_kind']}-${row['document_id']}',
          onOpen: (row) => openJobSource(
            context,
            '${row['document_kind']}',
            '${row['document_id']}',
          ),
          empty: 'No suggested links.',
        ),
      ],
    );
  }

  /// Invoices add revenue. Bills and expenses add cost. A cancelled job cannot
  /// take either until it is reopened; the server enforces the same rule.
  Widget _existingDocumentBar(List<(String, String, String)> actions) {
    if (!_canWrite) {
      return const SizedBox.shrink();
    }
    if (_job['stage'] == 'cancelled') {
      return const Padding(
        padding: EdgeInsets.only(bottom: 8),
        child: ZoomNotice(
          'This job is cancelled. Reopen it before linking an invoice, bill, or expense.',
          key: Key('job-link-cancelled'),
          tone: ZoomTone.warning,
        ),
      );
    }
    return Align(
      alignment: Alignment.centerLeft,
      child: Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final action in actions)
              ZoomOutlineButton(
                key: Key(action.$1),
                label: action.$2,
                onPressed: _busy ? null : () => _selectExisting(action.$3),
              ),
          ],
        ),
      ),
    );
  }

  Widget _linesList(
    String side,
    List<Map<String, dynamic>> rows,
    String total,
  ) {
    final actions = side == 'revenue'
        ? const [
            ('job-select-invoice', 'Select existing invoice', 'sales_invoice'),
          ]
        : const [
            ('job-select-bill', 'Select existing bill', 'supplier_bill'),
            ('job-select-expense', 'Select existing expense', 'direct_expense'),
          ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _existingDocumentBar(actions),
        ZoomListView<Map<String, dynamic>>(
          key: Key('job-lines-$side'),
          columns: [
            ZoomColumn(
              id: 'date',
              label: 'Date',
              text: (row) => '${row['accounting_date']}',
              width: 100,
            ),
            ZoomColumn(
              id: 'kind',
              label: 'Type',
              text: (row) => jobDocumentKind('${row['document_kind']}'),
              width: 130,
            ),
            ZoomColumn(
              id: 'number',
              label: 'Document',
              text: (row) => '${row['document_number'] ?? ''}',
              width: 120,
            ),
            ZoomColumn(
              id: 'description',
              label: 'Line',
              text: (row) =>
                  '${row['line_number']}. ${row['description'] ?? ''}${row['phase'] == -1 ? ' (reversal)' : ''}',
              width: 200,
              flex: 2,
            ),
            ZoomColumn(
              id: 'via',
              label: 'How',
              text: (row) => row['via'] == 'allocation'
                  ? 'Shared ${row['percent']}%'
                  : 'Whole document',
              width: 130,
              optional: true,
            ),
            ZoomColumn(
              id: 'amount',
              label: side == 'revenue' ? 'Revenue' : 'Cost',
              text: (row) => '${row[side]}',
              numeric: true,
              width: 120,
            ),
          ],
          rows: rows,
          rowKey: (row) =>
              '${row['source_line_id']}-${row['phase']}-${row['allocation_id'] ?? ''}',
          onOpen: (row) => openJobSource(
            context,
            '${row['document_kind']}',
            '${row['document_id']}',
          ),
          empty: side == 'revenue'
              ? 'No posted revenue for this job.'
              : 'No posted costs for this job.',
          emptyHint: side == 'revenue'
              ? 'Select an existing invoice above, or post an invoice on this job.'
              : 'Select an existing bill or expense above, or post one on this job.',
          totals: {'amount': total},
          totalsLabel: 'Total',
        ),
      ],
    );
  }

  Widget _cash(Map<String, dynamic> detail) {
    final cash = detail['cash'] is Map ? detail['cash'] as Map : const {};
    Map side(String name) => cash[name] is Map ? cash[name] as Map : const {};
    final sales = side('sales');
    final purchases = side('purchases');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ZoomStatusTag(
          '${cash['basis'] ?? 'Attributed (proportional)'}, as of ${cash['as_of'] ?? ''}',
          key: const Key('job-cash-as-of'),
          tone: ZoomTone.info,
        ),
        const SizedBox(height: 8),
        Text(
          'Each document\'s payments are spread over its jobs in proportion to the job\'s share of the document. The last share takes the rounding remainder, so shares add up exactly.',
          style: ZoomType.muted,
        ),
        const SizedBox(height: 12),
        ZoomTwoColumns(
          left: ZoomFieldGroup(
            title: 'Customer side',
            fields: [
              ZoomField.text(
                'Invoiced to this job',
                'BHD ${sales['total'] ?? '0.000'}',
              ),
              ZoomField.text('Received', 'BHD ${sales['settled'] ?? '0.000'}'),
              ZoomField.text(
                'Still owed by customers',
                'BHD ${sales['open'] ?? '0.000'}',
                key: const Key('job-cash-sales-open'),
              ),
            ],
          ),
          right: ZoomFieldGroup(
            title: 'Supplier side',
            fields: [
              ZoomField.text(
                'Billed to this job',
                'BHD ${purchases['total'] ?? '0.000'}',
              ),
              ZoomField.text('Paid', 'BHD ${purchases['settled'] ?? '0.000'}'),
              ZoomField.text(
                'Still owed to suppliers',
                'BHD ${purchases['open'] ?? '0.000'}',
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _related() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Align(
          alignment: Alignment.centerLeft,
          child: Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                _existingDocumentBar(const [
                  (
                    'job-select-invoice',
                    'Select existing invoice',
                    'sales_invoice',
                  ),
                  ('job-select-bill', 'Select existing bill', 'supplier_bill'),
                  (
                    'job-select-expense',
                    'Select existing expense',
                    'direct_expense',
                  ),
                ]),
                if (_canWrite && _job['stage'] != 'cancelled')
                  ZoomOutlineButton(
                    key: const Key('job-add-document'),
                    label: 'Share a posted document',
                    onPressed: _busy ? null : _addDocument,
                  ),
                ZoomOutlineButton(
                  key: const Key('job-import-allocations'),
                  label: 'Import allocations',
                  onPressed: () => setState(() => _importAllocations = true),
                ),
              ],
            ),
          ),
        ),
        if (_importAllocations)
          ProjectAllocationImport(
            key: const Key('project-allocation-import'),
            jobs: widget.jobs,
            token: widget.token,
            companyId: widget.companyId,
            companyName: widget.companyName,
            jobId: widget.jobId,
            jobCode: '${_job['code'] ?? ''}',
            jobName: '${_job['name'] ?? ''}',
            customerId: _job['organization_id'] as String?,
            customerName: '${_job['customer_name'] ?? ''}',
            canWrite: _canWrite,
            onConfirmed: _load,
          ),
        ZoomListView<Map<String, dynamic>>(
          key: const Key('job-documents'),
          columns: [
            ZoomColumn(
              id: 'kind',
              label: 'Type',
              text: (row) => jobDocumentKind('${row['document_kind']}'),
              width: 130,
            ),
            ZoomColumn(
              id: 'number',
              label: 'Number',
              text: (row) => '${row['document_number'] ?? 'Draft'}',
              width: 120,
            ),
            ZoomColumn(
              id: 'date',
              label: 'Date',
              text: (row) => '${row['document_date'] ?? ''}',
              width: 100,
            ),
            ZoomColumn(
              id: 'party',
              label: 'Party',
              text: (row) => '${row['party'] ?? ''}',
              width: 150,
              optional: true,
            ),
            ZoomColumn(
              id: 'state',
              label: 'Status',
              text: (row) => zoomStateLabel('${row['state']}'),
              build: (row) => ZoomStatusTag.state('${row['state']}'),
              width: 110,
            ),
            ZoomColumn(
              id: 'revenue',
              label: 'Revenue',
              text: (row) => '${row['revenue'] ?? ''}',
              numeric: true,
              width: 100,
            ),
            ZoomColumn(
              id: 'cost',
              label: 'Cost',
              text: (row) => '${row['cost'] ?? ''}',
              numeric: true,
              width: 100,
            ),
            ZoomColumn(
              id: 'open',
              label: 'Open (attributed)',
              text: (row) => '${row['open'] ?? ''}',
              numeric: true,
              width: 130,
              optional: true,
            ),
            ZoomColumn(
              id: 'shares',
              label: '',
              text: (_) => '',
              width: 130,
              build: (row) =>
                  row['via'] != 'header' &&
                      _shareable.contains(row['document_kind'])
                  ? TextButton(
                      key: Key('job-shares-${row['document_id']}'),
                      onPressed: _busy
                          ? null
                          : () => _share(
                              '${row['document_kind']}',
                              '${row['document_id']}',
                            ),
                      child: const Text('Change shares'),
                    )
                  : const SizedBox.shrink(),
            ),
          ],
          rows: _documents,
          rowKey: (row) => '${row['document_kind']}-${row['document_id']}',
          onOpen: (row) => openJobSource(
            context,
            '${row['document_kind']}',
            '${row['document_id']}',
          ),
          empty: 'No documents for this job yet.',
          emptyHint: 'Choose this job on an invoice, bill, or expense, or share a posted document.',
        ),
      ],
    );
  }
}

/// Shares the posted lines of one document with jobs. The server keeps each
/// line at 100 percent or less and never changes the posted document.
class JobShareDialog extends StatefulWidget {
  const JobShareDialog({
    required this.jobs,
    required this.token,
    required this.companyId,
    required this.jobId,
    required this.jobCode,
    required this.kind,
    required this.documentId,
    required this.canWrite,
    super.key,
  });

  final JobsApi jobs;
  final String token;
  final String companyId;
  final String jobId;
  final String jobCode;
  final String kind;
  final String documentId;
  final bool canWrite;

  @override
  State<JobShareDialog> createState() => _JobShareDialogState();
}

class _JobShareDialogState extends State<JobShareDialog> {
  Map<String, dynamic>? _source;
  final _percents = <String, TextEditingController>{};
  var _busy = false;
  var _changed = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    for (final controller in _percents.values) {
      controller.dispose();
    }
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final source = await widget.jobs.source(
        widget.token,
        widget.companyId,
        widget.kind,
        widget.documentId,
      );
      if (mounted) {
        setState(() => _source = source);
      }
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
    }
  }

  TextEditingController _percent(String lineId, String initial) =>
      _percents.putIfAbsent(lineId, () => TextEditingController(text: initial));

  Future<void> _run(Future<void> Function() action) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
      _changed = true;
      await _load();
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final source = _source;
    final document = source?['document'] is Map
        ? source!['document'] as Map
        : const {};
    final lines = JobsApi.rows(source?['lines']);
    final allocations = JobsApi.rows(source?['allocations']);
    final eligible = document['eligible'] == true;
    return AlertDialog(
      title: Text(
        'Shares of ${jobDocumentKind(widget.kind)} ${document['number'] ?? ''}',
      ),
      content: SizedBox(
        width: 640,
        child: source == null
            ? (_error == null
                  ? const SizedBox(
                      height: 80,
                      child: Center(child: CircularProgressIndicator()),
                    )
                  : Text(
                      _error!,
                      style: const TextStyle(color: ZoomColors.danger),
                    ))
            : SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      eligible
                          ? 'Enter the percent of each line that belongs to ${widget.jobCode}. Each line can be shared up to 100 percent in total.'
                          : 'Only posted documents can be shared. For a draft, choose the job on the document itself.',
                      style: ZoomType.muted,
                    ),
                    if (document['header_job'] != null)
                      Text(
                        'The whole document belongs to job ${document['header_job']}. Shares here replace that for the lines you share.',
                        style: ZoomType.muted,
                      ),
                    const SizedBox(height: 12),
                    for (final line in lines)
                      _line(line, allocations, eligible),
                    if (_error != null)
                      Text(
                        _error!,
                        style: const TextStyle(color: ZoomColors.danger),
                      ),
                  ],
                ),
              ),
      ),
      actions: [
        ZoomPrimaryButton(
          key: const Key('job-share-close'),
          label: 'Close',
          onPressed: _busy ? null : () => Navigator.of(context).pop(_changed),
        ),
      ],
    );
  }

  Widget _line(
    Map<String, dynamic> line,
    List<Map<String, dynamic>> allocations,
    bool eligible,
  ) {
    final lineId = '${line['source_line_id']}';
    final shares = allocations
        .where((row) => '${row['source_line_id']}' == lineId)
        .toList();
    final mine = shares
        .where((row) => '${row['job_id']}' == widget.jobId)
        .firstOrNull;
    final controller = _percent(
      lineId,
      mine == null ? '' : '${mine['percent']}',
    );
    final editable = widget.canWrite && eligible && !_busy;
    return Container(
      key: Key('share-line-$lineId'),
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        border: Border.all(color: ZoomColors.lineSoft),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '${line['line_number']}. ${line['description'] ?? ''} · BHD ${line['amount']}',
            style: const TextStyle(
              fontWeight: FontWeight.w600,
              color: ZoomColors.ink,
            ),
          ),
          for (final share in shares)
            Text(
              '${share['job_code']} ${share['job_name']}: ${share['percent']}%${share['origin'] == 'manual' ? '' : ' (${share['origin']})'}',
              style: ZoomType.muted,
            ),
          if (widget.canWrite && eligible)
            Row(
              children: [
                SizedBox(
                  width: 120,
                  child: TextField(
                    key: Key('share-percent-$lineId'),
                    controller: controller,
                    enabled: editable,
                    decoration: InputDecoration(
                      labelText: 'Share for ${widget.jobCode} %',
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                TextButton(
                  key: Key('share-save-$lineId'),
                  onPressed: !editable
                      ? null
                      : () => _run(() async {
                          if (mine == null) {
                            await widget.jobs.allocate(
                              widget.token,
                              widget.companyId,
                              widget.jobId,
                              sourceKind: '${line['source_kind']}',
                              sourceLineId: lineId,
                              percent: controller.text.trim(),
                            );
                          } else {
                            await widget.jobs.replaceAllocation(
                              widget.token,
                              widget.companyId,
                              '${mine['id']}',
                              percent: controller.text.trim(),
                            );
                          }
                        }),
                  child: Text(mine == null ? 'Share' : 'Change'),
                ),
                if (mine != null)
                  TextButton(
                    key: Key('share-release-$lineId'),
                    onPressed: !editable
                        ? null
                        : () => _run(() async {
                            await widget.jobs.releaseAllocation(
                              widget.token,
                              widget.companyId,
                              '${mine['id']}',
                            );
                            _percents.remove(lineId)?.dispose();
                          }),
                    child: const Text('Remove share'),
                  ),
              ],
            ),
        ],
      ),
    );
  }
}

/// Searches posted documents that can be linked to this project. Invoices are
/// limited to the project's customer; bills and expenses follow the same
/// server rule used by allocation import.
class ProjectExistingDocumentPicker extends StatefulWidget {
  const ProjectExistingDocumentPicker({
    required this.jobs,
    required this.token,
    required this.companyId,
    required this.jobId,
    required this.kind,
    this.customerName,
    super.key,
  });

  final JobsApi jobs;
  final String token;
  final String companyId;
  final String jobId;
  final String kind;
  final String? customerName;

  @override
  State<ProjectExistingDocumentPicker> createState() =>
      _ProjectExistingDocumentPickerState();
}

class _ProjectExistingDocumentPickerState
    extends State<ProjectExistingDocumentPicker> {
  final _search = TextEditingController();
  final _generation = LoadGeneration();
  List<Map<String, dynamic>> _rows = const [];
  var _loading = false;
  String? _error;

  String get _title => switch (widget.kind) {
    'sales_invoice' => 'Select existing invoice',
    'supplier_bill' => 'Select existing bill',
    'direct_expense' => 'Select existing expense',
    _ => 'Select existing document',
  };

  String get _hint {
    final customer = widget.customerName?.trim() ?? '';
    return switch (widget.kind) {
      'sales_invoice' =>
        customer.isEmpty
            ? 'Only invoices issued to this project\'s customer are listed.'
            : 'Only invoices issued to $customer are listed.',
      'supplier_bill' =>
        customer.isEmpty
            ? 'Posted supplier bills for this project\'s customer, or with no customer, are listed.'
            : 'Posted supplier bills for $customer, or with no customer, are listed.',
      'direct_expense' =>
        customer.isEmpty
            ? 'Posted expenses for this project\'s customer, or with no customer, are listed.'
            : 'Posted expenses for $customer, or with no customer, are listed.',
      _ => 'Posted documents that can be linked to this project are listed.',
    };
  }

  String get _empty => switch (widget.kind) {
    'sales_invoice' => 'No issued invoices found for this customer.',
    'supplier_bill' => 'No posted bills found.',
    'direct_expense' => 'No posted expenses found.',
    _ => 'No documents found.',
  };

  @override
  void initState() {
    super.initState();
    _find();
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Future<void> _find() async {
    final generation = _generation.begin();
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final body = await widget.jobs.existingAllocationCosts(
        widget.token,
        widget.companyId,
        widget.jobId,
        kind: widget.kind,
        query: _search.text.trim(),
      );
      if (mounted && _generation.current(generation)) {
        setState(() {
          _rows = JobsApi.rows(body['documents']);
          _loading = false;
        });
      }
    } on LedgerException catch (error) {
      if (mounted && _generation.current(generation)) {
        setState(() {
          _loading = false;
          _error = error.message;
        });
      }
    }
  }

  List<Map<String, dynamic>> _allocations(Map<String, dynamic> row) => [
    for (final line in JobsApi.rows(row['lines']))
      ...JobsApi.rows(line['current_allocations']),
  ];

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      key: Key('project-existing-${widget.kind}'),
      title: Text(_title),
      content: SizedBox(
        width: 560,
        height: 440,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(_hint, style: ZoomType.muted),
            const SizedBox(height: 8),
            TextField(
              key: Key('project-existing-search-${widget.kind}'),
              controller: _search,
              autofocus: true,
              decoration: const InputDecoration(
                labelText: 'Search number, old reference, or name',
                prefixIcon: Icon(Icons.search),
              ),
              onChanged: (_) => _find(),
              onSubmitted: (_) => _find(),
            ),
            const SizedBox(height: 8),
            if (_error != null)
              Text(_error!, style: const TextStyle(color: ZoomColors.danger)),
            Expanded(
              child: _loading && _rows.isEmpty
                  ? const Center(child: CircularProgressIndicator())
                  : _rows.isEmpty
                  ? Center(child: Text(_empty, style: ZoomType.muted))
                  : ListView(children: [for (final row in _rows) _tile(row)]),
            ),
          ],
        ),
      ),
      actions: [
        ZoomQuietButton(
          label: 'Cancel',
          onPressed: () => Navigator.of(context).pop(),
        ),
      ],
    );
  }

  Widget _tile(Map<String, dynamic> row) {
    final allocations = _allocations(row);
    final here = allocations.any(
      (alloc) => '${alloc['job_id']}' == widget.jobId,
    );
    final others = {
      for (final alloc in allocations)
        if ('${alloc['job_id']}' != widget.jobId) '${alloc['job_code'] ?? ''}',
    }..remove('');
    final reference = '${row['original_reference'] ?? ''}'.trim();
    final party = widget.kind == 'sales_invoice'
        ? '${row['customer_name'] ?? ''}'.trim()
        : '${row['payee_name'] ?? ''}'.trim();
    final details = [
      if (reference.isNotEmpty) 'Ref $reference',
      if (party.isNotEmpty) party,
      '${row['date'] ?? ''}',
      '${row['currency'] ?? 'BHD'} ${row['document_total'] ?? ''}',
      if (here) 'Already on this project',
      if (!here && others.isNotEmpty) 'On ${others.join(', ')}',
    ];
    return ListTile(
      key: Key('project-existing-${widget.kind}-${row['document_id']}'),
      dense: true,
      enabled: !here,
      title: Text('${row['document_number'] ?? ''}'),
      subtitle: Text(details.join(' · ')),
      onTap: here ? null : () => Navigator.of(context).pop(row),
    );
  }
}

/// Finds a posted customer invoice, supplier bill, or expense to share with
/// a job.
class JobDocumentPicker extends StatefulWidget {
  const JobDocumentPicker({
    required this.jobs,
    required this.token,
    required this.companyId,
    this.kinds = const ['sales_invoice', 'supplier_bill', 'direct_expense'],
    this.title = 'Share a posted document',
    super.key,
  });

  final JobsApi jobs;
  final String token;
  final String companyId;

  /// The document kinds offered, in order. The first is selected.
  final List<String> kinds;
  final String title;

  @override
  State<JobDocumentPicker> createState() => _JobDocumentPickerState();
}

class _JobDocumentPickerState extends State<JobDocumentPicker> {
  final _search = TextEditingController();
  late var _kind = widget.kinds.first;
  List<Map<String, dynamic>> _rows = const [];
  List<Map<String, dynamic>> _bills = const [];
  var _loading = false;
  String? _error;
  final _generation = LoadGeneration();

  @override
  void initState() {
    super.initState();
    _find();
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Future<void> _find() async {
    final generation = _generation.begin();
    setState(() {
      _loading = true;
      _error = null;
    });
    final text = _search.text.trim().toLowerCase();
    try {
      List<Map<String, dynamic>> rows;
      if (_kind == 'sales_invoice') {
        final page = await widget.jobs.sales.get(
          widget.token,
          'companies/${widget.companyId}/invoices?limit=50&state=issued${text.isEmpty ? '' : '&search=${Uri.encodeQueryComponent(text)}'}',
        );
        rows = JobsApi.rows(page['invoices']);
      } else if (_kind == 'direct_expense') {
        final page = await widget.jobs.sales.get(
          widget.token,
          'companies/${widget.companyId}/expenses?limit=50&state=posted${text.isEmpty ? '' : '&search=${Uri.encodeQueryComponent(text)}'}',
        );
        rows = JobsApi.rows(page['expenses']);
      } else {
        if (_bills.isEmpty) {
          final page = await widget.jobs.sales.listDocuments(
            widget.token,
            widget.companyId,
            'bills',
          );
          _bills = JobsApi.rows(page['bills'])
              .where((row) => row['state'] == 'posted')
              .toList();
        }
        rows = _bills
            .where(
              (row) =>
                  text.isEmpty ||
                  '${row['document_number']} ${row['supplier_name']} ${row['supplier_invoice_number']}'
                      .toLowerCase()
                      .contains(text),
            )
            .take(50)
            .toList();
      }
      if (mounted && _generation.current(generation)) {
        setState(() {
          _rows = rows;
          _loading = false;
        });
      }
    } on LedgerException catch (error) {
      if (mounted && _generation.current(generation)) {
        setState(() {
          _loading = false;
          _error = error.message;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    String party(Map<String, dynamic> row) => switch (_kind) {
      'sales_invoice' => '${row['customer_name'] ?? ''}',
      'direct_expense' => '${row['payee_name'] ?? ''}',
      _ => '${row['supplier_name'] ?? ''}',
    };
    String date(Map<String, dynamic> row) => switch (_kind) {
      'sales_invoice' => '${row['invoice_date'] ?? ''}',
      'direct_expense' => '${row['expense_date'] ?? ''}',
      _ => '${row['bill_date'] ?? ''}',
    };
    return AlertDialog(
      title: Text(widget.title),
      content: SizedBox(
        width: 560,
        height: 420,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SegmentedButton<String>(
              segments: [
                for (final kind in widget.kinds)
                  ButtonSegment(
                    value: kind,
                    label: Text(switch (kind) {
                      'sales_invoice' => 'Customer invoice',
                      'direct_expense' => 'Expense',
                      _ => 'Supplier bill',
                    }),
                  ),
              ],
              selected: {_kind},
              onSelectionChanged: (value) {
                setState(() => _kind = value.first);
                _find();
              },
            ),
            const SizedBox(height: 8),
            TextField(
              key: const Key('job-picker-search'),
              controller: _search,
              decoration: const InputDecoration(
                labelText: 'Search number or name',
                prefixIcon: Icon(Icons.search),
              ),
              onSubmitted: (_) => _find(),
            ),
            const SizedBox(height: 8),
            if (_error != null)
              Text(_error!, style: const TextStyle(color: ZoomColors.danger)),
            Expanded(
              child: _loading
                  ? const Center(child: CircularProgressIndicator())
                  : _rows.isEmpty
                  ? Center(child: Text('Nothing found.', style: ZoomType.muted))
                  : ListView(
                      children: [
                        for (final row in _rows)
                          ListTile(
                            key: Key('job-picker-${row['id']}'),
                            dense: true,
                            title: Text('${row['document_number'] ?? ''}'),
                            subtitle: Text(
                              '${party(row)} · ${date(row)} · BHD ${row['total']}',
                            ),
                            onTap: () =>
                                Navigator.of(context)
                                    .pop((_kind, '${row['id']}')),
                          ),
                      ],
                    ),
            ),
          ],
        ),
      ),
      actions: [
        ZoomQuietButton(
          label: 'Cancel',
          onPressed: () => Navigator.of(context).pop(),
        ),
      ],
    );
  }
}
