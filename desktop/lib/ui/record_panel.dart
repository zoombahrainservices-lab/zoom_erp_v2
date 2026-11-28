import 'package:flutter/material.dart';

import '../date_fields.dart';
import '../ledger_api.dart';
import '../record_api.dart';
import '../zoom_design.dart';
import 'list_memory.dart';
import 'zoom_record_form.dart';

/// History, internal notes, follow-up activities, and attachments for one
/// record. Notes are internal only: nothing here sends a message to a
/// customer or supplier.
class RecordPanel extends StatelessWidget {
  const RecordPanel({
    required this.api,
    required this.token,
    required this.companyId,
    required this.kind,
    required this.recordId,
    required this.canWrite,
    required this.canViewHistory,
    this.attachments,
    this.initialTab,
    super.key,
  });

  final RecordApi api;
  final String token;
  final String companyId;

  /// The record kind the server knows, such as `sales_invoice` or `job`.
  final String kind;
  final String recordId;
  final bool canWrite;

  /// Audit history is limited to administrators and accountants.
  final bool canViewHistory;
  final Widget? attachments;
  final String? initialTab;

  @override
  Widget build(BuildContext context) {
    final tabs = <ZoomFormTab>[
      ZoomFormTab('Notes', (_) => _NotesTab(panel: this)),
      ZoomFormTab('Activities', (_) => _ActivitiesTab(panel: this)),
      if (attachments != null) ZoomFormTab('Attachments', (_) => attachments!),
      if (canViewHistory)
        ZoomFormTab('History', (_) => _HistoryTab(panel: this)),
    ];
    final initial = tabs.indexWhere((tab) => tab.label == initialTab);
    return Container(
      key: const Key('record-panel'),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: ZoomColors.surface,
        border: Border.all(color: ZoomColors.line),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text('Notes and history', style: ZoomType.sectionTitle),
          const SizedBox(height: 8),
          ZoomFormTabs(
            key: ValueKey('record-panel-$kind-$recordId'),
            tabs: tabs,
            initial: initial < 0 ? 0 : initial,
          ),
        ],
      ),
    );
  }
}

String _actor(Object? value) {
  if (value is Map) {
    return '${value['username'] ?? ''}';
  }
  return '${value ?? ''}';
}

class _NotesTab extends StatefulWidget {
  const _NotesTab({required this.panel});

  final RecordPanel panel;

  @override
  State<_NotesTab> createState() => _NotesTabState();
}

class _NotesTabState extends State<_NotesTab> with RefreshOnChange {
  final _body = TextEditingController();
  final _loads = LoadGeneration();
  var _rows = const <Map<String, dynamic>>[];
  var _loading = true;
  var _saving = false;
  String? _error;

  RecordPanel get _p => widget.panel;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _body.dispose();
    super.dispose();
  }

  @override
  void refreshData() => _load();

  Future<void> _load() async {
    final generation = _loads.begin();
    setState(() => _loading = true);
    try {
      final rows = await _p.api.notes(
        _p.token,
        _p.companyId,
        _p.kind,
        _p.recordId,
      );
      if (!mounted || !_loads.current(generation)) {
        return;
      }
      setState(() {
        _rows = rows;
        _loading = false;
        _error = null;
      });
    } on LedgerException catch (error) {
      if (!mounted || !_loads.current(generation)) {
        return;
      }
      setState(() {
        _loading = false;
        _error = error.message;
      });
    }
  }

  Future<void> _add() async {
    final text = _body.text.trim();
    if (text.isEmpty || _saving) {
      return;
    }
    setState(() => _saving = true);
    try {
      await _p.api.addNote(_p.token, _p.companyId, _p.kind, _p.recordId, text);
      if (!mounted) {
        return;
      }
      _body.clear();
      setState(() => _saving = false);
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

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_p.canWrite) ...[
          TextField(
            key: const Key('note-body'),
            controller: _body,
            minLines: 2,
            maxLines: 5,
            maxLength: 4000,
            decoration: const InputDecoration(
              labelText: 'Internal note',
              helperText: 'Seen only by people in this company. It is not sent to anyone.',
            ),
          ),
          Align(
            alignment: Alignment.centerLeft,
            child: ZoomPrimaryButton(
              key: const Key('note-add'),
              label: _saving ? 'Saving...' : 'Add note',
              onPressed: _saving ? null : _add,
            ),
          ),
          const SizedBox(height: 12),
        ],
        if (_error != null)
          ZoomNotice(
            _error!,
            tone: ZoomTone.danger,
            action: 'Retry',
            onAction: _load,
          ),
        if (_loading && _rows.isEmpty)
          const LinearProgressIndicator(minHeight: 2),
        if (!_loading && _rows.isEmpty && _error == null)
          const Text(
            'No internal notes yet.',
            key: Key('notes-empty'),
            style: ZoomType.muted,
          ),
        for (final row in _rows)
          _Entry(
            icon: Icons.sticky_note_2_outlined,
            title: _actor(row['author']),
            when: instantToDisplay('${row['created_at'] ?? ''}'),
            body: '${row['body'] ?? ''}',
            tag: const ZoomStatusTag('Internal note', tone: ZoomTone.neutral),
          ),
      ],
    );
  }
}

class _ActivitiesTab extends StatefulWidget {
  const _ActivitiesTab({required this.panel});

  final RecordPanel panel;

  @override
  State<_ActivitiesTab> createState() => _ActivitiesTabState();
}

class _ActivitiesTabState extends State<_ActivitiesTab> with RefreshOnChange {
  final _summary = TextEditingController();
  final _note = TextEditingController();
  final _due = TextEditingController(text: dateToApi(DateTime.now()));
  final _loads = LoadGeneration();
  var _rows = const <Map<String, dynamic>>[];
  var _people = const <CompanyPerson>[];
  String? _assignee;
  var _loading = true;
  var _saving = false;
  var _composing = false;
  String? _error;

  RecordPanel get _p => widget.panel;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _summary.dispose();
    _note.dispose();
    _due.dispose();
    super.dispose();
  }

  @override
  void refreshData() => _load();

  Future<void> _load() async {
    final generation = _loads.begin();
    setState(() => _loading = true);
    try {
      final rows = await _p.api.activities(
        _p.token,
        _p.companyId,
        _p.kind,
        _p.recordId,
      );
      final people = _p.canWrite && _people.isEmpty
          ? await _p.api.people(_p.token, _p.companyId)
          : _people;
      if (!mounted || !_loads.current(generation)) {
        return;
      }
      setState(() {
        _rows = rows;
        _people = people;
        _loading = false;
        _error = null;
      });
    } on LedgerException catch (error) {
      if (!mounted || !_loads.current(generation)) {
        return;
      }
      setState(() {
        _loading = false;
        _error = error.message;
      });
    }
  }

  Future<void> _schedule() async {
    final summary = _summary.text.trim();
    if (summary.isEmpty) {
      setState(() => _error = 'Enter what needs to be done.');
      return;
    }
    if (dateFromApi(_due.text) == null) {
      setState(() => _error = 'Enter a due date.');
      return;
    }
    setState(() => _saving = true);
    try {
      await _p.api.addActivity(
        _p.token,
        _p.companyId,
        _p.kind,
        _p.recordId,
        summary: summary,
        dueDate: _due.text,
        note: _note.text.trim(),
        assignedTo: _assignee,
      );
      if (!mounted) {
        return;
      }
      _summary.clear();
      _note.clear();
      setState(() {
        _saving = false;
        _composing = false;
      });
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

  Future<void> _finish(String id, {bool cancel = false}) async {
    try {
      await _p.api.finishActivity(_p.token, _p.companyId, id, cancel: cancel);
      if (mounted) {
        await _load();
      }
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final today = dateToApi(DateTime.now());
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_p.canWrite && !_composing)
          Align(
            alignment: Alignment.centerLeft,
            child: ZoomOutlineButton(
              key: const Key('activity-new'),
              label: 'Schedule activity',
              onPressed: () => setState(() => _composing = true),
            ),
          ),
        if (_composing) ...[
          TextField(
            key: const Key('activity-summary'),
            controller: _summary,
            maxLength: 200,
            decoration: const InputDecoration(labelText: 'Follow-up'),
          ),
          const SizedBox(height: 8),
          AccountingDateField(controller: _due, label: 'Due date'),
          const SizedBox(height: 8),
          DropdownButtonFormField<String?>(
            key: const Key('activity-assignee'),
            initialValue: _assignee,
            decoration: const InputDecoration(labelText: 'Assigned to'),
            items: [
              const DropdownMenuItem(value: null, child: Text('Me')),
              for (final person in _people)
                DropdownMenuItem(
                  value: person.id,
                  child: Text(person.username),
                ),
            ],
            onChanged: (value) => setState(() => _assignee = value),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _note,
            maxLines: 3,
            maxLength: 2000,
            decoration: const InputDecoration(labelText: 'Details (internal)'),
          ),
          Wrap(
            spacing: 8,
            children: [
              ZoomPrimaryButton(
                key: const Key('activity-save'),
                label: _saving ? 'Saving...' : 'Schedule',
                onPressed: _saving ? null : _schedule,
              ),
              ZoomQuietButton(
                label: 'Cancel',
                onPressed: () => setState(() => _composing = false),
              ),
            ],
          ),
        ],
        const SizedBox(height: 12),
        if (_error != null)
          ZoomNotice(
            _error!,
            tone: ZoomTone.danger,
            action: 'Retry',
            onAction: _load,
          ),
        if (_loading && _rows.isEmpty)
          const LinearProgressIndicator(minHeight: 2),
        if (!_loading && _rows.isEmpty && _error == null)
          const Text(
            'No activities scheduled.',
            key: Key('activities-empty'),
            style: ZoomType.muted,
          ),
        for (final row in _rows)
          _Entry(
            icon: Icons.event_note_outlined,
            title: '${row['summary'] ?? ''}',
            when:
                'Due ${dateFromApi('${row['due_date'] ?? ''}') == null ? '' : dateToDisplay(dateFromApi('${row['due_date']}')!)}'
                ' · ${_actor(row['assigned_to'])}',
            body: '${row['note'] ?? ''}',
            tag: row['state'] == 'open'
                ? ZoomStatusTag(
                    '${row['due_date']}'.compareTo(today) < 0 ? 'Late' : 'Open',
                    tone: '${row['due_date']}'.compareTo(today) < 0
                        ? ZoomTone.danger
                        : ZoomTone.info,
                  )
                : ZoomStatusTag.state('${row['state'] ?? ''}'),
            actions: row['state'] == 'open' && _p.canWrite
                ? [
                    ZoomQuietButton(
                      label: 'Mark done',
                      onPressed: () => _finish('${row['id']}'),
                    ),
                    ZoomQuietButton(
                      label: 'Cancel',
                      onPressed: () => _finish('${row['id']}', cancel: true),
                    ),
                  ]
                : const [],
          ),
      ],
    );
  }
}

class _HistoryTab extends StatefulWidget {
  const _HistoryTab({required this.panel});

  final RecordPanel panel;

  @override
  State<_HistoryTab> createState() => _HistoryTabState();
}

class _HistoryTabState extends State<_HistoryTab> with RefreshOnChange {
  final _loads = LoadGeneration();
  var _rows = const <Map<String, dynamic>>[];
  var _loading = true;
  String? _error;

  RecordPanel get _p => widget.panel;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void refreshData() => _load();

  Future<void> _load() async {
    final generation = _loads.begin();
    setState(() => _loading = true);
    try {
      final rows = await _p.api.history(
        _p.token,
        _p.companyId,
        _p.kind,
        _p.recordId,
      );
      if (!mounted || !_loads.current(generation)) {
        return;
      }
      setState(() {
        _rows = rows;
        _loading = false;
        _error = null;
      });
    } on LedgerException catch (error) {
      if (!mounted || !_loads.current(generation)) {
        return;
      }
      setState(() {
        _loading = false;
        _error = error.message;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_error != null)
          ZoomNotice(
            _error!,
            tone: ZoomTone.danger,
            action: 'Retry',
            onAction: _load,
          ),
        if (_loading && _rows.isEmpty)
          const LinearProgressIndicator(minHeight: 2),
        if (!_loading && _rows.isEmpty && _error == null)
          const Text(
            'No recorded changes.',
            key: Key('history-empty'),
            style: ZoomType.muted,
          ),
        for (final row in _rows)
          _Entry(
            icon: Icons.history,
            title: _actor(row['actor']).isEmpty
                ? 'System'
                : _actor(row['actor']),
            when: instantToDisplay('${row['occurred_at'] ?? ''}'),
            body: [
              zoomStateLabel('${row['event_type'] ?? ''}'),
              if ('${row['detail'] ?? ''}'.isNotEmpty) '${row['detail']}',
            ].join(' — '),
            tag: row['outcome'] == 'failure'
                ? const ZoomStatusTag('Refused', tone: ZoomTone.danger)
                : null,
          ),
      ],
    );
  }
}

class _Entry extends StatelessWidget {
  const _Entry({
    required this.icon,
    required this.title,
    required this.when,
    required this.body,
    this.tag,
    this.actions = const [],
  });

  final IconData icon;
  final String title;
  final String when;
  final String body;
  final Widget? tag;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 8),
      decoration: const BoxDecoration(
        border: Border(bottom: BorderSide(color: ZoomColors.lineSoft)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 18, color: ZoomColors.muted),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      title,
                      style: ZoomType.body.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Text(when, style: ZoomType.muted),
                    ?tag,
                  ],
                ),
                if (body.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(body, style: ZoomType.body),
                ],
                if (actions.isNotEmpty) Wrap(spacing: 4, children: actions),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
