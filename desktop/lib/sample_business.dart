import 'dart:math';

import 'ledger_api.dart';
import 'sales_api.dart';

/// Fills an empty company with customers, invoices, and payments.
/// Running it again does not add a second copy of the same samples.
Future<void> loadSampleBusiness({
  required LedgerApi ledger,
  required SalesApi sales,
  required String token,
  required String companyId,
}) async {
  final settings = await ledger.settings(token, companyId);
  if (!settings.configured) {
    await ledger.configureBhd(token, companyId);
  }

  final periods = await ledger.periods(token, companyId);
  final yearOpen = periods.any(
    (period) =>
        period.state == 'open' &&
        period.startsOn.compareTo('2026-11-03') <= 0 &&
        period.endsOn.compareTo('2026-11-03') >= 0,
  );
  if (!yearOpen) {
    await ledger.createPeriod(
      token,
      companyId,
      name: '2026',
      startsOn: '2026-01-01',
      endsOn: '2026-12-31',
    );
  }

  var accounts = await ledger.accounts(token, companyId);
  final createdChart = accounts.isEmpty;
  if (createdChart) {
    await ledger.starterChart(token, companyId);
    accounts = await ledger.accounts(token, companyId);
  }
  if (accounts.every((account) => account.code != '1200')) {
    await ledger.createAccount(
      token,
      companyId,
      code: '1200',
      name: 'Accounts receivable',
      accountType: 'asset',
      reportingCategory: 'asset',
    );
    accounts = await ledger.accounts(token, companyId);
  }

  final cash = _account(accounts, '1000', 'Cash');
  final capital = _account(accounts, '3000', 'Owner capital');
  final revenue = _account(accounts, '4000', 'Sales');
  final receivable = _account(accounts, '1200', 'Money customers owe');

  if (createdChart) {
    await ledger.saveProfile(token, companyId, {
      'legal_name': 'Zoom Real Estate',
      'address': 'Manama, Bahrain',
      'tax_identifier': '',
      'phone': '',
      'email': '',
    });
  }
  await ledger.saveControlAccount(
    token,
    companyId,
    role: 'accounts_receivable',
    accountId: receivable.id,
  );
  await ledger.saveControlAccount(
    token,
    companyId,
    role: 'opening_balance_equity',
    accountId: capital.id,
  );
  await _ignoreUsedNumber(() {
    return ledger.saveSequence(
      token,
      companyId,
      documentKind: 'invoice',
      prefix: 'INV',
      nextNumber: 1,
    );
  });
  await _ignoreUsedNumber(() {
    return ledger.saveSequence(
      token,
      companyId,
      documentKind: 'receipt',
      prefix: 'RCT',
      nextNumber: 1,
    );
  });

  try {
    await ledger.postOpeningBalance(
      token,
      companyId,
      accountId: cash.id,
      accountingDate: '2026-01-01',
      debit: '2000.000',
      credit: '0.000',
      idempotencyKey: 'sample-opening-cash-v1',
    );
  } on LedgerException catch (error) {
    if (!error.message.contains('already has an opening balance')) {
      rethrow;
    }
  }

  final taxId = await _taxCode(sales, token, companyId);
  final ahmed = await _party(
    ledger,
    token,
    companyId,
    name: 'Ahmed Al Kooheji',
    address: 'Manama',
    phone: '39001111',
  );
  final sara = await _party(
    ledger,
    token,
    companyId,
    name: 'Sara Properties',
    address: 'Riffa',
    phone: '39002222',
  );
  final gulf = await _party(
    ledger,
    token,
    companyId,
    name: 'Gulf Builders',
    address: 'Muharraq',
    phone: '39003333',
  );

  final ahmedInvoice = await _invoice(
    sales,
    token,
    companyId,
    organizationId: ahmed,
    customerName: 'Ahmed Al Kooheji',
    date: '2026-11-01',
    due: '2026-11-30',
    description: 'Office rent for November',
    price: '1500.000',
    taxId: taxId,
    revenueAccountId: revenue.id,
  );
  final gulfInvoice = await _invoice(
    sales,
    token,
    companyId,
    organizationId: gulf,
    customerName: 'Gulf Builders',
    date: '2026-11-02',
    due: '2026-11-02',
    description: 'Sales commission',
    price: '2500.000',
    taxId: taxId,
    revenueAccountId: revenue.id,
  );
  await _invoice(
    sales,
    token,
    companyId,
    organizationId: sara,
    customerName: 'Sara Properties',
    date: '2026-10-01',
    due: '2026-10-20',
    description: 'Property consultancy',
    price: '800.000',
    taxId: taxId,
    revenueAccountId: revenue.id,
  );

  await _receipt(
    sales,
    token,
    companyId,
    organizationId: ahmed,
    customerName: 'Ahmed Al Kooheji',
    date: '2026-11-02',
    amount: '500.000',
    invoiceId: ahmedInvoice,
    cashAccountId: cash.id,
  );
  await _receipt(
    sales,
    token,
    companyId,
    organizationId: gulf,
    customerName: 'Gulf Builders',
    date: '2026-11-03',
    amount: '2500.000',
    invoiceId: gulfInvoice,
    cashAccountId: cash.id,
  );
}

LedgerAccount _account(
  List<LedgerAccount> accounts,
  String code,
  String label,
) {
  for (final account in accounts) {
    if (account.code == code) {
      return account;
    }
  }
  throw LedgerException(
    'The $label account ($code) is missing, so sample sales could not be added.',
  );
}

Future<void> _ignoreUsedNumber(Future<void> Function() save) async {
  try {
    await save();
  } on LedgerException catch (error) {
    if (!error.message.contains('cannot move backward')) {
      rethrow;
    }
  }
}

String _key() {
  final random = Random.secure();
  return List.generate(
    16,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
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

Future<String> _taxCode(SalesApi sales, String token, String companyId) async {
  final codes = await sales.taxCodes(token, companyId);
  for (final code in codes) {
    if (code['code'] == 'NOTAX') {
      return code['id'] as String;
    }
  }
  final created = await sales.createTaxCode(token, companyId, {
    'code': 'NOTAX',
    'name': 'No tax',
    'treatment': 'out_of_scope',
    'rate': '0.000',
    'output_account_id': null,
  });
  return created['id'] as String;
}

Future<String> _party(
  LedgerApi ledger,
  String token,
  String companyId, {
  required String name,
  required String address,
  required String phone,
}) async {
  final existing = await ledger.organizations(token, companyId);
  for (final party in existing) {
    if (party['name'] == name) {
      return party['id'] as String;
    }
  }
  await ledger.createOrganization(token, companyId, {
    'name': name,
    'is_customer': true,
    'is_supplier': false,
    'billing_address': address,
    'tax_identifier': '',
    'phone': phone,
    'email': '',
  });
  final created = await ledger.organizations(token, companyId);
  for (final party in created) {
    if (party['name'] == name) {
      return party['id'] as String;
    }
  }
  throw const LedgerException('The sample customer could not be saved.');
}

Future<String> _invoice(
  SalesApi sales,
  String token,
  String companyId, {
  required String organizationId,
  required String customerName,
  required String date,
  required String due,
  required String description,
  required String price,
  required String taxId,
  required String revenueAccountId,
}) async {
  final page = await sales.listDocuments(token, companyId, 'invoices');
  for (final row in _rows(page['invoices'])) {
    if (row['customer_name'] == customerName && row['total'] == price) {
      if (row['state'] == 'issued') {
        return row['id'] as String;
      }
      final full = await sales.document(
        token,
        companyId,
        'invoices',
        row['id'] as String,
      );
      final issued = await _issue(sales, token, companyId, full);
      return issued['id'] as String;
    }
  }
  final saved = await sales.saveDocument(token, companyId, 'invoices', {
    'organization_id': organizationId,
    'contact_id': null,
    'document_date': date,
    'secondary_date': due,
    'reference': '',
    'description': description,
    'operation_reference': '',
    'lines': [
      {
        'description': description,
        'quantity': '1',
        'unit_price': price,
        'discount_kind': 'amount',
        'discount_value': '0.000',
        'tax_code_id': taxId,
        'revenue_account_id': revenueAccountId,
      },
    ],
  });
  final issued = await _issue(sales, token, companyId, saved);
  return issued['id'] as String;
}

Future<Map<String, dynamic>> _issue(
  SalesApi sales,
  String token,
  String companyId,
  Map<String, dynamic> invoice,
) {
  if (invoice['state'] == 'issued') {
    return Future.value(invoice);
  }
  return sales.command(token, companyId, 'invoices/${invoice['id']}/issue', {
    'version': invoice['version'],
    'idempotency_key': _key(),
  });
}

Future<void> _receipt(
  SalesApi sales,
  String token,
  String companyId, {
  required String organizationId,
  required String customerName,
  required String date,
  required String amount,
  required String invoiceId,
  required String cashAccountId,
}) async {
  final page = await sales.listDocuments(token, companyId, 'receipts');
  for (final row in _rows(page['receipts'])) {
    if (row['customer_name'] == customerName && row['amount'] == amount) {
      return;
    }
  }
  await sales.command(token, companyId, 'receipts', {
    'idempotency_key': _key(),
    'organization_id': organizationId,
    'receipt_date': date,
    'cash_account_id': cashAccountId,
    'amount': amount,
    'reference': '',
    'description': 'Payment received',
    'allocations': [
      {'invoice_id': invoiceId, 'amount': amount},
    ],
  });
}
