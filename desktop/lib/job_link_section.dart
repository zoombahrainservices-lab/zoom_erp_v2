import 'dart:async';

import 'package:flutter/material.dart';

import 'date_fields.dart';
import 'jobs_api.dart';
import 'jobs_screen.dart';
import 'ledger_api.dart';
import 'record_api.dart';
import 'ui/list_memory.dart';
import 'ui/zoom_record_form.dart';
import 'verticals.dart';
import 'zoom_design.dart';

/// Activity choice shown with the vertical while a draft is being entered.
class ActivityMenu extends StatelessWidget {
  const ActivityMenu({
    required this.activities,
    required this.activityId,
    required this.onChanged,
    this.enabled = true,
    super.key,
  });

  final List<Map<String, dynamic>> activities;
  final String? activityId;
  final ValueChanged<String?> onChanged;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final known = activities.any((row) => '${row['id']}' == activityId);
    final value = activityId == null || known ? activityId : activityId;
    return DropdownButtonFormField<String?>(
      key: ValueKey('activity-menu-$value-${activities.length}'),
      initialValue: value,
      isExpanded: true,
      decoration: const InputDecoration(
        labelText: 'Activity',
        helperText: 'Optional. Office Rent, Warehouse Rent, Advertising, and the others. Choosing a vertical does not choose this.',
        isDense: true,
      ),
      items: [
        const DropdownMenuItem<String?>(
          value: null,
          child: Text('No activity'),
        ),
        if (activityId != null && !known)
          DropdownMenuItem<String?>(
            value: activityId,
            child: Text(activityId!),
          ),
        for (final activity in activities)
          DropdownMenuItem<String?>(
            value: '${activity['id']}',
            child: Text('${activity['name'] ?? ''}'),
          ),
      ],
      onChanged: enabled ? onChanged : null,
    );
  }
}

/// The job of a document, and for invoices the responsible person and the
/// service date. Drafts can change them; once a document is posted its job
/// is fixed and its lines are shared between jobs from the job workspace.
class JobLinkSection extends StatefulWidget {
  const JobLinkSection({
    required this.jobs,
    required this.people,
    required this.token,
    required this.companyId,
    required this.kind,
    required this.documentId,
    required this.canWrite,
    this.onSaved,
    this.onActivities,
    this.ledger,
    super.key,
  });

  final JobsApi jobs;
  final RecordApi people;
  final String token;
  final String companyId;

  /// When given, a draft invoice offers Create Project.
  final LedgerApi? ledger;

  /// `sales_invoice`, `sales_quotation`, `supplier_bill`, or `direct_expense`.
  final String kind;

  /// Null until the draft has been saved once.
  final String? documentId;
  final bool canWrite;
  final VoidCallback? onSaved;

  /// The editor's activity menu uses the same list, so it is not fetched again.
  final ValueChanged<List<Map<String, dynamic>>>? onActivities;

  @override
  State<JobLinkSection> createState() => _JobLinkSectionState();
}

class _JobLinkSectionState extends State<JobLinkSection> {
  final _serviceDate = TextEditingController();
  List<Map<String, dynamic>> _jobOptions = const [];
  List<CompanyPerson> _people = const [];
  Map<String, dynamic>? _link;
  var _editable = false;
  String? _jobId;
  String? _activityId;
  String? _customerId;
  String? _responsibleId;
  List<Map<String, dynamic>> _activities = const [];
  List<Map<String, dynamic>> _customers = const [];
  var _loading = false;
  var _saving = false;
  String? _error;
  String? _notice;

  bool get _invoice => widget.kind == 'sales_invoice';

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(JobLinkSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.documentId != widget.documentId) {
      _load();
    }
  }

  @override
  void dispose() {
    _serviceDate.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final id = widget.documentId;
    if (id == null) {
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final link = await widget.jobs.link(
        widget.token,
        widget.companyId,
        widget.kind,
        id,
      );
      final jobs = await widget.jobs.jobs(
        widget.token,
        widget.companyId,
        stage: 'all',
      );
      final activities = await widget.jobs.sales.get(
        widget.token,
        'companies/${widget.companyId}/business-results/activities',
      );
      final customers = _invoice || widget.kind == 'sales_quotation'
          ? const <String, dynamic>{}
          : await widget.jobs.sales.get(
              widget.token,
              'companies/${widget.companyId}/organizations?role=customer&limit=200',
            );
      final people = _invoice
          ? await widget.people.people(widget.token, widget.companyId)
          : const <CompanyPerson>[];
      if (!mounted) {
        return;
      }
      final current = link['link'] as Map<String, dynamic>? ?? const {};
      setState(() {
        _link = current;
        _editable = link['editable'] == true;
        _jobId = current['job_id'] as String?;
        _activityId = current['activity_id'] as String?;
        _customerId = current['customer_organization_id'] as String?;
        _activities = [
          for (final activity in JobsApi.rows(activities['activities']))
            if (activity['archived'] != true || activity['id'] == _activityId)
              activity,
        ];
        _customers = JobsApi.rows(customers['organizations']);
        _responsibleId = current['responsible_user_id'] as String?;
        _serviceDate.text = '${current['service_date'] ?? ''}';
        _jobOptions = [
          for (final job in JobsApi.rows(jobs['jobs']))
            if (job['stage'] != 'cancelled' || job['id'] == _jobId) job,
        ];
        _people = people;
        _loading = false;
      });
      widget.onActivities?.call(_activities);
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

  Future<void> _save() async {
    final id = widget.documentId;
    if (id == null) {
      return;
    }
    final service = _serviceDate.text.trim();
    if (service.isNotEmpty && dateFromApi(service) == null) {
      setState(() => _error = 'Enter the service date as a date.');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
      _notice = null;
    });
    try {
      await widget.jobs.saveLink(
        widget.token,
        widget.companyId,
        widget.kind,
        id,
        {
          'job_id': _jobId,
          if (_invoice) 'responsible_user_id': _responsibleId,
          if (_invoice) 'service_date': service.isEmpty ? null : service,
          'classification': {
            'activity_id': _activityId,
            if (widget.kind != 'sales_quotation')
              'customer_organization_id': _customerId,
          },
        },
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _saving = false;
        _notice = 'Saved.';
      });
      widget.onSaved?.call();
      await _load();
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

  String _jobLabel(Map<String, dynamic> job) =>
      '${job['code']} · ${job['name']}';

  Future<void> _chooseProject() async {
    final picked = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (context) => ProjectPickerDialog(
        jobs: widget.jobs,
        token: widget.token,
        companyId: widget.companyId,
        organizationId: _link?['customer_organization_id'] as String?,
      ),
    );
    if (picked != null && mounted) {
      setState(() {
        if (!_jobOptions.any((job) => job['id'] == picked['id'])) {
          _jobOptions = [..._jobOptions, picked];
        }
        _jobId = '${picked['id']}';
      });
    }
  }

  Future<void> _createProject() async {
    final ledger = widget.ledger;
    final id = widget.documentId;
    if (ledger == null || id == null) {
      return;
    }
    String? cr;
    try {
      final summary = await widget.jobs.invoiceProjectSummary(
        widget.token,
        widget.companyId,
        id,
      );
      cr = (summary['invoice'] as Map?)?['cr_number'] as String?;
    } on LedgerException {
      cr = null;
    }
    if (!mounted) {
      return;
    }
    final link = _link ?? const <String, dynamic>{};
    final created = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (context) => JobEditDialog(
        jobs: widget.jobs,
        records: widget.people,
        ledger: ledger,
        token: widget.token,
        companyId: widget.companyId,
        label: 'project',
        initial: {
          'organization_id': link['customer_organization_id'],
          'vertical_id': link['vertical_id'],
          'cr_number': cr,
          'stage': 'in_progress',
        },
      ),
    );
    if (created == null || created['id'] == null || !mounted) {
      return;
    }
    setState(() {
      _jobOptions = [..._jobOptions, created];
      _jobId = '${created['id']}';
    });
    await _save();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.documentId == null) {
      return Text(
        'Save the draft first, then choose its ${_invoice ? 'project' : 'job'} here.',
        key: Key('job-link-unsaved'),
        style: ZoomType.muted,
      );
    }
    if (_loading && _link == null) {
      return const LinearProgressIndicator(minHeight: 2);
    }
    final link = _link ?? const <String, dynamic>{};
    final writable = widget.canWrite && _editable && !_saving;
    final jobLabel = _invoice ? 'Project' : 'Job';
    final chosen = _jobOptions.where((job) => job['id'] == _jobId).firstOrNull;
    final fields = <ZoomField>[
      if (writable && _invoice)
        ZoomField(
          jobLabel,
          Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                chosen != null
                    ? _jobLabel(chosen)
                    : _jobId == null
                    ? 'No project'
                    : '${link['job_code'] ?? ''} · ${link['job_name'] ?? ''}',
                key: const Key('job-link-project-name'),
              ),
              TextButton(
                key: const Key('job-link-project-search'),
                onPressed: _chooseProject,
                child: const Text('Search projects'),
              ),
              if (_jobId != null)
                TextButton(
                  key: const Key('job-link-project-clear'),
                  onPressed: () => setState(() => _jobId = null),
                  child: const Text('No project'),
                ),
              if (widget.ledger != null)
                TextButton(
                  key: const Key('job-link-project-create'),
                  onPressed: _createProject,
                  child: const Text('Create Project'),
                ),
            ],
          ),
          key: const Key('job-link-job'),
        )
      else if (writable)
        ZoomField(
          jobLabel,
          DropdownButtonFormField<String?>(
            key: ValueKey('job-link-$_jobId-${_jobOptions.length}'),
            initialValue: _jobId,
            isExpanded: true,
            decoration: const InputDecoration(isDense: true),
            items: [
              const DropdownMenuItem<String?>(
                value: null,
                child: Text('No job'),
              ),
              for (final job in _jobOptions)
                DropdownMenuItem<String?>(
                  value: '${job['id']}',
                  child: Text(_jobLabel(job), overflow: TextOverflow.ellipsis),
                ),
            ],
            onChanged: (value) => setState(() => _jobId = value),
          ),
          key: const Key('job-link-job'),
        )
      else
        ZoomField.text(
          jobLabel,
          link['job_code'] == null
              ? ''
              : '${link['job_code']} · ${link['job_name'] ?? ''}',
          key: const Key('job-link-job'),
        ),
      if (writable)
        ZoomField(
          'Activity',
          DropdownButtonFormField<String?>(
            key: ValueKey('job-link-activity-$_activityId'),
            initialValue: _activityId,
            isExpanded: true,
            decoration: const InputDecoration(isDense: true),
            items: [
              const DropdownMenuItem<String?>(
                value: null,
                child: Text('No activity'),
              ),
              for (final activity in _activities)
                DropdownMenuItem<String?>(
                  value: '${activity['id']}',
                  child: Text(
                    '${activity['name'] ?? ''}',
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
            ],
            onChanged: (value) => setState(() => _activityId = value),
          ),
          key: const Key('job-link-activity'),
        )
      else
        ZoomField.text('Activity', '${link['activity_name'] ?? ''}'),
      if (_invoice)
        ZoomField.text(
          'Customer attribution',
          'The invoice customer${link['customer_name'] == null ? '' : ': ${link['customer_name']}'}',
          key: const Key('job-link-customer'),
        )
      else if (widget.kind != 'sales_quotation' && writable)
        ZoomField(
          'Customer attribution',
          DropdownButtonFormField<String?>(
            key: ValueKey('job-link-customer-$_customerId'),
            initialValue: _customerId,
            isExpanded: true,
            decoration: const InputDecoration(isDense: true),
            items: [
              const DropdownMenuItem<String?>(
                value: null,
                child: Text('No customer — not the payee'),
              ),
              for (final customer in _customers)
                DropdownMenuItem<String?>(
                  value: '${customer['id']}',
                  child: Text(
                    '${customer['name'] ?? ''}',
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
            ],
            onChanged: (value) => setState(() => _customerId = value),
          ),
          key: const Key('job-link-customer'),
        )
      else if (widget.kind != 'sales_quotation')
        ZoomField.text(
          'Customer attribution',
          '${link['customer_name'] ?? ''}',
          key: const Key('job-link-customer'),
        ),
      if (_invoice && writable)
        ZoomField(
          'Responsible',
          DropdownButtonFormField<String?>(
            key: ValueKey('job-link-person-$_responsibleId-${_people.length}'),
            initialValue: _responsibleId,
            isExpanded: true,
            decoration: const InputDecoration(isDense: true),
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
        )
      else if (_invoice)
        ZoomField.text('Responsible', '${link['responsible'] ?? ''}'),
      if (_invoice && writable)
        ZoomField(
          'Service date',
          AccountingDateField(
            controller: _serviceDate,
            label: 'Service date',
            enabled: writable,
          ),
        )
      else if (_invoice)
        ZoomField.text(
          'Service date',
          dateFromApi('${link['service_date'] ?? ''}') == null
              ? ''
              : dateToDisplay(dateFromApi('${link['service_date']}')!),
        ),
    ];
    return Column(
      key: const Key('job-link-section'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ZoomFieldGroup(fields: fields),
        if (!_editable)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              'Posted documents keep the job, activity, and customer attribution. A later allocation does not change the posted entry.${_invoice ? ' An issued invoice with no project is linked from Project Summary below.' : ''}',
              style: ZoomType.muted,
            ),
          ),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              _error!,
              style: const TextStyle(color: ZoomColors.danger),
            ),
          ),
        if (_notice != null)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(_notice!, style: ZoomType.muted),
          ),
        if (writable)
          Align(
            alignment: Alignment.centerLeft,
            child: Padding(
              padding: const EdgeInsets.only(top: 8),
              child: ZoomOutlineButton(
                key: const Key('job-link-save'),
                label: _invoice ? 'Save project details' : 'Save job details',
                onPressed: _save,
              ),
            ),
          ),
      ],
    );
  }
}

/// A project with no customer stays available so the invoice can name one.
/// A project that already has a customer matches only that customer id.
bool projectCustomerMatches(Map<String, dynamic>? project, String? customerId) {
  if (project == null) {
    return true;
  }
  final owner = '${project['organization_id'] ?? ''}'.trim();
  if (owner.isEmpty) {
    return true;
  }
  return owner == customerId;
}

/// `ZGC` is the group scope and matches only a project with no vertical.
/// A project with no vertical can still be used in a company vertical; the
/// server checks the commercial registration on save.
bool projectVerticalMatches(
  Map<String, dynamic>? project,
  String verticalCode,
) {
  if (project == null) {
    return true;
  }
  final code = '${project['vertical_code'] ?? ''}'.trim();
  if (verticalCode == 'ZGC') {
    return code.isEmpty;
  }
  return code.isEmpty || code == verticalCode;
}

/// The invoice project field. A chosen customer limits the list to that
/// customer's projects in this company. With no customer, the list is every
/// project the signed-in user can use here. Typing narrows it by number,
/// name, or customer.
class ProjectSearchField extends StatefulWidget {
  const ProjectSearchField({
    required this.jobs,
    required this.token,
    required this.companyId,
    required this.onSelected,
    this.selected,
    this.organizationId,
    this.verticalCode,
    this.helperText,
    this.expanded = false,
    this.enabled = true,
    super.key,
  });

  final JobsApi jobs;
  final String token;
  final String companyId;
  final Map<String, dynamic>? selected;
  final String? organizationId;
  final String? verticalCode;
  final String? helperText;

  /// Opens the customer's projects so one can be chosen. A single project is
  /// selected by the invoice form instead.
  final bool expanded;
  final ValueChanged<Map<String, dynamic>?> onSelected;
  final bool enabled;

  @override
  State<ProjectSearchField> createState() => _ProjectSearchFieldState();
}

class _ProjectSearchFieldState extends State<ProjectSearchField> {
  late final TextEditingController _text = TextEditingController();
  late final FocusNode _focus = FocusNode();
  Timer? _debounce;
  Timer? _closeTimer;
  var _request = 0;
  var _open = false;
  var _loading = false;
  String? _error;
  List<Map<String, dynamic>> _rows = const [];
  Map<String, dynamic>? _selected;

  @override
  void initState() {
    super.initState();
    _focus.addListener(_onFocus);
    _apply(widget.selected);
  }

  @override
  void didUpdateWidget(ProjectSearchField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.selected?['id'] != _selected?['id'] ||
        widget.selected?['name'] != _selected?['name'] ||
        widget.selected?['code'] != _selected?['code']) {
      _apply(widget.selected);
    }
    if (widget.expanded && !oldWidget.expanded) {
      _closeTimer?.cancel();
      setState(() => _open = true);
      _search('');
    } else if (!widget.expanded && oldWidget.expanded) {
      _closeTimer?.cancel();
      setState(() {
        _open = false;
        _text.text = _selected == null ? '' : _label(_selected!);
      });
    }
    if (widget.organizationId != oldWidget.organizationId ||
        widget.verticalCode != oldWidget.verticalCode) {
      if (_open) {
        _search(_text.text);
      }
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _closeTimer?.cancel();
    _focus.removeListener(_onFocus);
    _focus.dispose();
    _text.dispose();
    super.dispose();
  }

  String _label(Map<String, dynamic> job) {
    final code = '${job['code'] ?? ''}'.trim();
    final name = '${job['name'] ?? ''}'.trim();
    return [code, name].where((part) => part.isNotEmpty).join(' · ');
  }

  String _projectSubtitle(Map<String, dynamic> job) {
    final customer = '${job['customer_name'] ?? ''}'.trim();
    final code = '${job['vertical_code'] ?? ''}'.trim();
    var vertical = '';
    if (code.isNotEmpty) {
      for (final item in tradingVerticals) {
        if (item.code == code) {
          vertical = item.name;
          break;
        }
      }
      if (vertical.isEmpty) {
        vertical = code;
      }
    }
    final who = customer.isEmpty ? 'No customer' : customer;
    return vertical.isEmpty ? who : '$who · $vertical';
  }

  void _apply(Map<String, dynamic>? job) {
    _selected = job;
    if (!_open) {
      _text.text = job == null ? '' : _label(job);
    }
  }

  void _onFocus() {
    if (_focus.hasFocus) {
      _closeTimer?.cancel();
      setState(() => _open = true);
      final showing = _selected != null && _text.text == _label(_selected!);
      _text.selection = TextSelection(
        baseOffset: 0,
        extentOffset: _text.text.length,
      );
      _search(showing ? '' : _text.text);
      return;
    }
    _closeTimer?.cancel();
    _closeTimer = Timer(const Duration(milliseconds: 200), () {
      if (!mounted || _focus.hasFocus || widget.expanded) {
        return;
      }
      setState(() {
        _open = false;
        _text.text = _selected == null ? '' : _label(_selected!);
      });
    });
  }

  void _schedule() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 300), () {
      _search(_text.text);
    });
  }

  Future<void> _search(String query) async {
    final request = ++_request;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final page = await widget.jobs.jobs(
        widget.token,
        widget.companyId,
        search: query.trim(),
        organizationId: widget.organizationId,
        verticalCode: widget.verticalCode,
        stage: 'all',
      );
      if (!mounted || request != _request) {
        return;
      }
      setState(() {
        _loading = false;
        _rows = [
          for (final job in JobsApi.rows(page['jobs']))
            if (job['stage'] != 'cancelled' || job['id'] == _selected?['id'])
              job,
        ];
      });
    } on LedgerException catch (error) {
      if (!mounted || request != _request) {
        return;
      }
      setState(() {
        _loading = false;
        _error = error.message;
        _rows = const [];
      });
    }
  }

  void _choose(Map<String, dynamic>? job) {
    _debounce?.cancel();
    setState(() {
      _selected = job;
      _open = false;
      _text.text = job == null ? '' : _label(job);
    });
    _focus.unfocus();
    widget.onSelected(job);
  }

  void _clear() {
    _debounce?.cancel();
    _text.clear();
    setState(() {
      _selected = null;
      _open = true;
    });
    widget.onSelected(null);
    _focus.requestFocus();
    _search('');
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          key: const Key('invoice-project-search'),
          controller: _text,
          focusNode: _focus,
          enabled: widget.enabled,
          onTap: widget.enabled
              ? () {
                  setState(() => _open = true);
                  _focus.requestFocus();
                }
              : null,
          onChanged: (_) {
            setState(() => _open = true);
            _schedule();
          },
          decoration: InputDecoration(
            labelText: 'Project',
            hintText: 'Search projects',
            helperText: widget.helperText,
            suffixIcon: IconButton(
              key: const Key('invoice-project-clear'),
              tooltip: 'Clear project',
              onPressed: widget.enabled ? _clear : null,
              icon: const Icon(Icons.close),
            ),
          ),
        ),
        if (_open)
          Material(
            elevation: 2,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 280),
              child: _results(),
            ),
          ),
      ],
    );
  }

  Widget _results() {
    if (_loading && _rows.isEmpty) {
      return const ListTile(dense: true, title: Text('Searching…'));
    }
    if (_error != null) {
      return ListTile(dense: true, title: Text(_error!));
    }
    if (_rows.isEmpty) {
      final customer = widget.organizationId?.trim() ?? '';
      return ListTile(
        dense: true,
        title: Text(
          customer.isEmpty
              ? 'No projects yet.'
              : 'No projects for this customer.',
        ),
      );
    }
    return ListView(
      shrinkWrap: true,
      children: [
        for (final job in _rows)
          ListTile(
            key: Key('invoice-project-option-${job['id']}'),
            dense: true,
            selected: job['id'] == _selected?['id'],
            title: Text(_label(job), overflow: TextOverflow.ellipsis),
            subtitle: Text(
              _projectSubtitle(job),
              overflow: TextOverflow.ellipsis,
            ),
            onTap: () => _choose(job),
          ),
      ],
    );
  }
}

/// Searches the company's projects (Operations > Projects) by code, name, or
/// client. The client's own projects are listed first.
class ProjectPickerDialog extends StatefulWidget {
  const ProjectPickerDialog({
    required this.jobs,
    required this.token,
    required this.companyId,
    this.organizationId,
    this.title = 'Choose project',
    super.key,
  });

  final JobsApi jobs;
  final String token;
  final String companyId;
  final String? organizationId;
  final String title;

  @override
  State<ProjectPickerDialog> createState() => _ProjectPickerDialogState();
}

class _ProjectPickerDialogState extends State<ProjectPickerDialog> {
  final _search = TextEditingController();
  final _generation = LoadGeneration();
  List<Map<String, dynamic>> _rows = const [];
  var _loading = false;
  String? _error;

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
      final page = await widget.jobs.jobs(
        widget.token,
        widget.companyId,
        search: _search.text,
        stage: 'all',
      );
      if (!mounted || !_generation.current(generation)) {
        return;
      }
      final client = widget.organizationId;
      final rows =
          [
            for (final job in JobsApi.rows(page['jobs']))
              if (job['stage'] != 'cancelled') job,
          ]..sort((a, b) {
            final mineA = client != null && a['organization_id'] == client;
            final mineB = client != null && b['organization_id'] == client;
            return mineA == mineB ? 0 : (mineA ? -1 : 1);
          });
      setState(() {
        _rows = rows;
        _loading = false;
      });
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
    return AlertDialog(
      title: Text(widget.title),
      content: SizedBox(
        width: 520,
        height: 400,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              key: const Key('project-picker-search'),
              controller: _search,
              autofocus: true,
              decoration: const InputDecoration(
                labelText: 'Search code, name, or client',
                prefixIcon: Icon(Icons.search),
              ),
              onSubmitted: (_) => _find(),
              onChanged: (_) => _find(),
            ),
            const SizedBox(height: 8),
            if (_loading) const LinearProgressIndicator(),
            if (_error != null)
              Text(_error!, style: const TextStyle(color: ZoomColors.danger)),
            Expanded(
              child: _rows.isEmpty && !_loading
                  ? const Center(
                      child: Text('No projects match.', style: ZoomType.muted),
                    )
                  : ListView(
                      children: [
                        for (final job in _rows)
                          ListTile(
                            key: Key('project-picker-${job['id']}'),
                            dense: true,
                            title: Text('${job['code']} · ${job['name']}'),
                            subtitle: Text(
                              [
                                jobStageLabel('${job['stage']}'),
                                '${job['customer_name'] ?? 'No client'}',
                                if (job['vertical_code'] != null)
                                  '${job['vertical_code']}',
                                if (job['cr_number'] != null)
                                  'CR ${job['cr_number']}',
                              ].join(' · '),
                            ),
                            onTap: () => Navigator.of(context).pop(job),
                          ),
                      ],
                    ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
      ],
    );
  }
}
