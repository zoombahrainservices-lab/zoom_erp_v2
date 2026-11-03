import 'package:flutter/material.dart';

import 'ledger_api.dart';
import 'ledger_page.dart';

String _typeLabel(String type) {
  return switch (type) {
    'asset' => 'Money you have',
    'liability' => 'Money you owe',
    'equity' => 'Owner money',
    'income' => 'Income',
    'expense' => 'Expense',
    _ => type,
  };
}

String _categoryLabel(String category) {
  return switch (category) {
    'asset' => 'Asset',
    'inventory' => 'Inventory',
    'liability' => 'Liability',
    'equity' => 'Equity',
    'revenue' => 'Sales',
    'other_income' => 'Other income',
    'cost_of_sales' => 'Cost of sales',
    'operating_expense' => 'Running costs',
    'other_expense' => 'Other costs',
    'finance_cost' => 'Finance cost',
    'income_tax' => 'Income tax',
    _ => category,
  };
}

const accountTypes = <String, List<String>>{
  'asset': ['asset', 'inventory'],
  'liability': ['liability'],
  'equity': ['equity'],
  'income': ['revenue', 'other_income'],
  'expense': [
    'cost_of_sales',
    'operating_expense',
    'other_expense',
    'finance_cost',
    'income_tax',
  ],
};

class AccountsScreen extends StatefulWidget {
  const AccountsScreen({
    required this.api,
    required this.token,
    required this.companyId,
    required this.companyName,
    required this.role,
    this.embedded = false,
    this.onSignedOut,
    super.key,
  });

  final LedgerApi api;
  final String token;
  final String companyId;
  final String companyName;
  final String role;
  final bool embedded;
  final VoidCallback? onSignedOut;

  @override
  State<AccountsScreen> createState() => _AccountsScreenState();
}

class _AccountsScreenState extends State<AccountsScreen> {
  final _code = TextEditingController();
  final _name = TextEditingController();
  List<LedgerAccount> _accounts = const [];
  String _type = 'asset';
  String _category = 'asset';
  var _adding = false;
  bool _busy = false;
  String? _error;

  bool get _canManage => widget.role == 'company_administrator';

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _code.dispose();
    _name.dispose();
    super.dispose();
  }

  Future<void> _load() async {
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
      setState(() {
        _accounts = accounts;
        _busy = false;
      });
    } on LedgerException catch (error) {
      _fail(error);
    }
  }

  Future<void> _create() async {
    if (_busy) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.api.createAccount(
        widget.token,
        widget.companyId,
        code: _code.text.trim(),
        name: _name.text.trim(),
        accountType: _type,
        reportingCategory: _category,
      );
      _code.clear();
      _name.clear();
      if (!mounted) {
        return;
      }
      setState(() => _busy = false);
      await _load();
    } on LedgerException catch (error) {
      _fail(error);
    }
  }

  Future<void> _starter() async {
    if (_busy) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.api.starterChart(widget.token, widget.companyId);
      if (!mounted) {
        return;
      }
      setState(() => _busy = false);
      await _load();
    } on LedgerException catch (error) {
      _fail(error);
    }
  }

  Future<void> _setActive(LedgerAccount account, bool active) async {
    if (_busy) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.api.updateAccount(
        widget.token,
        widget.companyId,
        account.id,
        name: account.name,
        active: active,
      );
      if (!mounted) {
        return;
      }
      setState(() => _busy = false);
      await _load();
    } on LedgerException catch (error) {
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
  }

  @override
  Widget build(BuildContext context) {
    return LedgerPage(
      title: 'Accounts',
      embedded: widget.embedded,
      children: [
        const Text('Cash, sales, and the other accounts behind your invoices.'),
        LedgerErrorText(_error),
        const SizedBox(height: 12),
        for (final account in _accounts)
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text('${account.code} ${account.name}'),
            subtitle: Text(
              '${_typeLabel(account.accountType)} · ${_categoryLabel(account.reportingCategory)}${account.active ? '' : ' · inactive'}',
            ),
            trailing: _canManage
                ? TextButton(
                    onPressed: _busy
                        ? null
                        : () => _setActive(account, !account.active),
                    child: Text(account.active ? 'Deactivate' : 'Activate'),
                  )
                : null,
          ),
        if (_accounts.isEmpty) const Text('No accounts yet.'),
        if (_canManage && _accounts.isEmpty) ...[
          const SizedBox(height: 12),
          const Text('Add the usual accounts: cash, sales, and capital.'),
          const SizedBox(height: 8),
          OutlinedButton(
            onPressed: _busy ? null : _starter,
            child: const Text('Add usual accounts'),
          ),
        ],
        if (_canManage) ...[
          const SizedBox(height: 16),
          FilledButton(
            onPressed: _busy ? null : () => setState(() => _adding = !_adding),
            style: ledgerButtonStyle(),
            child: Text(_adding ? 'Close' : 'Add account'),
          ),
        ],
        if (_canManage && _adding) ...[
          const SizedBox(height: 8),
          TextField(
            controller: _code,
            enabled: !_busy,
            decoration: const InputDecoration(labelText: 'Account code'),
          ),
          TextField(
            controller: _name,
            enabled: !_busy,
            decoration: const InputDecoration(labelText: 'Account name'),
          ),
          DropdownButtonFormField<String>(
            key: ValueKey('account-type-$_type'),
            initialValue: _type,
            decoration: const InputDecoration(labelText: 'Account type'),
            items: [
              for (final type in accountTypes.keys)
                DropdownMenuItem(value: type, child: Text(_typeLabel(type))),
            ],
            onChanged: _busy
                ? null
                : (value) {
                    if (value == null) {
                      return;
                    }
                    setState(() {
                      _type = value;
                      _category = accountTypes[value]!.first;
                    });
                  },
          ),
          DropdownButtonFormField<String>(
            key: ValueKey('reporting-category-$_category'),
            initialValue: _category,
            decoration: const InputDecoration(labelText: 'Reporting category'),
            items: [
              for (final category in accountTypes[_type]!)
                DropdownMenuItem(
                  value: category,
                  child: Text(_categoryLabel(category)),
                ),
            ],
            onChanged: _busy
                ? null
                : (value) {
                    if (value == null) {
                      return;
                    }
                    setState(() => _category = value);
                  },
          ),
          const SizedBox(height: 12),
          FilledButton(
            onPressed: _busy ? null : _create,
            style: ledgerButtonStyle(),
            child: const Text('Create account'),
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
}
