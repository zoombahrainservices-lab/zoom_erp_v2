import 'package:flutter/material.dart';

import 'banking_api.dart';
import 'date_fields.dart';
import 'ledger_api.dart';
import 'ledger_page.dart';
import 'list_report_pdf.dart';
import 'local_files.dart';
import 'money.dart';
import 'monthly_reminders.dart';
import 'report_excel.dart';
import 'sales_api.dart';
import 'shell/zoom_nav.dart';
import 'ui/list_memory.dart';
import 'zoom_design.dart';
import 'zoom_layout.dart';

/// Open reminders for Home, soonest first.
/// A reminder is due during the 7 days before its date. If it is not marked
/// done, it stays after that date until it is marked done.
List<Map<String, dynamic>> dueHomeReminders(
  List<Map<String, dynamic>> rows,
  DateTime today,
) {
  final todayText = dateToApi(DateTime(today.year, today.month, today.day));
  final due = <Map<String, dynamic>>[
    for (final row in rows)
      if (_homeReminderDue(row, todayText)) row,
  ];
  due.sort(
    (left, right) =>
        '${left['next_due'] ?? ''}'.compareTo('${right['next_due'] ?? ''}'),
  );
  return due;
}

/// `overdue` after the date, `due` during the 7 days up to the date, otherwise
/// `upcoming`. Completed and future-snoozed reminders are `hidden`.
String homeReminderAttention(Map<String, dynamic> row, DateTime today) {
  final start = DateTime(today.year, today.month, today.day);
  final todayText = dateToApi(start);
  if (!_homeReminderDue(row, todayText)) {
    return 'hidden';
  }
  final next = '${row['next_due'] ?? ''}'.trim();
  if (next.compareTo(todayText) < 0 || row['overdue'] == true) {
    return 'overdue';
  }
  final week = dateToApi(start.add(const Duration(days: 7)));
  if (next.compareTo(week) <= 0) {
    return 'due';
  }
  return 'upcoming';
}

bool _homeReminderDue(Map<String, dynamic> row, String todayText) {
  if (row['status'] == 'completed') {
    return false;
  }
  final snooze = '${row['snooze_until'] ?? ''}'.trim();
  if (row['status'] == 'snoozed' &&
      snooze.isNotEmpty &&
      snooze.compareTo(todayText) > 0) {
    return false;
  }
  if (row['reminder_role'] == 'expiry') {
    return true;
  }
  // One rent collection reminder, noticed 3 days before the due date, on it,
  // and 3 days after. It stays visible from 3 days before while a balance remains.
  if (row['kind'] == 'rent' && row['reminder_role'] == 'payment') {
    final due = '${row['payment_due'] ?? row['next_due'] ?? ''}'.trim();
    if (due.isEmpty) {
      return false;
    }
    final showFrom = DateTime.parse(due).subtract(const Duration(days: 3));
    final today = DateTime.parse(todayText);
    final start = DateTime(showFrom.year, showFrom.month, showFrom.day);
    return !today.isBefore(start);
  }
  if (row['kind'] == 'rent' && row['reminder_role'] == 'renewal') {
    final due = '${row['next_due'] ?? ''}'.trim();
    return due.isNotEmpty && due.compareTo(todayText) <= 0;
  }
  final due = '${row['next_due'] ?? ''}'.trim();
  if (due.isEmpty) {
    return false;
  }
  final tone = calendarReminderTone(row, DateTime.parse(todayText));
  if (tone == 'hidden') {
    return false;
  }
  if (tone == 'orange' || tone == 'red') {
    return true;
  }
  final today = DateTime.parse(todayText);
  final week = dateToApi(today.add(const Duration(days: 7)));
  return due.compareTo(week) <= 0;
}

/// The Home card turns orange when a shown reminder is due or overdue.
bool homeReminderSectionAlert(
  Iterable<Map<String, dynamic>> rows,
  DateTime today,
) {
  for (final row in rows) {
    if (row['reminder_role'] == 'expiry') {
      final tone = '${row['expiry_tone'] ?? ''}';
      if (tone == 'warning' || tone == 'danger' || tone == 'review') {
        return true;
      }
      continue;
    }
    if (row['payment_due_state'] == 'needs_review') {
      return true;
    }
    final attention = homeReminderAttention(row, today);
    if (attention == 'overdue' || attention == 'due') {
      return true;
    }
  }
  return false;
}

String _attentionLabel(String attention) {
  return switch (attention) {
    'overdue' => 'Overdue',
    'due' => 'Due this week',
    _ => 'Upcoming',
  };
}

String _reminderKind(Object? kind) {
  return switch ('$kind') {
    'cpr' => 'CPR',
    'passport' => 'Passport',
    'rp' => 'Residence permit',
    'visa' => 'Visa',
    'insurance' => 'Insurance',
    'staff_contract' => 'Staff contract',
    'gosi' => 'GOSI',
    'lmra' => 'LMRA',
    'ewa' => 'EWA',
    'echannel' => 'eChannel',
    'expense' => 'Expense',
    'rent' => 'Rent',
    'other' => 'Other',
    _ => '$kind',
  };
}

const _bookMonthNames = [
  'January',
  'February',
  'March',
  'April',
  'May',
  'June',
  'July',
  'August',
  'September',
  'October',
  'November',
  'December',
];

class HomeDashboard extends StatefulWidget {
  const HomeDashboard({
    required this.ledger,
    required this.sales,
    required this.token,
    required this.companyId,
    required this.companyName,
    required this.role,
    required this.onAction,
    required this.onSignedOut,
    super.key,
  });

  final LedgerApi ledger;
  final SalesApi sales;
  final String token;
  final String companyId;
  final String companyName;
  final String role;
  final void Function(String action) onAction;
  final VoidCallback onSignedOut;

  @override
  State<HomeDashboard> createState() => _HomeDashboardState();
}

class _HomeDashboardState extends State<HomeDashboard> with RefreshOnChange {
  String _sold = '0.000';
  String _purchases = '0.000';
  Map<String, dynamic>? _receivables;
  Map<String, dynamic>? _payables;
  String? _receivablesNote;
  String? _payablesNote;
  String? _cash;
  String? _bank;
  List<Map<String, String>> _extraBanks = const [];
  List<Map<String, dynamic>> _invoices = const [];
  var _loaded = false;
  var _busy = false;
  String? _error;
  String? _status;
  Map<String, dynamic>? _fleet;
  List<Map<String, dynamic>>? _reminders;
  String? _reminderNote;
  var _reminderBusy = false;
  final _from = TextEditingController();
  final _to = TextEditingController();

  @override
  void initState() {
    super.initState();
    final today = DateTime.now();
    _from.text = '${today.year}-01-01';
    _to.text = dateToApi(today);
    _load();
    _loadReminders();
  }

  @override
  void didUpdateWidget(HomeDashboard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.companyId != widget.companyId ||
        oldWidget.sales.scope.query != widget.sales.scope.query ||
        oldWidget.sales.scope.verticalId != widget.sales.scope.verticalId) {
      _load();
      _loadReminders();
    }
  }

  @override
  void refreshData() {
    _load();
    _loadReminders();
  }

  @override
  void dispose() {
    _from.dispose();
    _to.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final invoicePage = await widget.sales.listDocuments(
        widget.token,
        widget.companyId,
        'invoices',
      );
      final invoices = _rows(invoicePage['invoices']);
      final from = _from.text.trim();
      final to = _to.text.trim().isEmpty
          ? dateToApi(DateTime.now())
          : _to.text.trim();
      final issued = await widget.sales.listDocuments(
        widget.token,
        widget.companyId,
        'invoices?state=issued&limit=1${from.isEmpty ? '' : '&from=${Uri.encodeQueryComponent(from)}'}&to=${Uri.encodeQueryComponent(to)}',
      );
      final sold = issued['total_amount'] as String? ?? '0.000';
      final (receivables, receivablesNote) = await _control(
        'reports/receivables-control?as_of=${Uri.encodeQueryComponent(to)}',
      );
      final (payables, payablesNote) = await _control(
        'reports/payables-control?as_of=${Uri.encodeQueryComponent(to)}',
      );
      String? cash;
      String? bank;
      var purchases = '0.000';
      try {
        final controls = await widget.ledger.report(
          widget.token,
          widget.companyId,
          'control-accounts',
        );
        final trial = await widget.ledger.report(
          widget.token,
          widget.companyId,
          'reports/trial-balance?to=$to',
        );
        final balances = {
          for (final row in _rows(trial['accounts']))
            row['account_id'] as String: _signedBalance(row),
        };
        for (final control in _rows(controls['control_accounts'])) {
          final balance = balances[control['account_id']];
          if (control['role'] == 'default_cash') {
            cash = balance ?? '0.000';
          }
          if (control['role'] == 'default_bank') {
            bank = balance ?? '0.000';
          }
        }
        final bills = await widget.sales.listDocuments(
          widget.token,
          widget.companyId,
          'bills',
        );
        purchases = bills['posted_amount'] as String? ?? '0.000';
        final banks = await BankingApi(
          client: widget.ledger.client,
          baseUri: widget.ledger.baseUri,
          scope: widget.ledger.scope,
        ).getJson(widget.token, 'companies/${widget.companyId}/bank-accounts');
        final mappedBank = _rows(controls['control_accounts'])
            .where((row) => row['role'] == 'default_bank')
            .map((row) => row['account_id'])
            .whereType<String>()
            .toSet();
        _extraBanks = [
          for (final account in _rows(banks['accounts']))
            if (account['ledger_account_id'] is String &&
                !mappedBank.contains(account['ledger_account_id']))
              {
                'name': '${account['display_name']}',
                'balance': '${account['book_balance']}',
              },
        ];
      } on LedgerException catch (error) {
        if (error.statusCode == 401) {
          rethrow;
        }
      }
      if (!mounted) {
        return;
      }
      setState(() {
        _sold = sold;
        _purchases = purchases;
        _receivables = receivables;
        _payables = payables;
        _receivablesNote = receivablesNote;
        _payablesNote = payablesNote;
        _cash = cash;
        _bank = bank;
        _invoices = invoices;
        _loaded = true;
        _busy = false;
        _error = null;
        _status = null;
      });
      try {
        final fleet = await widget.sales.get(
          widget.token,
          'companies/${widget.companyId}/asset-dashboard',
        );
        if (mounted) {
          setState(() => _fleet = fleet);
        }
      } on LedgerException {
        // The asset register is absent on an older server. Home stays usable.
      }
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      if (error.statusCode == 401) {
        widget.onSignedOut();
        return;
      }
      setState(() {
        _loaded = true;
        _busy = false;
        _error = error.message;
        _status = null;
      });
    }
  }

  bool get _canCompleteReminders =>
      widget.role == 'company_administrator' || widget.role == 'accountant';

  Future<bool> _loadReminders({bool clearNote = true}) async {
    try {
      final body = await widget.sales.get(
        widget.token,
        'companies/${widget.companyId}/obligations',
      );
      if (!mounted) {
        return false;
      }
      final rows = body['obligations'];
      setState(() {
        _reminders = [
          for (final row in rows is List ? rows : const [])
            if (row is Map<String, dynamic>)
              row
            else if (row is Map)
              row.cast<String, dynamic>(),
        ];
        if (clearNote) {
          _reminderNote = null;
        }
      });
      return true;
    } on LedgerException catch (error) {
      if (!mounted || error.statusCode == 401) {
        return false;
      }
      setState(() {
        _reminders = const [];
        _reminderNote = 'Reminders could not be loaded.';
      });
      return false;
    }
  }

  Future<void> _completeReminder(Map<String, dynamic> row) async {
    final id = '${row['id'] ?? ''}';
    final version = row['version'];
    final parsed = version is int ? version : int.tryParse('$version');
    if (id.isEmpty || parsed == null || _reminderBusy) {
      return;
    }
    setState(() => _reminderBusy = true);
    try {
      await widget.sales.command(
        widget.token,
        widget.companyId,
        'obligations/$id',
        {
          'kind': '${row['kind'] ?? 'other'}',
          'title': '${row['title'] ?? ''}',
          'next_due': '${row['next_due'] ?? ''}',
          'action': 'complete',
          'interval_months': 1,
          'version': parsed,
        },
      );
      if (!mounted) {
        return;
      }
      final loaded = await _loadReminders(clearNote: false);
      if (!mounted) {
        return;
      }
      setState(() {
        _reminderBusy = false;
        if (loaded) {
          _reminderNote = row['recurrence'] == 'none'
              ? 'Marked done. Nothing was posted.'
              : 'Marked done. The next date is saved. Nothing was posted.';
        }
      });
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _reminderBusy = false;
        _reminderNote = error.message;
      });
    }
  }

  Widget _reminderLine(Map<String, dynamic> row) {
    if (row['reminder_role'] == 'expiry') {
      final date = '${row['next_due'] ?? ''}'.trim();
      final label = '${row['expiry_label'] ?? ''}'.trim();
      final tone = '${row['expiry_tone'] ?? ''}';
      final detail = date.isEmpty ? label : '$date · $label';
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('${row['title'] ?? ''}', style: ZoomType.body),
          Text(
            detail,
            style: tone == 'danger' || tone == 'review'
                ? ZoomType.muted.copyWith(color: ZoomColors.danger)
                : tone == 'warning'
                ? ZoomType.muted.copyWith(color: ZoomColors.warning)
                : ZoomType.muted,
          ),
        ],
      );
    }
    final attention = homeReminderAttention(row, DateTime.now());
    final calendar = calendarReminderTone(row, DateTime.now());
    final review = row['payment_due_state'] == 'needs_review';
    final outstanding = '${row['outstanding_amount'] ?? ''}'.trim();
    final rentBalance =
        row['kind'] == 'rent' &&
            row['reminder_role'] == 'payment' &&
            outstanding.isNotEmpty
        ? ' · Outstanding BHD $outstanding'
        : (outstanding.isEmpty ? '' : ' · $outstanding');
    final detail = review
        ? '${_reminderKind(row['kind'])} · Due date needs review'
        : '${_reminderKind(row['kind'])} · ${row['next_due'] ?? ''} · ${_attentionLabel(attention)}$rentBalance';
    final Color? ink =
        calendar == 'red' ||
            calendar == 'orange' ||
            attention == 'overdue' ||
            attention == 'due' ||
            review
        ? ZoomColors.warning
        : null;
    final titleStyle = ink == null
        ? ZoomType.body
        : ZoomType.body.copyWith(color: ink);
    final detailStyle = ink == null
        ? ZoomType.muted
        : ZoomType.muted.copyWith(color: ink);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('${row['title'] ?? ''}', style: titleStyle),
        Text(detail, style: detailStyle),
      ],
    );
  }

  Widget _reminderCard() {
    final loaded = _reminders;
    final due = loaded == null
        ? const <Map<String, dynamic>>[]
        : dueHomeReminders(loaded, DateTime.now());
    final shown = due.take(6).toList();
    final alert = homeReminderSectionAlert(shown, DateTime.now());
    return Container(
      key: const Key('home-reminders'),
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: alert ? ZoomColors.warningSoft : ZoomColors.surface,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: alert ? ZoomColors.warning : ZoomColors.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  'Reminders',
                  style: alert
                      ? ZoomType.sectionTitle.copyWith(
                          color: ZoomColors.warning,
                        )
                      : ZoomType.sectionTitle,
                ),
              ),
              TextButton(
                key: const Key('home-reminders-all'),
                onPressed: () => widget.onAction('obligations'),
                child: const Text('All reminders'),
              ),
            ],
          ),
          if (_reminderNote != null) ...[
            const SizedBox(height: 4),
            Text(_reminderNote!, style: ZoomType.muted),
          ],
          const SizedBox(height: 4),
          const Text(
            'A reminder is marked due for the 7 days before its date. If you do not mark it done, it stays here after that date.',
            style: ZoomType.muted,
          ),
          const SizedBox(height: 8),
          if (loaded == null)
            const Text('Loading reminders...', style: ZoomType.muted)
          else if (shown.isEmpty)
            Text(
              loaded.isEmpty
                  ? 'No reminders saved yet. Open All reminders, then Add monthly reminders.'
                  : 'Nothing is due in the next 7 days.',
              style: ZoomType.muted,
            )
          else
            for (final row in shown)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Expanded(
                      child: InkWell(
                        key: Key('home-reminder-open-${row['id']}'),
                        onTap: () => widget.onAction(reminderDestination(row)),
                        child: _reminderLine(row),
                      ),
                    ),
                    if (_canCompleteReminders &&
                        row['status'] != 'completed' &&
                        row['reminder_role'] != 'choice' &&
                        row['reminder_role'] != 'expiry')
                      ZoomOutlineButton(
                        key: Key('home-reminder-done-${row['id']}'),
                        label: 'Mark done',
                        onPressed: _reminderBusy
                            ? null
                            : () => _completeReminder(row),
                      ),
                  ],
                ),
              ),
          if (due.length > shown.length)
            Text(
              '${due.length - shown.length} more are on the reminders page.',
              style: ZoomType.muted,
            ),
        ],
      ),
    );
  }

  Future<(Map<String, dynamic>?, String?)> _control(String path) async {
    try {
      return (
        await widget.ledger.report(widget.token, widget.companyId, path),
        null,
      );
    } on LedgerException catch (error) {
      if (error.statusCode == 401) {
        rethrow;
      }
      return (null, error.message);
    }
  }

  String _controlDetail(
    Map<String, dynamic>? report,
    String? note,
    String open,
    String unapplied,
  ) {
    if (report == null) {
      return note ?? 'Not available.';
    }
    final detail =
        'Ledger balance as of ${report['as_of']}. $open ${report['open_documents']}, $unapplied ${report['unapplied_payments']}, available credits ${report['available_credits']}.';
    if (report['difference'] == '0.000') {
      return detail;
    }
    return '$detail Not reconciled: difference ${report['difference']}. See Reports.';
  }

  String _signedBalance(Map<String, dynamic> row) {
    final debit = row['debit'] as String? ?? '0.000';
    final credit = row['credit'] as String? ?? '0.000';
    if (debit == '0.000') {
      return credit == '0.000' ? '0.000' : '-$credit';
    }
    return debit;
  }

  List<Map<String, dynamic>> get _periodInvoices {
    final from = _from.text.trim();
    final to = _to.text.trim();
    return [
      for (final invoice in _invoices)
        if (_between(invoice['invoice_date'] as String? ?? '', from, to))
          invoice,
    ];
  }

  bool _between(String date, String from, String to) {
    if (date.isEmpty) {
      return false;
    }
    if (from.isNotEmpty && date.compareTo(from) < 0) {
      return false;
    }
    if (to.isNotEmpty && date.compareTo(to) > 0) {
      return false;
    }
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final period = _periodInvoices;
    final inShell = ZoomNav.maybeOf(context) != null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        zoomPhone(context)
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (!inShell) ...[
                    const Text(
                      'Home',
                      overflow: TextOverflow.ellipsis,
                      style: ZoomType.pageTitle,
                    ),
                    const SizedBox(height: ZoomSpace.chip),
                  ],
                  Wrap(
                    spacing: ZoomSpace.button,
                    runSpacing: ZoomSpace.chip,
                    children: [
                      ZoomOutlineButton(
                        label: 'Business results',
                        onPressed: () => widget.onAction('business-results'),
                      ),
                      ZoomPrimaryButton(
                        label: '+ Add Sale',
                        onPressed: () => widget.onAction('sale'),
                      ),
                    ],
                  ),
                ],
              )
            : Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  if (!inShell)
                    const Expanded(
                      child: Text(
                        'Home',
                        overflow: TextOverflow.ellipsis,
                        style: ZoomType.pageTitle,
                      ),
                    )
                  else
                    const Spacer(),
                  const SizedBox(width: ZoomSpace.button),
                  ZoomOutlineButton(
                    label: 'Business results',
                    onPressed: () => widget.onAction('business-results'),
                  ),
                  const SizedBox(width: ZoomSpace.button),
                  ZoomPrimaryButton(
                    label: '+ Add Sale',
                    onPressed: () => widget.onAction('sale'),
                  ),
                ],
              ),
        const SizedBox(height: 4),
        Text(widget.companyName, style: ZoomType.muted),
        if (_fleet?['counts'] is Map) ...[
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final item in [
                ('Due today', 'due_today', 'fleet-due-today'),
                ('Due soon', 'due_soon', 'fleet-due-soon'),
                ('Overdue', 'overdue', 'fleet-overdue'),
                ('Failed', 'failed', 'fleet-failed'),
                ('Missing', 'missing', 'fleet-missing'),
              ])
                ActionChip(
                  label: Text(
                    '${item.$1}: ${(_fleet!['counts'] as Map)[item.$2] ?? 0}',
                  ),
                  onPressed: () => widget.onAction(item.$3),
                ),
            ],
          ),
        ],
        const SizedBox(height: ZoomSpace.section),
        _reminderCard(),
        const SizedBox(height: ZoomSpace.section),
        zoomPhone(context)
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  AccountingDateField(controller: _from, label: 'From'),
                  const SizedBox(height: 8),
                  AccountingDateField(controller: _to, label: 'To'),
                  const SizedBox(height: 8),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: ZoomToolbarButton(
                      label: 'Apply',
                      onPressed: _busy ? null : _load,
                    ),
                  ),
                ],
              )
            : Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  // The date fields narrow on a tablet-width window so Apply
                  // stays on screen.
                  Flexible(
                    child: SizedBox(
                      width: 220,
                      child: AccountingDateField(
                        controller: _from,
                        label: 'From',
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Flexible(
                    child: SizedBox(
                      width: 220,
                      child: AccountingDateField(controller: _to, label: 'To'),
                    ),
                  ),
                  const SizedBox(width: ZoomSpace.button),
                  Padding(
                    padding: const EdgeInsets.only(bottom: 2),
                    child: ZoomToolbarButton(
                      label: 'Apply',
                      onPressed: _busy ? null : _load,
                    ),
                  ),
                ],
              ),
        if (_status != null) ...[
          const SizedBox(height: 12),
          const LinearProgressIndicator(),
          const SizedBox(height: 8),
          Text(_status!),
        ],
        if (_error != null) ...[
          LedgerErrorText(_error),
          Align(
            alignment: Alignment.centerLeft,
            child: ZoomOutlineButton(
              label: 'Retry',
              onPressed: _busy ? null : _load,
            ),
          ),
        ],
        if (!_loaded && _status == null)
          const Padding(
            padding: EdgeInsets.only(top: 16),
            child: Text('Loading...'),
          )
        else if (_loaded) ...[
          const SizedBox(height: 20),
          _cardGrid([
            _SummaryCard(
              label: 'Total Sales',
              value: _bhd(_sold),
              detail: 'Issued invoices dated in the selected dates, before credit notes',
            ),
            _SummaryCard(
              label: 'Total Purchases',
              value: _bhd(_purchases),
              detail: 'Posted supplier bills. Drafts and cancelled bills are excluded.',
            ),
            _SummaryCard(
              label: 'To Receive',
              value: _receivables == null
                  ? 'Not available'
                  : _bhd('${_receivables!['control_balance']}'),
              detail: _controlDetail(
                _receivables,
                _receivablesNote,
                'Open invoices',
                'unapplied receipts',
              ),
            ),
            _SummaryCard(
              label: 'To Pay',
              value: _payables == null
                  ? 'Not available'
                  : _bhd('${_payables!['control_balance']}'),
              detail: _controlDetail(
                _payables,
                _payablesNote,
                'Open bills',
                'unapplied payments',
              ),
            ),
            _SummaryCard(
              label: 'Cash in Hand',
              value: _cash == null ? 'Not configured' : _bhd(_cash!),
              detail: 'Mapped default cash account as of ${_to.text}',
            ),
            _SummaryCard(
              label: 'Bank Balance',
              value: _bank == null ? 'Not configured' : _bhd(_bank!),
              detail: 'Mapped default bank book balance. This is not customer income.',
            ),
            for (final account in _extraBanks)
              _SummaryCard(
                label: '${account['name']} book balance',
                value: _bhd(account['balance'] ?? ''),
                detail: 'Posted ledger balance for this bank register. This is not a statement balance.',
              ),
          ]),
          const SizedBox(height: 16),
          _cardGrid([
            _Panel(
              title: 'Sales & Purchases',
              body: period.isEmpty
                  ? 'No issued sales in this period.'
                  : '${period.where((row) => row['state'] == 'issued' || row['state'] == null).length} invoices in this period.',
            ),
            _Panel(
              title: 'Money In & Money Out',
              body: _cash == null
                  ? 'Map a default cash account under Records before cash is shown.'
                  : 'Cash in hand ${_bhd(_cash!)}. Customer receipts are under Sale. Internal transfers are under Banking and are not income.',
            ),
          ], columns: 2),
          const SizedBox(height: ZoomSpace.section),
          DayBookPanel(
            ledger: widget.ledger,
            token: widget.token,
            companyId: widget.companyId,
            companyName: widget.companyName,
            scopeKey:
                '${widget.sales.scope.query}|${widget.sales.scope.verticalId}',
            onSignedOut: widget.onSignedOut,
            limit: 40,
            onOpenFull: () => widget.onAction('day-book'),
          ),
          const SizedBox(height: ZoomSpace.chip),
          Align(
            alignment: Alignment.centerLeft,
            child: Wrap(
              spacing: 8,
              children: [
                ZoomQuietButton(
                  key: const Key('dashboard-receivables'),
                  label: 'Unpaid and overdue invoices',
                  onPressed: () => widget.onAction('receivables'),
                ),
                ZoomQuietButton(
                  key: const Key('dashboard-transactions'),
                  label: 'Transaction register',
                  onPressed: () => widget.onAction('transactions'),
                ),
              ],
            ),
          ),
          const SizedBox(height: ZoomSpace.section),
          const Text('Recent transactions', style: ZoomType.sectionTitle),
          const SizedBox(height: ZoomSpace.chip),
          ZoomTable(
            headers: const [
              'Date',
              'Number',
              'Customer',
              'Total',
              'Settlement',
            ],
            amountFrom: 3,
            empty: 'No invoices in this period.',
            onRowTap: (_) => widget.onAction('invoices'),
            rows: [
              for (final invoice in period.take(8))
                [
                  invoice['invoice_date'] as String? ?? '',
                  invoice['document_number'] as String? ?? 'Draft',
                  '${invoice['customer_name'] ?? ''}',
                  _bhd(invoice['total'] as String?),
                  _settlement(invoice),
                ],
            ],
          ),
          const SizedBox(height: 16),
          const Text('Shortcuts', style: ZoomType.sectionTitle),
          const SizedBox(height: ZoomSpace.chip),
          Wrap(
            spacing: ZoomSpace.chip,
            runSpacing: ZoomSpace.chip,
            children: [
              for (final shortcut in const [
                ('sale', '+ Add Sale'),
                ('purchase', 'Purchase'),
                ('estimate', 'Add Estimate'),
                ('payment', 'Payment In'),
                ('invoices', 'Sale Invoices'),
                ('receipts', 'Payments & Receipts'),
                ('reports', 'Reports'),
                ('journal', 'Journal entry'),
                ('parties', 'Parties'),
              ])
                ZoomOutlineButton(
                  label: shortcut.$2,
                  onPressed: () => widget.onAction(shortcut.$1),
                ),
            ],
          ),
        ],
      ],
    );
  }
}

/// The day book: posted journals by accounting date, with income, outcome,
/// and net from the profit and loss report for the same dates. Home shows the
/// latest entries; Reports → Day book (ledger) shows every entry with the same
/// calculation.
class DayBookPanel extends StatefulWidget {
  const DayBookPanel({
    required this.ledger,
    required this.token,
    required this.companyId,
    required this.onSignedOut,
    this.companyName = '',
    this.scopeKey = '',
    this.limit,
    this.onOpenFull,
    super.key,
  });

  final LedgerApi ledger;
  final String token;
  final String companyId;
  final String companyName;
  final VoidCallback onSignedOut;

  /// Changes when the business vertical changes, so the book loads again.
  final String scopeKey;

  /// How many of the latest entries to show, or every entry when null.
  final int? limit;
  final VoidCallback? onOpenFull;

  @override
  State<DayBookPanel> createState() => _DayBookPanelState();
}

class _DayBookPanelState extends State<DayBookPanel> with RefreshOnChange {
  var _bookPeriod = 'Today';
  var _bookBusy = false;
  String? _bookError;
  String? _bookNotice;
  String _bookFrom = '';
  String _bookTo = '';
  final _bookStart = TextEditingController();
  final _bookEnd = TextEditingController();
  DateTime? _companyToday;
  var _calendarChecked = false;
  String _income = '0.000';
  String _outcome = '0.000';
  String _net = '0.000';
  String _periodIncome = '';
  String _periodOutcome = '';
  String _periodNet = '';
  List<Map<String, dynamic>> _journals = const [];
  String? _focusMonth;
  String? _focusDay;
  var _bookCount = 0;
  final _loads = LoadGeneration();

  @override
  void initState() {
    super.initState();
    final range = _bookRange('Today');
    _bookStart.text = range.from;
    _bookEnd.text = range.to;
    _loadBook();
  }

  @override
  void dispose() {
    _bookStart.dispose();
    _bookEnd.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(DayBookPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.companyId != widget.companyId ||
        oldWidget.scopeKey != widget.scopeKey) {
      _loadBook();
    }
  }

  @override
  void refreshData() => _loadBook();

  void _selectPeriod(String period) {
    final range = _bookRange(period);
    _bookStart.text = range.from;
    _bookEnd.text = range.to;
    _focusMonth = null;
    _focusDay = null;
    setState(() => _bookPeriod = period);
    _loadBook();
  }

  ({String from, String to}) _bookRange(String period) {
    final now = _companyToday ?? DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final DateTime from;
    var to = today;
    switch (period) {
      case 'Yesterday':
        final yesterday = today.subtract(const Duration(days: 1));
        from = yesterday;
        to = yesterday;
      case 'This week':
        from = today.subtract(Duration(days: today.weekday % 7));
      case 'This month':
        from = DateTime(today.year, today.month, 1);
        to = DateTime(today.year, today.month + 1, 0);
      case 'Last month':
        final firstThisMonth = DateTime(today.year, today.month, 1);
        to = firstThisMonth.subtract(const Duration(days: 1));
        from = DateTime(to.year, to.month, 1);
      case '3 months':
        from = _shiftMonths(today, -3);
      case 'This year':
        from = DateTime(today.year, 1, 1);
        to = DateTime(today.year, 12, 31);
      case '1 year':
        from = _shiftMonths(today, -12);
      default:
        from = today;
    }
    return (from: dateToApi(from), to: dateToApi(to));
  }

  DateTime _shiftMonths(DateTime date, int months) {
    final total = date.year * 12 + (date.month - 1) + months;
    final year = total ~/ 12;
    final month = total % 12 + 1;
    final lastDay = DateTime(year, month + 1, 0).day;
    final day = date.day > lastDay ? lastDay : date.day;
    return DateTime(year, month, day);
  }

  Future<void> _alignCompanyToday() async {
    if (_calendarChecked || _bookPeriod == 'Custom') {
      return;
    }
    _calendarChecked = true;
    try {
      final calendar = await widget.ledger.report(
        widget.token,
        widget.companyId,
        'business-calendar',
      );
      final today = dateFromApi('${calendar['today'] ?? ''}');
      if (today == null || !mounted || _bookPeriod == 'Custom') {
        return;
      }
      final now = DateTime.now();
      final local = DateTime(now.year, now.month, now.day);
      if (today == local && _companyToday == null) {
        _companyToday = today;
        if (mounted) {
          setState(() {});
        }
        return;
      }
      _companyToday = today;
      final range = _bookRange(_bookPeriod);
      _bookStart.text = range.from;
      _bookEnd.text = range.to;
      _loadBook();
    } on LedgerException {
      return;
    }
  }

  Future<void> _loadBook() async {
    final generation = _loads.begin();
    final invalid = validateReportRange(_bookStart.text, _bookEnd.text);
    if (invalid != null) {
      if (!mounted || !_loads.current(generation)) {
        return;
      }
      setState(() {
        _bookBusy = false;
        _bookError = invalid;
      });
      return;
    }
    final range = (from: _bookStart.text.trim(), to: _bookEnd.text.trim());
    _alignCompanyToday();
    final start = dateFromApi(range.from);
    final end = dateFromApi(range.to);
    final days = start == null || end == null
        ? 0
        : end.difference(start).inDays;
    setState(() {
      _bookFrom = range.from;
      _bookTo = range.to;
      _bookBusy = true;
      _bookError = null;
    });
    await _fetchSlice(
      generation,
      from: range.from,
      to: range.to,
      withJournals: days <= 31,
      cachePeriod: true,
    );
  }

  void _applyBookDates() {
    final invalid = validateReportRange(_bookStart.text, _bookEnd.text);
    if (invalid != null) {
      setState(() => _bookError = invalid);
      return;
    }
    _focusMonth = null;
    _focusDay = null;
    setState(() => _bookPeriod = 'Custom');
    _loadBook();
  }

  Future<void> _fetchSlice(
    int generation, {
    required String from,
    required String to,
    required bool withJournals,
    required bool cachePeriod,
  }) async {
    final bookFuture = withJournals
        ? widget.ledger.report(
            widget.token,
            widget.companyId,
            'reports/day-book?from=${Uri.encodeQueryComponent(from)}&to=${Uri.encodeQueryComponent(to)}',
          )
        : null;
    final profitFuture = widget.ledger.report(
      widget.token,
      widget.companyId,
      'reports/profit-and-loss?from=${Uri.encodeQueryComponent(from)}&to=${Uri.encodeQueryComponent(to)}',
    );
    Map<String, dynamic>? book;
    Map<String, dynamic>? profit;
    String? error;
    if (bookFuture != null) {
      try {
        book = await bookFuture;
      } on LedgerException catch (failure) {
        if (failure.statusCode == 401) {
          widget.onSignedOut();
          return;
        }
        error = failure.message;
      }
    }
    try {
      profit = await profitFuture;
    } on LedgerException catch (failure) {
      if (failure.statusCode == 401) {
        widget.onSignedOut();
        return;
      }
      error ??= failure.message;
    }
    if (!mounted || !_loads.current(generation)) {
      return;
    }
    final journals = book == null
        ? const <Map<String, dynamic>>[]
        : _rows(book['journals']);
    final income = profit == null
        ? ''
        : _moneySum([
            '${profit['revenue'] ?? '0.000'}',
            '${profit['other_income'] ?? '0.000'}',
          ]);
    final outcome = profit == null
        ? ''
        : _moneySum([
            '${profit['cost_of_sales'] ?? '0.000'}',
            '${profit['operating_expenses'] ?? '0.000'}',
            '${profit['other_expenses'] ?? '0.000'}',
            '${profit['finance_costs'] ?? '0.000'}',
            '${profit['income_tax'] ?? '0.000'}',
          ]);
    final net = profit == null ? '' : '${profit['net_profit'] ?? '0.000'}';
    setState(() {
      if (withJournals) {
        _journals = journals;
        _bookCount = journals.length;
      }
      if (cachePeriod) {
        _periodIncome = income;
        _periodOutcome = outcome;
        _periodNet = net;
      }
      _income = income;
      _outcome = outcome;
      _net = net;
      _bookBusy = false;
      _bookError = error;
    });
  }

  List<String> _bookRow(Map<String, dynamic> journal) {
    final totals = _journalTotals(journal);
    final party = '${journal['party_name'] ?? ''}'.trim();
    return [
      '${journal['accounting_date'] ?? ''}',
      '${journal['posted_number'] ?? ''}',
      party.isEmpty ? '—' : party,
      '${journal['description'] ?? ''}',
      formatBhd(totals.debit),
      formatBhd(totals.credit),
    ];
  }

  ({BigInt debit, BigInt credit}) _journalTotals(Map<String, dynamic> journal) {
    var debit = BigInt.zero;
    var credit = BigInt.zero;
    final lines = journal['lines'];
    if (lines is List) {
      for (final line in lines) {
        if (line is! Map) {
          continue;
        }
        debit += _tryMoney('${line['debit'] ?? '0'}');
        credit += _tryMoney('${line['credit'] ?? '0'}');
      }
    }
    return (debit: debit, credit: credit);
  }

  static const _bookHeaders = [
    'Date',
    'Journal',
    'Party',
    'Description',
    'Debit',
    'Credit',
  ];

  List<List<String>> _bookExportRows() {
    final journals = _visibleJournals().toList();
    var debit = BigInt.zero;
    var credit = BigInt.zero;
    final table = <List<String>>[];
    for (final journal in journals) {
      final totals = _journalTotals(journal);
      debit += totals.debit;
      credit += totals.credit;
      table.add(_bookRow(journal));
    }
    table.add([
      '',
      '',
      '',
      'Total of ${journals.length}',
      formatBhd(debit),
      formatBhd(credit),
    ]);
    return table;
  }

  Future<void> _downloadBook({required bool reportPdf}) async {
    if (_bookBusy) {
      return;
    }
    final journals = _visibleJournals().toList();
    if (journals.isEmpty) {
      setState(() => _bookError = 'There are no day book entries to download.');
      return;
    }
    setState(() {
      _bookBusy = true;
      _bookError = null;
    });
    try {
      final table = _bookExportRows();
      final from = _bookFrom.isEmpty ? 'start' : _bookFrom;
      final to = _bookTo.isEmpty ? 'end' : _bookTo;
      final details = [
        '$from  to  $to',
        if (_income.isNotEmpty) 'Income ${_bhd(_income)}',
        if (_outcome.isNotEmpty) 'Outcome ${_bhd(_outcome)}',
        if (_net.isNotEmpty) 'Net ${_bhd(_net)}',
      ];
      final saved = reportPdf
          ? await saveToDownloads(
              'day-book-$from-to-$to.pdf',
              await buildListReportPdf(
                title: 'Day book',
                companyName: widget.companyName,
                details: details,
                headers: _bookHeaders,
                rows: table,
                amountFrom: 4,
              ),
            )
          : await saveToDownloads(
              'day-book-$from-to-$to.xlsx',
              buildReportXlsx(
                sheetName: 'Day book',
                title: 'Day book',
                details: [
                  if (widget.companyName.isNotEmpty) widget.companyName,
                  ...details,
                ],
                headers: _bookHeaders,
                rows: table,
                amountFrom: 4,
                boldRows: {table.length - 1},
              ),
            );
      if (!mounted) {
        return;
      }
      setState(() {
        _bookBusy = false;
        _bookError = null;
        _bookNotice = saved;
      });
    } catch (_) {
      if (!mounted) {
        return;
      }
      setState(() {
        _bookBusy = false;
        _bookNotice = null;
        _bookError = 'The day book download could not be saved.';
      });
    }
  }

  BigInt _tryMoney(String amount) {
    try {
      return parseBhd(amount);
    } on MoneyException {
      return BigInt.zero;
    }
  }

  String _moneySum(List<String> amounts) {
    var total = BigInt.zero;
    for (final amount in amounts) {
      total += _tryMoney(amount);
    }
    return formatBhd(total);
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text('Day book', style: ZoomType.sectionTitle),
        const SizedBox(height: 4),
        const Text(
          'Posted journals for the period. Income is revenue and other income. Outcome is costs and expenses.',
          style: ZoomType.muted,
        ),
        const SizedBox(height: 12),
        ZoomChoiceBar(
          options: const [
            'Today',
            'Yesterday',
            'This month',
            'Last month',
            'This year',
            'Custom',
          ],
          selected: _bookPeriod,
          onSelected: (label) {
            if (label == 'Custom') {
              setState(() => _bookPeriod = 'Custom');
              return;
            }
            _selectPeriod(label);
          },
        ),
        const SizedBox(height: 12),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: AccountingDateField(
                controller: _bookStart,
                label: 'Start Date',
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: AccountingDateField(
                controller: _bookEnd,
                label: 'End Date',
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            FilledButton(
              key: const Key('day-book-apply'),
              onPressed: _bookBusy ? null : _applyBookDates,
              child: const Text('Apply'),
            ),
            OutlinedButton(
              onPressed: _bookBusy ? null : _loadBook,
              child: const Text('Refresh'),
            ),
            OutlinedButton(
              key: const Key('day-book-excel'),
              onPressed: _bookBusy
                  ? null
                  : () => _downloadBook(reportPdf: false),
              child: const Text('Download Excel'),
            ),
            OutlinedButton(
              key: const Key('day-book-pdf'),
              onPressed: _bookBusy
                  ? null
                  : () => _downloadBook(reportPdf: true),
              child: const Text('Download PDF'),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Text(
          _bookFrom.isEmpty ? '' : '$_bookFrom  to  $_bookTo',
          style: ZoomType.muted,
        ),
        if (_bookBusy) ...[
          const SizedBox(height: 8),
          const LinearProgressIndicator(),
        ],
        if (_bookNotice != null) ...[
          const SizedBox(height: 8),
          ZoomNotice(_bookNotice!, tone: ZoomTone.success),
        ],
        if (_bookError != null) LedgerErrorText(_bookError),
        const SizedBox(height: 12),
        _cardGrid([
          _SummaryCard(
            label: 'Income',
            value: _income.isEmpty ? 'Not available' : _bhd(_income),
            detail: _figureDetail('Revenue and other income'),
          ),
          _SummaryCard(
            label: 'Outcome',
            value: _outcome.isEmpty ? 'Not available' : _bhd(_outcome),
            detail: _figureDetail('Costs, expenses, finance, and tax'),
          ),
          _SummaryCard(
            label: 'Net',
            value: _net.isEmpty ? 'Not available' : _bhd(_net),
            detail: _figureDetail('Income minus outcome'),
          ),
        ]),
        const SizedBox(height: 12),
        ZoomTable(
          headers: const [
            'Date',
            'Journal',
            'Party',
            'Description',
            'Debit',
            'Credit',
          ],
          amountFrom: 4,
          empty: _journalHint(),
          rows: [for (final journal in _visibleJournals()) _bookRow(journal)],
        ),
        if (_trimmedCount() > 0) ...[
          const SizedBox(height: 8),
          Text(
            'Showing the latest ${widget.limit} of $_bookCount.',
            style: ZoomType.muted,
          ),
          if (widget.onOpenFull != null)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                key: const Key('day-book-full'),
                onPressed: widget.onOpenFull,
                child: const Text('Open the full day book'),
              ),
            ),
        ],
      ],
    );
  }

  // Retained for the full day-book view, which will expose the month/day
  // drill-down again when that view is re-enabled.
  // ignore: unused_element
  Widget _breakdown() {
    final months = _monthsInSpan();
    if (months.isEmpty) {
      return const SizedBox.shrink();
    }
    final active = _activeMonth();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (months.length > 1) ...[
          const SizedBox(height: 12),
          const Text('Months', style: ZoomType.sectionTitle),
          const SizedBox(height: 4),
          const Text('Select a month to see its days.', style: ZoomType.muted),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final month in months)
                _sliceChip(
                  key: Key('day-book-month-${_monthKey(month)}'),
                  label: _monthLabel(month),
                  selected: _focusMonth == _monthKey(month),
                  onPressed: () => _chooseMonth(_monthKey(month)),
                ),
            ],
          ),
        ],
        if (active != null) ...[
          const SizedBox(height: 12),
          const Text('Days', style: ZoomType.sectionTitle),
          const SizedBox(height: 4),
          Text(
            'Select a day to see that day\'s entries.',
            style: ZoomType.muted,
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final day in _daysIn(active))
                _sliceChip(
                  key: Key('day-book-day-$day'),
                  label: '${dateFromApi(day)?.day ?? ''}',
                  selected: _focusDay == day,
                  onPressed: () => _chooseDay(day),
                ),
            ],
          ),
        ],
      ],
    );
  }

  Widget _sliceChip({
    required Key key,
    required String label,
    required bool selected,
    required VoidCallback? onPressed,
    bool quiet = false,
  }) {
    final ink = selected
        ? Colors.white
        : (quiet ? ZoomColors.muted : ZoomColors.ink);
    return TextButton(
      key: key,
      style: TextButton.styleFrom(
        foregroundColor: ink,
        backgroundColor: selected ? ZoomColors.action : ZoomColors.surface,
        side: BorderSide(color: selected ? ZoomColors.action : ZoomColors.line),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        minimumSize: const Size(36, 36),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
      ),
      onPressed: onPressed,
      child: Text(label),
    );
  }

  void _chooseMonth(String key) {
    final clearing = _focusMonth == key;
    setState(() {
      _focusMonth = clearing ? null : key;
      _focusDay = null;
      _journals = const [];
      _bookCount = 0;
      if (clearing) {
        _income = _periodIncome;
        _outcome = _periodOutcome;
        _net = _periodNet;
      }
    });
    if (!clearing) {
      _loadFocused();
    }
  }

  void _chooseDay(String day) {
    final clearing = _focusDay == day;
    setState(() {
      _focusDay = clearing ? null : day;
      _journals = const [];
      _bookCount = 0;
    });
    if (clearing && _focusMonth == null) {
      setState(() {
        _income = _periodIncome;
        _outcome = _periodOutcome;
        _net = _periodNet;
      });
      if (_bookFrom == _bookTo) {
        _loadBook();
      }
      return;
    }
    _loadFocused();
  }

  Future<void> _loadFocused() async {
    final range = _focusRange();
    if (range == null) {
      return;
    }
    final generation = _loads.begin();
    setState(() => _bookBusy = true);
    await _fetchSlice(
      generation,
      from: range.from,
      to: range.to,
      withJournals: range.from == range.to,
      cachePeriod: false,
    );
  }

  String _journalHint() {
    if (_focusDay != null || _bookFrom == _bookTo) {
      return 'No posted entries on this day.';
    }
    if (_focusMonth != null || _activeMonth() != null) {
      return 'Select a day to load its entries.';
    }
    return 'Select a month, then a day, to load its entries.';
  }

  ({String from, String to})? _focusRange() {
    if (_focusDay != null) {
      return (from: _focusDay!, to: _focusDay!);
    }
    if (_focusMonth == null) {
      return null;
    }
    final parsed = dateFromApi('$_focusMonth-01');
    if (parsed == null) {
      return null;
    }
    final start = DateTime(parsed.year, parsed.month, 1);
    final end = DateTime(parsed.year, parsed.month + 1, 0);
    final spanStart = dateFromApi(_bookFrom) ?? start;
    final spanEnd = dateFromApi(_bookTo) ?? end;
    final from = start.isBefore(spanStart) ? spanStart : start;
    final to = end.isAfter(spanEnd) ? spanEnd : end;
    return (from: dateToApi(from), to: dateToApi(to));
  }

  List<DateTime> _monthsInSpan() {
    final start = dateFromApi(_bookFrom);
    final end = dateFromApi(_bookTo);
    if (start == null || end == null || end.isBefore(start)) {
      return const [];
    }
    final months = <DateTime>[];
    var cursor = DateTime(start.year, start.month, 1);
    final last = DateTime(end.year, end.month, 1);
    while (!cursor.isAfter(last) && months.length < 36) {
      months.add(cursor);
      cursor = DateTime(cursor.year, cursor.month + 1, 1);
    }
    return months;
  }

  String? _activeMonth() {
    if (_focusMonth != null) {
      return _focusMonth;
    }
    final months = _monthsInSpan();
    if (months.length == 1) {
      return _monthKey(months.first);
    }
    return null;
  }

  List<String> _daysIn(String monthKey) {
    final start = dateFromApi('$monthKey-01');
    if (start == null) {
      return const [];
    }
    final end = DateTime(start.year, start.month + 1, 0);
    final spanStart = dateFromApi(_bookFrom) ?? start;
    final spanEnd = dateFromApi(_bookTo) ?? end;
    final from = start.isBefore(spanStart) ? spanStart : start;
    final to = end.isAfter(spanEnd) ? spanEnd : end;
    final days = <String>[];
    var cursor = DateTime(from.year, from.month, from.day);
    final last = DateTime(to.year, to.month, to.day);
    while (!cursor.isAfter(last) && days.length < 31) {
      days.add(dateToApi(cursor));
      cursor = DateTime(cursor.year, cursor.month, cursor.day + 1);
    }
    return days;
  }

  String _monthKey(DateTime month) {
    final value = month.month.toString().padLeft(2, '0');
    return '${month.year}-$value';
  }

  String _monthLabel(DateTime month) =>
      '${_bookMonthNames[month.month - 1]} ${month.year}';

  String _monthLabelFromKey(String key) {
    final date = dateFromApi('$key-01');
    if (date == null) {
      return key;
    }
    return _monthLabel(date);
  }

  Iterable<Map<String, dynamic>> _visibleJournals() {
    final filtered = [
      for (final journal in _journals)
        if (_matchesJournal(journal)) journal,
    ];
    final latest = filtered.reversed;
    final limit = widget.limit;
    if (limit != null && _focusMonth == null && _focusDay == null) {
      return latest.take(limit);
    }
    return latest;
  }

  bool _matchesJournal(Map<String, dynamic> journal) {
    final date = '${journal['accounting_date'] ?? ''}';
    if (_focusDay != null) {
      return date == _focusDay;
    }
    if (_focusMonth != null) {
      return date.startsWith('$_focusMonth-');
    }
    return true;
  }

  int _trimmedCount() {
    final limit = widget.limit;
    if (limit == null || _focusMonth != null || _focusDay != null) {
      return 0;
    }
    return _bookCount > limit ? _bookCount - limit : 0;
  }

  String _figureDetail(String base) {
    if (_focusDay != null) {
      final date = dateFromApi(_focusDay!);
      final shown = date == null ? _focusDay! : dateToDisplay(date);
      return '$base on $shown';
    }
    if (_focusMonth != null) {
      return '$base in ${_monthLabelFromKey(_focusMonth!)}';
    }
    return '$base in this period';
  }
}

Widget _cardGrid(List<Widget> cards, {int columns = 3}) {
  return LayoutBuilder(
    builder: (context, constraints) {
      final count = constraints.maxWidth < 720 ? 1 : columns;
      final width = (constraints.maxWidth - (count - 1) * 12) / count;
      return Wrap(
        spacing: 12,
        runSpacing: 12,
        children: [
          for (final card in cards) SizedBox(width: width, child: card),
        ],
      );
    },
  );
}

class _Panel extends StatelessWidget {
  const _Panel({required this.title, required this.body});

  final String title;
  final String body;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: ZoomColors.surface,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: ZoomColors.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: ZoomType.sectionTitle),
          const SizedBox(height: ZoomSpace.chip),
          Text(body, style: ZoomType.body),
        ],
      ),
    );
  }
}

class _SummaryCard extends StatelessWidget {
  const _SummaryCard({
    required this.label,
    required this.value,
    required this.detail,
  });

  final String label;
  final String value;
  final String detail;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: ZoomColors.surface,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: ZoomColors.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: ZoomType.muted),
          const SizedBox(height: ZoomSpace.chip),
          Text(
            value,
            style: const TextStyle(
              color: ZoomColors.ink,
              fontSize: 20,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 4),
          Text(detail, style: ZoomType.muted),
        ],
      ),
    );
  }
}

List<Map<String, dynamic>> _rows(Object? value) {
  if (value is! List) {
    return const [];
  }
  return [
    for (final row in value)
      if (row is Map<String, dynamic>) row,
  ];
}

String _bhd(String? amount) {
  final raw = amount ?? '0.000';
  if (raw.startsWith('-')) {
    return 'BHD ${groupAmount(raw)}';
  }
  try {
    return 'BHD ${displayBhd(parseBhd(raw))}';
  } on MoneyException {
    return 'BHD $raw';
  }
}

String _settlement(Map<String, dynamic> invoice) {
  return switch (invoice['settlement']) {
    'paid' => 'Paid',
    'part_paid' => 'Part paid',
    'unpaid' => invoice['overdue'] == true ? 'Overdue' : 'Unpaid',
    _ => invoice['state'] as String? ?? '',
  };
}
