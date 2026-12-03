import 'package:flutter/material.dart';

import 'amount_input.dart';
import 'date_fields.dart';
import 'money.dart';
import 'ledger_api.dart';
import 'sales_api.dart';
import 'zoom_design.dart';

class CompanyChoice {
  const CompanyChoice(this.value, this.label);

  final String value;
  final String label;
}

const companyLegalForms = <CompanyChoice>[
  CompanyChoice('wll', 'With limited liability (W.L.L.)'),
  CompanyChoice('spc', 'Single person company (S.P.C.)'),
  CompanyChoice('bsc', 'Bahrain shareholding company (B.S.C.)'),
  CompanyChoice('bsc_closed', 'Bahrain shareholding company (closed)'),
  CompanyChoice('general_partnership', 'General partnership'),
  CompanyChoice('limited_partnership', 'Limited partnership'),
  CompanyChoice('individual', 'Individual establishment'),
  CompanyChoice('foreign_branch', 'Branch of a foreign company'),
  CompanyChoice('sijili', 'Virtual commercial registration (Sijili)'),
  CompanyChoice('holding', 'Holding company'),
];

const companyRegistrationStatuses = <CompanyChoice>[
  CompanyChoice('active', 'Active'),
  CompanyChoice('inactive', 'Inactive'),
  CompanyChoice('expired', 'Expired'),
  CompanyChoice('suspended', 'Suspended'),
  CompanyChoice('cancelled', 'Cancelled'),
  CompanyChoice('under_liquidation', 'Under liquidation'),
];

String companyChoiceLabel(List<CompanyChoice> choices, String value) {
  for (final choice in choices) {
    if (choice.value == value) {
      return choice.label;
    }
  }
  return value;
}

/// Commercial registration particulars for a company in Bahrain.
/// A saved date is the date on the certificate. It does not renew the CR.
class CompanyDetailsSection extends StatefulWidget {
  const CompanyDetailsSection({
    required this.sales,
    required this.token,
    required this.companyId,
    required this.canEdit,
    this.sample = false,
    super.key,
  });

  final SalesApi? sales;
  final String token;
  final String companyId;
  final bool canEdit;
  final bool sample;

  @override
  State<CompanyDetailsSection> createState() => CompanyDetailsSectionState();
}

class CompanyDetailsSectionState extends State<CompanyDetailsSection> {
  List<Map<String, dynamic>> _rows = const [];
  Map<String, dynamic>? _draft;
  String? _error;
  String? _notice;
  var _busy = false;

  @override
  void initState() {
    super.initState();
    if (!widget.sample) {
      _load();
    }
  }

  void startAdd() {
    if (!widget.canEdit || _busy) {
      return;
    }
    setState(() {
      _draft = const {};
      _error = null;
    });
  }

  Future<void> _load() async {
    final sales = widget.sales;
    if (sales == null) {
      return;
    }
    try {
      final body = await sales.get(
        widget.token,
        'companies/${widget.companyId}/registrations',
      );
      final rows = body['registrations'];
      if (!mounted) {
        return;
      }
      setState(() {
        _rows = [
          for (final row in rows is List ? rows : const [])
            if (row is Map<String, dynamic>) row,
        ];
        _error = null;
      });
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
    }
  }

  Future<void> _save(Map<String, Object?> body) async {
    if (widget.sample || widget.sales == null) {
      setState(() {
        _notice = 'Sample only. Company details were not saved.';
        _draft = null;
      });
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final id = '${_draft?['id'] ?? ''}'.trim();
      await widget.sales!.saveRegistration(
        widget.token,
        widget.companyId,
        body,
        id: id.isEmpty ? null : id,
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _draft = null;
        _busy = false;
        _notice =
            'Company details saved. This does not renew the registration on Sijilat.';
      });
      await _load();
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = error.message;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final draft = _draft;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text('Company details', style: ZoomType.sectionTitle),
        const SizedBox(height: 4),
        const Text(
          'A Bahrain commercial registration certificate shows the CR number, the establishment date, the expiry date, the legal form, the commercial name, and the legal representative. The licensed activity is added once it is approved. A virtual CR (Sijili) may have no office. The VAT account number is the 15-digit number from the National Bureau for Revenue, and it is not the CR number.',
          style: ZoomType.muted,
        ),
        if (!widget.canEdit) ...[
          const SizedBox(height: 4),
          const Text(
            'A company administrator can add or change these details.',
            style: ZoomType.muted,
          ),
        ],
        if (_notice != null) ...[
          const SizedBox(height: ZoomSpace.field),
          ZoomNotice(_notice!),
        ],
        if (_error != null) ...[
          const SizedBox(height: ZoomSpace.field),
          ZoomNotice(_error!, tone: ZoomTone.danger),
        ],
        const SizedBox(height: ZoomSpace.field),
        if (draft != null)
          _CompanyDetailsForm(
            initial: draft,
            busy: _busy,
            onCancel: _busy
                ? null
                : () => setState(() {
                    _draft = null;
                    _error = null;
                  }),
            onSave: _save,
          )
        else ...[
          if (widget.canEdit)
            Align(
              alignment: Alignment.centerLeft,
              child: ZoomPrimaryButton(
                key: const Key('add-company-details'),
                label: 'Add company details',
                onPressed: _busy ? null : startAdd,
              ),
            ),
          const SizedBox(height: ZoomSpace.field),
          if (_rows.isEmpty)
            const Text(
              'No commercial registration is saved yet.',
              style: ZoomType.body,
            )
          else
            for (final row in _rows) ...[
              _RegistrationSummary(
                row: row,
                canEdit: widget.canEdit,
                onEdit: () => setState(() {
                  _draft = row;
                  _error = null;
                }),
              ),
              const SizedBox(height: ZoomSpace.field),
            ],
        ],
      ],
    );
  }
}

class _RegistrationSummary extends StatelessWidget {
  const _RegistrationSummary({
    required this.row,
    required this.canEdit,
    required this.onEdit,
  });

  final Map<String, dynamic> row;
  final bool canEdit;
  final VoidCallback onEdit;

  @override
  Widget build(BuildContext context) {
    final issue = '${row['issue_date'] ?? ''}'.trim();
    final expiry = '${row['expiry_date'] ?? ''}'.trim();
    final form = companyChoiceLabel(
      companyLegalForms,
      '${row['legal_form'] ?? ''}',
    );
    return DecoratedBox(
      decoration: BoxDecoration(
        color: ZoomColors.surface,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: ZoomColors.line),
      ),
      child: Padding(
        padding: const EdgeInsets.all(ZoomSpace.page),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('${row['cr_number'] ?? ''}', style: ZoomType.sectionTitle),
            const SizedBox(height: 4),
            Text('${row['legal_name'] ?? ''}', style: ZoomType.body),
            if (form.isNotEmpty) Text(form, style: ZoomType.body),
            Text(
              'Issued ${issue.isEmpty ? 'not entered' : issue} · Expires ${expiry.isEmpty ? 'not entered' : expiry}',
              style: ZoomType.body,
            ),
            Text(
              companyChoiceLabel(
                companyRegistrationStatuses,
                '${row['status'] ?? 'active'}',
              ),
              style: ZoomType.muted,
            ),
            if (canEdit) ...[
              const SizedBox(height: ZoomSpace.field),
              ZoomOutlineButton(label: 'Edit company details', onPressed: onEdit),
            ],
          ],
        ),
      ),
    );
  }
}

class _CompanyDetailsForm extends StatefulWidget {
  const _CompanyDetailsForm({
    required this.initial,
    required this.busy,
    required this.onCancel,
    required this.onSave,
  });

  final Map<String, dynamic> initial;
  final bool busy;
  final VoidCallback? onCancel;
  final Future<void> Function(Map<String, Object?> body) onSave;

  @override
  State<_CompanyDetailsForm> createState() => _CompanyDetailsFormState();
}

class _CompanyDetailsFormState extends State<_CompanyDetailsForm> {
  late final TextEditingController _number = TextEditingController(
    text: _text('cr_number'),
  );
  late final TextEditingController _base = TextEditingController(
    text: _text('base_number'),
  );
  late final TextEditingController _branch = TextEditingController(
    text: _text('branch_code'),
  );
  late final TextEditingController _name = TextEditingController(
    text: _text('legal_name'),
  );
  late final TextEditingController _nameAr = TextEditingController(
    text: _text('name_ar'),
  );
  late final TextEditingController _activity = TextEditingController(
    text: _text('activity'),
  );
  late final TextEditingController _issue = TextEditingController(
    text: _text('issue_date'),
  );
  late final TextEditingController _expiry = TextEditingController(
    text: _text('expiry_date'),
  );
  late final TextEditingController _representative = TextEditingController(
    text: _text('legal_representative'),
  );
  late final TextEditingController _representativeNationality =
      TextEditingController(text: _text('representative_nationality'));
  late final TextEditingController _nationality = TextEditingController(
    text: _text('company_nationality'),
  );
  late final TextEditingController _signatory = TextEditingController(
    text: _text('authorized_signatory'),
  );
  late final TextEditingController _capital = TextEditingController(
    text: groupAmount(_text('capital_bhd')),
  );
  late final TextEditingController _address = TextEditingController(
    text: _text('commercial_address'),
  );
  late final TextEditingController _poBox = TextEditingController(
    text: _text('po_box'),
  );
  late final TextEditingController _phone = TextEditingController(
    text: _text('phone'),
  );
  late final TextEditingController _email = TextEditingController(
    text: _text('email'),
  );
  late final TextEditingController _vat = TextEditingController(
    text: _text('vat_account_number'),
  );
  late String _form = _known(companyLegalForms, _text('legal_form'));
  late String _status = _known(
    companyRegistrationStatuses,
    _text('status').isEmpty ? 'active' : _text('status'),
  );
  String? _error;
  var _saving = false;

  String _text(String key) => '${widget.initial[key] ?? ''}';

  String _known(List<CompanyChoice> choices, String value) {
    return choices.any((choice) => choice.value == value) ? value : '';
  }

  @override
  void dispose() {
    for (final controller in [
      _number,
      _base,
      _branch,
      _name,
      _nameAr,
      _activity,
      _issue,
      _expiry,
      _representative,
      _representativeNationality,
      _nationality,
      _signatory,
      _capital,
      _address,
      _poBox,
      _phone,
      _email,
      _vat,
    ]) {
      controller.dispose();
    }
    super.dispose();
  }

  String? _invalid() {
    final number = _number.text.trim();
    if (number.isEmpty) {
      return 'Enter the commercial registration number.';
    }
    if (number.contains(RegExp(r'\s'))) {
      return 'Keep the registration number without spaces.';
    }
    if (_name.text.trim().isEmpty) {
      return 'Enter the legal name in English.';
    }
    if (_form.isEmpty) {
      return 'Choose the legal form on the commercial registration.';
    }
    if (_representative.text.trim().isEmpty) {
      return 'Enter the legal representative named on the commercial registration.';
    }
    final issue = _issue.text.trim();
    final expiry = _expiry.text.trim();
    if (dateFromApi(issue) == null) {
      return 'Enter the issue date from the commercial registration.';
    }
    if (dateFromApi(expiry) == null) {
      return 'Enter the expiry date from the commercial registration.';
    }
    if (expiry.compareTo(issue) < 0) {
      return 'The expiry date is before the issue date.';
    }
    final String capital;
    try {
      capital = plainAmount(_capital.text);
    } on MoneyException catch (error) {
      return error.message;
    }
    if (capital.isNotEmpty &&
        !RegExp(r'^\d{1,15}(\.\d{1,3})?$').hasMatch(capital)) {
      return 'Enter capital in Bahraini dinars, with up to three decimal places.';
    }
    final email = _email.text.trim();
    if (email.isNotEmpty &&
        (email.contains(RegExp(r'\s')) ||
            !email.contains('@') ||
            email.startsWith('@') ||
            email.endsWith('@'))) {
      return 'Enter a valid email, or leave it blank.';
    }
    final vat = _vat.text.trim();
    if (vat.isNotEmpty && !RegExp(r'^\d{15}$').hasMatch(vat)) {
      return 'A Bahrain VAT account number is 15 digits. Leave it blank when the company is not registered for VAT.';
    }
    return null;
  }

  Future<void> _submit() async {
    final error = _invalid();
    if (error != null) {
      setState(() => _error = error);
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    await widget.onSave({
      'cr_number': _number.text.trim(),
      'base_number': _base.text.trim(),
      'branch_code': _branch.text.trim(),
      'legal_name': _name.text.trim(),
      'name_ar': _nameAr.text.trim(),
      'legal_form': _form,
      'activity': _activity.text.trim(),
      'status': _status.isEmpty ? 'active' : _status,
      'issue_date': _issue.text.trim(),
      'expiry_date': _expiry.text.trim(),
      'legal_representative': _representative.text.trim(),
      'representative_nationality': _representativeNationality.text.trim(),
      'company_nationality': _nationality.text.trim(),
      'authorized_signatory': _signatory.text.trim(),
      'capital_bhd': plainAmount(_capital.text),
      'commercial_address': _address.text.trim(),
      'po_box': _poBox.text.trim(),
      'phone': _phone.text.trim(),
      'email': _email.text.trim(),
      'vat_account_number': _vat.text.trim(),
    });
    if (mounted) {
      setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final locked = widget.busy || _saving;
    return ZoomFormCard(
      title: '${widget.initial['id'] ?? ''}'.isEmpty
          ? 'Add company details'
          : 'Company details',
      note:
          'Use the dates printed on the commercial registration. Saving this record does not renew it on Sijilat and does not register the company for VAT.',
      children: [
        if (_error != null) ZoomNotice(_error!, tone: ZoomTone.danger),
        TextField(
          controller: _number,
          enabled: !locked,
          decoration: const InputDecoration(
            labelText: 'Commercial registration number',
          ),
        ),
        TextField(
          controller: _base,
          enabled: !locked,
          decoration: const InputDecoration(
            labelText: 'CR base number',
            helperText: 'The number before the branch, such as 68542.',
          ),
        ),
        TextField(
          controller: _branch,
          enabled: !locked,
          decoration: const InputDecoration(
            labelText: 'Branch number',
            helperText: 'The branch suffix, such as 01.',
          ),
        ),
        TextField(
          controller: _name,
          enabled: !locked,
          decoration: const InputDecoration(labelText: 'Legal name (English)'),
        ),
        TextField(
          controller: _nameAr,
          enabled: !locked,
          decoration: const InputDecoration(labelText: 'Legal name (Arabic)'),
        ),
        DropdownButtonFormField<String>(
          initialValue: _form.isEmpty ? null : _form,
          isExpanded: true,
          decoration: const InputDecoration(labelText: 'Legal form'),
          items: [
            for (final choice in companyLegalForms)
              DropdownMenuItem(value: choice.value, child: Text(choice.label)),
          ],
          onChanged: locked
              ? null
              : (value) {
                  if (value != null) {
                    setState(() => _form = value);
                  }
                },
        ),
        TextField(
          controller: _nationality,
          enabled: !locked,
          decoration: const InputDecoration(labelText: 'Company nationality'),
        ),
        TextField(
          controller: _activity,
          enabled: !locked,
          decoration: const InputDecoration(
            labelText: 'Licensed activities',
            helperText: 'Leave blank until the activity licence is issued.',
          ),
        ),
        DropdownButtonFormField<String>(
          initialValue: _status.isEmpty ? 'active' : _status,
          isExpanded: true,
          decoration: const InputDecoration(labelText: 'Registration status'),
          items: [
            for (final choice in companyRegistrationStatuses)
              DropdownMenuItem(value: choice.value, child: Text(choice.label)),
          ],
          onChanged: locked
              ? null
              : (value) {
                  if (value != null) {
                    setState(() => _status = value);
                  }
                },
        ),
        AccountingDateField(
          controller: _issue,
          label: 'Issue date',
          enabled: !locked,
        ),
        AccountingDateField(
          controller: _expiry,
          label: 'Expiry date',
          enabled: !locked,
        ),
        TextField(
          controller: _representative,
          enabled: !locked,
          decoration: const InputDecoration(labelText: 'Legal representative'),
        ),
        TextField(
          controller: _representativeNationality,
          enabled: !locked,
          decoration: const InputDecoration(
            labelText: 'Representative nationality',
          ),
        ),
        TextField(
          controller: _signatory,
          enabled: !locked,
          decoration: const InputDecoration(labelText: 'Authorized signatory'),
        ),
        TextField(
          controller: _capital,
          inputFormatters: amountInputFormatters,
          enabled: !locked,
          decoration: const InputDecoration(
            labelText: 'Capital (BHD)',
            helperText: 'Leave blank when the certificate does not state capital.',
          ),
        ),
        TextField(
          controller: _address,
          enabled: !locked,
          decoration: const InputDecoration(
            labelText: 'Commercial address',
            helperText: 'Office, building, road, block, area, and governorate.',
          ),
        ),
        TextField(
          controller: _poBox,
          enabled: !locked,
          decoration: const InputDecoration(labelText: 'P.O. Box'),
        ),
        TextField(
          controller: _phone,
          enabled: !locked,
          decoration: const InputDecoration(labelText: 'Phone'),
        ),
        TextField(
          controller: _email,
          enabled: !locked,
          decoration: const InputDecoration(labelText: 'Email'),
        ),
        TextField(
          controller: _vat,
          enabled: !locked,
          decoration: const InputDecoration(
            labelText: 'VAT account number',
            helperText: '15 digits. Leave blank when the company is not VAT registered.',
          ),
        ),
        ZoomButtonRow(
          children: [
            ZoomPrimaryButton(
              label: 'Save company details',
              onPressed: locked ? null : _submit,
            ),
            ZoomOutlineButton(label: 'Cancel', onPressed: widget.onCancel),
          ],
        ),
      ],
    );
  }
}
