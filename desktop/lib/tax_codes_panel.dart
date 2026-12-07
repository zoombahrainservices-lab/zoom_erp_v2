import 'package:flutter/material.dart';

import 'ledger_api.dart';
import 'ledger_page.dart';
import 'sales_api.dart';
import 'shell/zoom_nav.dart';
import 'ui/zoom_control_panel.dart';
import 'ui/zoom_list_view.dart';
import 'zoom_design.dart';

String _treatmentLabel(String treatment) {
  return switch (treatment) {
    'standard' => 'Standard 10%',
    'zero_rated' => 'Zero-rated',
    'exempt' => 'Exempt',
    'out_of_scope' => 'Out of scope',
    _ => treatment,
  };
}

class TaxCodesPanel extends StatefulWidget {
  const TaxCodesPanel({
    required this.ledger,
    required this.sales,
    required this.token,
    required this.companyId,
    required this.canManage,
    super.key,
  });

  final LedgerApi ledger;
  final SalesApi sales;
  final String token;
  final String companyId;
  final bool canManage;

  @override
  State<TaxCodesPanel> createState() => _TaxCodesPanelState();
}

class _TaxCodesPanelState extends State<TaxCodesPanel> {
  final _code = TextEditingController();
  final _name = TextEditingController();
  List<Map<String, dynamic>> _codes = const [];
  List<LedgerAccount> _accounts = const [];
  String _treatment = 'out_of_scope';
  String _search = '';
  String _treatmentFilter = '';
  String? _outputAccountId;
  String? _inputAccountId;
  String? _repairAccountId;
  var _adding = false;
  var _busy = false;
  String? _error;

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

  List<Map<String, dynamic>> get _shown {
    final needle = _search.trim().toLowerCase();
    return [
      for (final code in _codes)
        if ((_treatmentFilter.isEmpty ||
                '${code['treatment']}' == _treatmentFilter) &&
            (needle.isEmpty ||
                '${code['code']} ${code['name']} ${_treatmentLabel('${code['treatment']}')}'
                    .toLowerCase()
                    .contains(needle)))
          code,
    ];
  }

  Future<void> _load() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final codes = await widget.sales.taxCodes(widget.token, widget.companyId);
      final accounts = await widget.ledger.accounts(
        widget.token,
        widget.companyId,
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _codes = codes;
        _accounts = accounts.where((account) => account.active).toList();
        _busy = false;
      });
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = error.message;
      });
    }
  }

  Future<void> _save() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.sales.createTaxCode(widget.token, widget.companyId, {
        'code': _code.text.trim(),
        'name': _name.text.trim(),
        'treatment': _treatment,
        'rate': _treatment == 'standard' ? '10.000' : '0.000',
        'output_account_id': _treatment == 'standard' ? _outputAccountId : null,
        'input_account_id': _treatment == 'standard' ? _inputAccountId : null,
      });
      _code.clear();
      _name.clear();
      if (!mounted) {
        return;
      }
      setState(() {
        _adding = false;
        _treatment = 'out_of_scope';
        _outputAccountId = null;
        _inputAccountId = null;
      });
      await _load();
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = error.message;
      });
    }
  }

  /// Standard codes without an input VAT account. Purchases on them cannot
  /// recover VAT, so the VAT is added to the expense cost.
  List<Map<String, dynamic>> get _missingInput => [
    for (final code in _codes)
      if (code['treatment'] == 'standard' &&
          code['active'] != false &&
          code['input_account_id'] == null)
        code,
  ];

  Future<void> _repair(Map<String, dynamic> code) async {
    final account = _repairAccountId;
    if (account == null) {
      setState(() => _error = 'Choose the input VAT account first.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.sales.addInputVatAccount(
        widget.token,
        widget.companyId,
        code,
        account,
      );
      if (!mounted) {
        return;
      }
      setState(() => _repairAccountId = null);
      await _load();
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = error.message;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final shown = _shown;
    final missing = _missingInput;
    return LedgerPage(
      title: 'VAT codes',
      embedded: true,
      children: [
        ZoomControlPanel(
          crumbs: ZoomNav.maybeOf(context)?.crumbs() ?? const [],
          primaryLabel: widget.canManage && !_adding ? 'Add tax code' : null,
          primaryKey: const Key('tax-add'),
          onPrimary: _busy ? null : () => setState(() => _adding = true),
          onRefresh: _busy ? null : _load,
          refreshing: _busy,
          search: ZoomSearchBar(
            key: const Key('tax-search'),
            text: _search,
            hint: 'Search code or name...',
            onSearch: (text) => setState(() => _search = text),
            facets: [
              if (_treatmentFilter.isNotEmpty)
                ZoomFacet(
                  label: 'Treatment',
                  value: _treatmentLabel(_treatmentFilter),
                  onRemove: () => setState(() => _treatmentFilter = ''),
                ),
            ],
            filters: [
              for (final treatment in const [
                'standard',
                'zero_rated',
                'exempt',
                'out_of_scope',
              ])
                ZoomMenuOption(
                  id: treatment,
                  label: _treatmentLabel(treatment),
                  selected: _treatmentFilter == treatment,
                  group: 'treatment',
                ),
            ],
            onFilter: (id) => setState(
              () => _treatmentFilter = _treatmentFilter == id ? '' : id,
            ),
          ),
        ),
        const SizedBox(height: ZoomSpace.chip),
        const Text(
          'Every invoice line needs a tax code. Blank is not allowed.',
          style: ZoomType.muted,
        ),
        LedgerErrorText(_error),
        for (final code in missing) ...[
          const SizedBox(height: ZoomSpace.button),
          ZoomFormCard(
            key: Key('tax-input-missing-${code['id']}'),
            title: '${code['code']} has no input VAT account',
            note: widget.canManage
                ? 'Purchase VAT on this code cannot be recovered, so it is added to the expense cost. Add the input VAT account. Posted documents keep their own amounts.'
                : 'Purchase VAT on this code cannot be recovered, so it is added to the expense cost. Ask an accounting administrator to add the input VAT account.',
            children: [
              if (widget.canManage) ...[
                _account('Input VAT account', 'asset', _repairAccountId, (
                  value,
                ) {
                  _repairAccountId = value;
                }),
                ZoomButtonRow(
                  children: [
                    ZoomPrimaryButton(
                      key: Key('tax-input-save-${code['id']}'),
                      label: 'Add input VAT account',
                      onPressed: _busy ? null : () => _repair(code),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ],
        const SizedBox(height: ZoomSpace.button),
        ZoomListView<Map<String, dynamic>>(
          key: const Key('tax-list'),
          columns: [
            ZoomColumn(
              id: 'code',
              label: 'Code',
              text: (code) => '${code['code'] ?? ''}',
              width: 110,
            ),
            ZoomColumn(
              id: 'name',
              label: 'Name',
              text: (code) => '${code['name'] ?? ''}',
              width: 220,
              flex: 3,
            ),
            ZoomColumn(
              id: 'treatment',
              label: 'Treatment',
              text: (code) => _treatmentLabel('${code['treatment'] ?? ''}'),
              build: (code) => ZoomStatusTag(
                _treatmentLabel('${code['treatment'] ?? ''}'),
                tone: code['treatment'] == 'standard'
                    ? ZoomTone.info
                    : ZoomTone.neutral,
              ),
              width: 150,
            ),
            ZoomColumn(
              id: 'rate',
              label: 'Rate',
              text: (code) => '${code['rate'] ?? ''}',
              numeric: true,
              width: 90,
            ),
          ],
          rows: shown,
          rowKey: (code) => '${code['id'] ?? code['code']}',
          loading: _busy && _codes.isEmpty,
          empty: _codes.isEmpty ? 'No tax codes yet.' : 'No tax codes match.',
        ),
        if (widget.canManage && _adding) ...[
          const SizedBox(height: ZoomSpace.section),
          ZoomFormCard(
            title: 'New tax code',
            note: 'Standard is 10 percent and needs the output VAT account. The other treatments are zero and have no VAT account.',
            children: [
              TextField(
                key: const Key('tax-code'),
                controller: _code,
                enabled: !_busy,
                decoration: const InputDecoration(labelText: 'Tax code'),
              ),
              TextField(
                key: const Key('tax-name'),
                controller: _name,
                enabled: !_busy,
                decoration: const InputDecoration(labelText: 'Tax name'),
              ),
              DropdownButtonFormField<String>(
                key: ValueKey('tax-treatment-$_treatment'),
                initialValue: _treatment,
                decoration: const InputDecoration(labelText: 'Treatment'),
                items: const [
                  DropdownMenuItem(
                    value: 'standard',
                    child: Text('Standard 10%'),
                  ),
                  DropdownMenuItem(
                    value: 'zero_rated',
                    child: Text('Zero-rated'),
                  ),
                  DropdownMenuItem(value: 'exempt', child: Text('Exempt')),
                  DropdownMenuItem(
                    value: 'out_of_scope',
                    child: Text('Out of scope'),
                  ),
                ],
                onChanged: _busy
                    ? null
                    : (value) =>
                          setState(() => _treatment = value ?? 'out_of_scope'),
              ),
              if (_treatment == 'standard') ...[
                _account('Output VAT account', 'liability', _outputAccountId, (
                  value,
                ) {
                  _outputAccountId = value;
                }),
                _account('Input VAT account', 'asset', _inputAccountId, (
                  value,
                ) {
                  _inputAccountId = value;
                }),
              ],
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
                    key: const Key('tax-save'),
                    label: 'Save tax code',
                    onPressed: _busy ? null : _save,
                  ),
                ],
              ),
            ],
          ),
        ],
      ],
    );
  }

  Widget _account(
    String label,
    String type,
    String? value,
    void Function(String? value) assign,
  ) {
    final accounts = _accounts
        .where((account) => account.accountType == type)
        .toList();
    if (accounts.isEmpty) {
      return Text('No $label yet. Add one in Accounts.', style: ZoomType.muted);
    }
    return DropdownButtonFormField<String>(
      key: ValueKey('$label-$value'),
      initialValue: accounts.any((account) => account.id == value)
          ? value
          : null,
      isExpanded: true,
      decoration: InputDecoration(labelText: label),
      items: [
        for (final account in accounts)
          DropdownMenuItem(value: account.id, child: Text(account.name)),
      ],
      onChanged: _busy ? null : (selected) => setState(() => assign(selected)),
    );
  }
}
