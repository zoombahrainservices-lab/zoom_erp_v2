import 'package:flutter/material.dart';

import 'ledger_api.dart';
import 'sales_api.dart';
import 'zoom_design.dart';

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
  String? _outputAccountId;
  String? _inputAccountId;
  bool _loading = true;
  bool _busy = false;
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

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final codes = await widget.sales.taxCodes(widget.token, widget.companyId);
      final accounts = await widget.ledger.accounts(widget.token, widget.companyId);
      if (!mounted) {
        return;
      }
      setState(() {
        _codes = codes;
        _accounts = accounts.where((account) => account.active).toList();
        _loading = false;
      });
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _loading = false;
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
      await _load();
      if (mounted) {
        setState(() => _busy = false);
      }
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
    if (_loading) {
      return const LinearProgressIndicator();
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('Tax codes', style: ZoomType.pageTitle),
        const SizedBox(height: ZoomSpace.field),
        const Text('Every invoice line needs a tax code. Blank is not allowed.'),
        if (_error != null) ...[
          const SizedBox(height: ZoomSpace.field),
          Text(_error!),
        ],
        const SizedBox(height: ZoomSpace.field),
        for (final code in _codes)
          Text('${code['code']}  ${code['name']}  ${code['treatment']}  ${code['rate']}'),
        if (widget.canManage) ...[
          const SizedBox(height: ZoomSpace.section),
          TextField(
            controller: _code,
            decoration: const InputDecoration(labelText: 'Tax code'),
          ),
          TextField(
            controller: _name,
            decoration: const InputDecoration(labelText: 'Tax name'),
          ),
          DropdownButtonFormField<String>(
            initialValue: _treatment,
            decoration: const InputDecoration(labelText: 'Treatment'),
            items: const [
              DropdownMenuItem(value: 'standard', child: Text('Standard 10%')),
              DropdownMenuItem(value: 'zero_rated', child: Text('Zero-rated')),
              DropdownMenuItem(value: 'exempt', child: Text('Exempt')),
              DropdownMenuItem(value: 'out_of_scope', child: Text('Out of scope')),
            ],
            onChanged: (value) => setState(() => _treatment = value ?? 'out_of_scope'),
          ),
          if (_treatment == 'standard') ...[
            _account('Output VAT account', 'liability', _outputAccountId, (value) {
              _outputAccountId = value;
            }),
            _account('Input VAT account', 'asset', _inputAccountId, (value) {
              _inputAccountId = value;
            }),
          ],
          const SizedBox(height: ZoomSpace.field),
          Align(
            alignment: Alignment.centerLeft,
            child: FilledButton(
              onPressed: _busy ? null : _save,
              child: const Text('Save tax code'),
            ),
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
    final accounts = _accounts.where((account) => account.accountType == type).toList();
    if (accounts.isEmpty) {
      return Text('No $label yet. Add one in Accounts.');
    }
    return DropdownButtonFormField<String>(
      key: ValueKey('$label-$value'),
      initialValue: accounts.any((account) => account.id == value) ? value : null,
      isExpanded: true,
      decoration: InputDecoration(labelText: label),
      items: [
        for (final account in accounts)
          DropdownMenuItem(
            value: account.id,
            child: Text('${account.code} ${account.name}'),
          ),
      ],
      onChanged: (selected) => setState(() => assign(selected)),
    );
  }
}
