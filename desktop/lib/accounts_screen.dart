import 'package:flutter/material.dart';

import 'ledger_api.dart';
import 'record_removal.dart';
import 'ledger_page.dart';
import 'shell/zoom_nav.dart';
import 'ui/zoom_control_panel.dart';
import 'ui/zoom_list_view.dart';
import 'zoom_design.dart';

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
  var _search = '';
  var _status = '';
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

  List<LedgerAccount> get _shown {
    final words = _search.trim().toLowerCase();
    return [
      for (final account in _accounts)
        if ((_status == 'archived'
                ? account.archived
                : !account.archived &&
                    (_status == '' || (_status == 'active') == account.active)) &&
            (words.isEmpty ||
                '${account.code} ${account.name} ${_typeLabel(account.accountType)} '
                        '${_categoryLabel(account.reportingCategory)}'
                    .toLowerCase()
                    .contains(words)))
          account,
    ];
  }

  @override
  Widget build(BuildContext context) {
    final shown = _shown;
    return LedgerPage(
      title: 'Accounts',
      embedded: widget.embedded,
      children: [
        ZoomControlPanel(
          crumbs: ZoomNav.maybeOf(context)?.crumbs() ?? const [],
          primaryLabel: _canManage && !_adding ? 'Add account' : null,
          primaryKey: const Key('account-add'),
          onPrimary: _busy ? null : () => setState(() => _adding = true),
          onRefresh: _busy ? null : _load,
          refreshing: _busy,
          search: ZoomSearchBar(
            key: const Key('account-search'),
            text: _search,
            hint: 'Search code, name, type...',
            onSearch: (text) => setState(() => _search = text),
            facets: [
              if (_status.isNotEmpty)
                ZoomFacet(
                  label: 'Status',
                  value: _status == 'active'
                      ? 'Active'
                      : _status == 'archived'
                      ? 'Archived'
                      : 'Inactive',
                  onRemove: () => setState(() => _status = ''),
                ),
            ],
            filters: [
              ZoomMenuOption(
                id: 'active',
                label: 'Active',
                selected: _status == 'active',
                group: 'status',
              ),
              ZoomMenuOption(
                id: 'inactive',
                label: 'Inactive',
                selected: _status == 'inactive',
                group: 'status',
              ),
              ZoomMenuOption(
                id: 'archived',
                label: 'Archived',
                selected: _status == 'archived',
                group: 'status',
              ),
            ],
            onFilter: (id) => setState(() => _status = _status == id ? '' : id),
          ),
        ),
        const SizedBox(height: ZoomSpace.chip),
        const Text(
          'Cash, sales, and the other accounts behind your invoices.',
          style: ZoomType.muted,
        ),
        LedgerErrorText(_error),
        const SizedBox(height: ZoomSpace.button),
        ZoomListView<LedgerAccount>(
          key: const Key('accounts-list'),
          columns: [
            ZoomColumn(
              id: 'code',
              label: 'Code',
              text: (account) => account.code,
              width: 90,
            ),
            ZoomColumn(
              id: 'name',
              label: 'Name',
              text: (account) => account.name,
              width: 200,
              flex: 3,
            ),
            ZoomColumn(
              id: 'type',
              label: 'Type',
              text: (account) => _typeLabel(account.accountType),
              width: 120,
            ),
            ZoomColumn(
              id: 'category',
              label: 'Category',
              text: (account) => _categoryLabel(account.reportingCategory),
              width: 160,
              flex: 2,
            ),
            ZoomColumn(
              id: 'status',
              label: 'Status',
              text: (account) => account.archived
                  ? 'Archived'
                  : account.active
                  ? 'Active'
                  : 'Inactive',
              build: (account) => ZoomStatusTag(
                account.archived
                    ? 'Archived'
                    : account.active
                    ? 'Active'
                    : 'Inactive',
                tone: account.archived
                    ? ZoomTone.neutral
                    : account.active
                    ? ZoomTone.success
                    : ZoomTone.neutral,
              ),
              width: 100,
            ),
            if (_canManage)
              ZoomColumn(
                id: 'action',
                label: '',
                text: (account) => '',
                build: (account) => account.active
                    ? ZoomDangerButton(
                        key: Key('account-deactivate-${account.id}'),
                        label: 'Deactivate',
                        onPressed: _busy
                            ? null
                            : () => _setActive(account, false),
                      )
                    : ZoomQuietButton(
                        key: Key('account-activate-${account.id}'),
                        label: 'Activate',
                        onPressed: _busy
                            ? null
                            : () => _setActive(account, true),
                      ),
                width: 130,
              ),
          ],
          rows: shown,
          rowKey: (account) => account.id,
          rowActions: _canManage
              ? (account) => [
                  ZoomRowAction(
                    label: account.archived ? 'Restore' : 'Archive or delete',
                    onSelected: () => confirmRecordRemoval(
                      context: context,
                      post: (path, body) => widget.api.recordAction(
                        widget.token,
                        widget.companyId,
                        path,
                        body,
                      ),
                      kind: 'accounting_account',
                      ids: [account.id],
                      preferredAction: account.archived ? 'restore' : null,
                      onFinished: _load,
                    ),
                  ),
                ]
              : null,
          loading: _busy && _accounts.isEmpty,
          empty: _accounts.isEmpty ? 'No accounts yet.' : 'No accounts match.',
        ),
        if (_canManage && _accounts.isEmpty) ...[
          const SizedBox(height: ZoomSpace.section),
          const Text(
            'Add the usual accounts: cash, sales, and capital.',
            style: ZoomType.body,
          ),
          const SizedBox(height: ZoomSpace.chip),
          Align(
            alignment: Alignment.centerLeft,
            child: ZoomOutlineButton(
              label: 'Add usual accounts',
              onPressed: _busy ? null : _starter,
            ),
          ),
        ],
        if (_canManage && _adding) ...[
          const SizedBox(height: ZoomSpace.section),
          ZoomFormCard(
            title: 'New account',
            children: [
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
                    DropdownMenuItem(
                      value: type,
                      child: Text(_typeLabel(type)),
                    ),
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
                decoration: const InputDecoration(
                  labelText: 'Reporting category',
                ),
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
              ZoomButtonRow(
                expand: true,
                children: [
                  ZoomQuietButton(
                    label: 'Close',
                    onPressed: _busy
                        ? null
                        : () => setState(() => _adding = false),
                  ),
                  ZoomPrimaryButton(
                    label: 'Create account',
                    onPressed: _busy ? null : _create,
                  ),
                ],
              ),
            ],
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
