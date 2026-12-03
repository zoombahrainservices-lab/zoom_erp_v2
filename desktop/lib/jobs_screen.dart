import 'package:flutter/material.dart';

import 'amount_input.dart';
import 'date_fields.dart';
import 'money.dart';
import 'job_workspace.dart';
import 'jobs_api.dart';
import 'ledger_api.dart';
import 'party_search_field.dart';
import 'project_portfolio_panel.dart';
import 'project_reports_panel.dart';
import 'project_window_bar.dart';
import 'record_api.dart';
import 'report_chart.dart';
import 'sales_api.dart';
import 'shell/zoom_nav.dart';
import 'ui/list_memory.dart';
import 'ui/zoom_control_panel.dart';
import 'ui/zoom_kanban.dart';
import 'ui/zoom_list_view.dart';
import 'zoom_design.dart';

const jobStages = projectStatuses;

List<Widget> _withFieldGaps(List<Widget> fields) {
  return [
    for (var index = 0; index < fields.length; index += 1) ...[
      if (index > 0) const SizedBox(height: ZoomSpace.field),
      fields[index],
    ],
  ];
}

String jobStageLabel(String stage) => projectStatusLabel(stage);

ZoomTone jobStageTone(String stage) => switch (stage) {
  'in_progress' => ZoomTone.info,
  'done' => ZoomTone.success,
  'pending' || 'cancelled' => ZoomTone.neutral,
  _ => ZoomTone.warning,
};

/// Jobs as a list or a stage board. In profitability mode the same server
/// figures are shown for a period, as a report.
class JobsScreen extends StatefulWidget {
  const JobsScreen({
    required this.sales,
    required this.ledger,
    required this.token,
    required this.companyId,
    required this.role,
    this.companyName,
    this.profitability = false,
    this.initialJobId,
    super.key,
  });

  final SalesApi sales;
  final LedgerApi ledger;
  final String token;
  final String companyId;
  final String role;
  final String? companyName;
  final bool profitability;
  final String? initialJobId;

  @override
  State<JobsScreen> createState() => _JobsScreenState();
}

class _JobsScreenState extends State<JobsScreen> with RefreshOnChange {
  late final _jobs = JobsApi(widget.sales);
  late final _records = RecordApi(widget.sales);
  final _generation = LoadGeneration();
  ProjectWindow? _window;
  List<Map<String, dynamic>> _rows = const [];
  List<Map<String, dynamic>> _verticals = const [];
  var _unassignedVisible = false;
  Map<String, dynamic> _page = const {};
  var _loading = false;
  String? _error;
  String? _openJobId;
  var _summary = false;
  Map<String, dynamic>? _portfolio;
  String? _portfolioFrom;
  String? _portfolioTo;
  var _portfolioCustom = false;
  ProjectReportRequest? _reportRequest;
  var _started = false;

  bool get _canWrite =>
      widget.role == 'company_administrator' || widget.role == 'accountant';

  ListState get _memory =>
      ListMemoryScope.of(context)
          .of(widget.profitability ? 'job-profitability' : 'jobs');

  @override
  void initState() {
    super.initState();
    _openJobId = widget.initialJobId;
    final now = DateTime.now();
    if (widget.profitability) {
      _window = ProjectWindow.period(
        dateToApi(DateTime(now.year, 1, 1)),
        dateToApi(now),
      );
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_started) {
      _started = true;
      _load();
    }
  }

  @override
  void refreshData() => _load();

  Future<void> _load() async {
    final memory = _memory;
    final generation = _generation.begin();
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final verticalsFuture = _readVerticals();
      final page = await _jobs.jobs(
        widget.token,
        widget.companyId,
        search: memory.search,
        stage: _stageQuery(memory),
        responsible: memory.filters['responsible'],
        verticalId: _verticalQuery(memory),
        window: _window,
      );
      final verticals = await verticalsFuture;
      if (!mounted || !_generation.current(generation)) {
        return;
      }
      setState(() {
        _page = page;
        _rows = JobsApi.rows(page['jobs']);
        if (verticals != null) {
          _verticals = JobsApi.rows(verticals['verticals']);
          _unassignedVisible = verticals['unassigned_visible'] == true;
        }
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

  Future<Map<String, dynamic>?> _readVerticals() async {
    try {
      return await _jobs.sales.get(
        widget.token,
        'companies/${widget.companyId}/verticals',
      );
    } on LedgerException {
      return null;
    }
  }

  /// The workspace vertical, or the vertical chosen in Filters.
  /// Whole company sends nothing. The project number is not consulted.
  String? _verticalQuery(ListState memory) {
    final scoped = widget.sales.scope.verticalId;
    if (scoped != null && scoped.isNotEmpty) {
      return null;
    }
    if (widget.sales.scope.query == 'unassigned') {
      return null;
    }
    final chosen = memory.filters['vertical'];
    if (chosen == null || chosen.isEmpty || chosen == 'all') {
      return null;
    }
    if (chosen == 'unassigned') {
      return _unassignedVisible ? 'unassigned' : null;
    }
    for (final vertical in _verticals) {
      if ('${vertical['code']}'.trim().toUpperCase() ==
          chosen.trim().toUpperCase()) {
        return '${vertical['id']}';
      }
    }
    return null;
  }

  ({String? verticalId, String? code, bool unassigned}) _verticalSelection(
    ListState memory,
  ) {
    final scoped = widget.sales.scope.verticalId;
    if (scoped != null && scoped.isNotEmpty) {
      return (verticalId: scoped, code: null, unassigned: false);
    }
    if (widget.sales.scope.query == 'unassigned') {
      return (verticalId: null, code: null, unassigned: true);
    }
    final chosen = memory.filters['vertical'];
    if (chosen == null || chosen.isEmpty || chosen == 'all') {
      return (verticalId: null, code: null, unassigned: false);
    }
    if (chosen == 'unassigned') {
      return (verticalId: null, code: null, unassigned: _unassignedVisible);
    }
    for (final vertical in _verticals) {
      if ('${vertical['code']}'.trim().toUpperCase() ==
          chosen.trim().toUpperCase()) {
        return (
          verticalId: '${vertical['id']}',
          code: null,
          unassigned: false,
        );
      }
    }
    return (verticalId: null, code: chosen, unassigned: false);
  }

  List<Map<String, dynamic>> _shownRows(ListState memory) {
    final selection = _verticalSelection(memory);
    return projectsMatchingVertical(
      _rows,
      verticalId: selection.verticalId,
      code: selection.code,
      unassigned: selection.unassigned,
    );
  }

  String? _verticalFacet(ListState memory) {
    final selection = _verticalSelection(memory);
    if (widget.sales.scope.verticalId?.isNotEmpty == true ||
        widget.sales.scope.query == 'unassigned') {
      return null;
    }
    if (selection.unassigned) {
      return 'Unassigned';
    }
    final id = selection.verticalId;
    if (id == null || id.isEmpty) {
      return null;
    }
    for (final vertical in _verticals) {
      if ('${vertical['id']}' == id) {
        return '${vertical['code']} · ${vertical['name']}';
      }
    }
    return null;
  }

  List<Map<String, dynamic>> _menuVerticals() {
    final scoped = widget.sales.scope.verticalId;
    if (scoped == null || scoped.isEmpty) {
      return _verticals;
    }
    return [
      for (final vertical in _verticals)
        if ('${vertical['id']}' == scoped) vertical,
    ];
  }

  /// No status is sent until the person chooses one. All statuses is the default.
  String? _stageQuery(ListState memory) {
    final value = memory.filters['stage'];
    if (value == null || value.isEmpty || value == 'all') {
      return null;
    }
    if (projectStatuses.any((status) => status.$1 == value)) {
      return value;
    }
    return null;
  }

  void _setFilter(String key, String? value, {bool reload = true}) {
    final memory = _memory;
    setState(() {
      if (value == null || value.isEmpty || value == 'all') {
        memory.filters.remove(key);
      } else {
        memory.filters[key] = value;
      }
      if (reload) {
        _rows = const [];
        _page = const {};
        _error = null;
      }
    });
    if (reload) {
      _load();
    }
  }

  Future<void> _edit([Map<String, dynamic>? job]) async {
    final saved = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (context) => JobEditDialog(
        jobs: _jobs,
        records: _records,
        ledger: widget.ledger,
        token: widget.token,
        companyId: widget.companyId,
        job: job,
        label: 'project',
      ),
    );
    if (saved == null || !mounted) {
      return;
    }
    final savedStage = '${saved['stage'] ?? ''}';
    final showing = _memory.filters['stage'];
    if (showing != null &&
        showing.isNotEmpty &&
        showing != 'all' &&
        savedStage != showing) {
      _memory.filters.remove('stage');
    }
    announceChange();
    await _load();
    final id = saved['id'];
    if (job == null && id is String) {
      setState(() => _openJobId = id);
    }
  }

  Future<void> _moveStage(Map<String, dynamic> job, String stage) async {
    try {
      await _jobs.saveJob(
        widget.token,
        widget.companyId,
        {...jobBody(job), 'stage': stage},
        id: '${job['id']}',
        version: job['version'] as int?,
      );
      announceChange();
      await _load();
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final open = _openJobId;
    if (open != null) {
      return JobWorkspace(
        key: ValueKey('job-$open'),
        jobs: _jobs,
        records: _records,
        ledger: widget.ledger,
        token: widget.token,
        companyId: widget.companyId,
        companyName: widget.companyName,
        role: widget.role,
        jobId: open,
        initialWindow: _window ?? const ProjectWindow.lifetime(),
        reportRequest: _reportRequest,
        onRepeated: (jobId) => setState(() => _openJobId = jobId),
        onBack: () {
          setState(() {
            _openJobId = null;
            _reportRequest = null;
          });
          _load();
        },
      );
    }
    if (_summary) {
      return ProjectPortfolioPanel(
        jobs: _jobs,
        ledger: widget.ledger,
        token: widget.token,
        companyId: widget.companyId,
        cached: _portfolio,
        initialFrom: _portfolioFrom,
        initialTo: _portfolioTo,
        initialCustom: _portfolioCustom,
        onRemember: (report, from, to, custom) {
          _portfolio = report;
          _portfolioFrom = from;
          _portfolioTo = to;
          _portfolioCustom = custom;
        },
        onBack: () => setState(() => _summary = false),
        onOpenProject: (jobId, from, to) {
          setState(() {
            _openJobId = jobId;
            _reportRequest = ProjectReportRequest(from: from, to: to);
          });
        },
      );
    }
    final memory = _memory;
    final storedView = memory.filters['view'] ?? 'list';
    final view = widget.profitability || storedView == 'kanban'
        ? 'list'
        : storedView;
    final stage = _stageQuery(memory);
    final mine = memory.filters['responsible'] == 'me';
    final shown = _shownRows(memory);
    final verticalLabel = _verticalFacet(memory);
    final menuVerticals = _menuVerticals();
    final verticalSelection = _verticalSelection(memory);
    final workspaceVertical = widget.sales.scope.verticalId?.isNotEmpty == true;
    final unallocated = _page['unallocated'];
    final totals = _page['totals'] is Map ? _page['totals'] as Map : const {};
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ZoomControlPanel(
          crumbs: ZoomNav.maybeOf(context)?.crumbs() ?? const [],
          primaryLabel: _canWrite && !widget.profitability
              ? 'New project'
              : null,
          primaryKey: const Key('jobs-new'),
          onPrimary: () => _edit(),
          secondaryLabel:
              !widget.profitability && _page['costs_visible'] == true
              ? 'All Projects Summary'
              : null,
          secondaryKey: const Key('projects-summary-open'),
          onSecondary: () => setState(() => _summary = true),
          onRefresh: _load,
          refreshing: _loading,
          search: ZoomSearchBar(
            text: memory.search,
            hint: 'Search project number, name, or customer',
            facets: [
              if (stage != null)
                ZoomFacet(
                  label: 'Status',
                  value: projectStatusLabel(stage),
                  onRemove: () => _setFilter('stage', null),
                ),
              if (mine)
                ZoomFacet(
                  label: 'Responsible',
                  value: 'Me',
                  onRemove: () => _setFilter('responsible', null),
                ),
              if (verticalLabel != null)
                ZoomFacet(
                  label: 'Vertical',
                  value: verticalLabel,
                  onRemove: () => _setFilter('vertical', null),
                ),
            ],
            filterLabel: 'Vertical',
            filterIcon: Icons.account_tree_outlined,
            filterMenuKey: const Key('vertical-menu'),
            filters: [
              if (!workspaceVertical)
                ZoomMenuOption(
                  id: 'vertical:all',
                  label: 'All verticals',
                  selected:
                      !verticalSelection.unassigned &&
                      (verticalSelection.verticalId == null ||
                          verticalSelection.verticalId!.isEmpty),
                ),
              for (final vertical in menuVerticals)
                ZoomMenuOption(
                  id: 'vertical:${vertical['code']}',
                  label: '${vertical['code']} · ${vertical['name']}',
                  selected:
                      verticalSelection.verticalId == '${vertical['id']}',
                ),
              if (_unassignedVisible && !workspaceVertical)
                ZoomMenuOption(
                  id: 'vertical:unassigned',
                  label: 'Unassigned',
                  selected: verticalSelection.unassigned,
                ),
            ],
            altFilterLabel: 'Status',
            altFilterMenuKey: const Key('status-menu'),
            altFilters: [
              ZoomMenuOption(
                id: 'stage:all',
                label: 'All statuses',
                selected: stage == null,
              ),
              for (final status in projectStatuses)
                ZoomMenuOption(
                  id: 'stage:${status.$1}',
                  label: status.$2,
                  selected: stage == status.$1,
                ),
              ZoomMenuOption(
                id: 'responsible:me',
                label: 'My projects',
                selected: mine,
              ),
            ],
            onFilter: (id) {
              final (key, value) = switch (id.split(':')) {
                [final key, final value] => (key, value),
                _ => ('', ''),
              };
              if (key.isEmpty) {
                return;
              }
              if (key == 'vertical') {
                if (workspaceVertical) {
                  return;
                }
                if (value == 'all' || memory.filters[key] == value) {
                  _setFilter('vertical', null);
                  return;
                }
                _setFilter('vertical', value);
                return;
              }
              if (key == 'stage' &&
                  (value == 'all' || memory.filters[key] == value)) {
                _setFilter('stage', null);
                return;
              }
              _setFilter(key, memory.filters[key] == value ? null : value);
            },
            onSearch: (text) {
              memory.search = text.trim();
              _load();
            },
          ),
        ),
        if (_window case final window?) ...[
          const SizedBox(height: 12),
          ProjectWindowBar(
            initial: window,
            keyPrefix: 'jobs-period',
            busy: _loading,
            onShow: (window) {
              _window = window;
              _load();
            },
          ),
        ],
        const SizedBox(height: 12),
        if (unallocated is Map &&
            (unallocated['revenue'] != '0.000' ||
                unallocated['cost'] != '0.000'))
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: ZoomNotice(
              'Not attributed to any job${_window == null ? '' : ' (${_window!.label})'}: revenue BHD ${unallocated['revenue']}, cost BHD ${unallocated['cost']}. Job profit covers only attributed lines.',
              key: const Key('jobs-coverage'),
              tone: ZoomTone.warning,
            ),
          ),
        if (_costsHidden)
          const Padding(
            padding: EdgeInsets.only(bottom: 12),
            child: ZoomNotice(
              projectCostsHiddenNotice,
              key: Key('jobs-costs-hidden'),
            ),
          )
        else if (widget.profitability) ...[
          _profitChart(totals, unallocated is Map ? unallocated : const {}),
          const SizedBox(height: 12),
        ],
        if (view == 'kanban')
          _board()
        else
          ZoomListView<Map<String, dynamic>>(
            key: const Key('jobs-list'),
            columns: [
              ZoomColumn(
                id: 'code',
                label: 'Code',
                text: (row) => '${row['code']}',
                width: 110,
              ),
              ZoomColumn(
                id: 'name',
                label: 'Project',
                text: (row) => '${row['name']}',
                width: 200,
                flex: 2,
              ),
              if (!_costsHidden) ...[
                ZoomColumn(
                  id: 'margin',
                  label: 'Profit',
                  text: (row) => postedFigure(row['margin']),
                  numeric: true,
                  width: 110,
                ),
                ZoomColumn(
                  id: 'budget',
                  label: 'Profit plan',
                  text: (row) => _budgetProfit(row),
                  numeric: true,
                  width: 110,
                ),
              ],
              ZoomColumn(
                id: 'customer',
                label: 'Customer',
                text: (row) => '${row['customer_name'] ?? ''}',
                width: 160,
                optional: true,
              ),
              ZoomColumn(
                id: 'stage',
                label: 'Stage',
                text: (row) => jobStageLabel('${row['stage']}'),
                build: (row) => ZoomStatusTag(
                  jobStageLabel('${row['stage']}'),
                  tone: jobStageTone('${row['stage']}'),
                ),
                width: 120,
              ),
              ZoomColumn(
                id: 'responsible',
                label: 'Responsible',
                text: (row) => '${row['responsible'] ?? ''}',
                width: 130,
                optional: true,
              ),
              if (!_costsHidden) ...[
                ZoomColumn(
                  id: 'revenue',
                  label: 'Income',
                  text: (row) => postedFigure(row['revenue']),
                  numeric: true,
                  width: 110,
                ),
                ZoomColumn(
                  id: 'cost',
                  label: 'Posted cost',
                  text: (row) => postedFigure(row['cost']),
                  numeric: true,
                  width: 120,
                ),
                ZoomColumn(
                  id: 'budget_cost',
                  label: 'Budget',
                  text: (row) => postedFigure(row['budget_cost']),
                  numeric: true,
                  width: 110,
                ),
              ],
            ],
            rows: shown,
            rowKey: (row) => '${row['id']}',
            onOpen: (row) => setState(() => _openJobId = '${row['id']}'),
            loading: _loading && _rows.isEmpty,
            error: _error,
            onRetry: _load,
            empty: memory.search.isNotEmpty ||
                    stage != null ||
                    mine ||
                    verticalSelection.unassigned ||
                    (verticalSelection.verticalId?.isNotEmpty ?? false)
                ? 'No projects match.'
                : 'No projects yet.',
            emptyHint: _canWrite
                ? 'A job groups the invoices, bills, and expenses of one piece of work.'
                : null,
            totals: {
              if (totals['revenue'] != null) 'revenue': '${totals['revenue']}',
              if (totals['cost'] != null) 'cost': '${totals['cost']}',
              if (totals['margin'] != null) 'margin': '${totals['margin']}',
            },
            totalsLabel: 'Total of ${shown.length}',
          ),
        const SizedBox(height: 8),
        Text('${_page['basis'] ?? ''}', style: ZoomType.muted),
      ],
    );
  }

  Widget _profitChart(Map totals, Map unallocated) {
    final ranked = [..._shownRows(_memory)]
      ..sort(
        (left, right) =>
            reportAmount(right['margin'])
                .abs()
                .compareTo(reportAmount(left['margin']).abs()),
      );
    final shown = ranked.take(8).toList();
    final uncovered =
        '${unallocated['revenue'] ?? '0.000'}' != '0.000' ||
        '${unallocated['cost'] ?? '0.000'}' != '0.000';
    return ReportChart(
      subtitle: shown.length < _shownRows(_memory).length
          ? 'Revenue, cost, and job profit for the largest jobs. The list below has the jobs in this view. Lines with no job are shown as Not on a job.'
          : 'Revenue, cost, and job profit for each job in this view. Lines with no job are shown as Not on a job.',
      kpis: [
        ReportKpi('Revenue', reportBhd(totals['revenue'])),
        ReportKpi('Cost', reportBhd(totals['cost'])),
        ReportKpi(
          'Job profit',
          reportBhd(totals['margin']),
          color: reportTone(totals['margin']),
        ),
        if (uncovered)
          ReportKpi(
            'Not on a job',
            reportBhdDifference(unallocated['revenue'], unallocated['cost']),
            color: reportTone(
              reportBhdDifference(unallocated['revenue'], unallocated['cost']),
            ),
          ),
      ],
      measures: const [
        ReportMeasure('Revenue', ZoomColors.action),
        ReportMeasure('Cost', ZoomColors.warning),
        ReportMeasure('Job profit', ZoomColors.success),
      ],
      groups: [
        for (final row in shown)
          ReportBarGroup('${row['code']}  ${row['name']}', [
            '${row['revenue'] ?? '0.000'}',
            '${row['cost'] ?? '0.000'}',
            '${row['margin'] ?? '0.000'}',
          ]),
        if (uncovered)
          ReportBarGroup('Not on a job', [
            '${unallocated['revenue'] ?? '0.000'}',
            '${unallocated['cost'] ?? '0.000'}',
            reportBhdDifference(unallocated['revenue'], unallocated['cost']),
          ]),
      ],
    );
  }

  bool get _costsHidden => _page['costs_visible'] == false;

  String _budgetProfit(Map<String, dynamic> row) {
    final revenue = row['budget_revenue'];
    final cost = row['budget_cost'];
    if (revenue == null && cost == null) {
      return '—';
    }
    return reportBhdDifference(revenue, cost);
  }

  /// Search, vertical, or "My projects" is on, apart from a chosen status.
  bool _projectsFiltered(ListState memory) {
    return memory.search.trim().isNotEmpty ||
        memory.filters['responsible'] == 'me' ||
        _verticalFacet(memory) != null;
  }

  /// A chosen status is the only column. Any other filter keeps the statuses
  /// that still have a project. With no filter, every status stays visible.
  List<(String, String)> _visibleBoardColumns(
    ListState memory,
    List<Map<String, dynamic>> rows,
  ) {
    final stage = _stageQuery(memory);
    if (stage != null) {
      return [
        for (final column in jobStages)
          if (column.$1 == stage) column,
      ];
    }
    if (!_projectsFiltered(memory)) {
      return jobStages;
    }
    return [
      for (final column in jobStages)
        if (rows.any((row) => '${row['stage']}' == column.$1)) column,
    ];
  }

  Widget _board() {
    if (_error != null) {
      return ZoomNotice(_error!, tone: ZoomTone.danger);
    }
    final memory = _memory;
    final rows = _shownRows(memory);
    final columns = _visibleBoardColumns(memory, rows);
    if (columns.isEmpty) {
      return const ZoomNotice(
        'No projects match this filter.',
        key: Key('jobs-board-empty'),
      );
    }
    return ZoomKanban<Map<String, dynamic>>(
      key: const Key('jobs-board'),
      columns: columns,
      items: rows,
      columnOf: (row) => '${row['stage']}',
      card: (row) => ZoomKanbanCard(
        key: Key('job-card-${row['id']}'),
        title: '${row['code']}',
        lines: [
          '${row['name']}',
          '${row['customer_name'] ?? ''}',
          '${row['responsible'] ?? ''}',
        ],
        amount: _costsHidden ? null : 'Job profit BHD ${row['margin']}',
        onTap: () => setState(() => _openJobId = '${row['id']}'),
        menu: _canWrite
            ? PopupMenuButton<String>(
                key: Key('job-move-${row['id']}'),
                tooltip: 'Move to stage',
                icon: const Icon(Icons.more_horiz, size: 18),
                onSelected: (stage) => _moveStage(row, stage),
                itemBuilder: (context) => [
                  for (final stage in jobStages)
                    if (stage.$1 != row['stage'])
                      PopupMenuItem(
                        value: stage.$1,
                        child: Text('Move to ${stage.$2}'),
                      ),
                ],
              )
            : null,
      ),
    );
  }
}

/// Shown wherever project revenue, cost, and profit are withheld by role.
const projectCostsHiddenNotice =
    'Project costs and profit are not shown for your role.';

/// The editable fields of a job, for a full update.
Map<String, Object?> jobBody(Map<String, dynamic> job) => {
  'code': job['code'],
  'name': job['name'],
  'vertical_id': job['vertical_id'],
  'organization_id': job['organization_id'],
  'responsible_user_id': job['responsible_user_id'],
  'stage': job['stage'],
  'start_date': job['start_date'],
  'end_date': job['end_date'],
  'budget_revenue': job['budget_revenue'],
  'budget_cost': job['budget_cost'],
  'origin': job['origin'],
  'destination': job['destination'],
  'tracking_reference': job['tracking_reference'],
  'notes': job['notes'] ?? '',
  'default_activity_id': job['default_activity_id'],
  'default_expense_category_id': job['default_expense_category_id'],
};

class JobEditDialog extends StatefulWidget {
  const JobEditDialog({
    required this.jobs,
    required this.records,
    required this.ledger,
    required this.token,
    required this.companyId,
    this.job,
    this.initial,
    this.label = 'job',
    super.key,
  });

  final JobsApi jobs;
  final RecordApi records;
  final LedgerApi ledger;
  final String token;
  final String companyId;
  final Map<String, dynamic>? job;

  /// Prefilled fields of a new job, such as the client and vertical of the
  /// invoice it is created from. `cr_number` is shown, not saved; the server
  /// derives the Zoom CR from the vertical and the client.
  final Map<String, dynamic>? initial;

  /// `job`, or `project` when the job is created from a sales document.
  final String label;

  @override
  State<JobEditDialog> createState() => _JobEditDialogState();
}

class _JobEditDialogState extends State<JobEditDialog> {
  late final Map<String, dynamic>? _seed = widget.job ?? widget.initial;
  late final bool _creating = widget.job == null;
  late final bool _groupNumbering = _seed?['group_numbering'] == true;
  late final String? _verticalCode = _seed?['vertical_code'] as String?;
  late final String _createKey =
      'prj${DateTime.now().microsecondsSinceEpoch.toRadixString(16)}';
  late final _code = TextEditingController(
    text: _creating ? '' : '${_seed?['code'] ?? ''}',
  );
  late final _name = TextEditingController(text: '${_seed?['name'] ?? ''}');
  late final _start = TextEditingController(
    text: '${_seed?['start_date'] ?? ''}',
  );
  late final _end = TextEditingController(text: '${_seed?['end_date'] ?? ''}');
  late final _budgetRevenue = TextEditingController(
    text: groupAmount('${_seed?['budget_revenue'] ?? ''}'),
  );
  late final _budgetCost = TextEditingController(
    text: groupAmount('${_seed?['budget_cost'] ?? ''}'),
  );
  late final _notes = TextEditingController(text: '${_seed?['notes'] ?? ''}');
  late final _origin = TextEditingController(text: '${_seed?['origin'] ?? ''}');
  late final _destination = TextEditingController(
    text: '${_seed?['destination'] ?? ''}',
  );
  late final _tracking = TextEditingController(
    text: '${_seed?['tracking_reference'] ?? ''}',
  );
  late String _stage = '${_seed?['stage'] ?? 'planned'}';
  late String? _customerId = _seed?['organization_id'] as String?;
  late String? _responsibleId = _seed?['responsible_user_id'] as String?;
  late String? _defaultActivityId = _seed?['default_activity_id'] as String?;
  late String? _defaultCategoryId =
      _seed?['default_expense_category_id'] as String?;
  String? _propertyId;
  List<Map<String, dynamic>> _activities = const [];
  List<Map<String, dynamic>> _categories = const [];
  List<CompanyPerson> _people = const [];
  List<Map<String, dynamic>> _verticals = const [];
  String? _verticalId;
  late String _kind = '${_seed?['kind'] ?? 'standard'}';
  late final _unit = TextEditingController();
  late final _rent = TextEditingController();
  late final _currency = TextEditingController(text: 'BHD');
  late final _dueDays = TextEditingController(text: '0');
  late final _agreementStart = TextEditingController();
  late final _firstBilling = TextEditingController();
  late final _contractEnd = TextEditingController();
  late final _rate = TextEditingController();
  late final _rateDate = TextEditingController();
  late final _rateSource = TextEditingController();
  var _frequency = 'monthly';
  String? _taxCodeId;
  String? _incomeAccountId;
  List<Map<String, dynamic>> _taxCodes = const [];
  List<LedgerAccount> _incomeAccounts = const [];
  String? _previewInvoice;
  String? _previewDue;
  String? _previewPastCount;
  String? _previewPeriods;
  String? _previewUntil;
  String? _previewNote;
  var _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    widget.records.people(widget.token, widget.companyId).then((people) {
      if (mounted) {
        setState(() => _people = people);
      }
    }, onError: (_) {});
    widget.jobs.sales
        .get(widget.token, 'companies/${widget.companyId}/verticals')
        .then((json) {
          if (!mounted) {
            return;
          }
          final rows = JobsApi.rows(json['verticals']);
          final current = _seed?['vertical_id'] as String?;
          final scoped = widget.jobs.sales.scope.verticalId;
          String? chosen;
          if (!_groupNumbering) {
            if (scoped != null &&
                scoped.isNotEmpty &&
                rows.any((row) => row['id'] == scoped)) {
              chosen = scoped;
            } else if (rows.any((row) => row['id'] == current)) {
              chosen = current;
            } else if (_verticalCode != null && _verticalCode != 'ZGC') {
              for (final row in rows) {
                if ('${row['code']}'.toUpperCase() ==
                    _verticalCode.toUpperCase()) {
                  chosen = '${row['id']}';
                  break;
                }
              }
            } else if (rows.length == 1) {
              chosen = '${rows.first['id']}';
            }
            if (_creating && _kind == 'logistics_shipment') {
              for (final row in rows) {
                if ('${row['code']}'.toUpperCase() == 'LOG') {
                  chosen = '${row['id']}';
                  break;
                }
              }
            }
          }
          setState(() {
            _verticals = rows;
            _verticalId = chosen;
          });
        }, onError: (_) {});
    widget.jobs.sales
        .get(
          widget.token,
          'companies/${widget.companyId}/business-results/activities',
        )
        .then((json) {
          if (!mounted) {
            return;
          }
          setState(() {
            _activities = [
              for (final row in JobsApi.rows(json['activities']))
                if (row['archived'] != true || row['id'] == _defaultActivityId)
                  row,
            ];
          });
        }, onError: (_) {});
    widget.jobs.sales
        .get(widget.token, 'companies/${widget.companyId}/expense-categories')
        .then((json) {
          if (!mounted) {
            return;
          }
          final rows = JobsApi.rows(
            json['categories'] ?? json['expense_categories'],
          );
          setState(() {
            _categories = [
              for (final row in rows)
                if (row['active'] != false || row['id'] == _defaultCategoryId)
                  row,
            ];
          });
          }, onError: (_) {});
    widget.jobs.sales.taxCodes(widget.token, widget.companyId).then((codes) {
      if (mounted) {
        setState(() => _taxCodes = codes);
      }
    }, onError: (_) {});
    widget.ledger.accounts(widget.token, widget.companyId).then((accounts) {
      if (!mounted) {
        return;
      }
      final income = [
        for (final account in accounts)
          if (account.accountType == 'income' && account.active) account,
      ];
      setState(() {
        _incomeAccounts = income;
        if (_incomeAccountId == null && income.length == 1) {
          _incomeAccountId = income.first.id;
        }
      });
    }, onError: (_) {});
  }

  @override
  void dispose() {
    for (final controller in [
      _code,
      _name,
      _start,
      _end,
      _budgetRevenue,
      _budgetCost,
      _notes,
      _origin,
      _destination,
      _tracking,
      _unit,
      _rent,
      _currency,
      _dueDays,
      _agreementStart,
      _firstBilling,
      _contractEnd,
      _rate,
      _rateDate,
      _rateSource,
    ]) {
      controller.dispose();
    }
    super.dispose();
  }

  bool get _shipments => widget.jobs.sales.logisticsShipment;
  bool get _recurringProjects => widget.jobs.sales.recurringProject;

  String? _text(TextEditingController controller) {
    final text = controller.text.trim();
    return text.isEmpty ? null : text;
  }

  String? _amountOrNull(TextEditingController controller) {
    if (controller.text.trim().isEmpty) {
      return null;
    }
    return plainAmount(controller.text);
  }

  /// Creating inside a vertical already chooses it. The whole-company view
  /// still asks, unless the company has only one vertical.
  bool get _verticalFixed {
    if (_groupNumbering || !_creating) {
      return false;
    }
    final scoped = widget.jobs.sales.scope.verticalId;
    if (scoped != null && scoped.isNotEmpty) {
      return true;
    }
    return _verticals.length == 1;
  }

  String get _verticalLabel {
    for (final vertical in _verticals) {
      if ('${vertical['id']}' == _verticalId) {
        return '${vertical['code']} · ${vertical['name']}';
      }
    }
    return 'This vertical';
  }

  void _useLogisticsVertical() {
    for (final vertical in _verticals) {
      if ('${vertical['code']}'.toUpperCase() == 'LOG') {
        _verticalId = '${vertical['id']}';
        return;
      }
    }
  }

  Future<void> _save() async {
    if (_name.text.trim().isEmpty) {
      setState(
        () => _error = _creating
            ? 'Enter the project name.'
            : 'Enter the job code and name.',
      );
      return;
    }
    if (!_creating && _code.text.trim().isEmpty) {
      setState(() => _error = 'Enter the job code and name.');
      return;
    }
    if (_creating &&
        !_groupNumbering &&
        (_verticalId == null || _verticalId!.isEmpty)) {
      setState(
        () => _error = _kind == 'logistics_shipment'
            ? 'Zoom Logistics is not available for this company.'
            : 'Choose the business vertical for this job.',
      );
      return;
    }
    final start = dateFromApi(_start.text);
    final end = dateFromApi(_end.text);
    if (_start.text.trim().isNotEmpty && start == null) {
      setState(() => _error = 'Use a real start date, or leave it blank.');
      return;
    }
    if (_end.text.trim().isNotEmpty && end == null) {
      setState(() => _error = 'Use a real end date, or leave it blank.');
      return;
    }
    if (start != null && end != null && end.isBefore(start)) {
      setState(() => _error = 'The end date cannot be before the start date.');
      return;
    }
    if (_creating && _kind == 'recurring') {
      final first = dateFromApi(_firstBilling.text);
      final days = int.tryParse(_dueDays.text.trim());
      final currency = _currency.text.trim().toUpperCase();
      if (_customerId == null) {
        setState(() => _error = 'Choose the customer for this rental agreement.');
        return;
      }
      if (_propertyId == null || _propertyId!.isEmpty) {
        setState(
          () => _error = 'Choose the rental group for this tenant.',
        );
        return;
      }
      if (_responsibleId == null) {
        setState(
          () => _error = 'Choose the staff member who reviews the rent invoices.',
        );
        return;
      }
      if (_unit.text.trim().isEmpty) {
        setState(() => _error = 'Enter the office, unit, or service.');
        return;
      }
      if (_rent.text.trim().isEmpty) {
        setState(() => _error = 'Enter the rent amount.');
        return;
      }
      try {
        plainAmount(_rent.text);
        if (currency != 'BHD') {
          plainAmount(_rate.text);
        }
      } on MoneyException catch (error) {
        setState(() => _error = error.message);
        return;
      }
      if (_taxCodeId == null) {
        setState(() => _error = 'Choose a tax code.');
        return;
      }
      if (_incomeAccountId == null) {
        setState(() => _error = 'Choose an income account.');
        return;
      }
      final agreementStart = dateFromApi(_agreementStart.text);
      if (agreementStart == null) {
        setState(() => _error = 'Enter the agreement start date.');
        return;
      }
      if (first == null) {
        setState(() => _error = 'Enter Start ERP billing from.');
        return;
      }
      if (first.isBefore(agreementStart)) {
        setState(
          () => _error =
              'Start ERP billing from cannot be earlier than the agreement start date.',
        );
        return;
      }
      if (days == null || days < 0 || days > 365) {
        setState(
          () => _error = 'Payment is due on the invoice date or up to 365 days after it.',
        );
        return;
      }
      if (currency != 'BHD' &&
          (_rate.text.trim().isEmpty ||
              dateFromApi(_rateDate.text) == null ||
              _rateSource.text.trim().isEmpty)) {
        setState(
          () => _error = 'Enter the exchange rate, its date, and where it came from.',
        );
        return;
      }
      if (_name.text.trim().isEmpty) {
        _name.text = _unit.text.trim();
      }
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    final job = widget.job;
    try {
      final saved = await widget.jobs.saveJob(
        widget.token,
        widget.companyId,
        {
          if (job != null) ...jobBody(job),
          if (!_creating) 'code': _code.text.trim(),
          if (_creating) 'idempotency_key': _createKey,
          if (_creating && (_shipments || _recurringProjects)) 'kind': _kind,
          if (_creating && _kind == 'recurring')
            'recurring': {
              'property_activity_id': _propertyId,
              'unit_label': _unit.text.trim(),
              'rent_amount': plainAmount(_rent.text),
              'currency_code': _currency.text.trim().toUpperCase(),
              'tax_code_id': _taxCodeId,
              'revenue_account_id': _incomeAccountId,
              'frequency': _frequency,
              'agreement_start': dateToApi(dateFromApi(_agreementStart.text)!),
              'first_billing_date': dateToApi(dateFromApi(_firstBilling.text)!),
              'due_days': int.parse(_dueDays.text.trim()),
              if (dateFromApi(_contractEnd.text) != null)
                'contract_end': dateToApi(dateFromApi(_contractEnd.text)!),
              if (_currency.text.trim().toUpperCase() != 'BHD') ...{
                'accounting_rate': plainAmount(_rate.text),
                'rate_date': dateToApi(dateFromApi(_rateDate.text)!),
                'rate_source': _rateSource.text.trim(),
              },
            },
          if (_creating && _groupNumbering) 'group_numbering': true,
          'name': _name.text.trim(),
          'vertical_id': _groupNumbering ? null : _verticalId,
          'organization_id': _customerId,
          'responsible_user_id': _responsibleId,
          'stage': _stage,
          'start_date': _text(_start),
          'end_date': _text(_end),
          'budget_revenue': _amountOrNull(_budgetRevenue),
          'budget_cost': _amountOrNull(_budgetCost),
          if (_shipments) ...{
            'origin': _text(_origin),
            'destination': _text(_destination),
            'tracking_reference': _text(_tracking),
          },
          'notes': _notes.text.trim(),
          'default_activity_id': _defaultActivityId,
          'default_expense_category_id': _defaultCategoryId,
        },
        id: job?['id'] as String?,
        version: job?['version'] as int?,
      );
      if (!mounted) {
        return;
      }
      Navigator.of(context).pop(
        saved['job'] is Map<String, dynamic>
            ? saved['job'] as Map<String, dynamic>
            : saved,
      );
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _saving = false;
        _error = error.message;
      });
    } on MoneyException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _saving = false;
        _error = error.message;
      });
    }
  }

  Future<void> _previewRecurring() async {
    if (!_creating || _kind != 'recurring') {
      return;
    }
    final first = dateFromApi(_firstBilling.text);
    final days = int.tryParse(_dueDays.text.trim());
    if (first == null || days == null) {
      if (mounted) {
        setState(() {
          _previewInvoice = null;
          _previewDue = null;
          _previewPastCount = null;
          _previewPeriods = null;
          _previewUntil = null;
          _previewNote = null;
        });
      }
      return;
    }
    final end = dateFromApi(_contractEnd.text);
    try {
      final body = await widget.jobs.previewRecurring(
        widget.token,
        widget.companyId,
        {
          'frequency': _frequency,
          'first_billing_date': dateToApi(first),
          if (dateFromApi(_agreementStart.text) != null)
            'agreement_start': dateToApi(dateFromApi(_agreementStart.text)!),
          'due_days': days,
          if (end != null) 'contract_end': dateToApi(end),
        },
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _previewInvoice = '${body['next_invoice_date'] ?? ''}';
        _previewDue = '${body['payment_due_date'] ?? ''}';
        _previewPastCount = '${body['past_draft_count'] ?? '0'}';
        final periods = body['past_periods'];
        _previewPeriods = periods is List
            ? [
                for (final row in periods)
                  if (row is Map) '${row['label'] ?? row['date'] ?? ''}',
              ].where((label) => label.isNotEmpty).join(', ')
            : '';
        final until = '${body['no_draft_until'] ?? ''}'.trim();
        _previewUntil = until.isEmpty ? null : until;
        _previewNote = '${body['note'] ?? ''}'.trim();
      });
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _previewInvoice = null;
        _previewDue = null;
        _previewPastCount = null;
        _previewPeriods = null;
        _previewUntil = null;
        _previewNote = error.message;
      });
    }
  }

  List<Widget> _recurringFields() {
    final foreign = _currency.text.trim().toUpperCase() != 'BHD';
    final properties = [
      for (final row in _activities)
        if (row['rental_category_id'] != null && row['archived'] != true) row,
    ];
    final known = properties.any((row) => row['id'] == _propertyId);
    return [
      if (properties.isEmpty)
        const Text(
          'Add a rental group under Office Rental or Warehouse Rental before this agreement.',
        )
      else
        DropdownButtonFormField<String>(
          key: ValueKey('job-recurring-property-$_propertyId'),
          initialValue: known ? _propertyId : null,
          isExpanded: true,
          decoration: const InputDecoration(
            labelText: 'Rental group',
            helperText:
                'Edama Offices covers every office unit. Each warehouse is its own group. The unit stays on this agreement.',
          ),
          items: [
            for (final property in properties)
              DropdownMenuItem(
                value: '${property['id']}',
                child: Text('${property['name']}'),
              ),
          ],
          onChanged: (value) => setState(() => _propertyId = value),
        ),
      TextField(
        key: const Key('job-recurring-unit'),
        controller: _unit,
        decoration: const InputDecoration(
          labelText: 'Office, unit, or service',
        ),
      ),
      TextField(
        key: const Key('job-recurring-rent'),
        controller: _rent,
        inputFormatters: amountInputFormatters,
        decoration: const InputDecoration(
          labelText: 'Rent amount',
          helperText: 'BHD uses 3 decimals, such as 500.000.',
        ),
      ),
      TextField(
        key: const Key('job-recurring-currency'),
        controller: _currency,
        decoration: const InputDecoration(labelText: 'Currency'),
        onChanged: (_) => setState(() {}),
      ),
      if (foreign) ...[
        TextField(
          key: const Key('job-recurring-rate'),
          controller: _rate,
          inputFormatters: amountInputFormatters,
          decoration: const InputDecoration(labelText: 'Exchange rate into BHD'),
        ),
        AccountingDateField(
          controller: _rateDate,
          label: 'Rate date',
        ),
        TextField(
          key: const Key('job-recurring-rate-source'),
          controller: _rateSource,
          decoration: const InputDecoration(labelText: 'Rate source'),
        ),
      ],
      DropdownButtonFormField<String>(
        key: ValueKey('job-recurring-tax-${_taxCodes.length}'),
        initialValue: _taxCodes.any((row) => row['id'] == _taxCodeId)
            ? _taxCodeId
            : null,
        isExpanded: true,
        decoration: const InputDecoration(labelText: 'Tax code'),
        items: [
          for (final code in _taxCodes)
            DropdownMenuItem(
              value: '${code['id']}',
              child: Text('${code['code']} · ${code['name']}'),
            ),
        ],
        onChanged: (value) => setState(() => _taxCodeId = value),
      ),
      DropdownButtonFormField<String>(
        key: ValueKey('job-recurring-income-${_incomeAccounts.length}'),
        initialValue: _incomeAccounts.any((account) => account.id == _incomeAccountId)
            ? _incomeAccountId
            : null,
        isExpanded: true,
        decoration: const InputDecoration(
          labelText: 'Income account',
          helperText: 'Used on each rent invoice. The draft does not post income.',
        ),
        items: [
          for (final account in _incomeAccounts)
            DropdownMenuItem(
              value: account.id,
              child: Text('${account.code} · ${account.name}'),
            ),
        ],
        onChanged: (value) => setState(() => _incomeAccountId = value),
      ),
      DropdownButtonFormField<String>(
        key: const Key('job-recurring-frequency'),
        initialValue: _frequency,
        isExpanded: true,
        decoration: const InputDecoration(labelText: 'Billing frequency'),
        items: const [
          DropdownMenuItem(value: 'monthly', child: Text('Monthly')),
          DropdownMenuItem(value: 'quarterly', child: Text('Quarterly')),
          DropdownMenuItem(value: 'yearly', child: Text('Yearly')),
        ],
        onChanged: (value) {
          setState(() => _frequency = value ?? 'monthly');
          _previewRecurring();
        },
      ),
      AccountingDateField(
        key: const Key('job-recurring-agreement-start'),
        controller: _agreementStart,
        label: 'Agreement start date',
        onEdited: _previewRecurring,
      ),
      AccountingDateField(
        key: const Key('job-recurring-first'),
        controller: _firstBilling,
        label: 'Start ERP billing from',
        onEdited: _previewRecurring,
      ),
      const Text(
        'Drafts begin on this date. Months before it, including ones already invoiced by hand, are not created.',
        style: ZoomType.muted,
      ),
      TextField(
        key: const Key('job-recurring-due-days'),
        controller: _dueDays,
        decoration: const InputDecoration(
          labelText: 'Payment due date rule',
          helperText: 'Days after the invoice date. 0 means due on the invoice date.',
        ),
        onChanged: (_) => _previewRecurring(),
      ),
      AccountingDateField(
        key: const Key('job-recurring-contract-end'),
        controller: _contractEnd,
        label: 'Contract end date',
        onEdited: _previewRecurring,
      ),
      InputDecorator(
        key: const Key('job-recurring-preview'),
        decoration: const InputDecoration(labelText: 'Before saving'),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Drafts created now: ${_previewPastCount ?? '—'}',
              key: const Key('job-recurring-past-count'),
            ),
            Text(
              () {
                final periods = _previewPeriods;
                if (periods == null || periods.isEmpty) {
                  return 'Periods: none';
                }
                return 'Periods: $periods';
              }(),
              key: const Key('job-recurring-past-periods'),
            ),
            if (_previewUntil != null)
              Text(
                'No draft is created until $_previewUntil.',
                key: const Key('job-recurring-no-draft-until'),
              ),
            Text(
              'Next invoice date ${_previewInvoice ?? '—'}',
              key: const Key('job-recurring-next-invoice'),
            ),
            Text(
              'Payment due date ${_previewDue ?? '—'}',
              key: const Key('job-recurring-next-due'),
            ),
            if (_previewNote != null && _previewNote!.isNotEmpty)
              Text(_previewNote!, style: ZoomType.muted),
          ],
        ),
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(
        widget.job == null ? 'New ${widget.label}' : 'Edit ${widget.label}',
      ),
      content: SizedBox(
        width: 520,
        child: SingleChildScrollView(
          padding: const EdgeInsets.only(top: ZoomSpace.field),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ..._withFieldGaps([
                if (_creating)
                  const InputDecorator(
                    key: Key('job-code'),
                    decoration: InputDecoration(
                      labelText: 'Project number',
                      helperText: 'Assigned on save',
                    ),
                    child: Text('Assigned on save'),
                  )
                else
                  TextField(
                    key: const Key('job-code'),
                    controller: _code,
                    decoration: const InputDecoration(labelText: 'Code'),
                  ),
                if (_creating && (_shipments || _recurringProjects))
                  DropdownButtonFormField<String>(
                    key: const Key('job-kind'),
                    initialValue: _kind,
                    isExpanded: true,
                    decoration: const InputDecoration(labelText: 'Project type'),
                    items: [
                      const DropdownMenuItem(
                        value: 'standard',
                        child: Text('Project'),
                      ),
                      if (_shipments)
                        const DropdownMenuItem(
                          value: 'logistics_shipment',
                          child: Text('Logistics shipment'),
                        ),
                      if (_recurringProjects)
                        const DropdownMenuItem(
                          value: 'recurring',
                          child: Text('Recurring project'),
                        ),
                    ],
                    onChanged: (value) {
                      setState(() {
                        _kind = value ?? 'standard';
                        if (_kind == 'logistics_shipment') {
                          _useLogisticsVertical();
                        }
                      });
                      _previewRecurring();
                    },
                  )
                else if (_kind != 'standard')
                  InputDecorator(
                    key: const Key('job-kind'),
                    decoration: const InputDecoration(labelText: 'Project type'),
                    child: Text(
                      _kind == 'recurring'
                          ? 'Recurring project'
                          : 'Logistics shipment',
                    ),
                  ),
                if (_creating && _kind == 'logistics_shipment')
                  const Text(
                    'A logistics shipment keeps one customer invoice.',
                    style: ZoomType.muted,
                  ),
                if (_shipments) ...[
                  TextField(
                    key: const Key('job-origin'),
                    controller: _origin,
                    decoration: const InputDecoration(labelText: 'Origin'),
                  ),
                  TextField(
                    key: const Key('job-destination'),
                    controller: _destination,
                    decoration: const InputDecoration(labelText: 'Destination'),
                  ),
                  TextField(
                    key: const Key('job-tracking'),
                    controller: _tracking,
                    decoration: const InputDecoration(
                      labelText: 'Tracking reference',
                    ),
                  ),
                ],
                TextField(
                  key: const Key('job-name'),
                  controller: _name,
                  decoration: const InputDecoration(labelText: 'Name'),
                ),
                if (_kind != 'logistics_shipment' && _groupNumbering)
                  const InputDecorator(
                    key: Key('job-vertical'),
                    decoration: InputDecoration(
                      labelText: 'Business vertical',
                      helperText: 'Uses the invoice group numbering.',
                    ),
                    child: Text('Zoom Group'),
                  )
                else if (_kind != 'logistics_shipment' && _verticalFixed)
                  InputDecorator(
                    key: const Key('job-vertical'),
                    decoration: InputDecoration(
                      labelText: 'Business vertical',
                      helperText: widget.jobs.sales.scope.verticalId == null
                          ? 'This company has one business vertical.'
                          : 'Taken from the vertical you are working in.',
                    ),
                    child: Text(_verticalLabel),
                  )
                else if (_kind != 'logistics_shipment')
                  DropdownButtonFormField<String>(
                    key: ValueKey(
                      'job-vertical-${_verticalId ?? ''}-${_verticals.length}',
                    ),
                    initialValue:
                        _verticals.any((row) => row['id'] == _verticalId)
                        ? _verticalId
                        : null,
                    isExpanded: true,
                    decoration: const InputDecoration(
                      labelText: 'Business vertical',
                    ),
                    items: [
                      for (final vertical in _verticals)
                        DropdownMenuItem(
                          value: '${vertical['id']}',
                          child: Text(
                            '${vertical['code']} · ${vertical['name']}',
                          ),
                        ),
                    ],
                    onChanged: (value) => setState(() => _verticalId = value),
                  ),
                if (widget.job == null && widget.initial?['cr_number'] != null)
                  InputDecorator(
                    key: const Key('job-cr'),
                    decoration: const InputDecoration(
                      labelText: 'Zoom CR',
                      helperText: 'From the vertical and the client. Saving checks that they agree.',
                    ),
                    child: Text('${widget.initial!['cr_number']}'),
                  ),
                DropdownButtonFormField<String?>(
                  key: ValueKey(
                    'job-default-activity-${_defaultActivityId ?? ''}-${_activities.length}',
                  ),
                  initialValue:
                      _activities.any((row) => row['id'] == _defaultActivityId)
                      ? _defaultActivityId
                      : null,
                  isExpanded: true,
                  decoration: const InputDecoration(
                    labelText: 'Default activity',
                    helperText: 'Optional. A new project cost leaves this blank when it is empty.',
                  ),
                  items: [
                    const DropdownMenuItem<String?>(
                      value: null,
                      child: Text('No default'),
                    ),
                    for (final activity in _activities)
                      DropdownMenuItem<String?>(
                        value: '${activity['id']}',
                        child: Text('${activity['name'] ?? ''}'),
                      ),
                  ],
                  onChanged: (value) =>
                      setState(() => _defaultActivityId = value),
                ),
                DropdownButtonFormField<String?>(
                  key: ValueKey(
                    'job-default-category-${_defaultCategoryId ?? ''}-${_categories.length}',
                  ),
                  initialValue:
                      _categories.any((row) => row['id'] == _defaultCategoryId)
                      ? _defaultCategoryId
                      : null,
                  isExpanded: true,
                  decoration: const InputDecoration(
                    labelText: 'Default expense category',
                    helperText: 'Optional. A new project cost leaves this blank when it is empty.',
                  ),
                  items: [
                    const DropdownMenuItem<String?>(
                      value: null,
                      child: Text('No default'),
                    ),
                    for (final category in _categories)
                      DropdownMenuItem<String?>(
                        value: '${category['id']}',
                        child: Text('${category['name'] ?? ''}'),
                      ),
                  ],
                  onChanged: (value) =>
                      setState(() => _defaultCategoryId = value),
                ),
                PartySearchField(
                  ledger: widget.ledger,
                  token: widget.token,
                  companyId: widget.companyId,
                  role: 'customer',
                  label: 'Customer',
                  selectedId: _customerId,
                  allowEmpty: true,
                  emptySelectionLabel: 'No customer',
                  onSelected: (party) =>
                      setState(() => _customerId = party?['id'] as String?),
                ),
                DropdownButtonFormField<String?>(
                  key: ValueKey('job-responsible-${_people.length}'),
                  initialValue:
                      _people.any((person) => person.id == _responsibleId)
                      ? _responsibleId
                      : null,
                  isExpanded: true,
                  decoration: const InputDecoration(labelText: 'Responsible'),
                  items: [
                    const DropdownMenuItem<String?>(
                      value: null,
                      child: Text('Nobody'),
                    ),
                    for (final person in _people)
                      DropdownMenuItem<String?>(
                        value: person.id,
                        child: Text(person.username),
                      ),
                  ],
                  onChanged: (value) => setState(() => _responsibleId = value),
                ),
                if (_creating && _kind == 'recurring') ..._recurringFields(),
                DropdownButtonFormField<String>(
                  initialValue: _stage,
                  isExpanded: true,
                  decoration: const InputDecoration(labelText: 'Stage'),
                  items: [
                    for (final stage in jobStages)
                      DropdownMenuItem(value: stage.$1, child: Text(stage.$2)),
                  ],
                  onChanged: (value) =>
                      setState(() => _stage = value ?? _stage),
                ),
                if (!(_creating && _kind == 'recurring'))
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: AccountingDateField(
                              controller: _start,
                              label: 'Start date',
                            ),
                          ),
                          const SizedBox(width: ZoomSpace.field),
                          Expanded(
                            child: AccountingDateField(
                              controller: _end,
                              label: _kind == 'recurring'
                                  ? 'Contract end date'
                                  : 'End date',
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        _kind == 'recurring'
                            ? 'Optional. A contract end stops invoices after that day. Unpaid issued invoices stay open.'
                            : 'Optional. Leave the end date blank to keep the project open. A past end date does not complete it.',
                        style: ZoomType.muted,
                      ),
                    ],
                  ),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _budgetRevenue,
                        inputFormatters: amountInputFormatters,
                        decoration: const InputDecoration(
                          labelText: 'Budget revenue (BHD)',
                        ),
                      ),
                    ),
                    const SizedBox(width: ZoomSpace.field),
                    Expanded(
                      child: TextField(
                        controller: _budgetCost,
                        inputFormatters: amountInputFormatters,
                        decoration: const InputDecoration(
                          labelText: 'Budget cost (BHD)',
                        ),
                      ),
                    ),
                  ],
                ),
                TextField(
                  controller: _notes,
                  minLines: 3,
                  maxLines: 3,
                  decoration: const InputDecoration(labelText: 'Notes'),
                ),
              ]),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(top: ZoomSpace.chip),
                  child: Text(
                    _error!,
                    style: const TextStyle(color: ZoomColors.danger),
                  ),
                ),
            ],
          ),
        ),
      ),
      actions: [
        ZoomQuietButton(
          label: 'Cancel',
          onPressed: _saving ? null : () => Navigator.of(context).pop(),
        ),
        ZoomPrimaryButton(
          key: const Key('job-save'),
          label: _saving ? 'Saving...' : 'Save',
          onPressed: _saving ? null : _save,
        ),
      ],
    );
  }
}
