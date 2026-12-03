import 'package:flutter/material.dart';

import 'job_link_section.dart';
import 'job_workspace.dart';
import 'jobs_api.dart';
import 'jobs_screen.dart';
import 'ledger_api.dart';
import 'money.dart';
import 'report_chart.dart';
import 'shell/zoom_nav.dart';
import 'ui/list_memory.dart';
import 'zoom_design.dart';

/// Which part of the project a summary tile stands for, and so which source
/// records its drill-down lists.
enum ProjectFigure {
  invoiced('Invoiced'),
  costs('Project Costs'),
  profit('Profit Before Overhead'),
  margin('Margin'),
  received('Cash Received'),
  paid('Cash Paid'),
  customerOpen('Customer Outstanding'),
  supplierOpen('Supplier Outstanding');

  const ProjectFigure(this.label);

  final String label;

  bool get usesLines => index <= ProjectFigure.margin.index;

  bool get salesSide =>
      this == ProjectFigure.received || this == ProjectFigure.customerOpen;
}

const _salesKinds = {'sales_invoice', 'customer_credit', 'customer_charge'};

/// Internal profit of the projects an invoice belongs to. It is shown on the
/// invoice screen only, never on the invoice PDF, print, or share output.
/// Every figure covers the whole project and comes from the same server
/// calculation as Operations > Jobs.
class ProjectSummaryPanel extends StatefulWidget {
  const ProjectSummaryPanel({
    required this.jobs,
    required this.token,
    required this.companyId,
    required this.invoiceId,
    required this.canWrite,
    super.key,
  });

  final JobsApi jobs;
  final String token;
  final String companyId;
  final String invoiceId;
  final bool canWrite;

  @override
  State<ProjectSummaryPanel> createState() => _ProjectSummaryPanelState();
}

class _ProjectSummaryPanelState extends State<ProjectSummaryPanel>
    with RefreshOnChange {
  final _generation = LoadGeneration();
  Map<String, dynamic>? _summary;
  String? _error;
  String? _notice;
  var _busy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(ProjectSummaryPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.invoiceId != widget.invoiceId) {
      _summary = null;
      _load();
    }
  }

  @override
  void refreshData() {
    if (!_busy) {
      _load();
    }
  }

  Future<void> _load() async {
    final generation = _generation.begin();
    try {
      final summary = await widget.jobs.invoiceProjectSummary(
        widget.token,
        widget.companyId,
        widget.invoiceId,
      );
      if (mounted && _generation.current(generation)) {
        setState(() {
          _summary = summary;
          _error = null;
        });
      }
    } on LedgerException catch (error) {
      if (mounted && _generation.current(generation)) {
        setState(() => _error = error.message);
      }
    }
  }

  Future<void> _run(Future<void> Function() action, String done) async {
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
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

  Map<String, dynamic> get _invoice =>
      (_summary?['invoice'] as Map?)?.cast<String, dynamic>() ?? const {};

  Future<void> _linkInvoice() async {
    final picked = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (context) => ProjectPickerDialog(
        jobs: widget.jobs,
        token: widget.token,
        companyId: widget.companyId,
        organizationId: _invoice['organization_id'] as String?,
        title: 'Link this invoice to a project',
      ),
    );
    if (picked == null || !mounted) {
      return;
    }
    await _run(
      () => widget.jobs.linkDocument(
        widget.token,
        widget.companyId,
        '${picked['id']}',
        kind: 'sales_invoice',
        documentId: widget.invoiceId,
      ),
      'Invoice linked to ${picked['code']}. The issued invoice and its journal were not changed.',
    );
  }

  void _addCost(String page, Map<String, dynamic> job) {
    final client =
        job['organization_id'] as String? ??
        _invoice['organization_id'] as String?;
    ZoomNav.maybeOf(context)?.open(
      page,
      ZoomOpenArgs(
        editor: true,
        filters: {'job': '${job['id']}', 'customer': ?client},
      ),
    );
  }

  Future<void> _linkCost(Map<String, dynamic> job) async {
    final picked = await showDialog<(String, String)>(
      context: context,
      builder: (context) => JobDocumentPicker(
        jobs: widget.jobs,
        token: widget.token,
        companyId: widget.companyId,
        kinds: const ['supplier_bill', 'direct_expense'],
        title: 'Link an existing cost to ${job['code']}',
      ),
    );
    if (picked == null || !mounted) {
      return;
    }
    final how = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Link ${jobDocumentKind(picked.$1).toLowerCase()}'),
        content: const Text(
          'Link the whole document to this project, or split its lines when it covers more than one project.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
          TextButton(
            key: const Key('link-cost-split'),
            onPressed: () => Navigator.of(context).pop('split'),
            child: const Text('Split lines'),
          ),
          ZoomPrimaryButton(
            key: const Key('link-cost-whole'),
            label: 'Whole document',
            onPressed: () => Navigator.of(context).pop('whole'),
          ),
        ],
      ),
    );
    if (how == null || !mounted) {
      return;
    }
    if (how == 'whole') {
      await _run(
        () => widget.jobs.linkDocument(
          widget.token,
          widget.companyId,
          '${job['id']}',
          kind: picked.$1,
          documentId: picked.$2,
        ),
        'Cost linked to ${job['code']}.',
      );
      return;
    }
    final changed = await showDialog<bool>(
      context: context,
      builder: (context) => JobShareDialog(
        jobs: widget.jobs,
        token: widget.token,
        companyId: widget.companyId,
        jobId: '${job['id']}',
        jobCode: '${job['code'] ?? ''}',
        kind: picked.$1,
        documentId: picked.$2,
        canWrite: widget.canWrite,
      ),
    );
    if (changed == true && mounted) {
      announceChange();
      setState(() => _notice = 'Shares saved.');
      await _load();
    }
  }

  Future<void> _drill(
    Map<String, dynamic> project,
    ProjectFigure figure,
  ) async {
    final row = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (context) => ProjectSourceDialog(
        jobs: widget.jobs,
        token: widget.token,
        companyId: widget.companyId,
        job: (project['job'] as Map).cast<String, dynamic>(),
        figure: figure,
        asOf: _summary?['as_of'] as String?,
      ),
    );
    if (row != null && mounted) {
      openJobSource(
        context,
        '${row['document_kind']}',
        '${row['document_id']}',
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final summary = _summary;
    if (summary == null) {
      return _error == null
          ? const LinearProgressIndicator()
          : ZoomNotice(
              _error!,
              tone: ZoomTone.danger,
              action: 'Try again',
              onAction: _load,
            );
    }
    final projects = JobsApi.rows(summary['projects']);
    final visible = summary['costs_visible'] == true;
    return Column(
      key: const Key('project-summary'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (projects.isEmpty) ...[
          const Text('Project Summary', style: ZoomType.sectionTitle),
          const SizedBox(height: 4),
          Text(
            summary['link_eligible'] == true
                ? 'This issued invoice is not linked to a project. Linking keeps the issued invoice and its journal; its lines are shared with the project through an audited allocation.'
                : _invoice['state'] == 'draft'
                ? 'Choose or create a project above to see its profit here.'
                : 'This invoice does not count toward any project.',
            key: const Key('project-summary-none'),
            style: ZoomType.muted,
          ),
          if (summary['link_eligible'] == true && widget.canWrite) ...[
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerLeft,
              child: ZoomOutlineButton(
                key: const Key('project-link-invoice'),
                label: 'Link to project',
                onPressed: _busy ? null : _linkInvoice,
              ),
            ),
          ],
        ],
        for (final project in projects) ...[
          _project(project, visible),
          const SizedBox(height: 12),
        ],
        if (_error != null)
          Text(_error!, style: const TextStyle(color: ZoomColors.danger)),
        if (_notice != null) Text(_notice!, style: ZoomType.muted),
      ],
    );
  }

  Widget _project(Map<String, dynamic> project, bool visible) {
    final job = (project['job'] as Map?)?.cast<String, dynamic>() ?? const {};
    final profit = (project['profit'] as Map?) ?? const {};
    final cash = (project['cash'] as Map?) ?? const {};
    Map side(String name) => cash[name] is Map ? cash[name] as Map : const {};
    final sales = side('sales');
    final purchases = side('purchases');
    final draft = project['link'] == 'draft_header';
    final canAdd = widget.canWrite && job['stage'] != 'cancelled';
    final values = {
      ProjectFigure.invoiced: reportBhd(profit['revenue']),
      ProjectFigure.costs: reportBhd(profit['cost']),
      ProjectFigure.profit: reportBhd(profit['margin']),
      ProjectFigure.margin: profit['margin_percent'] == null
          ? '—'
          : '${profit['margin_percent']}%',
      ProjectFigure.received: reportBhd(sales['settled']),
      ProjectFigure.paid: reportBhd(purchases['settled']),
      ProjectFigure.customerOpen: reportBhd(sales['open']),
      ProjectFigure.supplierOpen: reportBhd(purchases['open']),
    };
    return Container(
      key: Key('project-summary-${job['id']}'),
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
            'Project Summary: ${job['code']} · ${job['name']}',
            key: const Key('project-summary-title'),
            style: ZoomType.sectionTitle,
          ),
          const SizedBox(height: 2),
          Text(
            [
              'Totals cover the whole project, not only this invoice: ${_summary?['window']?['label'] ?? 'Lifetime'}.',
              if (job['customer_name'] != null)
                'Client ${job['customer_name']}.',
              if (job['cr_number'] != null) 'Zoom CR ${job['cr_number']}.',
              'Internal: not printed on the invoice.',
            ].join(' '),
            style: ZoomType.muted,
          ),
          if (draft)
            const Padding(
              padding: EdgeInsets.only(top: 4),
              child: Text(
                'This invoice is a draft, so it is not counted yet. It counts once it is issued.',
                key: Key('project-summary-draft'),
                style: ZoomType.muted,
              ),
            ),
          const SizedBox(height: 10),
          if (!visible)
            const ZoomNotice(
              projectCostsHiddenNotice,
              key: Key('project-costs-hidden'),
            )
          else
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final entry in values.entries)
                  _tile(project, entry.key, entry.value),
              ],
            ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (canAdd && visible) ...[
                ZoomOutlineButton(
                  key: const Key('project-add-bill'),
                  label: 'Add Bill',
                  onPressed: _busy ? null : () => _addCost('bills', job),
                ),
                ZoomOutlineButton(
                  key: const Key('project-add-expense'),
                  label: 'Add Expense',
                  onPressed: _busy ? null : () => _addCost('expenses', job),
                ),
                ZoomOutlineButton(
                  key: const Key('project-link-cost'),
                  label: 'Link Existing Cost',
                  onPressed: _busy ? null : () => _linkCost(job),
                ),
              ],
              ZoomOutlineButton(
                key: const Key('project-open'),
                label: 'Open Project',
                onPressed: () =>
                    ZoomNav.maybeOf(context)
                        ?.open('jobs', ZoomOpenArgs(recordId: '${job['id']}')),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _tile(
    Map<String, dynamic> project,
    ProjectFigure figure,
    String value,
  ) {
    return InkWell(
      key: Key('project-figure-${figure.name}'),
      borderRadius: BorderRadius.circular(6),
      onTap: () => _drill(project, figure),
      child: Container(
        width: 180,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: ZoomColors.lineSoft),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(figure.label, style: ZoomType.muted),
            const SizedBox(height: 2),
            Text(
              value,
              key: Key('project-value-${figure.name}'),
              style: const TextStyle(
                fontWeight: FontWeight.w700,
                color: ZoomColors.ink,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// The source records behind one Project Summary total: the posted lines for
/// revenue, cost, profit, and margin, and the documents with their project
/// share of the total and the open amount for cash and outstanding figures.
class ProjectSourceDialog extends StatefulWidget {
  const ProjectSourceDialog({
    required this.jobs,
    required this.token,
    required this.companyId,
    required this.job,
    required this.figure,
    this.asOf,
    this.window = const ProjectWindow.lifetime(),
    super.key,
  });

  final ProjectWindow window;
  final JobsApi jobs;
  final String token;
  final String companyId;
  final Map<String, dynamic> job;
  final ProjectFigure figure;
  final String? asOf;

  @override
  State<ProjectSourceDialog> createState() => _ProjectSourceDialogState();
}

class _ProjectSourceDialogState extends State<ProjectSourceDialog> {
  List<Map<String, dynamic>>? _rows;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final jobId = '${widget.job['id']}';
    try {
      final figure = widget.figure;
      List<Map<String, dynamic>> rows;
      if (figure.usesLines) {
        final lines = await widget.jobs.lines(
          widget.token,
          widget.companyId,
          jobId,
          window: widget.window,
        );
        rows = [
          for (final line in lines)
            if (figure == ProjectFigure.invoiced
                ? line['side'] == 'revenue'
                : figure == ProjectFigure.costs
                ? line['side'] == 'cost'
                : true)
              line,
        ];
      } else {
        final page = await widget.jobs.documents(
          widget.token,
          widget.companyId,
          jobId,
          window: widget.window,
        );
        rows = [
          for (final row in JobsApi.rows(page['documents']))
            if (_salesKinds.contains(row['document_kind']) ==
                    figure.salesSide &&
                row['document_kind'] != 'sales_quotation')
              row,
        ];
        rows.sort(
          (a, b) => (_counted(a) ? 0 : 1).compareTo(_counted(b) ? 0 : 1),
        );
      }
      if (mounted) {
        setState(() => _rows = rows);
      }
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
    }
  }

  bool _counted(Map<String, dynamic> row) =>
      row['state'] == 'posted' || row['state'] == 'reversed';

  String _amount(Map<String, dynamic> row) {
    final figure = widget.figure;
    if (figure.usesLines) {
      final revenue = row['side'] == 'revenue';
      final value = revenue ? row['revenue'] : row['cost'];
      return revenue || figure == ProjectFigure.costs
          ? reportBhd(value)
          : '-${reportBhd(value)}';
    }
    if (!_counted(row)) {
      return row['state'] == 'draft'
          ? 'Draft, not counted'
          : '${zoomStateLabel('${row['state']}')}, not counted';
    }
    final total = reportAmount(row['total']);
    final open = reportAmount(row['open']);
    return switch (figure) {
      ProjectFigure.received || ProjectFigure.paid =>
        'BHD ${displayBhd(total - open)} of ${reportBhd(row['total'])}',
      _ => '${reportBhd(row['open'])} open of ${reportBhd(row['total'])}',
    };
  }

  @override
  Widget build(BuildContext context) {
    final rows = _rows;
    return AlertDialog(
      key: const Key('project-source-dialog'),
      title: Text('${widget.figure.label}: ${widget.job['code']}'),
      content: SizedBox(
        width: 640,
        height: 420,
        child: rows == null
            ? (_error == null
                  ? const Center(child: CircularProgressIndicator())
                  : Text(
                      _error!,
                      style: const TextStyle(color: ZoomColors.danger),
                    ))
            : Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    widget.figure.usesLines
                        ? 'Posted lines counted for the whole project, ex VAT, by accounting date. Drafts are not counted.'
                        : 'Documents of the project with its share of each total and open amount${widget.asOf == null ? '' : ' as of ${widget.asOf}'}.',
                    style: ZoomType.muted,
                  ),
                  const SizedBox(height: 8),
                  Expanded(
                    child: rows.isEmpty
                        ? const Center(
                            child: Text(
                              'No records for this total.',
                              style: ZoomType.muted,
                            ),
                          )
                        : ListView(
                            children: [
                              for (final row in rows)
                                ListTile(
                                  key: Key(
                                    'project-source-${row['document_id']}-${row['source_line_id'] ?? ''}-${row['phase'] ?? ''}',
                                  ),
                                  dense: true,
                                  title: Text(
                                    '${jobDocumentKind('${row['document_kind']}')} ${row['document_number'] ?? 'Draft'}'
                                    '${row['line_number'] == null ? '' : ' line ${row['line_number']}'}'
                                    '${row['phase'] == -1 ? ' (reversal)' : ''}',
                                  ),
                                  subtitle: Text(
                                    [
                                      '${row['accounting_date'] ?? row['document_date'] ?? ''}',
                                      if (row['description'] != null)
                                        '${row['description']}',
                                      if (row['party'] != null)
                                        '${row['party']}',
                                      if (row['via'] == 'allocation')
                                        row['percent'] == null
                                            ? 'shared'
                                            : 'shared ${row['percent']}%',
                                    ].join(' · '),
                                  ),
                                  trailing: Text(_amount(row)),
                                  onTap: () => Navigator.of(context).pop(row),
                                ),
                            ],
                          ),
                  ),
                ],
              ),
      ),
      actions: [
        TextButton(
          key: const Key('project-source-close'),
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Close'),
        ),
      ],
    );
  }
}
