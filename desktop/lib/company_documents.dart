import 'package:flutter/material.dart';

import 'attachments_panel.dart';
import 'date_fields.dart';
import 'ledger_api.dart';
import 'local_files.dart';
import 'monthly_reminders.dart';
import 'sales_api.dart';
import 'shell/zoom_nav.dart';
import 'staff_centre.dart';
import 'ui/zoom_control_panel.dart';
import 'ui/zoom_list_view.dart';
import 'zoom_design.dart';

/// The five filing drawers. Existing document types stay on their records and
/// are grouped here. A new file uses the first type code that the company has.
const filingDrawers = <({String id, String label, List<String> codes})>[
  (id: 'agreements', label: 'Agreements & Leases', codes: ['agreement', 'premises_lease', 'lease_agreement', 'lease_registration']),
  (id: 'licences', label: 'CRs & Licences', codes: ['cr_certificate', 'cr_branch', 'activity_licence', 'municipality_approval', 'civil_defence']),
  (id: 'insurance', label: 'Company Insurance', codes: ['company_insurance']),
  (id: 'letters', label: 'Official Letters', codes: ['official_letter', 'board_resolution', 'signatory_record']),
  (id: 'other', label: 'Other', codes: ['company_other']),
];

String filingLabel(String code) {
  for (final drawer in filingDrawers) {
    if (drawer.codes.contains(code)) {
      return drawer.label;
    }
  }
  return 'Other';
}

String? filingIdForCode(String code) {
  for (final drawer in filingDrawers) {
    if (drawer.codes.contains(code)) {
      return drawer.id;
    }
  }
  return 'other';
}

/// Company files: title, company, category, and a file. Dates are optional.
class CompanyDocuments extends StatefulWidget {
  const CompanyDocuments({
    required this.sales,
    required this.token,
    required this.companyId,
    required this.companyName,
    required this.role,
    this.initialDocumentId,
    super.key,
  });

  final SalesApi sales;
  final String token;
  final String companyId;
  final String companyName;
  final String role;
  final String? initialDocumentId;

  @override
  State<CompanyDocuments> createState() => _CompanyDocumentsState();
}

class _CompanyDocumentsState extends State<CompanyDocuments> {
  List<Map<String, dynamic>> _rows = const [];
  List<Map<String, dynamic>> _types = const [];
  List<Map<String, dynamic>> _registrations = const [];
  Map<String, dynamic>? _open;
  var _busy = false;
  var _form = false;
  var _renewal = false;
  String? _error;
  String? _notice;
  var _search = '';
  var _drawer = '';
  var _registration = '';
  var _expiryFilter = '';
  final _searchBox = TextEditingController();

  bool get _canEdit => widget.role == 'company_administrator';
  bool get _canDownload =>
      widget.role == 'company_administrator' || widget.role == 'accountant';

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(CompanyDocuments oldWidget) {
    super.didUpdateWidget(oldWidget);
    final id = widget.initialDocumentId;
    if (id != null && id.isNotEmpty && id != oldWidget.initialDocumentId) {
      _openById(id);
    }
  }

  @override
  void dispose() {
    _searchBox.dispose();
    super.dispose();
  }

  List<Map<String, dynamic>> _maps(Object? value) => [
    for (final row in value is List ? value : const [])
      if (row is Map<String, dynamic>) row,
  ];

  Future<void> _load() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final query = <String, String>{
        'view': 'company',
        'limit': '100',
        if (_search.isNotEmpty) 'search': _search,
      };
      final suffix = '?${Uri(queryParameters: query).query}';
      final docs = await widget.sales.get(
        widget.token,
        'companies/${widget.companyId}/record-documents$suffix',
      );
      final types = await widget.sales.get(
        widget.token,
        'companies/${widget.companyId}/asset-document-types',
      );
      Map<String, dynamic> regs = const {};
      try {
        regs = await widget.sales.get(
          widget.token,
          'companies/${widget.companyId}/registrations',
        );
      } on LedgerException {
        regs = const {};
      }
      if (!mounted) {
        return;
      }
      setState(() {
        _rows = _maps(docs['documents']);
        _types = _maps(types['types']);
        _registrations = _maps(regs['registrations']);
        _busy = false;
      });
      final id = widget.initialDocumentId;
      if (id != null && id.isNotEmpty && _open == null && !_form) {
        await _openById(id);
      }
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = error.message;
        });
      }
    }
  }

  Future<void> _openById(String id) async {
    try {
      final document = await widget.sales.get(
        widget.token,
        'companies/${widget.companyId}/asset-documents/$id',
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _open = document;
        _form = false;
        _error = null;
      });
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
    }
  }

  Future<void> _confirm() async {
    final open = _open;
    final id = open?['id'];
    final version = open?['version'];
    if (id is! String || version is! num) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.sales.command(
        widget.token,
        widget.companyId,
        'asset-documents/$id/review',
        {'decision': 'confirm', 'version': version.round()},
      );
      if (!mounted) {
        return;
      }
      setState(() => _notice = 'Dates confirmed. Reminders use these dates.');
      await _openById(id);
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  List<Map<String, dynamic>> get _visible {
    return [
      for (final row in _rows)
        if (_matches(row)) row,
    ];
  }

  bool _matches(Map<String, dynamic> row) {
    final code = '${row['document_type'] ?? ''}';
    if (_drawer.isNotEmpty && filingIdForCode(code) != _drawer) {
      return false;
    }
    if (_registration.isNotEmpty && '${row['registration_id'] ?? ''}' != _registration) {
      return false;
    }
    final days = row['days_remaining'];
    final dated = '${row['expiry_state'] ?? ''}' == 'dated' && days is num;
    if (_expiryFilter == 'expiring') {
      return dated && days >= 0 && days <= 14;
    }
    if (_expiryFilter == 'expired') {
      return dated && days < 0;
    }
    if (_expiryFilter == 'none') {
      return !dated;
    }
    return true;
  }

  void _startNew() {
    setState(() {
      _open = {'expiry_state': 'not_applicable'};
      _form = true;
      _renewal = false;
      _error = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final open = _open;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ZoomControlPanel(
          crumbs: const [
            ZoomCrumb('Documents'),
            ZoomCrumb('Company Documents'),
          ],
          onRefresh: _busy ? null : _load,
          refreshing: _busy,
          primaryLabel: _canEdit && open == null ? 'Upload Document' : null,
          primaryKey: const Key('upload-document'),
          onPrimary: _canEdit && open == null ? _startNew : null,
          search: open == null
              ? ZoomSearchBar(
                  text: _searchBox.text,
                  hint: 'Search title, reference, or counterparty',
                  onSearch: (value) {
                    _search = value.trim();
                    _searchBox.text = _search;
                    _load();
                  },
                )
              : null,
        ),
        const SizedBox(height: ZoomSpace.section),
        if (_notice != null) ...[
          ZoomNotice(_notice!),
          const SizedBox(height: ZoomSpace.field),
        ],
        if (_error != null) ...[
          ZoomNotice(_error!, tone: ZoomTone.danger),
          const SizedBox(height: ZoomSpace.field),
        ],
        if (open != null && _form)
          _FilingForm(
            key: ValueKey('${open['id'] ?? 'new'}-$_renewal'),
            document: open,
            types: _types,
            registrations: _registrations,
            companyName: widget.companyName,
            renewal: _renewal,
            sales: widget.sales,
            token: widget.token,
            companyId: widget.companyId,
            onCancel: () => setState(() {
              _form = false;
              if ('${open['id'] ?? ''}'.isEmpty) {
                _open = null;
              }
            }),
            onSaved: (message) {
              setState(() {
                _notice = message;
                _form = false;
                _open = null;
                _renewal = false;
              });
              _load();
            },
          )
        else if (open != null)
          _FilingDetail(
            document: open,
            companyName: widget.companyName,
            canEdit: _canEdit,
            canDownload: _canDownload,
            sales: widget.sales,
            token: widget.token,
            companyId: widget.companyId,
            onClose: () => setState(() => _open = null),
            onEdit: () => setState(() {
              _form = true;
              _renewal = false;
            }),
            onRenew: () => setState(() {
              _form = true;
              _renewal = true;
            }),
            onConfirm: _confirm,
          )
        else ...[
          Wrap(
            spacing: ZoomSpace.button,
            runSpacing: ZoomSpace.button,
            crossAxisAlignment: WrapCrossAlignment.end,
            children: [
              _filter('Category', _drawer, {
                '': 'Every category',
                for (final drawer in filingDrawers) drawer.id: drawer.label,
              }, (value) => _drawer = value),
              _filter('Company / CR', _registration, {
                '': 'Every CR',
                for (final row in _registrations)
                  '${row['id']}': '${row['cr_number'] ?? ''} ${row['legal_name'] ?? ''}'.trim(),
              }, (value) => _registration = value),
              _filter('Expiry', _expiryFilter, const {
                '': 'Any expiry',
                'expiring': 'Expiring within 14 days',
                'expired': 'Expired',
                'none': 'No expiry date',
              }, (value) => _expiryFilter = value),
            ],
          ),
          const SizedBox(height: ZoomSpace.field),
          ZoomListView<Map<String, dynamic>>(
            columns: [
              ZoomColumn(
                id: 'title',
                label: 'Title',
                width: 200,
                flex: 2,
                text: (row) => '${row['title'] ?? row['type_name'] ?? ''}',
              ),
              ZoomColumn(
                id: 'category',
                label: 'Category',
                width: 160,
                text: (row) => filingLabel('${row['document_type'] ?? ''}'),
              ),
              ZoomColumn(
                id: 'company',
                label: 'Company / CR',
                width: 180,
                text: (row) {
                  final cr = '${row['registration_label'] ?? ''}'.trim();
                  return cr.isEmpty ? widget.companyName : cr;
                },
              ),
              ZoomColumn(
                id: 'expiry',
                label: 'Expiry',
                width: 170,
                text: (row) => expiryLabel(row),
                build: (row) => ExpiryTag(
                  state: '${row['expiry_state'] ?? ''}',
                  days: row['days_remaining'] is num ? (row['days_remaining'] as num).round() : null,
                  date: '${row['expiry_date'] ?? ''}',
                  confirmed: '${row['review_state'] ?? ''}' == 'confirmed',
                ),
              ),
              ZoomColumn(
                id: 'status',
                label: 'Status',
                width: 130,
                text: (row) => '${row['review_state'] ?? ''}' == 'confirmed'
                    ? 'Confirmed'
                    : 'Needs review',
              ),
            ],
            rows: _visible,
            rowKey: (row) => '${row['id']}',
            loading: _busy && _rows.isEmpty,
            empty: 'No company documents in this view.',
            onOpen: (row) => _openById('${row['id']}'),
          ),
        ],
      ],
    );
  }

  Widget _filter(
    String label,
    String selected,
    Map<String, String> options,
    ValueChanged<String> onChanged,
  ) {
    return SizedBox(
      width: 240,
      child: DropdownButtonFormField<String>(
        key: ValueKey('$label-$selected-${options.length}'),
        initialValue: options.containsKey(selected) ? selected : '',
        isExpanded: true,
        decoration: InputDecoration(labelText: label),
        items: [
          for (final entry in options.entries)
            DropdownMenuItem(value: entry.key, child: Text(entry.value)),
        ],
        onChanged: (value) {
          if (value != null) {
            setState(() => onChanged(value));
          }
        },
      ),
    );
  }
}

class _FilingForm extends StatefulWidget {
  const _FilingForm({
    required this.document,
    required this.types,
    required this.registrations,
    required this.companyName,
    required this.renewal,
    required this.sales,
    required this.token,
    required this.companyId,
    required this.onCancel,
    required this.onSaved,
    super.key,
  });

  final Map<String, dynamic> document;
  final List<Map<String, dynamic>> types;
  final List<Map<String, dynamic>> registrations;
  final String companyName;
  final bool renewal;
  final SalesApi sales;
  final String token;
  final String companyId;
  final VoidCallback onCancel;
  final ValueChanged<String> onSaved;

  @override
  State<_FilingForm> createState() => _FilingFormState();
}

class _FilingFormState extends State<_FilingForm> {
  late final TextEditingController _title = TextEditingController(
    text: '${widget.document['title'] ?? ''}',
  );
  late final TextEditingController _reference = TextEditingController(
    text: '${widget.document['reference_number'] ?? ''}',
  );
  late final TextEditingController _counterparty = TextEditingController(
    text: '${widget.document['issuer_name'] ?? ''}',
  );
  late final TextEditingController _expiry = TextEditingController(
    text: '${widget.document['expiry_date'] ?? ''}',
  );
  late final TextEditingController _notice = TextEditingController(
    text: '${widget.document['notice_deadline'] ?? ''}',
  );
  late final TextEditingController _notes = TextEditingController(
    text: '${widget.document['notes'] ?? ''}',
  );
  late String _drawer = () {
    final code = '${widget.document['document_type'] ?? ''}';
    if (code.isEmpty) {
      return 'agreements';
    }
    return filingIdForCode(code) ?? 'other';
  }();
  late String _registration = '${widget.document['registration_id'] ?? ''}';
  PickedLocalFile? _file;
  var _busy = false;
  String? _error;

  bool get _creating {
    final id = widget.document['id'];
    return widget.renewal || id is! String || id.isEmpty;
  }

  @override
  void dispose() {
    _title.dispose();
    _reference.dispose();
    _counterparty.dispose();
    _expiry.dispose();
    _notice.dispose();
    _notes.dispose();
    super.dispose();
  }

  String? _typeId() {
    final drawer = filingDrawers.where((item) => item.id == _drawer);
    final codes = drawer.isEmpty ? const ['company_other'] : drawer.first.codes;
    for (final code in codes) {
      for (final type in widget.types) {
        if ('${type['code']}' == code && type['active'] != false) {
          return '${type['id']}';
        }
      }
    }
    for (final type in widget.types) {
      if ('${type['applies_to']}' == 'company' && type['active'] != false) {
        return '${type['id']}';
      }
    }
    return null;
  }

  Future<void> _pick() async {
    final picked = await pickAttachment();
    if (picked != null && mounted) {
      setState(() => _file = picked);
    }
  }

  Future<void> _save() async {
    final title = _title.text.trim();
    if (title.isEmpty) {
      setState(() => _error = 'Enter a title.');
      return;
    }
    final typeId = _typeId();
    if (typeId == null) {
      setState(() => _error = 'This company has no document type for that category.');
      return;
    }
    if (_creating && _file == null) {
      setState(() => _error = 'Choose the file to file.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final expiry = _expiry.text.trim();
    final existing = widget.document['id'];
    final body = <String, Object?>{
      'document_type_id': typeId,
      'title': title,
      'reference_number': _reference.text.trim(),
      'issuer_name': _counterparty.text.trim(),
      'expiry_date': expiry,
      'expiry_state': expiry.isEmpty ? 'not_applicable' : 'dated',
      'no_expiry': false,
      if (expiry.isEmpty) 'exception_reason': 'No expiry date applies to this file.',
      'notice_deadline': _drawer == 'agreements' ? _notice.text.trim() : '',
      'notes': _notes.text.trim(),
      if (_registration.isNotEmpty) 'registration_id': _registration,
      if (widget.renewal && existing is String) 'predecessor_id': existing,
    };
    try {
      final saved = await widget.sales.saveDocument(
        widget.token,
        widget.companyId,
        'asset-documents',
        body,
        id: _creating ? null : (existing is String ? existing : null),
        version: widget.document['version'] is num
            ? (widget.document['version'] as num).round()
            : null,
      );
      final id = '${saved['id'] ?? existing ?? ''}';
      final file = _file;
      if (file != null && id.isNotEmpty) {
        await widget.sales.uploadAttachment(
          widget.token,
          widget.companyId,
          sourceKind: 'asset-documents',
          sourceId: id,
          fileName: file.name,
          bytes: file.bytes,
          contentType: _contentType(file.name),
          category: 'supporting',
          description: title,
        );
      }
      widget.onSaved(
        widget.renewal
            ? 'Renewal filed for review. The current file stays in force until this one is confirmed.'
            : 'Document filed. This does not send it to a government office.',
      );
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
    return ZoomFormCard(
      title: widget.renewal
          ? 'Upload renewal'
          : _creating
          ? 'Upload Document'
          : 'Edit details',
      note: 'The active company is already selected. A signed file can be saved without an expiry or a notice date.',
      children: [
        if (_error != null) ZoomNotice(_error!, tone: ZoomTone.danger),
        TextField(
          key: const Key('company-document-title'),
          controller: _title,
          decoration: const InputDecoration(labelText: 'Title'),
        ),
        InputDecorator(
          decoration: const InputDecoration(labelText: 'Zoom company'),
          child: Text(widget.companyName),
        ),
        DropdownButtonFormField<String>(
          key: ValueKey('company-document-category-$_drawer'),
          initialValue: _drawer,
          isExpanded: true,
          decoration: const InputDecoration(labelText: 'Category'),
          items: [
            for (final drawer in filingDrawers)
              DropdownMenuItem(value: drawer.id, child: Text(drawer.label)),
          ],
          onChanged: _busy
              ? null
              : (value) {
                  if (value != null) {
                    setState(() => _drawer = value);
                  }
                },
        ),
        DropdownButtonFormField<String>(
          key: ValueKey('company-document-cr-$_registration'),
          initialValue: widget.registrations.any((row) => '${row['id']}' == _registration)
              ? _registration
              : '',
          isExpanded: true,
          decoration: const InputDecoration(labelText: 'Commercial registration'),
          items: [
            const DropdownMenuItem(value: '', child: Text('Whole company')),
            for (final row in widget.registrations)
              DropdownMenuItem(
                value: '${row['id']}',
                child: Text(
                  '${row['cr_number'] ?? ''} ${row['legal_name'] ?? ''}'.trim(),
                ),
              ),
          ],
          onChanged: _busy
              ? null
              : (value) {
                  if (value != null) {
                    setState(() => _registration = value);
                  }
                },
        ),
        TextField(
          controller: _reference,
          decoration: const InputDecoration(labelText: 'Reference'),
        ),
        TextField(
          controller: _counterparty,
          decoration: const InputDecoration(labelText: 'Counterparty'),
        ),
        AccountingDateField(controller: _expiry, label: 'Expiry date'),
        if (_drawer == 'agreements')
          AccountingDateField(controller: _notice, label: 'Notice deadline'),
        TextField(
          controller: _notes,
          decoration: const InputDecoration(labelText: 'Notes'),
        ),
        Row(
          children: [
            ZoomOutlineButton(
              key: const Key('company-document-file'),
              label: _file == null ? 'Choose file' : _file!.name,
              onPressed: _busy ? null : _pick,
            ),
          ],
        ),
        ZoomButtonRow(
          children: [
            ZoomPrimaryButton(
              key: const Key('company-document-save'),
              label: widget.renewal ? 'Upload renewal' : 'Save',
              onPressed: _busy ? null : _save,
            ),
            ZoomQuietButton(label: 'Cancel', onPressed: _busy ? null : widget.onCancel),
          ],
        ),
      ],
    );
  }
}

class _FilingDetail extends StatelessWidget {
  const _FilingDetail({
    required this.document,
    required this.companyName,
    required this.canEdit,
    required this.canDownload,
    required this.sales,
    required this.token,
    required this.companyId,
    required this.onClose,
    required this.onEdit,
    required this.onRenew,
    required this.onConfirm,
  });

  final Map<String, dynamic> document;
  final String companyName;
  final bool canEdit;
  final bool canDownload;
  final SalesApi sales;
  final String token;
  final String companyId;
  final VoidCallback onClose;
  final VoidCallback onEdit;
  final VoidCallback onRenew;
  final VoidCallback onConfirm;

  @override
  Widget build(BuildContext context) {
    final id = '${document['id'] ?? ''}';
    final history = [
      for (final row in document['history'] is List ? document['history'] as List : const [])
        if (row is Map<String, dynamic>) row,
    ];
    final title = '${document['title'] ?? document['document_type'] ?? 'Document'}';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(title, style: ZoomType.sectionTitle),
        const SizedBox(height: ZoomSpace.field),
        Text(filingLabel('${document['document_type'] ?? ''}')),
        Text(companyName),
        if ('${document['notice_deadline'] ?? ''}'.isNotEmpty)
          Text('Notice deadline ${document['notice_deadline']}'),
        const SizedBox(height: ZoomSpace.field),
        ExpiryTag(
          state: '${document['expiry_state'] ?? ''}',
          days: document['days_remaining'] is num
              ? (document['days_remaining'] as num).round()
              : null,
          date: '${document['expiry_date'] ?? ''}',
          confirmed: '${document['review_state'] ?? ''}' == 'confirmed',
        ),
        const SizedBox(height: ZoomSpace.section),
        ZoomButtonRow(
          children: [
            if (canDownload)
              ZoomOutlineButton(
                label: 'Download',
                onPressed: () => _download(context),
              ),
            if (canEdit && '${document['review_state'] ?? ''}' != 'confirmed')
              ZoomOutlineButton(
                key: const Key('company-document-confirm'),
                label: 'Confirm dates',
                onPressed: onConfirm,
              ),
            if (canEdit) ZoomOutlineButton(label: 'Edit details', onPressed: onEdit),
            if (canEdit) ZoomOutlineButton(label: 'Upload renewal', onPressed: onRenew),
            ZoomQuietButton(label: 'Back', onPressed: onClose),
          ],
        ),
        if (id.isNotEmpty) ...[
          const SizedBox(height: ZoomSpace.section),
          AttachmentsPanel(
            sales: sales,
            token: token,
            companyId: companyId,
            sourceKind: 'asset-documents',
            sourceId: id,
            canWrite: canEdit,
            canManage: canEdit,
          ),
        ],
        if (history.isNotEmpty) ...[
          const SizedBox(height: ZoomSpace.section),
          const Text('Version history', style: ZoomType.sectionTitle),
          const SizedBox(height: ZoomSpace.field),
          for (final row in history)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Text(
                '${row['document_type'] ?? row['type_name'] ?? 'Version'} · ${expiryLabel(row)} · ${row['review_state'] ?? ''}',
              ),
            ),
        ],
      ],
    );
  }

  Future<void> _download(BuildContext context) async {
    final id = document['id'];
    if (id is! String) {
      return;
    }
    final files = await sales.attachments(token, companyId, 'asset-documents', id);
    if (files.isEmpty) {
      return;
    }
    final file = files.first;
    final bytes = await sales.attachmentBytes(
      token,
      companyId,
      '${file['id']}',
      inline: false,
    );
    await saveToDownloads('${file['file_name'] ?? 'document'}', bytes);
  }
}

class DocumentReminders extends StatefulWidget {
  const DocumentReminders({
    required this.sales,
    required this.token,
    required this.companyId,
    required this.role,
    super.key,
  });

  final SalesApi sales;
  final String token;
  final String companyId;
  final String role;

  @override
  State<DocumentReminders> createState() => _DocumentRemindersState();
}

class _DocumentRemindersState extends State<DocumentReminders> {
  List<Map<String, dynamic>> _rows = const [];
  var _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final body = await widget.sales.get(
        widget.token,
        'companies/${widget.companyId}/obligations',
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _rows = [
          for (final row in body['obligations'] is List ? body['obligations'] as List : const [])
            if (row is Map<String, dynamic> &&
                (row['reminder_role'] == 'expiry' || row['reminder_role'] == 'notice'))
              row,
        ];
        _busy = false;
      });
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = error.message;
        });
      }
    }
  }

  void _open(Map<String, dynamic> row) {
    final destination = reminderDestination(row);
    final nav = ZoomNav.maybeOf(context);
    if (nav == null || !destination.startsWith('document:')) {
      return;
    }
    final parts = destination.split(':');
    if (parts.length < 3) {
      return;
    }
    if (parts[1] == 'staff') {
      nav.open(
        'staff',
        ZoomOpenArgs(
          recordId: parts[2],
          filters: {'document': parts.length > 3 ? parts[3] : ''},
        ),
      );
    } else if (parts[1] == 'company') {
      nav.open('documents', ZoomOpenArgs(filters: {'document': parts[2]}));
    } else {
      nav.open(
        'fleet-documents',
        ZoomOpenArgs(
          recordId: parts.length > 2 ? parts[2] : null,
          filters: {'document': parts.length > 3 ? parts[3] : ''},
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ZoomControlPanel(
          crumbs: const [ZoomCrumb('Documents'), ZoomCrumb('Reminders')],
          onRefresh: _busy ? null : _load,
          refreshing: _busy,
        ),
        const SizedBox(height: ZoomSpace.section),
        const Text(
          'Orange is 14 to 8 days. Red is 7 days or less, including today and overdue. A notice deadline and an end date are separate reminders for the same file.',
          style: ZoomType.muted,
        ),
        const SizedBox(height: ZoomSpace.field),
        if (_error != null) ZoomNotice(_error!, tone: ZoomTone.danger),
        ZoomListView<Map<String, dynamic>>(
          columns: [
            ZoomColumn(
              id: 'title',
              label: 'Reminder',
              width: 240,
              flex: 2,
              text: (row) => '${row['title'] ?? ''}',
            ),
            ZoomColumn(
              id: 'area',
              label: 'Area',
              width: 110,
              text: (row) => '${row['area'] ?? ''}',
            ),
            ZoomColumn(
              id: 'due',
              label: 'Date',
              width: 120,
              text: (row) => '${row['next_due'] ?? ''}',
            ),
            ZoomColumn(
              id: 'status',
              label: 'Status',
              width: 180,
              text: (row) => '${row['expiry_label'] ?? ''}',
              build: (row) => ExpiryTag(
                state: 'dated',
                days: row['days_remaining'] is num
                    ? (row['days_remaining'] as num).round()
                    : null,
                date: '${row['next_due'] ?? ''}',
                confirmed: '${row['expiry_label'] ?? ''}' != 'Expiry needs review',
              ),
            ),
          ],
          rows: _rows,
          rowKey: (row) => '${row['id']}',
          loading: _busy && _rows.isEmpty,
          empty: 'No document reminders are due.',
          onOpen: _open,
        ),
      ],
    );
  }
}

String _contentType(String name) {
  final lower = name.toLowerCase();
  if (lower.endsWith('.pdf')) {
    return 'application/pdf';
  }
  if (lower.endsWith('.png')) {
    return 'image/png';
  }
  if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) {
    return 'image/jpeg';
  }
  return 'application/octet-stream';
}
