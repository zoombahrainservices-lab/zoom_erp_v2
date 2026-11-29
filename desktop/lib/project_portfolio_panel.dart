import 'package:flutter/material.dart';

import 'date_fields.dart';
import 'document_images.dart';
import 'field_error.dart';
import 'jobs_api.dart';
import 'ledger_api.dart';
import 'local_files.dart';
import 'project_reports_export.dart';
import 'ui/zoom_list_view.dart';
import 'zoom_design.dart';

const _allHistory = 'All history';
const _customPeriod = 'Custom period';

/// All Projects Summary. The list screen does not request it, and this panel
/// does not request it until View or Download is pressed.
class ProjectPortfolioPanel extends StatefulWidget {
  const ProjectPortfolioPanel({
    required this.jobs,
    required this.ledger,
    required this.token,
    required this.companyId,
    required this.onBack,
    required this.onOpenProject,
    this.cached,
    this.initialFrom,
    this.initialTo,
    this.initialCustom = false,
    this.onRemember,
    this.saveFile = saveToDownloads,
    super.key,
  });

  final JobsApi jobs;
  final LedgerApi? ledger;
  final String token;
  final String companyId;
  final VoidCallback onBack;
  final void Function(String jobId, String? from, String to) onOpenProject;
  final Map<String, dynamic>? cached;
  final String? initialFrom;
  final String? initialTo;
  final bool initialCustom;
  final void Function(
    Map<String, dynamic>? report,
    String? from,
    String to,
    bool custom,
  )?
  onRemember;
  final Future<String> Function(String filename, List<int> bytes) saveFile;

  @override
  State<ProjectPortfolioPanel> createState() => _ProjectPortfolioPanelState();
}

class _ProjectPortfolioPanelState extends State<ProjectPortfolioPanel> {
  late var _basis = widget.initialCustom ? _customPeriod : _allHistory;
  late final _from = TextEditingController(text: widget.initialFrom ?? '');
  late final _to = TextEditingController(
    text: (widget.initialTo == null || widget.initialTo!.isEmpty)
        ? dateToApi(DateTime.now())
        : widget.initialTo!,
  );
  final _search = TextEditingController();
  var _stage = 'all';
  String? _periodError;
  String? _error;
  String? _notice;
  var _busy = false;
  var _epoch = 0;
  late Map<String, dynamic>? _report = widget.cached;
  late List<Map<String, dynamic>> _rows = JobsApi.rows(
    widget.cached?['projects'],
  );

  @override
  void dispose() {
    _from.dispose();
    _to.dispose();
    _search.dispose();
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

  void _remember({bool clear = false}) {
    widget.onRemember?.call(
      clear ? null : _report,
      _fromValue,
      _toValue,
      _basis == _customPeriod,
    );
  }

  void _periodChanged() {
    _epoch += 1;
    setState(() {
      _report = null;
      _rows = const [];
      _periodError = null;
      _error = null;
      _notice = null;
      _busy = false;
    });
    _remember(clear: true);
  }

  /// Status changes drop any in-flight summary, keep the dates, and load
  /// the first page again. A later response from the previous status is ignored.
  void _setStage(String value) {
    if (value == _stage) {
      return;
    }
    _epoch += 1;
    setState(() {
      _stage = value;
      _report = null;
      _rows = const [];
      _periodError = null;
      _error = null;
      _notice = null;
      _busy = false;
    });
    _remember(clear: true);
    _view();
  }

  void _show(Map<String, dynamic> report, {bool append = false}) {
    final rows = JobsApi.rows(report['projects']);
    setState(() {
      _report = report;
      _rows = append ? [..._rows, ...rows] : rows;
      _error = null;
    });
    _remember();
  }

  /// Loads the dates captured for this attempt. A response from an earlier
  /// attempt is dropped, so it cannot replace the range now on screen or be
  /// saved under that older range.
  Future<Map<String, dynamic>?> _load({
    int offset = 0,
    bool export = false,
  }) async {
    final epoch = _epoch;
    final from = _fromValue;
    final to = _toValue;
    final search = _search.text.trim();
    final stage = _stage == 'all' ? null : _stage;
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      final report = await widget.jobs.projectPortfolio(
        widget.token,
        widget.companyId,
        from: from,
        to: to,
        search: search,
        stage: stage,
        offset: offset,
        export: export,
      );
      if (!mounted || epoch != _epoch) {
        return null;
      }
      return report;
    } on LedgerException catch (error) {
      if (mounted && epoch == _epoch) {
        setState(() => _error = error.message);
      }
      return null;
    } catch (_) {
      if (mounted && epoch == _epoch) {
        setState(() => _error = 'The summary could not be loaded.');
      }
      return null;
    } finally {
      if (mounted && epoch == _epoch) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _view() async {
    if (!_periodValid()) {
      return;
    }
    final report = await _load();
    if (report != null && mounted) {
      _show(report);
    }
  }

  Future<void> _more() async {
    final report = await _load(offset: _rows.length);
    if (report != null && mounted) {
      _show(report, append: true);
    }
  }

  Future<void> _download(String extension) async {
    if (!_periodValid()) {
      return;
    }
    final epoch = _epoch;
    final report = await _load(export: true);
    if (report == null || !mounted || epoch != _epoch) {
      return;
    }
    final logo = extension == 'pdf'
        ? await companyLogoPng(widget.ledger, widget.token, widget.companyId)
        : null;
    if (!mounted || epoch != _epoch) {
      return;
    }
    final bytes = extension == 'pdf'
        ? await buildPortfolioPdf(report, logoPng: logo)
        : buildPortfolioXlsx(report);
    if (!mounted || epoch != _epoch) {
      return;
    }
    final saved = await widget.saveFile(
      portfolioFilename(report, extension),
      bytes,
    );
    if (mounted && epoch == _epoch) {
      _show(report);
      setState(() => _notice = saved);
    }
  }

  @override
  Widget build(BuildContext context) {
    final report = _report;
    final totals = report?['totals'] is Map
        ? (report!['totals'] as Map).cast<String, dynamic>()
        : const <String, dynamic>{};
    final totalRows =
        (report?['paging'] is Map
                ? (report!['paging'] as Map)['total_rows']
                : null)
            as num?;
    final period = report?['period'] is Map
        ? report!['period'] as Map
        : const {};
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            ZoomOutlineButton(
              key: const Key('projects-summary-back'),
              label: 'Back to projects',
              onPressed: _busy ? null : widget.onBack,
            ),
            const SizedBox(width: 12),
            Text('All Projects Summary', style: ZoomType.sectionTitle),
          ],
        ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 12,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.end,
          children: [
            ZoomChoiceBar(
              key: const Key('projects-summary-basis'),
              options: const [_allHistory, _customPeriod],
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
                  key: const Key('projects-summary-from'),
                  controller: _from,
                  label: 'From',
                  onEdited: _periodChanged,
                ),
              ),
            SizedBox(
              width: 180,
              child: AccountingDateField(
                key: const Key('projects-summary-to'),
                controller: _to,
                label: _basis == _customPeriod ? 'To' : 'Through',
                onEdited: _periodChanged,
              ),
            ),
            SizedBox(
              width: 220,
              child: DropdownButtonFormField<String>(
                key: const Key('projects-summary-stage'),
                initialValue: _stage,
                isExpanded: true,
                decoration: const InputDecoration(
                  labelText: 'Status',
                  isDense: true,
                ),
                items: [
                  const DropdownMenuItem(
                    value: 'all',
                    child: Text('All statuses'),
                  ),
                  for (final status in projectStatuses)
                    DropdownMenuItem(value: status.$1, child: Text(status.$2)),
                ],
                onChanged: (value) {
                  if (value == null) {
                    return;
                  }
                  _setStage(value);
                },
              ),
            ),
            SizedBox(
              width: 240,
              child: TextField(
                key: const Key('projects-summary-search'),
                controller: _search,
                decoration: const InputDecoration(
                  labelText: 'Search',
                  hintText: 'Code, name, or customer',
                ),
                onSubmitted: (_) => _view(),
              ),
            ),
          ],
        ),
        FieldErrorText(_periodError),
        const SizedBox(height: 12),
        ZoomButtonRow(
          children: [
            ZoomPrimaryButton(
              key: const Key('projects-summary-view'),
              label: 'View',
              onPressed: _busy ? null : _view,
            ),
            ZoomOutlineButton(
              key: const Key('projects-summary-pdf'),
              label: 'Download PDF',
              onPressed: _busy ? null : () => _download('pdf'),
            ),
            ZoomOutlineButton(
              key: const Key('projects-summary-excel'),
              label: 'Download Excel',
              onPressed: _busy ? null : () => _download('xlsx'),
            ),
          ],
        ),
        if (_error case final error?)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: ZoomNotice(
              error,
              key: const Key('projects-summary-error'),
              tone: ZoomTone.warning,
            ),
          ),
        if (_notice case final notice?)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: ZoomNotice(notice, key: const Key('projects-summary-saved')),
          ),
        if (_busy)
          const Padding(
            padding: EdgeInsets.all(16),
            child: Center(child: CircularProgressIndicator()),
          ),
        if (report != null) ...[
          const SizedBox(height: 16),
          Text(
            '${period['label'] ?? ''} · ${reportScopeText(report)} · Amounts in BHD. The total covers every matching project.',
            style: ZoomType.muted,
          ),
          const SizedBox(height: 8),
          ZoomListView<Map<String, dynamic>>(
            key: const Key('projects-summary-list'),
            selecting: false,
            columns: [
              ZoomColumn(
                id: 'code',
                label: 'Code',
                width: 110,
                text: (row) => '${row['code'] ?? ''}',
              ),
              ZoomColumn(
                id: 'name',
                label: 'Project',
                width: 200,
                flex: 2,
                text: (row) => '${row['name'] ?? ''}',
              ),
              ZoomColumn(
                id: 'status',
                label: 'Status',
                width: 120,
                text: (row) => projectStatusLabel(
                  '${row['status'] ?? row['stage'] ?? ''}',
                ),
              ),
              for (final (id, label) in const [
                ('posted_income', 'Income'),
                ('operating_expenses', 'Posted cost'),
                ('budget_cost', 'Budget'),
                ('operating_profit', 'Profit'),
                ('margin', 'Margin %'),
                ('capital_purchases', 'Capital'),
                ('cash_received', 'Cash in'),
                ('cash_paid', 'Cash out'),
                ('receivables_outstanding', 'Receivables'),
                ('payables_outstanding', 'Payables'),
              ])
                ZoomColumn(
                  id: id,
                  label: label,
                  numeric: true,
                  width: 120,
                  text: (row) => postedFigure(row[id]),
                ),
            ],
            rows: _rows,
            rowKey: (row) => '${row['id']}',
            onOpen: (row) {
              final from = period['from'];
              widget.onOpenProject(
                '${row['id']}',
                from == null || '$from'.isEmpty ? null : '$from',
                '${period['to'] ?? _toValue}',
              );
            },
            empty: _stage == 'all' && _search.text.trim().isEmpty
                ? 'No projects yet.'
                : 'No projects match.',
            totals: {
              'code': 'Total',
              'name': '${totals['project_count'] ?? _rows.length} projects',
              for (final id in const [
                'posted_income',
                'operating_expenses',
                'operating_profit',
                'margin',
                'capital_purchases',
                'cash_received',
                'cash_paid',
                'receivables_outstanding',
                'payables_outstanding',
              ])
                id: postedFigure(totals[id]),
            },
          ),
          if (totalRows != null && _rows.length < totalRows)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Row(
                children: [
                  Text('Showing ${_rows.length} of $totalRows'),
                  const SizedBox(width: 12),
                  ZoomOutlineButton(
                    key: const Key('projects-summary-more'),
                    label: 'Show more',
                    onPressed: _busy ? null : _more,
                  ),
                ],
              ),
            ),
        ],
      ],
    );
  }
}
