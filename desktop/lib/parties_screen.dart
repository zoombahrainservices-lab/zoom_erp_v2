import 'package:flutter/material.dart';

import 'ledger_api.dart';
import 'ledger_page.dart';
import 'verticals.dart';
import 'zoom_design.dart';

class PartiesScreen extends StatefulWidget {
  const PartiesScreen({
    required this.api,
    required this.token,
    required this.companyId,
    required this.companyName,
    required this.role,
    this.onSignedOut,
    super.key,
  });

  final LedgerApi api;
  final String token;
  final String companyId;
  final String companyName;
  final String role;
  final VoidCallback? onSignedOut;

  @override
  State<PartiesScreen> createState() => _PartiesScreenState();
}

class _PartiesScreenState extends State<PartiesScreen> {
  final _name = TextEditingController();
  final _address = TextEditingController();
  final _tax = TextEditingController();
  final _phone = TextEditingController();
  final _email = TextEditingController();
  final _contact = TextEditingController();
  List<Map<String, dynamic>> _parties = const [];
  var _customer = true;
  var _supplier = false;
  late String _companyCode;
  String? _contactPartyId;
  var _adding = false;
  var _addingContact = false;
  var _busy = false;
  String? _error;

  bool get _canManage => widget.role == 'company_administrator';

  @override
  void initState() {
    super.initState();
    _companyCode = verticalForCompany(widget.companyName).code;
    _load();
  }

  @override
  void dispose() {
    _name.dispose();
    _address.dispose();
    _tax.dispose();
    _phone.dispose();
    _email.dispose();
    _contact.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final parties = await widget.api.organizations(
        widget.token,
        widget.companyId,
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _parties = parties;
        _contactPartyId ??= parties.isEmpty
            ? null
            : parties.first['id'] as String;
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
      await widget.api.createOrganization(widget.token, widget.companyId, {
        'name': _name.text.trim(),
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
      _name.clear();
      _address.clear();
      _tax.clear();
      _phone.clear();
      _email.clear();
      setState(() => _busy = false);
      await _load();
    } on LedgerException catch (error) {
      _fail(error);
    }
  }

  Future<void> _addContact(String organizationId) async {
    final name = _contact.text.trim();
    if (_busy || name.isEmpty) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.api.createContact(
        widget.token,
        widget.companyId,
        organizationId,
        name: name,
        email: '',
      );
      if (!mounted) {
        return;
      }
      _contact.clear();
      setState(() => _busy = false);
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
      title: 'Parties',
      embedded: true,
      children: [
        const Text(
          'Customers and suppliers you do business with.',
          style: ZoomType.body,
        ),
        LedgerErrorText(_error),
        if (_busy)
          const Text('Loading parties...', style: ZoomType.body)
        else if (_error == null || _parties.isNotEmpty) ...[
          const SizedBox(height: ZoomSpace.section),
          ZoomTable(
            headers: const ['Name', 'Role', 'Phone'],
            empty: 'No parties yet.',
            rows: [
              for (final party in _parties)
                [
                  party['name'] as String? ?? '',
                  [
                    if (party['is_customer'] == true) 'Customer',
                    if (party['is_supplier'] == true) 'Supplier',
                  ].join(', '),
                  party['phone'] as String? ?? '',
                ],
            ],
          ),
        ],
        if (_canManage) ...[
          const SizedBox(height: ZoomSpace.section),
          if (!_adding)
            Align(
              alignment: Alignment.centerLeft,
              child: ZoomPrimaryButton(
                label: 'Add party',
                onPressed: _busy ? null : () => setState(() => _adding = true),
              ),
            )
          else
            ZoomFormCard(
              title: 'New party',
              children: [
                DropdownButtonFormField<String>(
                  key: ValueKey('party-page-company-$_companyCode'),
                  initialValue: _companyCode,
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
                          setState(() => _companyCode = value);
                        },
                ),
                TextField(
                  controller: _name,
                  enabled: !_busy,
                  decoration: const InputDecoration(labelText: 'Organization name'),
                ),
                TextField(
                  controller: _address,
                  enabled: !_busy,
                  decoration: const InputDecoration(labelText: 'Billing address'),
                ),
                TextField(
                  controller: _tax,
                  enabled: !_busy,
                  decoration: const InputDecoration(labelText: 'Tax identifier'),
                ),
                TextField(
                  controller: _phone,
                  enabled: !_busy,
                  decoration: const InputDecoration(labelText: 'Phone'),
                ),
                TextField(
                  controller: _email,
                  enabled: !_busy,
                  decoration: const InputDecoration(labelText: 'Email'),
                ),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Customer'),
                  value: _customer,
                  onChanged: _busy
                      ? null
                      : (value) => setState(() => _customer = value ?? false),
                ),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Supplier'),
                  value: _supplier,
                  onChanged: _busy
                      ? null
                      : (value) => setState(() => _supplier = value ?? false),
                ),
                ZoomButtonRow(
                  expand: true,
                  children: [
                    ZoomQuietButton(
                      label: 'Close',
                      onPressed: _busy ? null : () => setState(() => _adding = false),
                    ),
                    ZoomPrimaryButton(
                      label: 'Save party',
                      onPressed: _busy ? null : _create,
                    ),
                  ],
                ),
              ],
            ),
          if (_parties.isNotEmpty) ...[
            const SizedBox(height: ZoomSpace.section),
            if (!_addingContact)
              Align(
                alignment: Alignment.centerLeft,
                child: ZoomOutlineButton(
                  label: 'Add contact',
                  onPressed: _busy
                      ? null
                      : () => setState(() => _addingContact = true),
                ),
              )
            else
              ZoomFormCard(
                title: 'New contact',
                children: [
                  DropdownButtonFormField<String>(
                    key: ValueKey('contact-party-$_contactPartyId'),
                    initialValue: _contactPartyId,
                    decoration: const InputDecoration(labelText: 'Organization'),
                    items: [
                      for (final party in _parties)
                        DropdownMenuItem(
                          value: party['id'] as String,
                          child: Text(party['name'] as String? ?? ''),
                        ),
                    ],
                    onChanged: _busy
                        ? null
                        : (value) => setState(() => _contactPartyId = value),
                  ),
                  TextField(
                    controller: _contact,
                    enabled: !_busy,
                    decoration: const InputDecoration(labelText: 'Contact name'),
                  ),
                  ZoomButtonRow(
                    expand: true,
                    children: [
                      ZoomQuietButton(
                        label: 'Close',
                        onPressed: _busy
                            ? null
                            : () => setState(() => _addingContact = false),
                      ),
                      ZoomPrimaryButton(
                        label: 'Add contact',
                        onPressed: _busy || _contactPartyId == null
                            ? null
                            : () => _addContact(_contactPartyId!),
                      ),
                    ],
                  ),
                ],
              ),
          ],
        ],
      ],
    );
  }
}
