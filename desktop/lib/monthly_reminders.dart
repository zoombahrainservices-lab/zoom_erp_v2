/// Recurring company reminders whose dates come from a published rule.
/// The amount is never calculated here, and a contract pay day can be changed.
class MonthlyReminderDraft {
  const MonthlyReminderDraft({
    required this.kind,
    required this.title,
    required this.recurrence,
    required this.nextDue,
    required this.sourceNote,
    this.monthEnd = false,
    this.intervalMonths,
    this.reminderOffsets = const [],
  });

  final String kind;
  final String title;
  final String recurrence;
  final String nextDue;
  final String sourceNote;
  final bool monthEnd;
  final int? intervalMonths;
  final List<int> reminderOffsets;

  Map<String, dynamic> toJson() => {
    'kind': kind,
    'title': title,
    'recurrence': recurrence,
    'next_due': nextDue,
    'month_end': monthEnd,
    'source_note': sourceNote,
    if (intervalMonths != null) 'interval_months': intervalMonths,
    if (reminderOffsets.isNotEmpty) 'reminder_offsets': reminderOffsets,
  };
}

/// Company dates for the monthly bills. Orange starts on the first day.
/// Red starts after [redAfterDay]. A null red day stays orange until the due date.
class CalendarReminder {
  const CalendarReminder({
    required this.dueDay,
    required this.orangeFrom,
    this.redAfterDay,
  });

  final int dueDay;
  final int orangeFrom;
  final int? redAfterDay;
}

/// LMRA on the 25th, GOSI on the 15th, Edama on the 25th, and EWA on the 30th.
CalendarReminder? calendarReminder(Map<String, dynamic> row) {
  final role = '${row['reminder_role'] ?? ''}';
  if (role == 'payment' || role == 'check' || role == 'choice' || role == 'expiry') {
    return null;
  }
  final kind = '${row['kind'] ?? ''}'.toLowerCase();
  final title = '${row['title'] ?? ''}'.toLowerCase();
  if (kind == 'gosi' || title.contains('gosi') || title.contains('sio contribution')) {
    return const CalendarReminder(dueDay: 15, orangeFrom: 10, redAfterDay: 13);
  }
  if (kind == 'lmra' || title.contains('lmra')) {
    return const CalendarReminder(dueDay: 25, orangeFrom: 20);
  }
  if (title.contains('edama')) {
    return const CalendarReminder(dueDay: 25, orangeFrom: 15, redAfterDay: 20);
  }
  if (kind == 'ewa' || title.contains('ewa')) {
    return const CalendarReminder(dueDay: 30, orangeFrom: 20, redAfterDay: 25);
  }
  return null;
}

/// `orange`, `red`, or `hidden` before the reminder day. Other reminders return null.
String? calendarReminderTone(Map<String, dynamic> row, DateTime today) {
  final schedule = calendarReminder(row);
  if (schedule == null) {
    return null;
  }
  final due = DateTime.tryParse('${row['next_due'] ?? ''}');
  if (due == null) {
    return null;
  }
  final todayDate = DateTime(today.year, today.month, today.day);
  final dueDate = DateTime(due.year, due.month, due.day);
  final lastDay = DateTime(dueDate.year, dueDate.month + 1, 0).day;
  final dueDay = schedule.dueDay > lastDay ? lastDay : schedule.dueDay;
  if (dueDate.day != dueDay) {
    return null;
  }
  if (todayDate.isAfter(dueDate)) {
    return 'red';
  }
  if (todayDate.year != dueDate.year || todayDate.month != dueDate.month) {
    return 'hidden';
  }
  final redAfter = schedule.redAfterDay;
  if (redAfter != null && todayDate.day > redAfter) {
    return 'red';
  }
  if (todayDate.day >= schedule.orangeFrom) {
    return 'orange';
  }
  return 'hidden';
}

/// SIO on the 15th, LMRA on the 25th, Edama on the 25th, EWA on the 30th,
/// wages at month end, and the quarterly VAT return.
List<MonthlyReminderDraft> monthlyCompanyReminders(DateTime today) {
  final day = DateTime(today.year, today.month, today.day);
  return [
    MonthlyReminderDraft(
      kind: 'gosi',
      title: 'SIO contributions',
      recurrence: 'monthly',
      nextDue: _nextDayOfMonth(day, 15),
      reminderOffsets: const [5, 0, -1],
      sourceNote: 'SIO/GOSI is due on the 15th. The reminder starts on the 10th in orange and turns red after the 13th. Confirm the amount on the SIO invoice. This reminder does not calculate the contribution.',
    ),
    MonthlyReminderDraft(
      kind: 'lmra',
      title: 'LMRA monthly fees',
      recurrence: 'monthly',
      nextDue: _nextDayOfMonth(day, 25),
      reminderOffsets: const [5, 0, -1],
      sourceNote: 'LMRA is due on the 25th. The reminder starts on the 20th. Confirm the invoice in the LMRA Expat Management System. This reminder does not calculate the fee.',
    ),
    MonthlyReminderDraft(
      kind: 'other',
      title: 'Edama',
      recurrence: 'monthly',
      nextDue: _nextDayOfMonth(day, 25),
      reminderOffsets: const [10, 0, -1],
      sourceNote: 'Edama is due on the 25th. The reminder starts on the 15th in orange and turns red after the 20th. Confirm the bill. This reminder does not calculate the amount.',
    ),
    MonthlyReminderDraft(
      kind: 'ewa',
      title: 'EWA',
      recurrence: 'monthly',
      nextDue: _nextDayOfMonth(day, 30),
      reminderOffsets: const [10, 0, -1],
      sourceNote: 'EWA is due on the 30th, or the last day of February. The reminder starts on the 20th in orange and turns red after the 25th. Confirm the bill. This reminder does not calculate the amount.',
    ),
    MonthlyReminderDraft(
      kind: 'other',
      title: 'Wages through WPS',
      recurrence: 'monthly',
      monthEnd: true,
      nextDue: _monthEnd(day),
      sourceNote: 'Pay wages on the date in the employment contract and submit them through the Wage Protection System. This reminder uses the last day of the month until you change the due date.',
    ),
    MonthlyReminderDraft(
      kind: 'other',
      title: 'VAT return',
      recurrence: 'custom',
      intervalMonths: 3,
      monthEnd: true,
      nextDue: _nextVatDue(day),
      sourceNote: 'The NBR return and payment are due on the last day of the month after the tax period. Most businesses file quarterly. Confirm the period on the NBR account. This reminder does not calculate VAT.',
    ),
  ];
}

String _iso(DateTime date) {
  final month = date.month.toString().padLeft(2, '0');
  final day = date.day.toString().padLeft(2, '0');
  return '${date.year}-$month-$day';
}

String _nextDayOfMonth(DateTime today, int day) {
  final thisMonth = _clampedDay(today.year, today.month, day);
  final target = today.isAfter(thisMonth)
      ? _clampedDay(today.year, today.month + 1, day)
      : thisMonth;
  return _iso(target);
}

DateTime _clampedDay(int year, int month, int day) {
  final last = DateTime(year, month + 1, 0).day;
  return DateTime(year, month, day > last ? last : day);
}

String _monthEnd(DateTime today) {
  return _iso(DateTime(today.year, today.month + 1, 0));
}

String _nextVatDue(DateTime today) {
  final quarterEndMonth = ((today.month - 1) ~/ 3 + 1) * 3;
  var dueMonth = quarterEndMonth + 1;
  var dueYear = today.year;
  if (dueMonth > 12) {
    dueMonth = 1;
    dueYear += 1;
  }
  var due = DateTime(dueYear, dueMonth + 1, 0);
  if (today.isAfter(due)) {
    dueMonth += 3;
    if (dueMonth > 12) {
      dueMonth -= 12;
      dueYear += 1;
    }
    due = DateTime(dueYear, dueMonth + 1, 0);
  }
  return _iso(due);
}

/// Where a reminder opens. A payment opens that bill or expense.
/// A check, or a choice between accounts, opens the reminder itself.
String reminderDestination(Map<String, dynamic> row) {
  final role = row['reminder_role'];
  final bill = row['linked_bill_id'];
  final expense = row['linked_expense_id'];
  final invoice = row['linked_invoice_id'];
  final project = row['job_id'];
  if (role == 'payment' && bill is String && bill.isNotEmpty) {
    return 'bill:$bill';
  }
  if (role == 'payment' && expense is String && expense.isNotEmpty) {
    return 'expense:$expense';
  }
  if ((role == 'payment' || role == 'review') &&
      invoice is String &&
      invoice.isNotEmpty) {
    return 'invoice:$invoice';
  }
  if (role == 'renewal' && project is String && project.isNotEmpty) {
    return 'project:$project';
  }
  if (role == 'choice') {
    return 'choice:${row['id']}';
  }
  if (role == 'expiry' || role == 'notice') {
    final id = '${row['document_id'] ?? row['id']}';
    final area = '${row['area'] ?? 'fleet'}';
    if (area == 'staff') {
      return 'document:staff:${row['staff_id']}:$id';
    }
    if (area == 'company') {
      return 'document:company:$id';
    }
    return 'document:fleet:${row['asset_id']}:$id';
  }
  return 'obligation:${row['id']}';
}
