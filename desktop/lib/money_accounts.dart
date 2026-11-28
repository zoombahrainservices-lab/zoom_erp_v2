import 'ledger_api.dart';

/// Control roles whose account can never take or pay money directly.
const notMoneyRoles = {
  'accounts_receivable',
  'accounts_payable',
  'vat_output',
  'vat_input',
  'transfer_clearing',
  'opening_balance_equity',
};

/// Control roles that name the company's own cash or bank account.
const moneyRoles = {'default_cash', 'default_bank'};

/// Account ids mapped to any of [roles] in a `control_accounts` response.
Set<String> controlRoleIds(Object? rows, Set<String> roles) {
  if (rows is! List) {
    return {};
  }
  return {
    for (final row in rows)
      if (row is Map && roles.contains(row['role']) && row['account_id'] is String)
        row['account_id'] as String,
  };
}

/// The accounts the server accepts for a receipt or a payment: active asset
/// accounts that are cash equivalents, a registered bank's ledger, or the
/// mapped default cash or bank, and never a control account.
List<LedgerAccount> moneyAccountChoices(
  Iterable<LedgerAccount> accounts, {
  required Set<String> bankLedgerIds,
  required Set<String> excludedIds,
  required Set<String> mappedIds,
}) {
  return [
    for (final account in accounts)
      if (account.active &&
          account.accountType == 'asset' &&
          account.reportingCategory == 'asset' &&
          !excludedIds.contains(account.id) &&
          (account.cashEquivalent ||
              bankLedgerIds.contains(account.id) ||
              mappedIds.contains(account.id)))
        account,
  ];
}
