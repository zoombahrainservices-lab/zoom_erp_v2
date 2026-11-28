import 'package:flutter_test/flutter_test.dart';
import 'package:zoom_accounting/ledger_api.dart';
import 'package:zoom_accounting/money_accounts.dart';

LedgerAccount _account(
  String id, {
  String type = 'asset',
  String category = 'asset',
  bool active = true,
  bool cash = false,
}) => LedgerAccount(
  id: id,
  code: id,
  name: id,
  accountType: type,
  reportingCategory: category,
  active: active,
  cashEquivalent: cash,
);

void main() {
  test('receipts and payments offer only the accounts the server accepts', () {
    final controls = [
      {'role': 'accounts_receivable', 'account_id': 'receivable'},
      {'role': 'default_cash', 'account_id': 'till'},
      {'role': 'vat_input', 'account_id': 'input-vat'},
    ];
    final choices = moneyAccountChoices(
      [
        _account('cash', cash: true),
        _account('bank-ledger'),
        _account('till'),
        _account('prepayments'),
        _account('receivable', cash: true),
        _account('input-vat'),
        _account('closed', cash: true, active: false),
        _account('sales', type: 'income', category: 'revenue', cash: true),
      ],
      bankLedgerIds: {'bank-ledger'},
      excludedIds: controlRoleIds(controls, notMoneyRoles),
      mappedIds: controlRoleIds(controls, moneyRoles),
    );
    expect(choices.map((account) => account.id), [
      'cash',
      'bank-ledger',
      'till',
    ]);
  });
}
