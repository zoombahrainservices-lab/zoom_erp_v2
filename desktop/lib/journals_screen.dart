import 'package:flutter/material.dart';

import 'amount_input.dart';
import 'date_fields.dart';
import 'record_removal.dart';
import 'ledger_api.dart';
import 'ledger_page.dart';
import 'money.dart';
import 'operation_recovery.dart';
import 'shell/zoom_nav.dart';
import 'shell/zoom_navigation.dart';
import 'ui/zoom_control_panel.dart';
import 'ui/zoom_list_view.dart';
import 'ui/zoom_record_form.dart';
import 'work_context.dart';
import 'zoom_design.dart';
import 'zoom_layout.dart';

/// The page size [LedgerApi.journals] asks the server for.
const _journalPageSize = 25;

/// Label sits on the outline so it never covers the value. Callers stack
/// these with [ZoomSpace.field] between them.
InputDecoration _journalCompact(String hint) {
  return _journalFieldDecoration(hint).copyWith(
    labelText: null,
    hintText: hint,
    floatingLabelBehavior: FloatingLabelBehavior.never,
    contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
  );
}

InputDecoration _journalFieldDecoration(String label) {
  const border = OutlineInputBorder(
    borderSide: BorderSide(color: ZoomColors.line),
  );
  return const InputDecoration(
    floatingLabelBehavior: FloatingLabelBehavior.always,
    filled: true,
    fillColor: ZoomColors.surface,
    contentPadding: EdgeInsets.fromLTRB(12, 18, 12, 14),
    labelStyle: ZoomType.muted,
    floatingLabelStyle: TextStyle(
      color: ZoomColors.muted,
      fontSize: 13,
      fontWeight: FontWeight.w600,
    ),
  ).copyWith(
    labelText: label,
    border: border,
    enabledBorder: border,
    disabledBorder: border,
    focusedBorder: const OutlineInputBorder(
      borderSide: BorderSide(color: ZoomColors.action, width: 1.5),
    ),
  );
}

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

class _JournalLineHeader extends StatelessWidget {
  const _JournalLineHeader();

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 40,
      color: ZoomColors.heading,
      child: const Row(
        children: [
          Expanded(
            flex: 3,
            child: Text('Account', style: ZoomType.tableHeader),
          ),
          SizedBox(width: 8),
          Expanded(
            flex: 3,
            child: Text('Description', style: ZoomType.tableHeader),
          ),
          SizedBox(width: 8),
          Expanded(
            flex: 2,
            child: Text(
              'Debit',
              textAlign: TextAlign.right,
              style: ZoomType.tableHeader,
            ),
          ),
          SizedBox(width: 8),
          Expanded(
            flex: 2,
            child: Text(
              'Credit',
              textAlign: TextAlign.right,
              style: ZoomType.tableHeader,
            ),
          ),
          SizedBox(width: 40),
        ],
      ),
    );
  }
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
            ..debit.text = groupAmount(line.debit)
            ..credit.text = groupAmount(line.credit);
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

  String? _settlementEntry(JournalEntry journal) {
    return switch (journal.settlementDocumentKind) {
      'customer_receipt' => 'receipts',
      'supplier_payment' => 'supplier-payments',
      'direct_expense' => 'expenses',
      _ => null,
    };
  }

  bool _canOpenSettlement(JournalEntry journal) {
    final entry = _settlementEntry(journal);
    final documentId = journal.settlementDocumentId;
    if (entry == null || documentId == null || documentId.isEmpty) {
      return false;
    }
    final nav = ZoomNav.maybeOf(context);
    if (nav == null) {
      return false;
    }
    final location = locateEntry(entry);
    if (location == null ||
        !location.item.shown ||
        !location.item.allowed(nav.access)) {
      return false;
    }
    return true;
  }

  void _openSettlement(JournalEntry journal) {
    final entry = _settlementEntry(journal);
    final documentId = journal.settlementDocumentId;
    if (entry == null || documentId == null) {
      return;
    }
    ZoomNav.maybeOf(context)?.open(entry, ZoomOpenArgs(recordId: documentId));
  }

  Future<void> _openOwningDocumentOrReverse(String journalId) async {
    try {
      final entry = await widget.api.journal(
        widget.token,
        widget.companyId,
        journalId,
      );
      if (!mounted) {
        return;
      }
      if (_canOpenSettlement(entry)) {
        _openSettlement(entry);
        return;
      }
    } on LedgerException catch (error) {
      _fail(error);
      return;
    }
    if (!mounted) {
      return;
    }
    confirmRecordRemoval(
      context: context,
      post: (path, body) => widget.api.recordAction(
        widget.token,
        widget.companyId,
        path,
        body,
      ),
      kind: 'journal',
      ids: [journalId],
      preferredAction: 'reverse',
      onFinished: _loadList,
    );
  }

  String _settlementLabel(JournalEntry journal) {
    return switch (journal.settlementDocumentKind) {
      'customer_receipt' => 'Open receipt',
      'supplier_payment' => 'Open payment',
      'direct_expense' => 'Open expense',
      _ => 'Open document',
    };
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
            const SizedBox(height: ZoomSpace.field),
            AccountingDateField(controller: date, label: 'Reversal date'),
            const SizedBox(height: ZoomSpace.field),
            TextField(
              controller: reason,
              decoration: _journalFieldDecoration('Reason'),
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
        ? OperationAttempt(companyId: widget.companyId, action: action)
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
    final first = (_cursors.length - 1) * _journalPageSize + 1;
    final list = ZoomListView<JournalSummary>(
      key: const Key('journals-list'),
      columns: [
        ZoomColumn(
          id: 'date',
          label: 'Date',
          text: (journal) => journal.accountingDate ?? '',
          width: 110,
        ),
        ZoomColumn(
          id: 'number',
          label: 'Number',
          text: (journal) => journal.postedNumber?.toString() ?? '',
          width: 100,
        ),
        ZoomColumn(
          id: 'description',
          label: 'Description',
          text: (journal) => journal.description,
          width: 240,
          flex: 3,
        ),
        ZoomColumn(
          id: 'state',
          label: 'State',
          text: (journal) => zoomStateLabel(journal.state),
          build: (journal) => ZoomStatusTag.state(journal.state),
          width: 110,
        ),
      ],
      rows: _journals,
      rowKey: (journal) => journal.id,
      onOpen: (journal) {
        if (!_busy) {
          _openJournal(journal.id);
        }
      },
      loading: _busy && _journals.isEmpty,
      empty: 'No journals on this page.',
      rowActions: _canWrite
          ? (journal) => [
              ZoomRowAction(
                label: journal.state == 'draft'
                    ? 'Delete draft'
                    : 'Reverse journal',
                onSelected: () {
                  if (journal.state == 'draft') {
                    confirmRecordRemoval(
                      context: context,
                      post: (path, body) => widget.api.recordAction(
                        widget.token,
                        widget.companyId,
                        path,
                        body,
                      ),
                      kind: 'journal',
                      ids: [journal.id],
                      preferredAction: 'cancel',
                      onFinished: _loadList,
                    );
                    return;
                  }
                  _openOwningDocumentOrReverse(journal.id);
                },
              ),
            ]
          : null,
    );
    return LedgerPage(
      title: 'Adjustments',
      embedded: widget.embedded,
      children: [
        ZoomControlPanel(
          crumbs: ZoomNav.maybeOf(context)?.crumbs() ?? const [],
          primaryLabel: _canWrite ? 'New adjustment' : null,
          primaryKey: const Key('journal-new'),
          onPrimary: _busy ? null : _newDraft,
          onRefresh: _busy ? null : _loadList,
          refreshing: _busy,
          pager: _journals.isEmpty
              ? null
              : ZoomPager(
                  first: first,
                  last: first + _journals.length - 1,
                  onPrevious: _busy || _cursors.length <= 1
                      ? null
                      : _previousPage,
                  onNext: _busy || _pendingCursor == null ? null : _nextPage,
                ),
        ),
        const SizedBox(height: ZoomSpace.chip),
        const Text(
          'A normal sale is made under Sale. Use an adjustment only to correct the books by hand.',
          style: ZoomType.muted,
        ),
        const SizedBox(height: ZoomSpace.chip),
        Wrap(
          spacing: ZoomSpace.button,
          runSpacing: ZoomSpace.chip,
          crossAxisAlignment: WrapCrossAlignment.end,
          children: [
            SizedBox(
              width: 200,
              child: DropdownButtonFormField<String>(
                key: const Key('journal-state-filter'),
                isExpanded: true,
                initialValue: _stateFilter,
                decoration: const InputDecoration(labelText: 'State'),
                items: const [
                  DropdownMenuItem(value: '', child: Text('All states')),
                  DropdownMenuItem(value: 'draft', child: Text('Draft')),
                  DropdownMenuItem(value: 'posted', child: Text('Posted')),
                  DropdownMenuItem(
                    value: 'cancelled',
                    child: Text('Cancelled'),
                  ),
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
            ),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 520),
              child: AccountingDateRange(
                from: _from,
                to: _to,
                enabled: !_busy,
                financialYearStart: _yearStart,
                financialYearEnd: _yearEnd,
                onPreset: (_) {
                  _cursors
                    ..clear()
                    ..add(null);
                  _loadList();
                },
              ),
            ),
            ZoomOutlineButton(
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
          ],
        ),
        const SizedBox(height: ZoomSpace.button),
        if (_error != null) ...[
          LedgerErrorText(_error),
          Align(
            alignment: Alignment.centerLeft,
            child: ZoomQuietButton(
              key: const Key('journal-retry'),
              label: 'Retry',
              onPressed: _busy ? null : _loadList,
            ),
          ),
        ] else if (!_busy && _journals.isEmpty)
          KeyedSubtree(key: const Key('journals-empty'), child: list)
        else
          list,
        if (!widget.embedded)
          TextButton(
            onPressed: _busy ? null : () => Navigator.pop(context),
            child: const Text('Back'),
          ),
      ],
    );
  }

  Widget _journalLines(List<LedgerAccount> choices, bool readOnly) {
    final phone = zoomPhone(context);
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: ZoomColors.surface,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: ZoomColors.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!phone) const _JournalLineHeader(),
          for (var index = 0; index < _lines.length; index += 1)
            _journalLine(index, choices, readOnly, phone),
          if (!readOnly)
            Align(
              alignment: Alignment.centerLeft,
              child: ZoomPlusButton(
                onPressed: _busy
                    ? null
                    : () {
                        setState(() => _lines.add(_LineEditors(_onEdit)));
                        _publishUnsaved();
                      },
              ),
            ),
        ],
      ),
    );
  }

  Widget _journalLine(
    int index,
    List<LedgerAccount> choices,
    bool readOnly,
    bool phone,
  ) {
    final line = _lines[index];
    final account = _accountField(index, choices, readOnly, compact: true);
    final description = TextField(
      controller: line.description,
      enabled: !readOnly && !_busy,
      decoration: _journalCompact('Description'),
    );
    final debit = TextField(
      key: Key('debit-$index'),
      controller: line.debit,
      inputFormatters: amountInputFormatters,
      enabled: !readOnly && !_busy,
      textAlign: TextAlign.right,
      decoration: _journalCompact('Debit'),
      onChanged: (_) => setState(() {}),
    );
    final credit = TextField(
      key: Key('credit-$index'),
      controller: line.credit,
      inputFormatters: amountInputFormatters,
      enabled: !readOnly && !_busy,
      textAlign: TextAlign.right,
      decoration: _journalCompact('Credit'),
      onChanged: (_) => setState(() {}),
    );
    final remove = SizedBox(
      width: 40,
      child: !readOnly && _lines.length > 2
          ? IconButton(
              tooltip: 'Remove row',
              onPressed: _busy
                  ? null
                  : () {
                      final removed = _lines.removeAt(index);
                      removed.dispose();
                      setState(() {});
                      _publishUnsaved();
                    },
              icon: const Icon(Icons.delete_outline),
            )
          : const SizedBox.shrink(),
    );
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: phone
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                account,
                const SizedBox(height: 8),
                description,
                const SizedBox(height: 8),
                debit,
                const SizedBox(height: 8),
                credit,
                remove,
              ],
            )
          : Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Expanded(flex: 3, child: account),
                const SizedBox(width: 8),
                Expanded(flex: 3, child: description),
                const SizedBox(width: 8),
                Expanded(flex: 2, child: debit),
                const SizedBox(width: 8),
                Expanded(flex: 2, child: credit),
                remove,
              ],
            ),
    );
  }

  Widget _accountField(
    int index,
    List<LedgerAccount> choices,
    bool readOnly, {
    bool compact = false,
  }) {
    final selected =
        choices.any((account) => account.id == _lines[index].accountId)
        ? _lines[index].accountId
        : null;
    return DropdownButtonFormField<String>(
      key: ValueKey('journal-account-$index-$selected-${choices.length}'),
      initialValue: selected,
      isExpanded: true,
      decoration: compact
          ? _journalCompact('Account')
          : _journalFieldDecoration('Account'),
      hint: Text(
        readOnly ? _postedAccountLabel(index) : 'Account',
        overflow: TextOverflow.ellipsis,
      ),
      items: [
        for (final account in choices)
          DropdownMenuItem(
            value: account.id,
            child: Text(
              '${account.code} ${account.name}',
              overflow: TextOverflow.ellipsis,
            ),
          ),
      ],
      onChanged: readOnly || _busy
          ? null
          : (value) {
              setState(() => _lines[index].accountId = value);
              _publishUnsaved();
            },
    );
  }

  Widget _totalsBar(BhdColumnTotals totals) {
    final balanced = totals.difference == '0.000' || totals.difference == '0';
    final differenceStyle = ZoomType.body.copyWith(
      color: balanced ? ZoomColors.success : ZoomColors.danger,
      fontWeight: FontWeight.w700,
    );
    return Column(
      children: [
        ZoomAmountRow('Debit', totals.debit, key: const Key('debit-total')),
        ZoomAmountRow('Credit', totals.credit, key: const Key('credit-total')),
        Padding(
          key: const Key('difference'),
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: Row(
            children: [
              Expanded(child: Text('Difference', style: differenceStyle)),
              Text(totals.difference, textAlign: TextAlign.right, style: differenceStyle),
            ],
          ),
        ),
      ],
    );
  }

  String _shownDate() {
    final parsed = dateFromApi(_date.text.trim());
    if (parsed != null) {
      return dateToDisplay(parsed);
    }
    final raw = _date.text.trim();
    return raw.isEmpty ? '—' : raw;
  }

  List<Widget> _postedJournal(JournalEntry? journal, BhdColumnTotals totals) {
    return [
      ZoomFormCard(
        title: journal?.postedNumber != null
            ? 'Journal number ${journal!.postedNumber}'
            : 'Journal',
        note: journal == null ? null : zoomStateLabel(journal.state),
        children: [
          if (journal?.reversalOfJournalId != null)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: _busy
                    ? null
                    : () => _openJournal(journal!.reversalOfJournalId!),
                child: const Text('Original journal'),
              ),
            ),
          if (journal?.reversedByJournalId != null)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: _busy
                    ? null
                    : () => _openJournal(journal!.reversedByJournalId!),
                child: const Text('Reversal journal'),
              ),
            ),
          if (journal?.reversalReason != null)
            Text(
              'Reversal reason: ${journal!.reversalReason}',
              style: ZoomType.body,
            ),
          ZoomFieldGroup(
            fields: [
              ZoomField.text('Accounting date', _shownDate()),
              ZoomField.text('Description', _description.text.trim()),
              ZoomField.text('Reference', _reference.text.trim()),
            ],
          ),
        ],
      ),
      const SizedBox(height: ZoomSpace.section),
      ZoomTable(
        fitWidth: true,
        headers: const ['Account', 'Line description', 'Debit', 'Credit'],
        amountFrom: 2,
        columnFlex: const [2.2, 3, 1.2, 1.2],
        rows: [
          for (var index = 0; index < _lines.length; index += 1)
            [
              _postedAccountLabel(index),
              _lines[index].description.text,
              _lines[index].debit.text,
              _lines[index].credit.text,
            ],
        ],
      ),
      const SizedBox(height: ZoomSpace.section),
      _totalsBar(totals),
    ];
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
          if (readOnly) ..._postedJournal(journal, totals),
          if (!readOnly) ...[
          ZoomFormCard(
            title: journal?.postedNumber != null
                ? 'Journal number ${journal!.postedNumber}'
                : 'Journal draft',
            note: journal == null ? null : zoomStateLabel(journal.state),
            children: [
              if (journal?.reversalOfJournalId != null)
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton(
                    onPressed: _busy
                        ? null
                        : () => _openJournal(journal!.reversalOfJournalId!),
                    child: const Text('Original journal'),
                  ),
                ),
              if (journal?.reversedByJournalId != null)
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton(
                    onPressed: _busy
                        ? null
                        : () => _openJournal(journal!.reversedByJournalId!),
                    child: const Text('Reversal journal'),
                  ),
                ),
              if (journal?.reversalReason != null)
                Text(
                  'Reversal reason: ${journal!.reversalReason}',
                  style: ZoomType.body,
                ),
              AccountingDateField(
                controller: _date,
                label: 'Accounting date',
                enabled: !readOnly && !_busy,
              ),
              TextField(
                controller: _description,
                enabled: !readOnly && !_busy,
                decoration: _journalFieldDecoration('Description'),
              ),
              TextField(
                controller: _reference,
                enabled: !readOnly && !_busy,
                decoration: _journalFieldDecoration('Reference (optional)'),
              ),
            ],
          ),
          const SizedBox(height: ZoomSpace.page),
          _journalLines(choices, readOnly),
          const SizedBox(height: ZoomSpace.page),
          _totalsBar(totals),
          ],
          if (totals.error != null) LedgerErrorText(totals.error),
          LedgerErrorText(_error),
          const SizedBox(height: ZoomSpace.section),
          if (!readOnly && _canWrite) ...[
            Align(
              alignment: Alignment.centerRight,
              child: ZoomButtonRow(
                children: [
                  if (journal != null)
                    ZoomDangerButton(
                      label: 'Delete',
                      onPressed: _busy ? null : _cancelDraft,
                    ),
                  ZoomOutlineButton(
                    label: 'Save draft',
                    onPressed: _busy ? null : _save,
                  ),
                  ZoomPrimaryButton(
                    label: 'Post',
                    onPressed: _busy ? null : _post,
                  ),
                ],
              ),
            ),
          ],
          if (readOnly &&
              _canWrite &&
              journal?.state == 'posted' &&
              journal?.reversedByJournalId == null) ...[
            Align(
              alignment: Alignment.centerLeft,
              child: journal != null && _canOpenSettlement(journal)
                  ? ZoomOutlineButton(
                      label: _settlementLabel(journal),
                      onPressed: _busy ? null : () => _openSettlement(journal),
                    )
                  : ZoomDangerButton(
                      label: 'Delete',
                      onPressed: _busy ? null : _reverse,
                    ),
            ),
            const SizedBox(height: ZoomSpace.chip),
          ],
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
