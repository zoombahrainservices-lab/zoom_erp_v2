import 'package:flutter/material.dart';

import 'date_fields.dart';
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

const jobStages = [
  ('planned', 'Planned'),
  ('in_progress', 'In progress'),
  ('done', 'Completed'),
  ('cancelled', 'Cancelled'),
];

List<Widget> _withFieldGaps(List<Widget> fields) {
  return [
    for (var index = 0; index < fields.length; index += 1) ...[
      if (index > 0) const SizedBox(height: ZoomSpace.field),
      fields[index],
    ],
  ];
}

String jobStageLabel(String stage) => jobStages
    .firstWhere((option) => option.$1 == stage, orElse: () => (stage, stage))
    .$2;

ZoomTone jobStageTone(String stage) => switch (stage) {
  'in_progress' => ZoomTone.info,
  'done' => ZoomTone.success,
  'cancelled' => ZoomTone.neutral,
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
      final page = await _jobs.jobs(
        widget.token,
        widget.companyId,
        search: memory.search,
        stage: _stageQuery(_projectList(memory)),
        responsible: memory.filters['responsible'],
        window: _window,
      );
      if (!mounted || !_generation.current(generation)) {
        return;
      }
      setState(() {
        _page = page;
        _rows = JobsApi.rows(page['jobs']);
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

  /// Every project is shown until the person narrows the list to Active or Completed.
  String _projectList(ListState memory) {
    final value = memory.filters['list'];
    if (value == 'active' || value == 'completed' || value == 'all') {
      return value!;
    }
    return 'all';
  }

  String? _stageQuery(String list) => switch (list) {
    'all' => null,
    'completed' => 'completed',
    _ => 'active',
  };

  void _setFilter(String key, String? value) {
    final memory = _memory;
    setState(() {
      if (value == null) {
        memory.filters.remove(key);
      } else {
        memory.filters[key] = value;
      }
    });
    _load();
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
    final showing = _projectList(_memory);
    final shown = switch (showing) {
      'all' => true,
      'completed' => savedStage == 'done',
      _ => savedStage == 'planned' || savedStage == 'in_progress',
    };
    if (!shown) {
      _memory.filters.remove('list');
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
    final view = widget.profitability
        ? 'list'
        : (memory.filters['view'] ?? 'list');
    final list = _projectList(memory);
    final mine = memory.filters['responsible'] == 'me';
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
          views: widget.profitability
              ? const []
              : const [
                  ZoomViewOption('list', 'List', Icons.view_list_outlined),
                  ZoomViewOption('kanban', 'Board', Icons.view_kanban_outlined),
                ],
          view: view,
          onView: (id) => setState(() => memory.filters['view'] = id),
          search: ZoomSearchBar(
            text: memory.search,
            hint: 'Search project number, name, or customer',
            facets: [
              if (list == 'active' || list == 'completed')
                ZoomFacet(
                  label: 'Projects',
                  value: list == 'completed' ? 'Completed' : 'Active',
                  onRemove: () => _setFilter('list', null),
                ),
              if (mine)
                ZoomFacet(
                  label: 'Responsible',
                  value: 'Me',
                  onRemove: () => _setFilter('responsible', null),
                ),
            ],
            filters: [
              ZoomMenuOption(
                id: 'list:active',
                label: 'Active',
                selected: list == 'active',
                group: 'Projects',
              ),
              ZoomMenuOption(
                id: 'list:completed',
                label: 'Completed',
                selected: list == 'completed',
                group: 'Projects',
              ),
              ZoomMenuOption(
                id: 'list:all',
                label: 'All projects',
                selected: list == 'all',
                group: 'Projects',
              ),
              ZoomMenuOption(
                id: 'responsible:me',
                label: 'My projects',
                selected: mine,
                group: 'Responsible',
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
                  text: (row) =>
                      row['margin'] == null ? '—' : '${row['margin']}',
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
                  text: (row) => '${row['revenue'] ?? ''}',
                  numeric: true,
                  width: 110,
                ),
                ZoomColumn(
                  id: 'cost',
                  label: 'Expense',
                  text: (row) => '${row['cost'] ?? ''}',
                  numeric: true,
                  width: 110,
                ),
              ],
            ],
            rows: _rows,
            rowKey: (row) => '${row['id']}',
            onOpen: (row) => setState(() => _openJobId = '${row['id']}'),
            loading: _loading && _rows.isEmpty,
            error: _error,
            onRetry: _load,
            empty: memory.search.isNotEmpty || list != 'all' || mine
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
            totalsLabel: 'Total of ${_rows.length}',
          ),
        const SizedBox(height: 8),
        Text('${_page['basis'] ?? ''}', style: ZoomType.muted),
      ],
    );
  }

  Widget _profitChart(Map totals, Map unallocated) {
    final ranked = [..._rows]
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
      subtitle: shown.length < _rows.length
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

  Widget _board() {
    if (_error != null) {
      return ZoomNotice(_error!, tone: ZoomTone.danger);
    }
    return ZoomKanban<Map<String, dynamic>>(
      key: const Key('jobs-board'),
      columns: jobStages,
      items: _rows,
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
    text: '${_seed?['budget_revenue'] ?? ''}',
  );
  late final _budgetCost = TextEditingController(
    text: '${_seed?['budget_cost'] ?? ''}',
  );
  late final _notes = TextEditingController(text: '${_seed?['notes'] ?? ''}');
  late String _stage = '${_seed?['stage'] ?? 'planned'}';
  late String? _customerId = _seed?['organization_id'] as String?;
  late String? _responsibleId = _seed?['responsible_user_id'] as String?;
  late String? _defaultActivityId = _seed?['default_activity_id'] as String?;
  late String? _defaultCategoryId =
      _seed?['default_expense_category_id'] as String?;
  List<Map<String, dynamic>> _activities = const [];
  List<Map<String, dynamic>> _categories = const [];
  List<CompanyPerson> _people = const [];
  List<Map<String, dynamic>> _verticals = const [];
  String? _verticalId;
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
          String? chosen;
          if (!_groupNumbering) {
            if (rows.any((row) => row['id'] == current)) {
              chosen = current;
            } else if (_verticalCode != null && _verticalCode != 'ZGC') {
              for (final row in rows) {
                if ('${row['code']}'.toUpperCase() ==
                    _verticalCode!.toUpperCase()) {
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
    ]) {
      controller.dispose();
    }
    super.dispose();
  }

  String? _text(TextEditingController controller) {
    final text = controller.text.trim();
    return text.isEmpty ? null : text;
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
      setState(() => _error = 'Choose the business vertical for this job.');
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
      setState(
        () => _error = 'The end date cannot be before the start date.',
      );
      return;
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
          if (_creating && _groupNumbering) 'group_numbering': true,
          'name': _name.text.trim(),
          'vertical_id': _groupNumbering ? null : _verticalId,
          'organization_id': _customerId,
          'responsible_user_id': _responsibleId,
          'stage': _stage,
          'start_date': _text(_start),
          'end_date': _text(_end),
          'budget_revenue': _text(_budgetRevenue),
          'budget_cost': _text(_budgetCost),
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
    }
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
                TextField(
                  key: const Key('job-name'),
                  controller: _name,
                  decoration: const InputDecoration(labelText: 'Name'),
                ),
                if (_groupNumbering)
                  const InputDecorator(
                    key: Key('job-vertical'),
                    decoration: InputDecoration(
                      labelText: 'Business vertical',
                      helperText: 'Uses the invoice group numbering.',
                    ),
                    child: Text('Zoom Group'),
                  )
                else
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
                  initialValue: _activities.any(
                    (row) => row['id'] == _defaultActivityId,
                  )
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
                  initialValue: _categories.any(
                    (row) => row['id'] == _defaultCategoryId,
                  )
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
                            label: 'End date',
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    const Text(
                      'Optional. Leave the end date blank to keep the project open. A past end date does not complete it.',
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
                        decoration: const InputDecoration(
                          labelText: 'Budget revenue (BHD)',
                        ),
                      ),
                    ),
                    const SizedBox(width: ZoomSpace.field),
                    Expanded(
                      child: TextField(
                        controller: _budgetCost,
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
