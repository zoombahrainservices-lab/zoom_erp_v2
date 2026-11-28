import 'package:flutter_test/flutter_test.dart';
import 'package:zoom_accounting/monthly_reminders.dart';

void main() {
  test('monthly company reminders use the published dates', () {
    final drafts = monthlyCompanyReminders(DateTime(2026, 11, 17));
    expect(
      drafts.map((draft) => (draft.title, draft.nextDue, draft.kind)).toList(),
      [
        ('SIO contributions', '2026-12-15', 'gosi'),
        ('LMRA monthly fees', '2026-11-25', 'lmra'),
        ('Edama', '2026-11-25', 'other'),
        ('EWA', '2026-11-30', 'ewa'),
        ('Wages through WPS', '2026-11-30', 'other'),
        ('VAT return', '2027-01-31', 'other'),
      ],
    );
    expect(drafts[1].monthEnd, isFalse);
    expect(drafts[5].intervalMonths, 3);
    expect(
      monthlyCompanyReminders(DateTime(2027, 2, 10))
          .firstWhere((draft) => draft.kind == 'ewa')
          .nextDue,
      '2027-02-28',
    );
  });

  test('lmra gosi edama and ewa use their reminder days', () {
    String? tone(String title, String kind, String due, DateTime today) {
      return calendarReminderTone({
        'title': title,
        'kind': kind,
        'next_due': due,
      }, today);
    }

    expect(tone('SIO contributions', 'gosi', '2026-11-15', DateTime(2026, 11, 9)), 'hidden');
    expect(tone('SIO contributions', 'gosi', '2026-11-15', DateTime(2026, 11, 12)), 'orange');
    expect(tone('SIO contributions', 'gosi', '2026-11-15', DateTime(2026, 11, 14)), 'red');
    expect(tone('LMRA monthly fees', 'lmra', '2026-11-25', DateTime(2026, 11, 17)), 'hidden');
    expect(tone('LMRA monthly fees', 'lmra', '2026-11-25', DateTime(2026, 11, 22)), 'orange');
    expect(tone('LMRA monthly fees', 'lmra', '2026-11-25', DateTime(2026, 11, 26)), 'red');
    expect(tone('Edama', 'other', '2026-11-25', DateTime(2026, 11, 17)), 'orange');
    expect(tone('Edama', 'other', '2026-11-25', DateTime(2026, 11, 21)), 'red');
    expect(tone('EWA', 'ewa', '2026-11-30', DateTime(2026, 11, 17)), 'hidden');
    expect(tone('EWA', 'ewa', '2026-11-30', DateTime(2026, 11, 22)), 'orange');
    expect(tone('EWA', 'ewa', '2026-11-30', DateTime(2026, 11, 26)), 'red');
    expect(
      tone('Pay EWA', 'ewa', '2026-11-18', DateTime(2026, 11, 17),),
      isNull,
    );
  });

  test('a reminder opens the bill or the monthly check', () {
    expect(
      reminderDestination({'id': 'check-1', 'reminder_role': 'check'}),
      'obligation:check-1',
    );
    expect(
      reminderDestination({
        'id': 'pay-1',
        'reminder_role': 'payment',
        'linked_bill_id': 'bill-9',
      }),
      'bill:bill-9',
    );
    expect(
      reminderDestination({'id': 'ask-1', 'reminder_role': 'choice'}),
      'choice:ask-1',
    );
    expect(
      reminderDestination({
        'id': 'policy-1',
        'reminder_role': 'expiry',
        'area': 'fleet',
        'asset_id': 'van-1',
        'document_id': 'policy-1',
      }),
      'document:fleet:van-1:policy-1',
    );
    expect(
      reminderDestination({
        'id': 'cpr-1',
        'reminder_role': 'expiry',
        'area': 'staff',
        'staff_id': 'person-1',
        'document_id': 'cpr-1',
      }),
      'document:staff:person-1:cpr-1',
    );
    expect(
      reminderDestination({
        'id': 'cr-1',
        'reminder_role': 'expiry',
        'area': 'company',
        'document_id': 'cr-1',
      }),
      'document:company:cr-1',
    );
  });
}
