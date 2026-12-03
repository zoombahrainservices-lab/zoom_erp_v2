import 'package:flutter/material.dart';

import 'amount_input.dart';
import 'field_error.dart';
import 'ledger_api.dart';
import 'money.dart';
import 'operation_recovery.dart';
import 'verticals.dart';
import 'zoom_design.dart';
import 'zoom_layout.dart';

class PartyAddressFields {
  PartyAddressFields()
    : building = TextEditingController(),
      street = TextEditingController(),
      block = TextEditingController(),
      city = TextEditingController(),
      country = TextEditingController(),
      postal = TextEditingController();

  final TextEditingController building;
  final TextEditingController street;
  final TextEditingController block;
  final TextEditingController city;
  final TextEditingController country;
  final TextEditingController postal;

  bool get hasLocation => [
    building,
    street,
    block,
    city,
  ].any((field) => field.text.trim().isNotEmpty);

  bool get isBlank =>
      !hasLocation && country.text.trim().isEmpty && postal.text.trim().isEmpty;

  Map<String, String> toJson() => {
    'building': building.text.trim(),
    'street': street.text.trim(),
    'block': block.text.trim(),
    'city': city.text.trim(),
    'country': country.text.trim(),
    'postal_code': postal.text.trim(),
  };

  void fill(Map<String, dynamic>? address) {
    building.text = '${address?['building'] ?? ''}';
    street.text = '${address?['street'] ?? ''}';
    block.text = '${address?['block'] ?? ''}';
    city.text = '${address?['city'] ?? ''}';
    country.text = '${address?['country'] ?? ''}';
    postal.text = '${address?['postal_code'] ?? ''}';
  }

  void dispose() {
    building.dispose();
    street.dispose();
    block.dispose();
    city.dispose();
    country.dispose();
    postal.dispose();
  }
}

bool partyAddressHasLocation(Map<String, dynamic>? address) {
  if (address == null) {
    return false;
  }
  return [
    'building',
    'street',
    'block',
    'city',
  ].any((key) => '${address[key] ?? ''}'.trim().isNotEmpty);
}

String partyRoleLabel(Map<String, dynamic> party) {
  final customer = party['is_customer'] == true;
  final supplier = party['is_supplier'] == true;
  if (customer && supplier) {
    return 'Customer and supplier';
  }
  if (customer) {
    return 'Customer';
  }
  if (supplier) {
    return 'Supplier';
  }
  return '';
}

String partyReferenceLabel(Map<String, dynamic> party) {
  final partyId = '${party['party_id'] ?? ''}'.trim();
  if (partyId.isNotEmpty) {
    return partyId;
  }
  final references = party['references'];
  if (references is! List || references.isEmpty) {
    return '';
  }
  return '${references.first}'.trim();
}

/// Customer heading on an invoice. A trailing phone is left on the party
/// record and is not printed beside the name.
String invoiceCustomerHeading(String value) {
  final name = value.trim();
  final match = RegExp(
    r'^(.*?)(?:\s*[|·]\s*|\s+)\+?(?:\d[\d\s().-]{5,}\d)\s*$',
  ).firstMatch(name);
  if (match == null) {
    return name;
  }
  final head = match.group(1)?.trim() ?? '';
  return head.isEmpty ? name : head;
}

String partySelectorLabel(Map<String, dynamic> party) {
  final name = '${party['name'] ?? ''}'.trim();
  final partyId = partyReferenceLabel(party);
  if (partyId.isEmpty) {
    return name;
  }
  return '$partyId — $name';
}

Map<String, Object> adoptedPartyRequest(
  Map<String, dynamic> existing,
  Map<String, Object> requested,
) {
  final next = Map<String, Object>.from(requested);
  next.remove('idempotency_key');
  next['duplicate_confirmed'] = false;
  next['is_customer'] =
      existing['is_customer'] == true || requested['is_customer'] == true;
  next['is_supplier'] =
      existing['is_supplier'] == true || requested['is_supplier'] == true;
  next['active'] = existing['active'] != false;
  return next;
}

bool partyMatchesQuery(Map<String, dynamic> party, String query) {
  final needle = query.trim().toLowerCase();
  if (needle.isEmpty) {
    return true;
  }
  return [
    party['name'],
    partyReferenceLabel(party),
    party['phone'],
    party['email'],
    party['tax_identifier'],
    party['website'],
    party['social_media'],
  ].any((value) => '$value'.toLowerCase().contains(needle));
}

String partySearchSubtitle(Map<String, dynamic> party) {
  final parts = <String>[
    partyReferenceLabel(party),
    if ('${party['phone'] ?? ''}'.trim().isNotEmpty) '${party['phone']}'.trim(),
    if ('${party['tax_identifier'] ?? ''}'.trim().isNotEmpty)
      '${party['tax_identifier']}'.trim(),
  ].where((part) => part.isNotEmpty);
  return parts.join(' · ');
}

String partyEmailLabel(Map<String, dynamic> party) {
  final email = '${party['email'] ?? ''}'.trim();
  return email.isEmpty ? '—' : email;
}

/// A blank result means no credit limit was assigned. It is not money owed.
String partyCreditLabel(Map<String, dynamic> party) {
  if (party['is_customer'] != true) {
    return '—';
  }
  final credit = party['credit_limit'];
  if (credit == null) {
    return '—';
  }
  final text = '$credit'.trim();
  return text.isEmpty ? '—' : text;
}

String partyPhoneLabel(Map<String, dynamic> party) {
  final phone = '${party['phone'] ?? ''}'.trim();
  return phone.isEmpty ? '—' : phone;
}

bool plausibleEmail(String value) {
  if (value.isEmpty) {
    return true;
  }
  final at = value.indexOf('@');
  if (at <= 0 || at != value.lastIndexOf('@') || at == value.length - 1) {
    return false;
  }
  if (value.contains(RegExp(r'\s'))) {
    return false;
  }
  final domain = value.substring(at + 1);
  final dot = domain.lastIndexOf('.');
  return dot > 0 && dot < domain.length - 1;
}

Map<String, String> validatePartyForm({
  required String name,
  required bool customer,
  required bool supplier,
  required String email,
  required PartyAddressFields billing,
  required PartyAddressFields shipping,
  required bool sameShipping,
  String creditLimit = '',
  required bool creating,
  required bool structuredBilling,
}) {
  final errors = <String, String>{};
  if (name.trim().isEmpty) {
    errors['party_name'] = 'Enter the party name.';
  }
  if (!customer && !supplier) {
    errors['party_role'] = 'A party must be a customer, a supplier, or both.';
  }
  if (!plausibleEmail(email.trim())) {
    errors['email'] = 'Enter an email address such as name@example.com.';
  }
  if (customer && creditLimit.trim().isNotEmpty) {
    try {
      parseBhd(creditLimit.trim());
    } on MoneyException catch (error) {
      errors['credit_limit'] = error.message;
    }
  }
  if (!billing.hasLocation && (creating || structuredBilling)) {
    errors['billing_city'] = 'Enter a billing address. A building, street, block, or city is enough. A postal code is optional.';
  }
  if (!sameShipping &&
      !shipping.hasLocation &&
      (shipping.country.text.trim().isNotEmpty ||
          shipping.postal.text.trim().isNotEmpty)) {
    errors['shipping_city'] = 'Enter a building, street, block, or city for the shipping address. A postal code is optional.';
  }
  return errors;
}

Map<String, Object> partyRequest({
  required String name,
  required bool customer,
  required bool supplier,
  required String phone,
  required String email,
  required String website,
  required String social,
  required String tax,
  required PartyAddressFields billing,
  required PartyAddressFields shipping,
  required bool sameShipping,
  String creditLimit = '',
  String legacyBilling = '',
  String? companyCode,
  bool? active,
  String? idempotencyKey,
  bool duplicateConfirmed = false,
  String? owningRegistrationId,
}) {
  return {
    'name': name.trim(),
    'is_customer': customer,
    'is_supplier': supplier,
    'billing_address': billing.hasLocation ? '' : legacyBilling.trim(),
    'billing': billing.toJson(),
    'shipping_same_as_billing': sameShipping,
    'shipping': sameShipping
        ? const {
            'building': '',
            'street': '',
            'block': '',
            'city': '',
            'country': '',
            'postal_code': '',
          }
        : shipping.toJson(),
    'tax_identifier': tax.trim(),
    'phone': phone.trim(),
    'email': email.trim(),
    'website': website.trim(),
    'social_media': social.trim(),
    'credit_limit': !customer || creditLimit.trim().isEmpty
        ? ''
        : formatBhd(parseBhd(creditLimit.trim())),
    if (companyCode != null)
      'vertical_code': companyCode == 'ZGC' ? '' : companyCode,
    if (companyCode != null) 'group_context': companyCode == 'ZGC',
    'active': ?active,
    'idempotency_key': ?idempotencyKey,
    'duplicate_confirmed': duplicateConfirmed,
    if (owningRegistrationId != null && owningRegistrationId.isNotEmpty)
      'owning_registration_id': owningRegistrationId,
  };
}

class PartyAddressEditor extends StatefulWidget {
  const PartyAddressEditor({
    required this.prefix,
    required this.fields,
    required this.errors,
    required this.enabled,
    super.key,
  });

  final String prefix;
  final PartyAddressFields fields;
  final Map<String, String> errors;
  final bool enabled;

  @override
  State<PartyAddressEditor> createState() => _PartyAddressEditorState();
}

class _PartyAddressEditorState extends State<PartyAddressEditor> {
  final _keys = <String, GlobalKey>{};

  GlobalKey _key(String part) =>
      _keys.putIfAbsent('${widget.prefix}_$part', GlobalKey.new);

  Widget _field(String part, String label, TextEditingController controller) {
    final name = '${widget.prefix}_$part';
    return LabeledField(
      fieldKey: _key(part),
      error: widget.errors[name],
      child: TextField(
        key: Key('party-${name.replaceAll('_', '-')}'),
        controller: controller,
        enabled: widget.enabled,
        decoration: labeledDecoration(label, error: widget.errors[name]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ZoomFields(
          children: [
            _field('building', 'Building / unit', widget.fields.building),
            _field('street', 'Street / road', widget.fields.street),
          ],
        ),
        const SizedBox(height: ZoomSpace.field),
        ZoomFields(
          children: [
            _field('block', 'Block / area', widget.fields.block),
            _field('city', 'City', widget.fields.city),
          ],
        ),
        const SizedBox(height: ZoomSpace.field),
        ZoomFields(
          children: [
            _field('country', 'Country', widget.fields.country),
            _field('postal_code', 'Postal code', widget.fields.postal),
          ],
        ),
      ],
    );
  }
}

class PartyEditor extends StatefulWidget {
  const PartyEditor({
    required this.save,
    required this.onCancel,
    this.existing,
    this.companyCode = 'ZGC',
    this.showCompany = false,
    this.customer = true,
    this.supplier = false,
    this.lockCustomer = false,
    this.lockSupplier = false,
    this.showButtons = true,
    this.saveLabel = 'Save party',
    this.onSaved,
    this.adoptExisting,
    super.key,
  });

  final Map<String, dynamic>? existing;
  final String companyCode;
  final bool showCompany;
  final bool customer;
  final bool supplier;
  final bool lockCustomer;
  final bool lockSupplier;
  final bool showButtons;
  final String saveLabel;
  final Future<Map<String, dynamic>> Function(Map<String, Object> party) save;
  final VoidCallback onCancel;
  final ValueChanged<Map<String, dynamic>>? onSaved;
  final Future<Map<String, dynamic>> Function(
    Map<String, dynamic> existing,
    Map<String, Object> requested,
  )?
  adoptExisting;

  @override
  State<PartyEditor> createState() => PartyEditorState();
}

class PartyEditorState extends State<PartyEditor> {
  final _name = TextEditingController();
  final _phone = TextEditingController();
  final _email = TextEditingController();
  final _website = TextEditingController();
  final _social = TextEditingController();
  final _tax = TextEditingController();
  final _creditLimit = TextEditingController();
  final _billing = PartyAddressFields();
  final _shipping = PartyAddressFields();
  final _keys = <String, GlobalKey>{};
  late bool _customer = widget.customer;
  late bool _supplier = widget.supplier;
  late String _companyCode = widget.companyCode;
  var _sameShipping = false;
  var _busy = false;
  var _structuredBilling = false;
  var _legacyBilling = '';
  var _active = true;
  String? _creationKey;
  var _duplicateConfirmed = false;
  final _errors = <String, String>{};

  GlobalKey _key(String name) => _keys.putIfAbsent(name, GlobalKey.new);

  @override
  void initState() {
    super.initState();
    final existing = widget.existing;
    if (existing == null) {
      return;
    }
    _legacyBilling = '${existing['billing_address'] ?? ''}'.trim();
    _name.text = '${existing['name'] ?? ''}';
    _phone.text = '${existing['phone'] ?? ''}';
    _email.text = '${existing['email'] ?? ''}';
    _website.text = '${existing['website'] ?? ''}';
    _social.text = '${existing['social_media'] ?? ''}';
    _tax.text = '${existing['tax_identifier'] ?? ''}';
    final credit = existing['credit_limit'];
    _creditLimit.text = credit == null ? '' : groupAmount('$credit'.trim());
    _customer = existing['is_customer'] == true;
    _supplier = existing['is_supplier'] == true;
    _active = existing['active'] != false;
    final billing = existing['billing'];
    if (billing is Map<String, dynamic>) {
      _billing.fill(billing);
    } else if (billing is Map) {
      _billing.fill(billing.cast<String, dynamic>());
    }
    _structuredBilling = partyAddressHasLocation(
      billing is Map ? billing.cast<String, dynamic>() : null,
    );
    _sameShipping = existing['shipping_same_as_billing'] == true;
    final shipping = existing['shipping'];
    if (shipping is Map<String, dynamic>) {
      _shipping.fill(shipping);
    } else if (shipping is Map) {
      _shipping.fill(shipping.cast<String, dynamic>());
    }
  }

  @override
  void dispose() {
    _name.dispose();
    _phone.dispose();
    _email.dispose();
    _website.dispose();
    _social.dispose();
    _tax.dispose();
    _creditLimit.dispose();
    _billing.dispose();
    _shipping.dispose();
    super.dispose();
  }

  Future<void> submit() async {
    if (_busy) {
      return;
    }
    final errors = validatePartyForm(
      name: _name.text,
      customer: _customer,
      supplier: _supplier,
      email: _email.text,
      billing: _billing,
      shipping: _shipping,
      sameShipping: _sameShipping,
      creditLimit: _creditLimit.text,
      creating: widget.existing == null,
      structuredBilling: _structuredBilling,
    );
    if (errors.isNotEmpty) {
      setState(
        () => _errors
          ..clear()
          ..addAll(errors),
      );
      return;
    }
    setState(() {
      _busy = true;
      _errors.clear();
    });
    if (widget.existing == null) {
      _creationKey ??= newOperationKey();
    }
    final requested = partyRequest(
      name: _name.text,
      customer: _customer,
      supplier: _supplier,
      phone: _phone.text,
      email: _email.text,
      website: _website.text,
      social: _social.text,
      tax: _tax.text,
      billing: _billing,
      shipping: _shipping,
      sameShipping: _sameShipping,
      creditLimit: _creditLimit.text,
      legacyBilling: _legacyBilling,
      companyCode: widget.existing == null && widget.showCompany
          ? _companyCode
          : null,
      active: widget.existing == null ? null : _active,
      idempotencyKey: widget.existing == null ? _creationKey : null,
      duplicateConfirmed: _duplicateConfirmed,
    );
    try {
      final saved = await widget.save(requested);
      if (!mounted) {
        return;
      }
      setState(() => _busy = false);
      widget.onSaved?.call(saved);
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      if (error.code == 'party_matches' &&
          widget.existing == null &&
          error.matches.isNotEmpty) {
        setState(() => _busy = false);
        final choice = await _chooseMatch(error.matches);
        if (!mounted || choice == null) {
          return;
        }
        if (choice == 'distinct') {
          _duplicateConfirmed = true;
          await submit();
          return;
        }
        if (choice is Map<String, dynamic>) {
          final adopted =
              await widget.adoptExisting?.call(choice, requested) ?? choice;
          if (!mounted) {
            return;
          }
          widget.onSaved?.call(adopted);
        }
        return;
      }
      setState(() {
        _busy = false;
        if (error.field != null && error.field!.isNotEmpty) {
          _errors[error.field!] = error.message;
        } else {
          _errors['form'] = error.message;
        }
      });
    } on Exception {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _errors['form'] = 'The party could not be saved.';
      });
    }
  }

  Future<Object?> _chooseMatch(List<Map<String, dynamic>> matches) {
    return showDialog<Object>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('A similar party already exists'),
        content: SizedBox(
          width: 420,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text(
                  'Party ID identifies the customer or supplier. A shared phone or email can still belong to a different party.',
                  style: ZoomType.body,
                ),
                const SizedBox(height: ZoomSpace.button),
                for (final match in matches) ...[
                  Text(partySelectorLabel(match), style: ZoomType.sectionTitle),
                  Text(partyRoleLabel(match), style: ZoomType.body),
                  Text(
                    'Phone ${partyPhoneLabel(match)}    Email ${partyEmailLabel(match)}',
                    style: ZoomType.body,
                  ),
                  const SizedBox(height: ZoomSpace.button),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: ZoomOutlineButton(
                      label: 'Use existing party',
                      onPressed: _canAdopt(match)
                          ? () => Navigator.pop(context, match)
                          : null,
                    ),
                  ),
                  if (!_coversRequestedRole(match) &&
                      widget.adoptExisting == null)
                    const Padding(
                      padding: EdgeInsets.only(top: 4),
                      child: Text(
                        'An administrator can mark this party as both a customer and a supplier.',
                        style: ZoomType.muted,
                      ),
                    ),
                  const SizedBox(height: ZoomSpace.section),
                ],
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Back'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, 'distinct'),
            child: const Text('Create a different party'),
          ),
        ],
      ),
    );
  }

  bool _coversRequestedRole(Map<String, dynamic> party) {
    final customer = party['is_customer'] == true;
    final supplier = party['is_supplier'] == true;
    return (!_customer || customer) && (!_supplier || supplier);
  }

  bool _canAdopt(Map<String, dynamic> party) {
    return _coversRequestedRole(party) || widget.adoptExisting != null;
  }

  @override
  Widget build(BuildContext context) {
    final legacy = widget.existing == null
        ? ''
        : '${widget.existing!['billing_address'] ?? ''}'.trim();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (widget.existing != null &&
            partyReferenceLabel(widget.existing!).isNotEmpty) ...[
          const Text('Party ID', style: ZoomType.muted),
          Text(
            partyReferenceLabel(widget.existing!),
            key: const Key('party-id-value'),
            style: ZoomType.sectionTitle,
          ),
          const Text(
            'This identifies the customer or supplier. It does not change when the role or company changes.',
            style: ZoomType.muted,
          ),
          const SizedBox(height: ZoomSpace.section),
        ] else if (widget.existing == null) ...[
          const Text(
            'Party ID identifies this customer or supplier. It is assigned when the party is saved and does not change.',
            style: ZoomType.muted,
          ),
          const SizedBox(height: ZoomSpace.section),
        ],
        if (widget.showCompany && widget.existing == null)
          DropdownButtonFormField<String>(
            key: ValueKey('party-company-$_companyCode'),
            initialValue:
                tradingVerticals.any((company) => company.code == _companyCode)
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
                    setState(() => _companyCode = value);
                  },
          ),
        if (_errors['form'] != null) FieldErrorText(_errors['form']),
        LabeledField(
          fieldKey: _key('party_name'),
          error: _errors['party_name'],
          child: TextField(
            key: const Key('new-party-name'),
            controller: _name,
            enabled: !_busy,
            decoration: labeledDecoration(
              'Organization name',
              error: _errors['party_name'],
            ),
          ),
        ),
        LabeledField(
          fieldKey: _key('email'),
          error: _errors['email'],
          child: TextField(
            key: const Key('party-email'),
            controller: _email,
            enabled: !_busy,
            keyboardType: TextInputType.emailAddress,
            decoration: labeledDecoration('Email', error: _errors['email']),
          ),
        ),
        LabeledField(
          fieldKey: _key('phone'),
          error: _errors['phone'],
          child: TextField(
            controller: _phone,
            enabled: !_busy,
            decoration: labeledDecoration('Phone', error: _errors['phone']),
          ),
        ),
        LabeledField(
          fieldKey: _key('website'),
          error: _errors['website'],
          child: TextField(
            key: const Key('party-website'),
            controller: _website,
            enabled: !_busy,
            decoration: labeledDecoration(
              'Website',
              error: _errors['website'],
              helper: 'Optional. Example: zoomrealestate.com',
            ),
          ),
        ),
        LabeledField(
          fieldKey: _key('social_media'),
          error: _errors['social_media'],
          child: TextField(
            key: const Key('party-social'),
            controller: _social,
            enabled: !_busy,
            decoration: labeledDecoration(
              'Social media',
              error: _errors['social_media'],
              helper:
                  'Optional. Instagram, LinkedIn, Facebook, or another page.',
            ),
          ),
        ),
        LabeledField(
          fieldKey: _key('tax_identifier'),
          error: _errors['tax_identifier'],
          child: TextField(
            controller: _tax,
            enabled: !_busy,
            decoration: labeledDecoration(
              'Tax identifier',
              error: _errors['tax_identifier'],
            ),
          ),
        ),
        FieldErrorText(_errors['party_role']),
        if (!widget.lockCustomer)
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Customer'),
            value: _customer,
            onChanged: _busy
                ? null
                : (value) => setState(() => _customer = value ?? false),
          ),
        if (!widget.lockSupplier)
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(widget.lockCustomer ? 'Also a supplier' : 'Supplier'),
            value: _supplier,
            onChanged: _busy
                ? null
                : (value) => setState(() => _supplier = value ?? false),
          ),
        if (widget.lockCustomer && !widget.lockSupplier)
          const SizedBox.shrink(),
        if (_customer) ...[
          LabeledField(
            fieldKey: _key('credit_limit'),
            error: _errors['credit_limit'],
            child: TextField(
              key: const Key('party-credit-limit'),
              controller: _creditLimit,
              inputFormatters: amountInputFormatters,
              enabled: !_busy,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              decoration: labeledDecoration(
                'Credit limit',
                error: _errors['credit_limit'],
                helper: 'Optional. Leave blank when this customer has no credit limit. This is not the amount owed.',
              ),
            ),
          ),
        ],
        const SizedBox(height: ZoomSpace.section),
        const Text('Billing address', style: ZoomType.sectionTitle),
        const SizedBox(height: ZoomSpace.button),
        if (legacy.isNotEmpty && !_structuredBilling)
          Padding(
            padding: const EdgeInsets.only(bottom: ZoomSpace.button),
            child: Text(
              'Recorded billing address: $legacy',
              style: ZoomType.body,
            ),
          ),
        PartyAddressEditor(
          prefix: 'billing',
          fields: _billing,
          errors: _errors,
          enabled: !_busy,
        ),
        const SizedBox(height: ZoomSpace.button),
        const Text(
          'Issued invoices and bills keep the address saved on them.',
          style: ZoomType.muted,
        ),
        const SizedBox(height: ZoomSpace.section),
        const Text('Shipping address', style: ZoomType.sectionTitle),
        const SizedBox(height: ZoomSpace.button),
        CheckboxListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Same as billing address'),
          value: _sameShipping,
          onChanged: _busy
              ? null
              : (value) => setState(() => _sameShipping = value ?? false),
        ),
        if (!_sameShipping)
          PartyAddressEditor(
            prefix: 'shipping',
            fields: _shipping,
            errors: _errors,
            enabled: !_busy,
          ),
        const SizedBox(height: ZoomSpace.button),
        const Text(
          'Leave shipping blank when there is no separate shipping address. A shipping address does not add a charge.',
          style: ZoomType.muted,
        ),
        if (widget.existing != null)
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Active'),
            value: _active,
            onChanged: _busy
                ? null
                : (value) => setState(() => _active = value ?? false),
          ),
        if (widget.showButtons) ...[
          const SizedBox(height: ZoomSpace.section),
          ZoomButtonRow(
            expand: true,
            children: [
              ZoomQuietButton(
                label: 'Close',
                onPressed: _busy ? null : widget.onCancel,
              ),
              ZoomPrimaryButton(
                label: widget.saveLabel,
                onPressed: _busy ? null : submit,
              ),
            ],
          ),
        ],
      ],
    );
  }
}
