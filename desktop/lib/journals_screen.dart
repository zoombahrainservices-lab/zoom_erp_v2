import 'package:flutter/material.dart';

import 'date_fields.dart';
import 'ledger_api.dart';
import 'ledger_page.dart';
import 'money.dart';
import 'operation_recovery.dart';
import 'work_context.dart';
import 'zoom_design.dart';

class JournalsScreen extends StatefulWidget {
  const JournalsScreen({
    required this.api,
    required this.token,
    required this.companyId,
    required this.companyName,
    required this.role,
    this.embedded = false,
    this.onSignedOut,
    this.username = '',
    this.serverIdentity = '',
    super.key,
  });

  final LedgerApi api;
  final String token;
  final String companyId;
  final String companyName;
  final String role;
  final bool embedded;
  final VoidCallback? onSignedOut;
  final String username;
  final String serverIdentity;

  @override
  State<JournalsScreen> createState() => _JournalsScreenState();
}

class _LineEditors {
  _LineEditors(VoidCallback onChanged)
    : accountId = null,
      description = TextEditingController(),
      debit = TextEditingController(),
      credit = TextEditingController() {
    description.addListener(onChanged);
    debit.addListener(onChanged);
    credit.addListener(onChanged);
  }

  String? accountId;
  final TextEditingController description;
  final TextEditingController debit;
  final TextEditingController credit;

  void dispose() {
    description.dispose();
    debit.dispose();
    credit.dispose();
  }
}

class _JournalsScreenState extends State<JournalsScreen> {
  final _from = TextEditingController();
  final _to = TextEditingController();
  final _date = TextEditingController();
  final _description = TextEditingController();
  final _reference = TextEditingController();
  final List<_LineEditors> _lines = [];
  UnsavedWork? _work;
  var _silenceEdits = false;
  var _shownDirty = false;
  List<JournalSummary> _journals = const [];
  List<LedgerAccount> _accounts = const [];
  final List<String?> _cursors = [null];
  String _stateFilter = '';
  JournalEntry? _open;
  bool _editing = false;
  bool _busy = false;
  String? _error;
  String? _postKey;
  String? _postFingerprint;
  final _operations = OperationStore();
  String? _savedBody;
  String? _reverseKey;
  DateTime? _yearStart;
  DateTime? _yearEnd;

  bool get _canWrite =>
      widget.role == 'company_administrator' || widget.role == 'accountant';

  bool get _dirty => _editing && _savedBody != _bodyFingerprint();

  @override
  void initState() {
    super.initState();
    _lines.add(_LineEditors(_onEdit));
    _lines.add(_LineEditors(_onEdit));
    _date.addListener(_onEdit);
    _description.addListener(_onEdit);
    _reference.addListener(_onEdit);
    _loadList();
    _loadYear();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final next = UnsavedWorkScope.of(context);
    if (!identical(next, _work)) {
      _work?.report(this, false);
      _work = next;
    }
    _publishUnsaved();
  }

  void _onEdit() {
    if (_silenceEdits || !mounted) {
      return;
    }
    final dirty = _dirty;
    _work?.report(this, dirty);
    if (dirty != _shownDirty) {
      setState(() => _shownDirty = dirty);
    }
  }

  void _publishUnsaved() {
    _shownDirty = _dirty;
    _work?.report(this, _shownDirty);
  }

  Future<void> _loadYear() async {
    try {
      final periods = await widget.api.periods(widget.token, widget.companyId);
      if (!mounted || periods.isEmpty) {
        return;
      }
      final today = DateTime.now();
      final day = DateTime(today.year, today.month, today.day);
      FiscalPeriod chosen = periods.first;
      for (final period in periods) {
        final start = dateFromApi(period.startsOn);
        final end = dateFromApi(period.endsOn);
        if (start != null &&
            end != null &&
            !day.isBefore(start) &&
            !day.isAfter(end)) {
          chosen = period;
          break;
        }
      }
      final start = dateFromApi(chosen.startsOn);
      final end = dateFromApi(chosen.endsOn);
      if (start == null || end == null || !mounted) {
        return;
      }
      setState(() {
        _yearStart = start;
        _yearEnd = end;
      });
    } on LedgerException {
      // The other date presets remain available.
    }
  }

  @override
  void dispose() {
    _work?.report(this, false);
    _from.dispose();
    _to.dispose();
    _date.dispose();
    _description.dispose();
    _reference.dispose();
    for (final line in _lines) {
      line.dispose();
    }
    super.dispose();
  }

  Future<void> _loadList() async {
    if (_busy) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final page = await widget.api.journals(
        widget.token,
        widget.companyId,
        state: _stateFilter,
        from: _from.text.trim(),
        to: _to.text.trim(),
        cursor: _cursors.last,
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _journals = page.journals;
        _pendingCursor = page.nextCursor;
        _busy = false;
      });
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      if (error.statusCode == 401) {
        _fail(error);
        return;
      }
      setState(() {
        _journals = const [];
        _pendingCursor = null;
        _busy = false;
        _error = error.message;
      });
    }
  }

  String? _pendingCursor;

  Future<void> _nextPage() async {
    final cursor = _pendingCursor;
    if (cursor == null || _busy) {
      return;
    }
    _cursors.add(cursor);
    await _loadList();
  }

  Future<void> _previousPage() async {
    if (_cursors.length <= 1 || _busy) {
      return;
    }
    _cursors.removeLast();
    await _loadList();
  }

  Future<void> _openJournal(String id) async {
    if (_busy) {
      return;
    }
    if (_dirty && !await confirmLeaveUnsaved(context, _work)) {
      return;
    }
    if (!mounted) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final accounts = await widget.api.accounts(
        widget.token,
        widget.companyId,
      );
      final journal = await widget.api.journal(
        widget.token,
        widget.companyId,
        id,
      );
      if (!mounted) {
        return;
      }
      _silenceEdits = true;
      _fill(journal, accounts);
      _savedBody = journal.state == 'draft' ? _bodyFingerprint() : null;
      _silenceEdits = false;
      setState(() {
        _accounts = accounts;
        _open = journal;
        _editing = journal.state == 'draft';
        _busy = false;
      });
      _publishUnsaved();
    } on LedgerException catch (error) {
      _fail(error);
    }
  }

  void _fill(JournalEntry journal, List<LedgerAccount> accounts) {
    _date.text = journal.accountingDate ?? '';
    _description.text = journal.description;
    _reference.text = journal.reference ?? '';
    for (final line in _lines) {
      line.dispose();
    }
    _lines
      ..clear()
      ..addAll(
        journal.lines.map((line) {
          final editors = _LineEditors(_onEdit)
            ..accountId = line.accountId
            ..description.text = line.description
            ..debit.text = line.debit
            ..credit.text = line.credit;
          return editors;
        }),
      );
    if (_lines.isEmpty) {
      _lines.add(_LineEditors(_onEdit));
      _lines.add(_LineEditors(_onEdit));
    }
    _accounts = accounts;
  }

  Future<void> _newDraft() async {
    if (_busy) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final accounts = await widget.api.accounts(
        widget.token,
        widget.companyId,
      );
      if (!mounted) {
        return;
      }
      _silenceEdits = true;
      for (final line in _lines) {
        line.dispose();
      }
      _lines
        ..clear()
        ..add(_LineEditors(_onEdit))
        ..add(_LineEditors(_onEdit));
      _date.clear();
      _description.clear();
      _reference.clear();
      _postKey = null;
      _savedBody = null;
      _silenceEdits = false;
      setState(() {
        _accounts = accounts;
        _open = null;
        _editing = true;
        _busy = false;
      });
      _publishUnsaved();
    } on LedgerException catch (error) {
      _fail(error);
    }
  }

  List<Map<String, String>> _payloadLines() {
    return [
      for (final line in _lines)
        {
          'account_id': line.accountId ?? '',
          'description': line.description.text.trim(),
          'debit': canonicalBhd(line.debit.text),
          'credit': canonicalBhd(line.credit.text),
        },
    ];
  }

  String _bodyFingerprint() {
    try {
      return '${_date.text.trim()}|${_description.text.trim()}|${_reference.text.trim()}|${_payloadLines()}';
    } on MoneyException {
      return 'invalid|${_date.text}|${_description.text}|${_reference.text}|${[for (final line in _lines) '${line.accountId}|${line.description.text}|${line.debit.text}|${line.credit.text}']}';
    }
  }

  Future<void> _save() async {
    if (_busy) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final saved = await widget.api.saveDraft(
        widget.token,
        widget.companyId,
        journalId: _open?.id,
        version: _open?.version,
        accountingDate: _date.text.trim().isEmpty ? null : _date.text.trim(),
        description: _description.text.trim(),
        reference: _reference.text.trim().isEmpty
            ? null
            : _reference.text.trim(),
        lines: _payloadLines(),
      );
      if (!mounted) {
        return;
      }
      _savedBody = _bodyFingerprint();
      setState(() {
        _open = saved;
        _editing = saved.state == 'draft';
        _busy = false;
        _error = null;
      });
      _publishUnsaved();
    } on LedgerException catch (error) {
      _fail(error);
    } on MoneyException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = error.message;
      });
      _publishUnsaved();
    }
  }

  String _postedAccountLabel(int index) {
    final lines = _open?.lines;
    if (lines == null || index < 0 || index >= lines.length) {
      return 'Account';
    }
    return '${lines[index].accountCode} ${lines[index].accountName}';
  }

  Future<void> _post() async {
    if (_busy || (_open != null && _open!.state != 'draft')) {
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Post journal'),
        content: const Text(
          'Posting assigns a journal number and locks these amounts. Continue?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            key: const Key('confirm-post'),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Post'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      var current = _open;
      if (current == null || _bodyFingerprint() != _savedBody) {
        current = await widget.api.saveDraft(
          widget.token,
          widget.companyId,
          journalId: current?.id,
          version: current?.version,
          accountingDate: _date.text.trim().isEmpty ? null : _date.text.trim(),
          description: _description.text.trim(),
          reference: _reference.text.trim().isEmpty
              ? null
              : _reference.text.trim(),
          lines: _payloadLines(),
        );
        _savedBody = _bodyFingerprint();
        _open = current;
      }
      final fingerprint = '${current.id}|${current.version}';
      if (_postKey == null || _postFingerprint != fingerprint) {
        _postKey = await _rememberKey('post_journal', fingerprint);
        _postFingerprint = fingerprint;
      }
      final posted = await widget.api.postJournal(
        widget.token,
        widget.companyId,
        current.id,
        version: current.version,
        idempotencyKey: _postKey!,
      );
      if (!mounted) {
        return;
      }
      await _operations.clear(widget.companyId, 'post_journal');
      _postKey = null;
      setState(() {
        _open = posted;
        _editing = false;
        _busy = false;
      });
      _publishUnsaved();
    } on LedgerException catch (error) {
      if (!error.uncertain) {
        _postKey = null;
      }
      _fail(error);
    } on MoneyException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = error.message;
      });
      _publishUnsaved();
    }
  }

  Future<void> _cancelDraft() async {
    final current = _open;
    if (_busy || current == null) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.api.cancelDraft(
        widget.token,
        widget.companyId,
        current.id,
        current.version,
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _open = null;
        _editing = false;
        _busy = false;
      });
      _publishUnsaved();
      await _loadList();
    } on LedgerException catch (error) {
      _fail(error);
    }
  }

  Future<void> _reverse() async {
    final current = _open;
    if (_busy || current == null) {
      return;
    }
    final date = TextEditingController();
    final reason = TextEditingController();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Reverse journal'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
              'This creates a new posted journal that swaps every debit and credit. The original stays posted.',
            ),
            AccountingDateField(controller: date, label: 'Reversal date'),
            TextField(
              controller: reason,
              decoration: const InputDecoration(labelText: 'Reason'),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Reverse'),
          ),
        ],
      ),
    );
    final reversalDate = date.text.trim();
    final reversalReason = reason.text.trim();
    date.dispose();
    reason.dispose();
    if (confirmed != true || !mounted) {
      return;
    }
    _reverseKey ??= await _rememberKey('reverse_journal', current.id);
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final reversal = await widget.api.reverseJournal(
        widget.token,
        widget.companyId,
        current.id,
        idempotencyKey: _reverseKey!,
        accountingDate: reversalDate,
        reason: reversalReason,
      );
      if (!mounted) {
        return;
      }
      await _operations.clear(widget.companyId, 'reverse_journal');
      _reverseKey = null;
      setState(() {
        _open = reversal;
        _editing = false;
        _busy = false;
      });
      _publishUnsaved();
    } on LedgerException catch (error) {
      if (!error.uncertain) {
        _reverseKey = null;
      }
      _fail(error);
    }
  }

  void _fail(LedgerException error) {
    if (!mounted) {
      return;
    }
    if (error.statusCode == 401) {
      (widget.onSignedOut ?? () => Navigator.pop(context, 'signed-out'))();
      return;
    }
    setState(() {
      _busy = false;
      _error = error.message;
    });
    _publishUnsaved();
  }

  Future<void> _closeEditor() async {
    if (_busy) {
      return;
    }
    if (_dirty && !await confirmLeaveUnsaved(context, _work)) {
      return;
    }
    if (!mounted) {
      return;
    }
    setState(() {
      _open = null;
      _editing = false;
      _error = null;
      _savedBody = null;
    });
    _publishUnsaved();
    await _loadList();
  }

  Future<String> _rememberKey(String action, String fingerprint) async {
    _operations.use(
      RecoveryScope(
        server: widget.serverIdentity.isEmpty
            ? widget.api.baseUri.origin
            : widget.serverIdentity,
        username: widget.username,
      ),
    );
    await _operations.load();
    final hashed = operationFingerprint(fingerprint);
    final pending = _operations
        .pending(widget.companyId, verticalId: widget.api.scope.verticalId)
        .where((item) => item.action == action);
    final attempt = pending.isEmpty
        ? OperationAttempt(
            companyId: widget.companyId,
            action: action,
          )
        : pending.first;
    attempt.prepare(hashed);
    attempt.uncertain = true;
    await _operations.save(attempt);
    return attempt.key!;
  }

  @override
  Widget build(BuildContext context) {
    if (_editing || _open != null) {
      return _editor();
    }
    return LedgerPage(
      title: 'Adjustments',
      embedded: widget.embedded,
      children: [
        const Text(
          'A normal sale is made under Sale. Use an adjustment only to correct the books by hand.',
          style: ZoomType.body,
        ),
        const SizedBox(height: 12),
        DropdownButton<String>(
          value: _stateFilter,
          items: const [
            DropdownMenuItem(value: '', child: Text('All states')),
            DropdownMenuItem(value: 'draft', child: Text('Draft')),
            DropdownMenuItem(value: 'posted', child: Text('Posted')),
            DropdownMenuItem(value: 'cancelled', child: Text('Cancelled')),
          ],
          onChanged: _busy
              ? null
              : (value) {
                  setState(() {
                    _stateFilter = value ?? '';
                    _cursors
                      ..clear()
                      ..add(null);
                  });
                  _loadList();
                },
        ),
        AccountingDateRange(
          from: _from,
          to: _to,
          enabled: !_busy,
          financialYearStart: _yearStart,
          financialYearEnd: _yearEnd,
        ),
        const SizedBox(height: ZoomSpace.chip),
        Align(
          alignment: Alignment.centerLeft,
          child: ZoomToolbarButton(
            label: 'Apply filters',
            onPressed: _busy
                ? null
                : () {
                    _cursors
                      ..clear()
                      ..add(null);
                    _loadList();
                  },
          ),
        ),
        if (_busy && _journals.isEmpty)
          const Text('Loading journals...', style: ZoomType.body)
        else if (_error != null) ...[
          LedgerErrorText(_error),
          Align(
            alignment: Alignment.centerLeft,
            child: ZoomQuietButton(
              key: const Key('journal-retry'),
              label: 'Retry',
              onPressed: _busy ? null : _loadList,
            ),
          ),
        ] else ...[
          const SizedBox(height: ZoomSpace.section),
          ZoomTable(
            headers: const ['Date', 'Number', 'Description', 'State'],
            empty: 'No journals on this page.',
            emptyKey: const Key('journals-empty'),
            onRowTap: _busy ? null : (index) => _openJournal(_journals[index].id),
            rows: [
              for (final journal in _journals)
                [
                  journal.accountingDate ?? '',
                  journal.postedNumber?.toString() ?? '',
                  journal.description,
                  journal.state,
                ],
            ],
          ),
          const SizedBox(height: ZoomSpace.button),
          ZoomButtonRow(
            children: [
              ZoomOutlineButton(
                label: 'Previous',
                onPressed: _busy || _cursors.length <= 1 ? null : _previousPage,
              ),
              ZoomOutlineButton(
                label: 'Next',
                onPressed: _busy || _pendingCursor == null ? null : _nextPage,
              ),
            ],
          ),
        ],
        if (_canWrite) ...[
          const SizedBox(height: ZoomSpace.section),
          Align(
            alignment: Alignment.centerLeft,
            child: ZoomPrimaryButton(
              label: 'New adjustment',
              onPressed: _busy ? null : _newDraft,
            ),
          ),
        ],
        if (!widget.embedded)
          TextButton(
            onPressed: _busy ? null : () => Navigator.pop(context),
            child: const Text('Back'),
          ),
      ],
    );
  }

  Widget _editor() {
    final journal = _open;
    final readOnly =
        !_editing ||
        journal?.state == 'posted' ||
        journal?.state == 'cancelled';
    final totals = bhdTotals(
      [for (final line in _lines) line.debit.text],
      [for (final line in _lines) line.credit.text],
    );
    final choices = [
      for (final account in _accounts)
        if (account.active ||
            _lines.any((line) => line.accountId == account.id))
          account,
    ];
    return PopScope(
      canPop: !_dirty,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          _closeEditor();
        }
      },
      child: LedgerPage(
        title: journal?.state == 'posted' ? 'Posted journal' : 'Journal draft',
        embedded: widget.embedded,
        children: [
          if (journal?.postedNumber != null)
            Text('Journal number ${journal!.postedNumber}'),
          if (journal?.reversalOfJournalId != null)
            TextButton(
              onPressed: _busy
                  ? null
                  : () => _openJournal(journal!.reversalOfJournalId!),
              child: const Text('Original journal'),
            ),
          if (journal?.reversedByJournalId != null)
            TextButton(
              onPressed: _busy
                  ? null
                  : () => _openJournal(journal!.reversedByJournalId!),
              child: const Text('Reversal journal'),
            ),
          if (journal?.reversalReason != null)
            Text('Reversal reason: ${journal!.reversalReason}'),
          AccountingDateField(
            controller: _date,
            label: 'Accounting date',
            enabled: !readOnly && !_busy,
          ),
          TextField(
            controller: _description,
            enabled: !readOnly && !_busy,
            decoration: const InputDecoration(labelText: 'Description'),
          ),
          TextField(
            controller: _reference,
            enabled: !readOnly && !_busy,
            decoration: const InputDecoration(
              labelText: 'Reference (optional)',
            ),
          ),
          const SizedBox(height: 12),
          for (var index = 0; index < _lines.length; index += 1) ...[
            DropdownButton<String>(
              value:
                  choices.any(
                    (account) => account.id == _lines[index].accountId,
                  )
                  ? _lines[index].accountId
                  : null,
              hint: Text(readOnly ? _postedAccountLabel(index) : 'Account'),
              items: [
                for (final account in choices)
                  DropdownMenuItem(
                    value: account.id,
                    child: Text('${account.code} ${account.name}'),
                  ),
              ],
              onChanged: readOnly || _busy
                  ? null
                  : (value) {
                      setState(() => _lines[index].accountId = value);
                      _publishUnsaved();
                    },
            ),
            TextField(
              controller: _lines[index].description,
              enabled: !readOnly && !_busy,
              decoration: const InputDecoration(labelText: 'Line description'),
            ),
            TextField(
              key: Key('debit-$index'),
              controller: _lines[index].debit,
              enabled: !readOnly && !_busy,
              decoration: const InputDecoration(labelText: 'Debit'),
              onChanged: (_) => setState(() {}),
            ),
            TextField(
              key: Key('credit-$index'),
              controller: _lines[index].credit,
              enabled: !readOnly && !_busy,
              decoration: const InputDecoration(labelText: 'Credit'),
              onChanged: (_) => setState(() {}),
            ),
            if (!readOnly && _lines.length > 2)
              Align(
                alignment: Alignment.centerLeft,
                child: ZoomDangerButton(
                  label: 'Remove line',
                  onPressed: _busy
                      ? null
                      : () {
                          final removed = _lines.removeAt(index);
                          removed.dispose();
                          setState(() {});
                          _publishUnsaved();
                        },
                ),
              ),
            const Divider(),
          ],
          Text('Debit total ${totals.debit}', key: const Key('debit-total')),
          Text('Credit total ${totals.credit}', key: const Key('credit-total')),
          Text('Difference ${totals.difference}', key: const Key('difference')),
          if (totals.error != null) LedgerErrorText(totals.error),
          LedgerErrorText(_error),
          const SizedBox(height: 12),
          if (!readOnly && _canWrite) ...[
            Align(
              alignment: Alignment.centerLeft,
              child: ZoomOutlineButton(
                label: 'Add line',
                onPressed: _busy
                    ? null
                    : () {
                        setState(() => _lines.add(_LineEditors(_onEdit)));
                        _publishUnsaved();
                      },
              ),
            ),
            const SizedBox(height: ZoomSpace.button),
            ZoomButtonRow(
              expand: true,
              children: [
                ZoomOutlineButton(
                  label: 'Save draft',
                  onPressed: _busy ? null : _save,
                ),
                ZoomPrimaryButton(label: 'Post', onPressed: _busy ? null : _post),
              ],
            ),
            if (journal != null)
              Align(
                alignment: Alignment.centerLeft,
                child: ZoomQuietButton(
                  label: 'Cancel draft',
                  onPressed: _busy ? null : _cancelDraft,
                ),
              ),
          ],
          if (readOnly &&
              _canWrite &&
              journal?.state == 'posted' &&
              journal?.reversedByJournalId == null)
            Align(
              alignment: Alignment.centerLeft,
              child: ZoomDangerButton(
                label: 'Reverse',
                onPressed: _busy ? null : _reverse,
              ),
            ),
          Align(
            alignment: Alignment.centerLeft,
            child: ZoomQuietButton(
              label: 'Back to list',
              onPressed: _busy ? null : _closeEditor,
            ),
          ),
        ],
      ),
    );
  }
}
