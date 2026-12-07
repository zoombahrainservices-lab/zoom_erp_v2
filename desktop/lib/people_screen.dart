import 'package:flutter/material.dart';

import 'date_fields.dart';
import 'ledger_api.dart';
import 'list_report_pdf.dart';
import 'local_files.dart';
import 'monthly_reminders.dart';
import 'report_excel.dart';
import 'sales_api.dart';
import 'shell/zoom_nav.dart';
import 'staff_centre.dart';
import 'ui/zoom_control_panel.dart';
import 'ui/zoom_list_view.dart';
import 'zoom_design.dart';

/// Staff, attendance, company documents, and reminders.
/// A staff member is not a login. A reminder does not post a journal.
class PeopleScreen extends StatefulWidget {
  const PeopleScreen({
    required this.sales,
    required this.token,
    required this.companyId,
    required this.role,
    required this.section,
    this.initialView = 'staff',
    this.initialStaffId,
    this.initialObligationId,
    this.initialDocumentId,
    super.key,
  });

  final SalesApi sales;
  final String token;
  final String companyId;
  final String role;
  final String section;
  final String initialView;
  final String? initialStaffId;
  final String? initialObligationId;
  final String? initialDocumentId;

  @override
  State<PeopleScreen> createState() => _PeopleScreenState();
}

class _PeopleScreenState extends State<PeopleScreen> {
  List<Map<String, dynamic>> _rows = const [];
  String? _error;
  String? _notice;
  bool _busy = false;
  final _from = TextEditingController();
  final _to = TextEditingController();
  final _attendanceDate = TextEditingController();
  final _reminderTitle = TextEditingController();
  final _reminderDue = TextEditingController();
  final _accountTitle = TextEditingController();
  final _accountReference = TextEditingController();
  final _accountSupplier = TextEditingController();
  final _accountVertical = TextEditingController();
  final _accountUser = TextEditingController();
  final _accountCheckDay = TextEditingController(text: '1');
  final _linkBillNumber = TextEditingController();
  String? _openObligationId;
  var _accountKind = 'ewa';
  var _accountMonthEnd = false;
  var _accountPayment = 'from_bill';
  List<Map<String, dynamic>> _staff = const [];
  String? _staffFilter;
  String? _statusFilter;
  String? _attendanceStaff;
  var _attendanceStatus = 'present';
  var _reminderKind = 'other';
  var _reminderRepeat = 'none';
  var _reminderMonthEnd = false;
  String? _expenseCategoryId;
  List<Map<String, dynamic>> _expenseCategories = const [];

  bool get _canWrite =>
      widget.role == 'company_administrator' || widget.role == 'accountant';

  @override
  void initState() {
    super.initState();
    final today = dateToApi(DateTime.now());
    _attendanceDate.text = today;
    _reminderDue.text = today;
    _openObligationId = widget.initialObligationId;
    if (widget.section != 'staff' && widget.section != 'documents') {
      _load();
    }
  }

  @override
  void dispose() {
    _from.dispose();
    _to.dispose();
    _attendanceDate.dispose();
    _reminderTitle.dispose();
    _reminderDue.dispose();
    _accountTitle.dispose();
    _accountReference.dispose();
    _accountSupplier.dispose();
    _accountVertical.dispose();
    _accountUser.dispose();
    _accountCheckDay.dispose();
    _linkBillNumber.dispose();
    super.dispose();
  }

  String get _path => switch (widget.section) {
    'attendance' => 'attendance',
    'obligations' => 'obligations',
    'documents' => 'asset-documents',
    _ => 'staff',
  };

  String get _listKey => switch (widget.section) {
    'attendance' => 'attendance',
    'obligations' => 'obligations',
    'documents' => 'documents',
    _ => 'staff',
  };

  List<Map<String, dynamic>> _maps(Object? value) => [
    for (final row in value is List ? value : const [])
      if (row is Map<String, dynamic>) row,
  ];

  Future<Map<String, dynamic>> _read(String path) async {
    try {
      return await widget.sales.get(widget.token, path);
    } on LedgerException catch (error) {
      if (error.statusCode != 503) {
        rethrow;
      }
      return widget.sales.get(widget.token, path);
    }
  }

  Future<void> _load() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final query = widget.section == 'attendance'
          ? [
              if (_from.text.trim().isNotEmpty) 'from=${_from.text.trim()}',
              if (_to.text.trim().isNotEmpty) 'to=${_to.text.trim()}',
              if (_staffFilter != null) 'staff_id=$_staffFilter',
              if (_statusFilter != null) 'status=$_statusFilter',
            ].join('&')
          : '';
      final body = await _read(
        'companies/${widget.companyId}/$_path${query.isEmpty ? '' : '?$query'}',
      );
      List<Map<String, dynamic>> staff = _staff;
      var categories = _expenseCategories;
      if (widget.section == 'attendance' || widget.section == 'obligations') {
        final people = await _read('companies/${widget.companyId}/staff');
        staff = _maps(people['staff']);
      }
      if (widget.section == 'obligations') {
        try {
          final listed = await _read(
            'companies/${widget.companyId}/expense-categories',
          );
          categories = [
            for (final row in _maps(listed['categories']))
              if (row['active'] != false) row,
          ];
        } on LedgerException {
          categories = const [];
        }
      }
      if (!mounted) {
        return;
      }
      setState(() {
        _rows = _maps(body[_listKey]);
        _staff = staff;
        _expenseCategories = categories;
        _attendanceStaff ??= staff.isEmpty ? null : '${staff.first['id']}';
        _busy = false;
        if (body['note'] is String) {
          _notice = body['note'] as String;
        }
      });
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = error.message;
        });
      }
    }
  }

  Future<void> _saveAttendance() async {
    if (_attendanceStaff == null) {
      setState(() => _error = 'Add a staff record before marking attendance.');
      return;
    }
    if (_attendanceDate.text.trim().isEmpty) {
      setState(() => _error = 'Enter the attendance date.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.sales.command(widget.token, widget.companyId, 'attendance', {
        'staff_id': _attendanceStaff,
        'work_date': _attendanceDate.text.trim(),
        'status': _attendanceStatus,
        'source': 'manual',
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

  Future<void> _addRecurringAccount() async {
    if (_accountTitle.text.trim().isEmpty) {
      setState(() => _error = 'Enter a name for this account.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.sales.command(
        widget.token,
        widget.companyId,
        'recurring-accounts',
        {
          'kind': _accountKind,
          'title': _accountTitle.text.trim(),
          'account_reference': _accountReference.text.trim(),
          if (_accountSupplier.text.trim().isNotEmpty)
            'supplier_name': _accountSupplier.text.trim(),
          if (_accountVertical.text.trim().isNotEmpty)
            'vertical_code': _accountVertical.text.trim(),
          if (_accountUser.text.trim().isNotEmpty)
            'responsible_username': _accountUser.text.trim(),
          'check_month_end': _accountMonthEnd,
          if (!_accountMonthEnd)
            'check_day': int.tryParse(_accountCheckDay.text.trim()) ?? 1,
          'payment_rule': _accountPayment,
          'reminders_enabled': true,
        },
      );
      _accountTitle.clear();
      _accountReference.clear();
      await _load();
      if (mounted) {
        setState(
          () => _notice = 'Account saved. The monthly check is on Home. Nothing was posted.',
        );
      }
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = error.message;
        });
      }
    }
  }

  Future<void> _confirmAccount(String questionId, String accountId) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.sales.command(
        widget.token,
        widget.companyId,
        'recurring-questions/$questionId/confirm',
        {'recurring_account_id': accountId},
      );
      await _load();
      if (mounted) {
        setState(
          () => _notice = 'Saved for the next import. Nothing was posted.',
        );
      }
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = error.message;
        });
      }
    }
  }

  Future<void> _linkBill(String obligationId) async {
    if (_linkBillNumber.text.trim().isEmpty) {
      setState(() => _error = 'Enter the supplier invoice number.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.sales.command(
        widget.token,
        widget.companyId,
        'obligations/$obligationId/link-bill',
        {'supplier_document_number': _linkBillNumber.text.trim()},
      );
      _linkBillNumber.clear();
      await _load();
      if (mounted) {
        setState(() => _notice = 'Bill linked. Nothing was posted.');
      }
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = error.message;
        });
      }
    }
  }

  void _openReminder(Map<String, dynamic> row) {
    final destination = reminderDestination(row);
    if (destination.startsWith('document:')) {
      final nav = ZoomNav.maybeOf(context);
      final parts = destination.split(':');
      if (nav != null && parts.length >= 3) {
        if (parts[1] == 'staff') {
          nav.open(
            'staff',
            ZoomOpenArgs(
              recordId: parts[2],
              filters: {'document': parts.length > 3 ? parts[3] : ''},
            ),
          );
        } else if (parts[1] == 'company') {
          nav.open('documents', ZoomOpenArgs(filters: {'document': parts[2]}));
        } else {
          nav.open(
            'fleet-documents',
            ZoomOpenArgs(
              recordId: parts[2],
              filters: {'document': parts.length > 3 ? parts[3] : ''},
            ),
          );
        }
      }
      return;
    }
    if (destination.startsWith('invoice:') ||
        destination.startsWith('project:')) {
      final nav = ZoomNav.maybeOf(context);
      if (nav != null) {
        final id = destination.substring(destination.indexOf(':') + 1);
        nav.open(
          destination.startsWith('invoice:') ? 'invoices' : 'jobs',
          ZoomOpenArgs(recordId: id),
        );
        return;
      }
    }
    if (destination.startsWith('bill:') || destination.startsWith('expense:')) {
      final nav = ZoomNav.maybeOf(context);
      if (nav != null) {
        final id = destination.substring(destination.indexOf(':') + 1);
        nav.open(
          destination.startsWith('bill:') ? 'bills' : 'expenses',
          ZoomOpenArgs(recordId: id),
        );
        return;
      }
    }
    setState(() => _openObligationId = '${row['id']}');
  }

  Future<void> _addReminder() async {
    if (_reminderTitle.text.trim().isEmpty ||
        _reminderDue.text.trim().isEmpty) {
      setState(() => _error = 'Enter a reminder title and a due date.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.sales.command(
        widget.token,
        widget.companyId,
        'obligations',
        {
          'kind': _reminderKind,
          'title': _reminderTitle.text.trim(),
          'next_due': _reminderDue.text.trim(),
          'recurrence': _reminderRepeat,
          'month_end': _reminderRepeat == 'monthly' && _reminderMonthEnd,
          if (_expenseNote().isNotEmpty) 'source_note': _expenseNote(),
        },
      );
      _reminderTitle.clear();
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

  Future<void> _addMonthlyReminders() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final existing = {
        for (final row in _rows) '${row['title'] ?? ''}'.trim().toLowerCase(),
      };
      var added = 0;
      for (final draft in monthlyCompanyReminders(DateTime.now())) {
        if (existing.contains(draft.title.toLowerCase())) {
          continue;
        }
        await widget.sales.command(
          widget.token,
          widget.companyId,
          'obligations',
          draft.toJson(),
        );
        added += 1;
      }
      await _load();
      if (!mounted) {
        return;
      }
      setState(() {
        _notice = added == 0
            ? 'Those monthly reminders are already saved.'
            : 'Saved $added monthly reminders. Nothing was posted. Change a due date if the invoice shows a different day.';
      });
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = error.message;
        });
      }
    }
  }

  String _expenseNote() {
    for (final category in _expenseCategories) {
      if ('${category['id']}' == _expenseCategoryId) {
        final name = '${category['name'] ?? ''}'.trim();
        if (name.isNotEmpty) {
          return 'Expense category: $name';
        }
      }
    }
    return '';
  }

  Future<void> _completeReminder(Map<String, dynamic> row) async {
    final id = '${row['id'] ?? ''}';
    final version = row['version'];
    final parsed = version is int ? version : int.tryParse('$version');
    if (id.isEmpty || parsed == null) {
      setState(() => _error = 'Reload this reminder before marking it done.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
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
      await _load();
      if (mounted) {
        setState(() {
          _notice = row['recurrence'] == 'none'
              ? 'Marked done. Nothing was posted.'
              : 'Marked done. The next date is saved. Nothing was posted.';
        });
      }
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = error.message;
        });
      }
    }
  }

  String _kindLabel(Object? kind) {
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
      'other' => 'Other',
      _ => '$kind',
    };
  }

  String _repeatLabel(Map<String, dynamic> row) {
    return switch ('${row['recurrence'] ?? 'none'}') {
      'monthly' => row['month_end'] == true ? 'Monthly, month end' : 'Monthly',
      'yearly' => 'Yearly',
      'custom' => 'Custom',
      _ => 'Once',
    };
  }

  static const _attendanceHeaders = [
    'Date',
    'Staff',
    'Number',
    'Status',
    'Mark',
    'Minutes',
  ];

  List<List<String>> _attendanceRows() => [
    for (final row in _rows)
      [
        '${row['work_date'] ?? ''}',
        '${row['staff_name'] ?? ''}',
        '${row['staff_number'] ?? ''}',
        '${row['status'] ?? ''}',
        '${row['mark'] ?? ''}',
        '${row['worked_minutes'] ?? ''}',
      ],
  ];

  Future<void> _exportAttendance({bool reportPdf = false}) async {
    final table = _attendanceRows();
    final saved = reportPdf
        ? await saveToDownloads(
            'attendance.pdf',
            await buildListReportPdf(
              title: 'Attendance',
              companyName: '',
              details: const ['Staff attendance'],
              headers: _attendanceHeaders,
              rows: table,
              amountFrom: 5,
            ),
          )
        : await saveToDownloads(
            'attendance.xlsx',
            buildReportXlsx(
              sheetName: 'Attendance',
              title: 'Attendance',
              headers: _attendanceHeaders,
              rows: table,
            ),
          );
    if (mounted) {
      setState(() => _notice = saved);
    }
  }

  Map<String, dynamic>? _selectedReminder() {
    final id = _openObligationId;
    if (id == null) {
      return null;
    }
    for (final row in _rows) {
      if ('${row['id']}' == id) {
        return row;
      }
    }
    return null;
  }

  Widget _recurringAccountForm() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Expanded(
              flex: 2,
              child: TextField(
                key: const Key('recurring-account-title'),
                controller: _accountTitle,
                decoration: const InputDecoration(labelText: 'Account'),
              ),
            ),
            const SizedBox(width: ZoomSpace.button),
            Expanded(
              child: DropdownButtonFormField<String>(
                key: ValueKey('recurring-kind-$_accountKind'),
                initialValue: _accountKind,
                isExpanded: true,
                decoration: const InputDecoration(labelText: 'Account kind'),
                items: const [
                  DropdownMenuItem(value: 'ewa', child: Text('EWA')),
                  DropdownMenuItem(value: 'lmra', child: Text('LMRA')),
                  DropdownMenuItem(value: 'gosi', child: Text('SIO/GOSI')),
                  DropdownMenuItem(value: 'other', child: Text('Custom')),
                ],
                onChanged: _busy
                    ? null
                    : (value) {
                        if (value != null) {
                          setState(() => _accountKind = value);
                        }
                      },
              ),
            ),
            const SizedBox(width: ZoomSpace.button),
            Expanded(
              child: TextField(
                controller: _accountReference,
                decoration: const InputDecoration(
                  labelText: 'Account, CR, or unit',
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: ZoomSpace.field),
        Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Expanded(
              child: TextField(
                controller: _accountSupplier,
                decoration: const InputDecoration(labelText: 'Supplier'),
              ),
            ),
            const SizedBox(width: ZoomSpace.button),
            Expanded(
              child: TextField(
                controller: _accountVertical,
                decoration: const InputDecoration(labelText: 'CR code'),
              ),
            ),
            const SizedBox(width: ZoomSpace.button),
            Expanded(
              child: TextField(
                controller: _accountUser,
                decoration: const InputDecoration(
                  labelText: 'Responsible person',
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: ZoomSpace.field),
        Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            if (!_accountMonthEnd)
              SizedBox(
                width: 120,
                child: TextField(
                  controller: _accountCheckDay,
                  decoration: const InputDecoration(labelText: 'Check day'),
                ),
              ),
            const SizedBox(width: ZoomSpace.button),
            Expanded(
              child: DropdownButtonFormField<String>(
                key: ValueKey('recurring-payment-$_accountPayment'),
                initialValue: _accountPayment,
                isExpanded: true,
                decoration: const InputDecoration(labelText: 'Payment date'),
                items: const [
                  DropdownMenuItem(
                    value: 'from_bill',
                    child: Text('From the bill'),
                  ),
                  DropdownMenuItem(
                    value: 'month_end',
                    child: Text('Month end'),
                  ),
                  DropdownMenuItem(
                    value: 'day',
                    child: Text('A day of the month'),
                  ),
                ],
                onChanged: _busy
                    ? null
                    : (value) {
                        if (value != null) {
                          setState(() => _accountPayment = value);
                        }
                      },
              ),
            ),
            const SizedBox(width: ZoomSpace.button),
            FilterChip(
              label: const Text('Check at month end'),
              selected: _accountMonthEnd,
              onSelected: _busy
                  ? null
                  : (value) => setState(() => _accountMonthEnd = value),
            ),
            const SizedBox(width: ZoomSpace.button),
            ZoomPrimaryButton(
              key: const Key('add-recurring-account'),
              label: 'Save account',
              onPressed: _busy ? null : _addRecurringAccount,
            ),
          ],
        ),
      ],
    );
  }

  Widget _reminderDetail(Map<String, dynamic> row) {
    final review = row['payment_due_state'] == 'needs_review';
    final choices = row['choices'];
    final check = row['reminder_role'] == 'check';
    return Container(
      key: Key('reminder-detail-${row['id']}'),
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        border: Border.all(color: ZoomColors.line),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('${row['title'] ?? ''}', style: ZoomType.body),
          if (review)
            const Text('Due date needs review', style: ZoomType.muted),
          if ('${row['outstanding_amount'] ?? ''}'.trim().isNotEmpty)
            Text(
              'Outstanding ${row['outstanding_amount']}',
              style: ZoomType.muted,
            ),
          if (row['reminder_role'] == 'choice' && choices is List) ...[
            const SizedBox(height: 8),
            const Text(
              'Choose the account once. Later bills with the same reference use it.',
              style: ZoomType.muted,
            ),
            Wrap(
              spacing: 8,
              children: [
                for (final choice in choices)
                  if (choice is Map)
                    ZoomOutlineButton(
                      label: '${choice['title'] ?? 'Use account'}',
                      onPressed: _busy
                          ? null
                          : () => _confirmAccount(
                              '${row['id']}',
                              '${choice['id']}',
                            ),
                    ),
              ],
            ),
          ],
          if (check && row['linked_bill_id'] == null) ...[
            const SizedBox(height: 8),
            const Text(
              'The bill is not here yet. Upload it or link the supplier invoice.',
              style: ZoomType.muted,
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                ZoomOutlineButton(
                  label: 'Upload bill',
                  onPressed: () => ZoomNav.maybeOf(context)?.open(
                    'import-centre',
                    const ZoomOpenArgs(filters: {'type': 'supplier_bills'}),
                  ),
                ),
                const SizedBox(width: ZoomSpace.button),
                SizedBox(
                  width: 220,
                  child: TextField(
                    controller: _linkBillNumber,
                    decoration: const InputDecoration(
                      labelText: 'Supplier invoice number',
                    ),
                  ),
                ),
                const SizedBox(width: ZoomSpace.button),
                ZoomOutlineButton(
                  label: 'Link bill',
                  onPressed: _busy ? null : () => _linkBill('${row['id']}'),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.section == 'staff' ||
        widget.section == 'documents' ||
        widget.section == 'zoom-documents') {
      return StaffCentre(
        sales: widget.sales,
        token: widget.token,
        companyId: widget.companyId,
        role: widget.role,
        section: widget.section,
        initialView: widget.initialView,
        initialStaffId: widget.initialStaffId,
        initialDocumentId: widget.initialDocumentId,
      );
    }
    final title = switch (widget.section) {
      'attendance' => 'Attendance',
      'obligations' => 'Reminders',
      'documents' => 'Documents centre',
      _ => 'Staff records',
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ZoomControlPanel(
          crumbs: [const ZoomCrumb('Documents'), ZoomCrumb(title)],
          onRefresh: _busy ? null : _load,
          refreshing: _busy,
          secondaryLabel: _canWrite && widget.section == 'staff'
              ? 'Import staff'
              : _canWrite && widget.section == 'documents'
              ? 'Import documents'
              : null,
          onSecondary: ZoomNav.maybeOf(context) == null
              ? null
              : () => ZoomNav.maybeOf(context)?.open(
                  'import-centre',
                  ZoomOpenArgs(
                    filters: {
                      'type': widget.section == 'documents'
                          ? 'company_documents'
                          : 'staff_records',
                    },
                  ),
                ),
          actions: [
            if (widget.section == 'attendance') ...[
              ZoomActionItem(
                label: 'Export Excel',
                onPressed: _rows.isEmpty ? null : () => _exportAttendance(),
              ),
              ZoomActionItem(
                label: 'Download PDF',
                onPressed: _rows.isEmpty
                    ? null
                    : () => _exportAttendance(reportPdf: true),
              ),
            ],
          ],
        ),
        const SizedBox(height: ZoomSpace.section),
        if (_notice != null) ...[
          ZoomNotice(_notice!),
          const SizedBox(height: ZoomSpace.field),
        ],
        if (_error != null) ...[
          ZoomNotice(
            _error!,
            tone: ZoomTone.danger,
            action: 'Retry',
            onAction: _busy ? null : _load,
          ),
          const SizedBox(height: ZoomSpace.field),
        ],
        if (widget.section == 'attendance' && _canWrite) ...[
          if (_staff.isEmpty)
            const Text(
              'Add a staff record first. Attendance does not calculate pay.',
              style: ZoomType.muted,
            )
          else
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Expanded(
                  flex: 2,
                  child: DropdownButtonFormField<String>(
                    initialValue: _attendanceStaff,
                    isExpanded: true,
                    decoration: const InputDecoration(labelText: 'Staff'),
                    items: [
                      for (final person in _staff)
                        DropdownMenuItem(
                          value: '${person['id']}',
                          child: Text(
                            '${person['staff_number']} ${person['name']}',
                          ),
                        ),
                    ],
                    onChanged: _busy
                        ? null
                        : (value) => setState(() => _attendanceStaff = value),
                  ),
                ),
                const SizedBox(width: ZoomSpace.button),
                Expanded(
                  child: AccountingDateField(
                    controller: _attendanceDate,
                    label: 'Date',
                    enabled: !_busy,
                  ),
                ),
                const SizedBox(width: ZoomSpace.button),
                Expanded(
                  child: DropdownButtonFormField<String>(
                    initialValue: _attendanceStatus,
                    isExpanded: true,
                    decoration: const InputDecoration(labelText: 'Status'),
                    items: const [
                      DropdownMenuItem(
                        value: 'present',
                        child: Text('Present'),
                      ),
                      DropdownMenuItem(value: 'absent', child: Text('Absent')),
                      DropdownMenuItem(value: 'leave', child: Text('Leave')),
                      DropdownMenuItem(
                        value: 'day_off',
                        child: Text('Day off'),
                      ),
                    ],
                    onChanged: _busy
                        ? null
                        : (value) {
                            if (value != null) {
                              setState(() => _attendanceStatus = value);
                            }
                          },
                  ),
                ),
                const SizedBox(width: ZoomSpace.button),
                ZoomPrimaryButton(
                  label: 'Save attendance',
                  onPressed: _busy ? null : _saveAttendance,
                ),
              ],
            ),
          const SizedBox(height: ZoomSpace.section),
        ],
        if (widget.section == 'obligations') ...[
          const Text(
            'Set up EWA, LMRA, SIO/GOSI, or a custom account once. A saved bill, an accepted import, or a confirmed upload then keeps the check and the payment date. Nothing is posted.',
            style: ZoomType.muted,
          ),
          if (_canWrite) ...[
            const SizedBox(height: ZoomSpace.field),
            _recurringAccountForm(),
          ],
          if (_selectedReminder() != null) ...[
            const SizedBox(height: ZoomSpace.field),
            _reminderDetail(_selectedReminder()!),
          ],
          if (_canWrite) ...[
            const SizedBox(height: ZoomSpace.field),
            Align(
              alignment: Alignment.centerLeft,
              child: ZoomOutlineButton(
                key: const Key('add-monthly-reminders'),
                label: 'Add monthly reminders',
                onPressed: _busy ? null : _addMonthlyReminders,
              ),
            ),
            const SizedBox(height: ZoomSpace.field),
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Expanded(
                  flex: 2,
                  child: TextField(
                    controller: _reminderTitle,
                    decoration: const InputDecoration(labelText: 'Reminder'),
                  ),
                ),
                const SizedBox(width: ZoomSpace.button),
                Expanded(
                  child: DropdownButtonFormField<String>(
                    key: ValueKey('reminder-kind-$_reminderKind'),
                    initialValue: _reminderKind,
                    isExpanded: true,
                    decoration: const InputDecoration(labelText: 'Kind'),
                    items: const [
                      DropdownMenuItem(value: 'other', child: Text('Other')),
                      DropdownMenuItem(
                        value: 'expense',
                        child: Text('Expense'),
                      ),
                      DropdownMenuItem(value: 'cpr', child: Text('CPR')),
                      DropdownMenuItem(
                        value: 'passport',
                        child: Text('Passport'),
                      ),
                      DropdownMenuItem(
                        value: 'rp',
                        child: Text('Residence permit'),
                      ),
                      DropdownMenuItem(value: 'visa', child: Text('Visa')),
                      DropdownMenuItem(
                        value: 'insurance',
                        child: Text('Insurance'),
                      ),
                      DropdownMenuItem(
                        value: 'staff_contract',
                        child: Text('Staff contract'),
                      ),
                      DropdownMenuItem(value: 'gosi', child: Text('GOSI')),
                      DropdownMenuItem(value: 'lmra', child: Text('LMRA')),
                      DropdownMenuItem(value: 'ewa', child: Text('EWA')),
                      DropdownMenuItem(
                        value: 'echannel',
                        child: Text('eChannel'),
                      ),
                    ],
                    onChanged: _busy
                        ? null
                        : (value) {
                            if (value != null) {
                              setState(() {
                                _reminderKind = value;
                                if (value != 'expense') {
                                  _expenseCategoryId = null;
                                } else if (_reminderRepeat == 'none') {
                                  _reminderRepeat = 'monthly';
                                }
                              });
                            }
                          },
                  ),
                ),
                const SizedBox(width: ZoomSpace.button),
                Expanded(
                  child: AccountingDateField(
                    controller: _reminderDue,
                    label: 'Due',
                    enabled: !_busy,
                  ),
                ),
                const SizedBox(width: ZoomSpace.button),
                ZoomPrimaryButton(
                  label: 'Add reminder',
                  onPressed: _busy ? null : _addReminder,
                ),
              ],
            ),
            const SizedBox(height: ZoomSpace.field),
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Expanded(
                  child: DropdownButtonFormField<String>(
                    key: ValueKey('reminder-repeat-$_reminderRepeat'),
                    initialValue: _reminderRepeat,
                    isExpanded: true,
                    decoration: const InputDecoration(labelText: 'Repeat'),
                    items: const [
                      DropdownMenuItem(value: 'none', child: Text('Once')),
                      DropdownMenuItem(
                        value: 'monthly',
                        child: Text('Monthly'),
                      ),
                      DropdownMenuItem(value: 'yearly', child: Text('Yearly')),
                    ],
                    onChanged: _busy
                        ? null
                        : (value) {
                            if (value != null) {
                              setState(() => _reminderRepeat = value);
                            }
                          },
                  ),
                ),
                if (_reminderRepeat == 'monthly') ...[
                  const SizedBox(width: ZoomSpace.button),
                  Expanded(
                    child: CheckboxListTile(
                      contentPadding: EdgeInsets.zero,
                      controlAffinity: ListTileControlAffinity.leading,
                      title: const Text('Last day of the month'),
                      value: _reminderMonthEnd,
                      onChanged: _busy
                          ? null
                          : (value) => setState(
                              () => _reminderMonthEnd = value ?? false,
                            ),
                    ),
                  ),
                ],
                if (_reminderKind == 'expense') ...[
                  const SizedBox(width: ZoomSpace.button),
                  Expanded(
                    child: _expenseCategories.isEmpty
                        ? const Text(
                            'Type the expense in the reminder name. No expense categories are saved yet.',
                            style: ZoomType.muted,
                          )
                        : DropdownButtonFormField<String>(
                            key: ValueKey(
                              'expense-category-$_expenseCategoryId',
                            ),
                            initialValue:
                                _expenseCategories.any(
                                  (row) => '${row['id']}' == _expenseCategoryId,
                                )
                                ? _expenseCategoryId
                                : null,
                            isExpanded: true,
                            decoration: const InputDecoration(
                              labelText: 'Expense category',
                            ),
                            items: [
                              for (final category in _expenseCategories)
                                DropdownMenuItem(
                                  value: '${category['id']}',
                                  child: Text('${category['name'] ?? ''}'),
                                ),
                            ],
                            onChanged: _busy
                                ? null
                                : (value) {
                                    setState(() {
                                      _expenseCategoryId = value;
                                      for (final category
                                          in _expenseCategories) {
                                        if ('${category['id']}' == value &&
                                            _reminderTitle.text
                                                .trim()
                                                .isEmpty) {
                                          _reminderTitle.text =
                                              '${category['name'] ?? ''}';
                                        }
                                      }
                                    });
                                  },
                          ),
                  ),
                ],
              ],
            ),
          ],
          const SizedBox(height: ZoomSpace.section),
        ],
        ZoomListView<Map<String, dynamic>>(
          columns: _columns(),
          rows: _rows,
          rowKey: (row) => '${row['id']}',
          loading: _busy && _rows.isEmpty,
          empty: 'Nothing to show yet.',
          onOpen: widget.section == 'obligations' ? _openReminder : null,
        ),
      ],
    );
  }

  List<ZoomColumn<Map<String, dynamic>>> _columns() {
    return switch (widget.section) {
      'attendance' => [
        ZoomColumn(
          id: 'date',
          label: 'Date',
          text: (row) => '${row['work_date'] ?? ''}',
          width: 120,
        ),
        ZoomColumn(
          id: 'staff',
          label: 'Staff',
          text: (row) => '${row['staff_name'] ?? ''}',
          width: 180,
          flex: 2,
        ),
        ZoomColumn(
          id: 'status',
          label: 'Status',
          text: (row) => '${row['status'] ?? ''}',
          width: 100,
        ),
        ZoomColumn(
          id: 'mark',
          label: 'Mark',
          text: (row) => '${row['mark'] ?? ''}',
          width: 110,
        ),
        ZoomColumn(
          id: 'minutes',
          label: 'Minutes',
          text: (row) => '${row['worked_minutes'] ?? ''}',
          numeric: true,
          width: 90,
        ),
      ],
      'obligations' => [
        ZoomColumn(
          id: 'title',
          label: 'Reminder',
          text: (row) => '${row['title'] ?? ''}',
          width: 200,
          flex: 2,
        ),
        ZoomColumn(
          id: 'kind',
          label: 'Kind',
          text: (row) => _kindLabel(row['kind']),
          width: 140,
        ),
        ZoomColumn(
          id: 'repeat',
          label: 'Repeat',
          text: _repeatLabel,
          width: 150,
        ),
        ZoomColumn(
          id: 'due',
          label: 'Due',
          text: (row) => row['reminder_role'] == 'expiry'
              ? '${row['next_due'] ?? ''} ${row['expiry_label'] ?? ''}'.trim()
              : row['payment_due_state'] == 'needs_review'
              ? 'Due date needs review'
              : '${row['next_due'] ?? ''}',
          build: (row) {
            final text = row['reminder_role'] == 'expiry'
                ? '${row['next_due'] ?? ''} ${row['expiry_label'] ?? ''}'.trim()
                : row['payment_due_state'] == 'needs_review'
                ? 'Due date needs review'
                : '${row['next_due'] ?? ''}';
            final tone = calendarReminderTone(row, DateTime.now());
            final color = tone == 'red'
                ? ZoomColors.danger
                : tone == 'orange'
                ? ZoomColors.warning
                : null;
            return Text(text, style: TextStyle(color: color));
          },
          width: 160,
        ),
        ZoomColumn(
          id: 'status',
          label: 'Status',
          text: (row) =>
              row['overdue'] == true ? 'Overdue' : '${row['status'] ?? ''}',
          width: 110,
        ),
        ZoomColumn(
          id: 'source',
          label: 'Source',
          text: (row) => '${row['source_note'] ?? ''}',
          width: 180,
        ),
        if (_canWrite)
          ZoomColumn(
            id: 'done',
            label: '',
            text: (row) => row['status'] == 'completed' ? '' : 'Mark done',
            width: 110,
            build: (row) =>
                row['status'] == 'completed' ||
                    row['reminder_role'] == 'choice' ||
                    row['reminder_role'] == 'expiry'
                ? const SizedBox.shrink()
                : TextButton(
                    onPressed: _busy ? null : () => _completeReminder(row),
                    child: const Text('Mark done'),
                  ),
          ),
      ],
      'documents' => [
        ZoomColumn(
          id: 'type',
          label: 'Category',
          text: (row) => '${row['type_name'] ?? row['document_type'] ?? ''}',
          width: 160,
        ),
        ZoomColumn(
          id: 'reference',
          label: 'Reference',
          text: (row) => '${row['reference_number'] ?? ''}',
          width: 140,
        ),
        ZoomColumn(
          id: 'expiry',
          label: 'Expiry',
          text: (row) => '${row['expiry_date'] ?? ''}',
          width: 120,
        ),
        ZoomColumn(
          id: 'review',
          label: 'Review',
          text: (row) => '${row['review_state'] ?? ''}',
          width: 120,
        ),
      ],
      _ => [
        ZoomColumn(
          id: 'number',
          label: 'Staff number',
          text: (row) => '${row['staff_number'] ?? ''}',
          width: 130,
        ),
        ZoomColumn(
          id: 'name',
          label: 'Name',
          text: (row) => '${row['name'] ?? ''}',
          width: 200,
          flex: 2,
        ),
        ZoomColumn(
          id: 'status',
          label: 'Status',
          text: (row) => '${row['status'] ?? ''}',
          width: 110,
        ),
        ZoomColumn(
          id: 'title',
          label: 'Job title',
          text: (row) => '${row['job_title'] ?? ''}',
          width: 160,
        ),
        ZoomColumn(
          id: 'login',
          label: 'Login',
          text: (row) => row['login_user'] == true ? 'Linked' : 'No login',
          width: 100,
        ),
      ],
    };
  }
}
