import 'package:flutter/material.dart';

import 'ledger_api.dart';
import 'party_form.dart';
import 'record_removal.dart';
import 'sales_api.dart';
import 'ui/zoom_control_panel.dart';
import 'ui/zoom_list_view.dart';
import 'zoom_design.dart';

/// Directory of existing customers. The id is the customer id used on invoices.
class ContactsScreen extends StatefulWidget {
  const ContactsScreen({
    required this.ledger,
    required this.sales,
    required this.token,
    required this.companyId,
    required this.role,
    this.initialContactId,
    this.onOpenInvoice,
    super.key,
  });

  final LedgerApi ledger;
  final SalesApi sales;
  final String token;
  final String companyId;
  final String role;
  final String? initialContactId;
  final void Function(String organizationId)? onOpenInvoice;

  @override
  State<ContactsScreen> createState() => _ContactsScreenState();
}

class _ContactsScreenState extends State<ContactsScreen> {
  static const _pageSize = 25;

  final _search = TextEditingController();
  final _subject = TextEditingController();
  List<Map<String, dynamic>> _contacts = const [];
  List<Map<String, dynamic>> _registrations = const [];
  List<Map<String, dynamic>> _verticals = const [];
  var _registrationId = '';
  var _verticalId = '';
  var _archived = false;
  var _truncated = false;

  bool get _canRemove =>
      widget.role == 'company_administrator' || widget.role == 'accountant';
  Map<String, dynamic>? _selected;
  var _page = 0;
  var _loading = true;
  String? _error;
  String? _notice;

  bool get _canWrite =>
      widget.role == 'company_administrator' || widget.role == 'accountant';

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _search.dispose();
    _subject.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final directory = await widget.ledger.contacts(
        widget.token,
        widget.companyId,
        query: _search.text,
        registrationId: _registrationId.isEmpty ? null : _registrationId,
        verticalId: _verticalId.isEmpty ? null : _verticalId,
        archived: _archived,
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _contacts = _maps(directory['contacts']);
        _truncated = directory['truncated'] == true;
        _registrations = _maps(directory['registrations']);
        _verticals = _maps(directory['verticals']);
        final lastPage = _contacts.isEmpty
            ? 0
            : (_contacts.length - 1) ~/ _pageSize;
        if (_page > lastPage) {
          _page = lastPage;
        }
        _loading = false;
      });
      final requested = widget.initialContactId;
      if (requested != null &&
          _selected == null &&
          _contacts.any((row) => row['id'] == requested)) {
        await _open(requested);
      }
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

  Future<void> _open(String id) async {
    setState(() {
      _error = null;
      _notice = null;
    });
    try {
      final detail = await widget.ledger.contact(
        widget.token,
        widget.companyId,
        id,
      );
      if (!mounted) {
        return;
      }
      setState(() => _selected = detail);
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() => _error = error.message);
    }
  }

  Future<void> _create() async {
    final registrations = _registrations;
    final created = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (context) => _NewClientDialog(registrations: registrations),
    );
    if (created == null || !mounted) {
      return;
    }
    try {
      final saved = await widget.ledger.createOrganization(
        widget.token,
        widget.companyId,
        partyRequest(
          name: '${created['name']}',
          customer: true,
          supplier: false,
          phone: '${created['phone'] ?? ''}',
          email: '${created['email'] ?? ''}',
          website: '',
          social: '',
          tax: '${created['tax_identifier'] ?? ''}',
          billing: PartyAddressFields()..city.text = 'Manama',
          shipping: PartyAddressFields(),
          sameShipping: true,
          legacyBilling: 'Manama',
          owningRegistrationId: created['owning_registration_id'] as String?,
        ),
      );
      if (!mounted) {
        return;
      }
      setState(() => _notice = saved['ownership_notice'] as String?);
      await _load();
      await _open('${saved['id']}');
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() => _error = error.message);
    }
  }

  Future<void> _saveEnquiry() async {
    final selected = _selected;
    if (selected == null) {
      return;
    }
    final subject = _subject.text.trim();
    if (subject.isEmpty) {
      setState(() => _error = 'Enter a subject for the enquiry.');
      return;
    }
    try {
      final saved = await widget.ledger.createEnquiry(
        widget.token,
        widget.companyId,
        '${selected['id']}',
        {
          'subject': subject,
          'handling_registration_id': null,
          'vertical_id': _eventsVerticalId(),
        },
      );
      if (!mounted) {
        return;
      }
      _subject.clear();
      setState(() {
        _notice = saved['service_issue'] as String?;
      });
      await _open('${selected['id']}');
      await _reopenEnquiry('${saved['id']}');
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() => _error = error.message);
    }
  }

  String? _eventsVerticalId() {
    for (final vertical in _verticals) {
      final code = '${vertical['code'] ?? ''}'.toUpperCase();
      final name = '${vertical['name'] ?? ''}'.toLowerCase();
      if (code == 'EVN' || code == 'EVENTS' || name == 'events' || name == 'zoom events') {
        return '${vertical['id']}';
      }
    }
    return null;
  }

  Future<void> _reopenEnquiry(String id) async {
    final enquiry = await widget.ledger.enquiry(
      widget.token,
      widget.companyId,
      id,
    );
    if (!mounted) {
      return;
    }
    setState(() {
      _notice = [
        if (enquiry['handling_cr_label'] != null)
          'Handling CR: ${enquiry['handling_cr_label']}',
        if (enquiry['service_issue'] != null) '${enquiry['service_issue']}',
      ].join(' ');
    });
  }

  Future<void> _convert(Map<String, dynamic> enquiry) async {
    final owning = enquiry['owning_registration_id'];
    if (owning == null) {
      setState(() {
        _error =
            'This client has no owning Zoom CR. The draft invoice was not created.';
      });
      return;
    }
    final label = [
      enquiry['owning_cr_name'] ?? '',
      if (enquiry['owning_cr_number'] != null)
        '(${enquiry['owning_cr_number']})',
    ].join(' ').trim();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Owning Zoom CR'),
        content: Text(
          'The draft invoice uses $label. Events does not change this client.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            key: const Key('confirm-owning-cr'),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Create draft'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) {
      return;
    }
    try {
      final taxCodes = await widget.sales.taxCodes(
        widget.token,
        widget.companyId,
      );
      if (taxCodes.isEmpty) {
        setState(() => _error = 'Add a tax code before creating the draft.');
        return;
      }
      final draft = await widget.ledger.convertEnquiry(
        widget.token,
        widget.companyId,
        '${enquiry['id']}',
        {
          'confirm_registration_id': owning,
          'document_date': _today(),
          'due_date': _today(),
          'description': '${enquiry['subject'] ?? 'Enquiry'}',
          'idempotency_key': 'enquiry-${enquiry['id']}'.replaceAll('-', ''),
          'lines': [
            {
              'description': '${enquiry['subject'] ?? 'Enquiry'}',
              'quantity': '1.0000',
              'unit_price': '0.000',
              'tax_code_id': taxCodes.first['id'],
            },
          ],
        },
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _notice =
            'Draft invoice ${draft['invoice_id']} uses the owning CR ${draft['owning_cr_number'] ?? label}.';
      });
      await _open('${_selected!['id']}');
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() => _error = error.message);
    }
  }

  @override
  Widget build(BuildContext context) {
    final selected = _selected;
    final lastPage = _contacts.isEmpty
        ? 0
        : (_contacts.length - 1) ~/ _pageSize;
    final page = _page.clamp(0, lastPage);
    final visible = _contacts.skip(page * _pageSize).take(_pageSize).toList();
    final first = _contacts.isEmpty ? 0 : page * _pageSize + 1;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ZoomControlPanel(
          crumbs: const [ZoomCrumb('Contacts')],
          actions: [
            if (_canWrite)
              ZoomActionItem(
                key: const Key('new-contact'),
                label: 'New client',
                onPressed: _create,
              ),
          ],
          onRefresh: _load,
          refreshing: _loading,
          pager: ZoomPager(
            first: first,
            last: _contacts.isEmpty ? 0 : first + visible.length - 1,
            total: _contacts.length,
            onPrevious: page == 0 || _loading
                ? null
                : () => setState(() => _page = page - 1),
            onNext: page >= lastPage || _loading
                ? null
                : () => setState(() => _page = page + 1),
          ),
          search: ZoomSearchBar(
            text: _search.text,
            hint: 'Name, phone, or email',
            onSearch: (text) {
              _search.text = text;
              _page = 0;
              _load();
            },
          ),
        ),
        const SizedBox(height: ZoomSpace.field),
        Wrap(
          spacing: 12,
          runSpacing: 12,
          children: [
            SizedBox(
              width: 280,
              child: DropdownButtonFormField<String>(
                key: const Key('contact-cr-filter'),
                initialValue: _registrationId,
                decoration: const InputDecoration(labelText: 'Zoom CR'),
                items: [
                  const DropdownMenuItem(value: '', child: Text('All CRs')),
                  for (final registration in _registrations)
                    DropdownMenuItem(
                      value: '${registration['id']}',
                      child: Text(
                        '${registration['legal_name']} (${registration['cr_number']})',
                      ),
                    ),
                ],
                onChanged: (value) {
                  setState(() {
                    _registrationId = value ?? '';
                    _page = 0;
                  });
                  _load();
                },
              ),
            ),
            TextButton(
              key: const Key('contacts-archived'),
              onPressed: () {
                setState(() {
                  _archived = !_archived;
                  _page = 0;
                });
                _load();
              },
              child: Text(_archived ? 'Showing archived' : 'Archived'),
            ),
            SizedBox(
              width: 240,
              child: DropdownButtonFormField<String>(
                key: const Key('contact-vertical-filter'),
                initialValue: _verticalId,
                decoration: const InputDecoration(labelText: 'Vertical'),
                items: [
                  const DropdownMenuItem(value: '', child: Text('All verticals')),
                  for (final vertical in _verticals)
                    DropdownMenuItem(
                      value: '${vertical['id']}',
                      child: Text('${vertical['name']}'),
                    ),
                ],
                onChanged: (value) {
                  setState(() {
                    _verticalId = value ?? '';
                    _page = 0;
                  });
                  _load();
                },
              ),
            ),
          ],
        ),
        if (_error != null) ...[
          const SizedBox(height: ZoomSpace.field),
          Text(_error!, key: const Key('contacts-error'), style: ZoomType.muted),
        ],
        if (_notice != null) ...[
          const SizedBox(height: ZoomSpace.field),
          Text(_notice!, key: const Key('contacts-notice')),
        ],
        if (_truncated) ...[
          const SizedBox(height: ZoomSpace.field),
          Text(
            'Only the first ${_contacts.length} clients are listed. Search by name, phone, or email to find the others.',
            key: const Key('contacts-truncated'),
            style: ZoomType.muted,
          ),
        ],
        const SizedBox(height: ZoomSpace.section),
        ZoomListView<Map<String, dynamic>>(
          key: const Key('contacts-table'),
          columns: [
            ZoomColumn(
              id: 'name',
              label: 'Contact',
              text: (contact) => '${contact['name'] ?? ''}',
              width: 220,
              flex: 2,
            ),
            ZoomColumn(
              id: 'owning_cr',
              label: 'Owning CR',
              text: (contact) => contact['owning_cr_name'] == null
                  ? 'Not confirmed'
                  : '${contact['owning_cr_name']} (${contact['owning_cr_number']})',
              width: 280,
              flex: 2,
            ),
            ZoomColumn(
              id: 'activity',
              label: 'Activity',
              text: (contact) {
                final activity = '${contact['activity'] ?? ''}'.trim();
                return activity.isEmpty ? '—' : activity;
              },
              width: 180,
              flex: 1,
            ),
          ],
          rows: visible,
          rowKey: (contact) => '${contact['id']}',
          rowActions: _canRemove
              ? (contact) => [
                  ZoomRowAction(
                    label: contact['archived'] == true
                        ? 'Restore'
                        : 'Archive contact',
                    onSelected: () => confirmRecordRemoval(
                      context: context,
                      post: (path, body) => widget.sales.command(
                        widget.token,
                        widget.companyId,
                        path,
                        body,
                      ),
                      kind: 'organization',
                      ids: ['${contact['id']}'],
                      preferredAction:
                          contact['archived'] == true ? 'restore' : null,
                      onFinished: _load,
                    ),
                  ),
                ]
              : null,
          onOpen: (contact) => _open('${contact['id']}'),
          loading: _loading,
          empty: 'No contacts are visible for this search.',
          highlight: (contact) =>
              selected != null && selected['id'] == contact['id'],
        ),
        if (selected != null) ...[
          const SizedBox(height: ZoomSpace.section),
          Text('${selected['name']}', style: ZoomType.sectionTitle),
          Text('Client ID ${selected['id']}', key: const Key('contact-client-id')),
          Text(
            selected['owning_cr_name'] == null
                ? 'Owning Zoom CR is not confirmed.'
                : 'Owning Zoom CR: ${selected['owning_cr_name']} (${selected['owning_cr_number']})',
          ),
          const SizedBox(height: ZoomSpace.field),
          const Text('Invoices you can open'),
          for (final invoice in _maps(selected['invoices']))
            ListTile(
              title: Text(
                '${invoice['document_number'] ?? 'Draft'} · ${invoice['state']}',
              ),
              subtitle: Text('${invoice['invoice_date']}'),
              onTap: widget.onOpenInvoice == null
                  ? null
                  : () => widget.onOpenInvoice!('${selected['id']}'),
            ),
          const Text('Enquiries you can open'),
          for (final enquiry in _maps(selected['enquiries']))
            ListTile(
              key: Key('enquiry-${enquiry['id']}'),
              title: Text('${enquiry['subject']}'),
              subtitle: Text(
                'Handling CR: ${enquiry['handling_cr_label'] ?? 'Unassigned'}',
              ),
              trailing: enquiry['state'] == 'open' && _canWrite
                  ? TextButton(
                      onPressed: () => _convert(enquiry),
                      child: const Text('Convert'),
                    )
                  : null,
            ),
          if (_canWrite) ...[
            const SizedBox(height: ZoomSpace.field),
            TextField(
              key: const Key('enquiry-subject'),
              controller: _subject,
              decoration: const InputDecoration(
                labelText: 'Events enquiry subject',
              ),
            ),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                key: const Key('save-unassigned-enquiry'),
                onPressed: _saveEnquiry,
                child: const Text('Save enquiry with handling CR unassigned'),
              ),
            ),
          ],
          const Text(
            'Company balances and documents stay on the customer statement for the verticals you can open.',
            style: ZoomType.muted,
          ),
        ],
      ],
    );
  }
}

class _NewClientDialog extends StatefulWidget {
  const _NewClientDialog({required this.registrations});

  final List<Map<String, dynamic>> registrations;

  @override
  State<_NewClientDialog> createState() => _NewClientDialogState();
}

class _NewClientDialogState extends State<_NewClientDialog> {
  final _name = TextEditingController();
  final _phone = TextEditingController();
  final _email = TextEditingController();
  final _tax = TextEditingController();
  String? _registrationId;

  @override
  void dispose() {
    _name.dispose();
    _phone.dispose();
    _email.dispose();
    _tax.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('New client'),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              key: const Key('contact-name'),
              controller: _name,
              decoration: const InputDecoration(labelText: 'Name'),
            ),
            TextField(
              controller: _phone,
              decoration: const InputDecoration(labelText: 'Phone'),
            ),
            TextField(
              controller: _email,
              decoration: const InputDecoration(labelText: 'Email'),
            ),
            TextField(
              controller: _tax,
              decoration: const InputDecoration(labelText: 'Tax identifier'),
            ),
            DropdownButtonFormField<String>(
              key: const Key('contact-owning-cr'),
              initialValue: _registrationId,
              decoration: const InputDecoration(labelText: 'Owning Zoom CR'),
              items: [
                for (final registration in widget.registrations)
                  DropdownMenuItem(
                    value: '${registration['id']}',
                    child: Text(
                      '${registration['legal_name']} (${registration['cr_number']})',
                    ),
                  ),
              ],
              onChanged: (value) => setState(() => _registrationId = value),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(context, {
            'name': _name.text.trim(),
            'phone': _phone.text.trim(),
            'email': _email.text.trim(),
            'tax_identifier': _tax.text.trim(),
            'owning_registration_id': _registrationId,
          }),
          child: const Text('Save'),
        ),
      ],
    );
  }
}

List<Map<String, dynamic>> _maps(Object? value) {
  if (value is! List) {
    return const [];
  }
  return [
    for (final row in value)
      if (row is Map<String, dynamic>)
        row
      else if (row is Map)
        row.cast<String, dynamic>(),
  ];
}

String _today() {
  final now = DateTime.now();
  final month = now.month.toString().padLeft(2, '0');
  final day = now.day.toString().padLeft(2, '0');
  return '${now.year}-$month-$day';
}
