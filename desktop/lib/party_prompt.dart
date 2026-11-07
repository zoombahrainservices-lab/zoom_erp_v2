import 'package:flutter/material.dart';

import 'connection_screen.dart';
import 'ledger_api.dart';
import 'verticals.dart';
import 'zoom_design.dart';

const newPartyValue = '__new_party__';

String addPartyLabel(String label) => 'Add new ${label.toLowerCase()}';

DropdownMenuItem<String> newPartyMenuItem(String label) {
  return DropdownMenuItem(
    value: newPartyValue,
    child: Row(
      children: [
        const Icon(Icons.add, size: 18, color: zoomLightBlue),
        const SizedBox(width: 8),
        Text(
          addPartyLabel(label),
          style: const TextStyle(
            color: zoomLightBlue,
            fontWeight: FontWeight.w600,
          ),
        ),
      ],
    ),
  );
}

Widget partyField({
  required Widget field,
  required bool canAdd,
  required String label,
  required VoidCallback? onAdd,
}) {
  if (!canAdd) {
    return field;
  }
  return Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      field,
      Align(
        alignment: Alignment.centerLeft,
        child: TextButton.icon(
          key: Key('add-party-${label.toLowerCase()}'),
          onPressed: onAdd,
          icon: const Icon(Icons.add, size: 18),
          label: Text(addPartyLabel(label)),
        ),
      ),
    ],
  );
}

Future<Map<String, dynamic>?> showNewPartyDialog(
  BuildContext context, {
  required String title,
  required bool customer,
  required bool supplier,
  String companyCode = 'ZGC',
  required Future<Map<String, dynamic>> Function(Map<String, Object> party)
  create,
}) {
  return showDialog<Map<String, dynamic>>(
    context: context,
    builder: (context) => _NewPartyDialog(
      title: title,
      customer: customer,
      supplier: supplier,
      companyCode: companyCode,
      create: create,
    ),
  );
}

class _NewPartyDialog extends StatefulWidget {
  const _NewPartyDialog({
    required this.title,
    required this.customer,
    required this.supplier,
    required this.companyCode,
    required this.create,
  });

  final String title;
  final bool customer;
  final bool supplier;
  final String companyCode;
  final Future<Map<String, dynamic>> Function(Map<String, Object> party) create;

  @override
  State<_NewPartyDialog> createState() => _NewPartyDialogState();
}

class _NewPartyDialogState extends State<_NewPartyDialog> {
  final _name = TextEditingController();
  final _phone = TextEditingController();
  final _email = TextEditingController();
  final _tax = TextEditingController();
  final _address = TextEditingController();
  late bool _customer = widget.customer;
  late bool _supplier = widget.supplier;
  late String _companyCode = widget.companyCode;
  var _busy = false;
  String? _error;

  @override
  void dispose() {
    _name.dispose();
    _phone.dispose();
    _email.dispose();
    _tax.dispose();
    _address.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_busy) {
      return;
    }
    final name = _name.text.trim();
    if (name.isEmpty) {
      setState(() => _error = 'Enter a name.');
      return;
    }
    if (_companyCode.trim().isEmpty) {
      setState(() => _error = 'Choose a company.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final created = await widget.create({
        'name': name,
        'is_customer': _customer,
        'is_supplier': _supplier,
        'billing_address': _address.text.trim(),
        'tax_identifier': _tax.text.trim(),
        'phone': _phone.text.trim(),
        'email': _email.text.trim(),
        'vertical_code': _companyCode == 'ZGC' ? '' : _companyCode,
        'group_context': _companyCode == 'ZGC',
      });
      if (!mounted) {
        return;
      }
      if (created['id'] is! String) {
        setState(() {
          _busy = false;
          _error = 'The party was saved but could not be selected.';
        });
        return;
      }
      Navigator.pop(context, created);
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
    return AlertDialog(
      title: Text(widget.title),
      content: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: (MediaQuery.sizeOf(context).width - 48).clamp(160, 420).toDouble(),
          maxHeight: (MediaQuery.sizeOf(context).height * 0.7).clamp(160, 420).toDouble(),
        ),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              DropdownButtonFormField<String>(
                key: ValueKey('party-company-$_companyCode'),
                initialValue: tradingVerticals.any(
                  (company) => company.code == _companyCode,
                )
                    ? _companyCode
                    : null,
                isExpanded: true,
                menuMaxHeight: 280,
                decoration: const InputDecoration(labelText: 'Company'),
                items: [
                  for (final company in tradingVerticals)
                    DropdownMenuItem(
                      value: company.code,
                      child: Text(company.name),
                    ),
                ],
                onChanged: _busy
                    ? null
                    : (value) {
                        if (value == null) {
                          return;
                        }
                        setState(() {
                          _companyCode = value;
                          _error = null;
                        });
                      },
              ),
              TextField(
                key: const Key('new-party-name'),
                controller: _name,
                autofocus: true,
                enabled: !_busy,
                textInputAction: TextInputAction.next,
                decoration: const InputDecoration(labelText: 'Name'),
              ),
              TextField(
                controller: _phone,
                enabled: !_busy,
                textInputAction: TextInputAction.next,
                decoration: const InputDecoration(labelText: 'Phone'),
              ),
              TextField(
                controller: _email,
                enabled: !_busy,
                textInputAction: TextInputAction.next,
                decoration: const InputDecoration(labelText: 'Email'),
              ),
              TextField(
                controller: _tax,
                enabled: !_busy,
                textInputAction: TextInputAction.next,
                decoration: const InputDecoration(
                  labelText: 'Tax identifier',
                ),
              ),
              TextField(
                controller: _address,
                enabled: !_busy,
                decoration: const InputDecoration(labelText: 'Billing address'),
              ),
              if (!widget.customer)
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Also a customer'),
                  value: _customer,
                  onChanged: _busy
                      ? null
                      : (value) => setState(() => _customer = value ?? false),
                ),
              if (!widget.supplier)
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Also a supplier'),
                  value: _supplier,
                  onChanged: _busy
                      ? null
                      : (value) => setState(() => _supplier = value ?? false),
                ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    _error!,
                    style: const TextStyle(color: Color(0xFF8A2B2B)),
                  ),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _busy ? null : _save,
          style: zoomPrimaryButtonStyle(),
          child: const Text('Save'),
        ),
      ],
    );
  }
}
