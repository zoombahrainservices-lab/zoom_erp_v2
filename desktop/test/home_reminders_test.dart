import 'package:flutter_test/flutter_test.dart';
import 'package:zoom_accounting/home_dashboard.dart';

void main() {
  final today = DateTime(2026, 11, 17);

  test('home shows reminders only once they are due', () {
    final due = dueHomeReminders([
      {
        'title': 'Rent',
        'status': 'active',
        'next_due': '2026-11-20',
        'overdue': false,
      },
      {
        'title': 'Salary',
        'status': 'active',
        'next_due': '2026-11-10',
        'overdue': true,
      },
      {
        'title': 'Later',
        'status': 'active',
        'next_due': '2026-12-01',
        'overdue': false,
      },
      {
        'title': 'Finished',
        'status': 'completed',
        'next_due': '2026-11-01',
        'overdue': false,
      },
      {
        'title': 'Snoozed',
        'status': 'snoozed',
        'next_due': '2026-11-18',
        'snooze_until': '2026-11-25',
        'overdue': false,
      },
    ], today);
    expect(due.map((row) => row['title']).toList(), ['Salary', 'Rent']);
    expect(homeReminderAttention(due[0], today), 'overdue');
    expect(homeReminderAttention(due[1], today), 'due');
    expect(homeReminderSectionAlert(due, today), isTrue);
  });

  test('home hides wages and vat until their dates', () {
    final due = dueHomeReminders([
      {
        'title': 'Edama',
        'kind': 'other',
        'status': 'active',
        'next_due': '2026-11-25',
      },
      {
        'title': 'Wages through WPS',
        'kind': 'other',
        'status': 'active',
        'next_due': '2026-12-31',
      },
      {
        'title': 'VAT return',
        'kind': 'other',
        'status': 'active',
        'next_due': '2027-01-31',
      },
    ], DateTime(2026, 11, 18));
    expect(due.map((row) => row['title']).toList(), ['Edama']);
    expect(homeReminderSectionAlert(due, DateTime(2026, 11, 18)), isTrue);
  });
}
