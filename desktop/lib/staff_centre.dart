import 'package:flutter/material.dart';

import 'attachments_panel.dart';
import 'company_details.dart';
import 'date_fields.dart';
import 'ledger_api.dart';
import 'local_files.dart';
import 'sales_api.dart';
import 'shell/zoom_nav.dart';
import 'ui/zoom_control_panel.dart';
import 'ui/zoom_list_view.dart';
import 'ui/zoom_record_form.dart';
import 'zoom_design.dart';

/// Staff profiles and the Documents centre.
/// A staff record is not a login. A saved date is not a government result.
class StaffCentre extends StatefulWidget {
  const StaffCentre({
    required this.sales,
    required this.token,
    required this.companyId,
    required this.role,
    this.section = 'staff',
    this.initialView = 'staff',
    this.initialStaffId,
    this.initialDocumentId,
    super.key,
  }) : sample = false;

  const StaffCentre.sample({super.key})
    : sales = null,
      token = '',
      companyId = '',
      role = 'company_administrator',
      section = 'documents',
      initialView = 'staff',
      initialStaffId = null,
      initialDocumentId = null,
      sample = true;

  final SalesApi? sales;
  final String token;
  final String companyId;
  final String role;
  final String section;
  final String initialView;
  final String? initialStaffId;
  final String? initialDocumentId;
  final bool sample;

  @override
  State<StaffCentre> createState() => _StaffCentreState();
}

class _StaffCentreState extends State<StaffCentre> {
  static const _tabs = [
    'Overview',
    'Personal Details',
    'Employment',
    'Documents',
    'Expiries & Renewals',
    'Attendance/Leave',
    'History',
  ];

  List<Map<String, dynamic>> _staff = const [];
  List<Map<String, dynamic>> _documents = const [];
  List<Map<String, dynamic>> _types = const [];
  List<Map<String, dynamic>> _registrations = const [];
  List<Map<String, dynamic>> _verticals = const [];
  List<Map<String, dynamic>> _checklist = const [];
  List<Map<String, dynamic>> _history = const [];
  List<Map<String, dynamic>> _attendance = const [];
  List<Map<String, dynamic>> _renewals = const [];
  Map<String, dynamic>? _profile;
  Map<String, dynamic>? _openDocument;
  String? _error;
  String? _notice;
  bool _busy = false;
  bool _adding = false;
  int _total = 0;
  int _offset = 0;
  var _view = 'staff';
  final _companyDetailsKey = GlobalKey<CompanyDetailsSectionState>();
  var _search = '';
  var _status = '';
  var _documentStatus = '';
  var _vertical = '';
  final _searchBox = TextEditingController();

  bool get _admin => widget.role == 'company_administrator';
  bool get _documentsSection => widget.section == 'documents' || widget.sample;
  bool get _canDownload =>
      widget.role == 'company_administrator' || widget.role == 'accountant';

  @override
  void initState() {
    super.initState();
    _view = _startingView();
    if (widget.sample) {
      _loadSample();
    } else {
      final documentId = widget.initialDocumentId;
      final staffId = widget.initialStaffId;
      if (documentId != null && documentId.isNotEmpty) {
        _openSavedDocument(documentId, staffId);
      } else if (staffId != null && staffId.isNotEmpty) {
        _openStaff(staffId);
      } else {
        _load();
      }
    }
  }

  String _startingView() {
    if (widget.section == 'zoom-documents') {
      return 'company';
    }
    if (widget.initialView == 'company' || widget.initialView == 'fleet') {
      return widget.initialView;
    }
    return 'staff';
  }

  @override
  void didUpdateWidget(StaffCentre oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.section != widget.section ||
        oldWidget.initialView != widget.initialView) {
      setState(() {
        _profile = null;
        _openDocument = null;
        _adding = false;
        _offset = 0;
        _view = _startingView();
      });
      if (!widget.sample) {
        _load();
      }
      return;
    }
    final staffId = widget.initialStaffId;
    final documentId = widget.initialDocumentId;
    if (!widget.sample &&
        documentId != null &&
        documentId.isNotEmpty &&
        documentId != oldWidget.initialDocumentId) {
      _openSavedDocument(documentId, staffId);
      return;
    }
    if (!widget.sample &&
        staffId != null &&
        staffId.isNotEmpty &&
        staffId != oldWidget.initialStaffId) {
      _openStaff(staffId);
    }
  }

  Future<void> _openSavedDocument(String id, String? staffId) async {
    if (staffId != null && staffId.isNotEmpty) {
      await _openStaff(staffId);
    }
    if (!mounted) {
      return;
    }
    setState(() => _busy = true);
    try {
      final document = await _get(
        'companies/${widget.companyId}/asset-documents/$id',
      );
      final types = _types.isEmpty
          ? await _get('companies/${widget.companyId}/asset-document-types')
          : null;
      if (!mounted) {
        return;
      }
      setState(() {
        _openDocument = document;
        if (types != null) {
          _types = _maps(types['types']);
        }
        _busy = false;
        _error = null;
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

  @override
  void dispose() {
    _searchBox.dispose();
    super.dispose();
  }

  void _loadSample() {
    _staff = [
      {
        'id': 'sample-staff',
        'staff_number': 'Z-014',
        'name': 'Layla Hassan',
        'status': 'active',
        'job_title': 'Accountant',
        'document_status': 'expiring',
        'login_user': false,
      },
    ];
    _documents = [
      {
        'id': 'sample-cpr',
        'type_name': 'CPR / Bahrain ID',
        'document_type': 'cpr',
        'expiry_state': 'dated',
        'expiry_date': '2026-12-01',
        'days_remaining': 16,
        'review_state': 'confirmed',
        'staff_name': 'Layla Hassan',
      },
      {
        'id': 'sample-contract',
        'type_name': 'Employment contract',
        'document_type': 'staff_contract',
        'expiry_state': 'no_expiry',
        'review_state': 'confirmed',
        'staff_name': 'Layla Hassan',
      },
    ];
    _checklist = [
      {
        'name': 'CPR / Bahrain ID',
        'state': 'expiring',
        'days_remaining': 16,
      },
      {'name': 'Passport', 'state': 'unknown_date'},
      {'name': 'Residence permit', 'state': 'missing'},
    ];
    _profile = {
      'id': 'sample-staff',
      'staff_number': 'Z-014',
      'name': 'Layla Hassan',
      'status': 'active',
      'nationality': 'Bahraini',
      'residence_class': 'bahraini',
      'residence_basis': 'citizen',
      'job_title': 'Accountant',
      'department': 'Finance',
      'hired_on': '2024-02-01',
      'phone': '+973 1700 0000',
      'document_status': 'expiring',
      'creates_login': false,
      'checklist': _checklist,
    };
    _total = 1;
    _notice =
        'Sample only. Dates shown here are not read from a file and are not a government result.';
  }

  List<Map<String, dynamic>> _maps(Object? value) => [
    for (final row in value is List ? value : const [])
      if (row is Map<String, dynamic>) row,
  ];

  Future<Map<String, dynamic>> _get(String path) {
    final sales = widget.sales;
    if (sales == null) {
      return Future.error(const LedgerException('Sample data is not saved.'));
    }
    return sales.get(widget.token, path);
  }

  Future<Map<String, dynamic>> _tryGet(String path) async {
    try {
      return await _get(path);
    } on LedgerException {
      return const {};
    }
  }

  Future<void> _load() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (_view == 'staff' && _profile == null && !_adding) {
        final query = _query({
          'search': _search,
          'status': _status,
          'document_status': _documentStatus,
          'vertical': _vertical,
          'limit': '50',
          'offset': '$_offset',
        });
        final body = await _get('companies/${widget.companyId}/staff$query');
        final regs = await _tryGet('companies/${widget.companyId}/registrations');
        final verticals = await _tryGet(
          'companies/${widget.companyId}/verticals',
        );
        if (!mounted) {
          return;
        }
        setState(() {
          _staff = _maps(body['staff']);
          _total = body['total'] is num ? (body['total'] as num).round() : _staff.length;
          _registrations = _maps(regs['registrations']);
          _verticals = _maps(verticals['verticals']);
          _busy = false;
        });
        return;
      }
      if (_view != 'staff') {
        final query = _query({
          'view': _view,
          'search': _search,
          if (_profile?['id'] != null) 'staff_id': '${_profile!['id']}',
          'limit': '50',
        });
        final docs = await _get(
          'companies/${widget.companyId}/record-documents$query',
        );
        final types = await _get(
          'companies/${widget.companyId}/asset-document-types',
        );
        if (!mounted) {
          return;
        }
        setState(() {
          _documents = _maps(docs['documents']);
          _types = _maps(types['types']);
          _busy = false;
        });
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

  Future<void> _openStaff(String id) async {
    if (widget.sample) {
      return;
    }
    setState(() => _busy = true);
    try {
      final profile = await _get('companies/${widget.companyId}/staff/$id');
      final docs = await _get(
        'companies/${widget.companyId}/record-documents?view=staff&staff_id=$id&limit=50',
      );
      final types = await _get(
        'companies/${widget.companyId}/asset-document-types',
      );
      final attendance = await _tryGet(
        'companies/${widget.companyId}/attendance?staff_id=$id',
      );
      final history = await _tryGet(
        'companies/${widget.companyId}/records/staff_member/$id/history',
      );
      final due = await _tryGet(
        'companies/${widget.companyId}/asset-renewals?bucket=due_soon',
      );
      final overdue = await _tryGet(
        'companies/${widget.companyId}/asset-renewals?bucket=overdue',
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _profile = profile;
        _adding = false;
        _checklist = _maps(profile['checklist']);
        _documents = _maps(docs['documents']);
        _types = _maps(types['types']);
        _attendance = _maps(attendance['attendance']);
        _history = _maps(history['events']);
        _renewals = [
          ..._maps(due['items']),
          ..._maps(overdue['items']),
        ].where((row) => '${row['staff_id']}' == id).toList();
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

  void _startAdd() {
    setState(() {
      _adding = true;
      _profile = {
        'status': 'active',
        'residence_class': '',
        'residence_basis': '',
        'creates_login': false,
      };
      _checklist = const [];
      _documents = const [];
      _error = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final title = switch (widget.section) {
      'zoom-documents' => 'Zoom documents',
      'documents' => 'Documents centre',
      _ => 'Staff records',
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!widget.sample)
        ZoomControlPanel(
          crumbs: [const ZoomCrumb('Documents'), ZoomCrumb(title)],
          onRefresh: widget.sample || _busy ? null : _load,
          refreshing: _busy,
          primaryLabel: _admin && _profile == null && _openDocument == null
              ? (_view == 'staff' ? 'Add staff' : _view == 'company' ? 'Add document' : null)
              : null,
          onPrimary: !_admin || _profile != null || _openDocument != null
              ? null
              : _view == 'staff'
              ? _startAdd
              : _view == 'company'
              ? () => setState(() {
                  _openDocument = {'expiry_state': 'unknown'};
                })
              : null,
          secondaryLabel: widget.sample
              ? null
              : _view == 'staff'
              ? 'Import staff'
              : 'Import documents',
          actions: [
            if (widget.section == 'staff' && _profile == null && _openDocument == null)
              ZoomActionItem(
                label: 'Attendance',
                onPressed: () => ZoomNav.maybeOf(context)?.open('attendance'),
              ),
          ],
          extraLabel: _admin &&
                  _view == 'company' &&
                  _profile == null &&
                  _openDocument == null
              ? 'Add company details'
              : null,
          onExtra: () => _companyDetailsKey.currentState?.startAdd(),
          onSecondary: () => ZoomNav.maybeOf(context)?.open(
            'import-centre',
            ZoomOpenArgs(
              filters: {
                'type': _view == 'staff'
                    ? 'staff_records'
                    : 'company_documents',
              },
            ),
          ),
        ),
        const SizedBox(height: ZoomSpace.section),
        if (_documentsSection && widget.section != 'zoom-documents') ...[
          ZoomChoiceBar(
            key: const Key('document-views'),
            options: const ['Staff', 'Company/Branch', 'Fleet/Asset'],
            selected: switch (_view) {
              'company' => 'Company/Branch',
              'fleet' => 'Fleet/Asset',
              _ => 'Staff',
            },
            onSelected: (label) {
              final next = switch (label) {
                'Company/Branch' => 'company',
                'Fleet/Asset' => 'fleet',
                _ => 'staff',
              };
              setState(() {
                _view = next;
                _profile = null;
                _openDocument = null;
                _adding = false;
                _offset = 0;
              });
              if (!widget.sample) {
                _load();
              }
            },
          ),
          const SizedBox(height: ZoomSpace.section),
        ],
        if (_notice != null) ...[
          ZoomNotice(_notice!),
          const SizedBox(height: ZoomSpace.field),
        ],
        if (_error != null) ...[
          ZoomNotice(_error!, tone: ZoomTone.danger),
          const SizedBox(height: ZoomSpace.field),
        ],
        if (_openDocument != null)
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Align(
                alignment: Alignment.centerLeft,
                child: ZoomOutlineButton(
                  label: 'Back to list',
                  onPressed: () => setState(() => _openDocument = null),
                ),
              ),
              const SizedBox(height: ZoomSpace.field),
              DocumentEditor(
                document: _openDocument!,
                types: _types.where((row) => row['applies_to'] == 'company').toList(),
                sample: widget.sample,
                canEdit: _admin,
                canDownload: _canDownload,
                sales: widget.sales,
                token: widget.token,
                companyId: widget.companyId,
                staffId: null,
                onClose: () => setState(() => _openDocument = null),
                onSaved: (message) {
                  setState(() => _notice = message);
                  if (!widget.sample) {
                    _load();
                  }
                },
              ),
            ],
          )
        else if (_profile != null)
          _StaffProfile(
            key: ValueKey('${_profile!['id'] ?? 'new'}'),
            profile: _profile!,
            checklist: _checklist,
            documents: _documents,
            types: _types.where((row) {
              final applies = '${row['applies_to']}';
              if (_view == 'company') {
                return applies == 'company';
              }
              return applies == 'staff' || applies == 'person';
            }).toList(),
            registrations: _registrations,
            verticals: _verticals,
            attendance: _attendance,
            history: _history,
            renewals: _renewals,
            sample: widget.sample,
            canEdit: _admin,
            canDownload: _canDownload,
            canExport: _admin,
            sales: widget.sales,
            token: widget.token,
            companyId: widget.companyId,
            onSaved: (message) async {
              setState(() => _notice = message);
              final id = _profile?['id'];
              if (id is String && !widget.sample) {
                await _openStaff(id);
              }
            },
            onCreated: (id) async {
              setState(() => _notice = 'Staff record saved. This does not create a login.');
              await _openStaff(id);
            },
            onClose: () {
              setState(() {
                _profile = null;
                _adding = false;
              });
              if (!widget.sample) {
                _load();
              }
            },
          )
        else ...[
          if (_view == 'company') ...[
            if (widget.section == 'zoom-documents') ...[
              const Text(
                'Commercial registration, VAT, licences, leases, and other company files. Saving a file does not file it with a government office.',
                style: ZoomType.muted,
              ),
              if (!_admin) ...[
                const SizedBox(height: ZoomSpace.field),
                const Text(
                  'A company administrator adds these files.',
                  style: ZoomType.muted,
                ),
              ],
              const SizedBox(height: ZoomSpace.section),
            ],
            CompanyDetailsSection(
              key: _companyDetailsKey,
              sales: widget.sales,
              token: widget.token,
              companyId: widget.companyId,
              canEdit: _admin,
              sample: widget.sample,
            ),
            const SizedBox(height: ZoomSpace.section),
          ],
          if (_view == 'staff') _filters(),
          const SizedBox(height: ZoomSpace.field),
          ZoomListView<Map<String, dynamic>>(
            columns: _view == 'staff'
                ? _staffColumns()
                : _documentColumns(company: _view == 'company'),
            rows: _view == 'staff' ? _staff : _documents,
            rowKey: (row) => '${row['id']}',
            loading: _busy && (_view == 'staff' ? _staff.isEmpty : _documents.isEmpty),
            empty: _view == 'staff'
                ? 'No staff records match these filters.'
                : 'No documents in this view.',
            onOpen: (row) {
              if (widget.sample) {
                return;
              }
              if (_view == 'staff') {
                _openStaff('${row['id']}');
              } else {
                setState(() => _openDocument = row);
              }
            },
          ),
          if (_view == 'staff' && _total > 50) ...[
            const SizedBox(height: ZoomSpace.field),
            Row(
              children: [
                ZoomOutlineButton(
                  label: 'Previous',
                  onPressed: _offset == 0
                      ? null
                      : () {
                          setState(() => _offset = (_offset - 50).clamp(0, _total));
                          _load();
                        },
                ),
                const SizedBox(width: ZoomSpace.button),
                Text('${_offset + 1}-${_offset + _staff.length} / $_total'),
                const SizedBox(width: ZoomSpace.button),
                ZoomOutlineButton(
                  label: 'Next',
                  onPressed: _offset + 50 >= _total
                      ? null
                      : () {
                          setState(() => _offset += 50);
                          _load();
                        },
                ),
              ],
            ),
          ],
        ],
      ],
    );
  }

  Widget _filters() {
    return Wrap(
      spacing: ZoomSpace.button,
      runSpacing: ZoomSpace.button,
      crossAxisAlignment: WrapCrossAlignment.end,
      children: [
        SizedBox(
          width: 220,
          child: TextField(
            controller: _searchBox,
            decoration: const InputDecoration(labelText: 'Search name or number'),
            onSubmitted: (value) {
              _search = value.trim();
              _offset = 0;
              if (!widget.sample) {
                _load();
              }
            },
          ),
        ),
        _choice('Employment status', _status, const {
          '': 'Any status',
          'active': 'Active',
          'left': 'Left',
          'suspended': 'Suspended',
        }, (value) => _status = value),
        _choice('Document status', _documentStatus, const {
          '': 'Any document status',
          'clear': 'Clear',
          'expiring': 'Expiring',
          'expired': 'Expired',
          'missing': 'Missing',
          'unknown_date': 'Unknown date',
          'needs_review': 'Needs review',
          'renewal_in_progress': 'Renewal in progress',
          'unresolved': 'Unresolved',
        }, (value) => _documentStatus = value),
        _choice('Vertical', _vertical, {
          '': 'Any vertical',
          for (final row in _verticals) '${row['id']}': '${row['name'] ?? row['code'] ?? row['id']}',
        }, (value) => _vertical = value),
        ZoomOutlineButton(
          label: 'Apply',
          onPressed: widget.sample
              ? null
              : () {
                  _search = _searchBox.text.trim();
                  _offset = 0;
                  _load();
                },
        ),
      ],
    );
  }

  Widget _choice(
    String label,
    String selected,
    Map<String, String> options,
    ValueChanged<String> onChanged,
  ) {
    return SizedBox(
      width: 200,
      child: DropdownButtonFormField<String>(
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

  List<ZoomColumn<Map<String, dynamic>>> _staffColumns() {
    return [
      ZoomColumn(id: 'number', label: 'Staff number', text: (row) => '${row['staff_number'] ?? ''}', width: 130),
      ZoomColumn(id: 'name', label: 'Name', text: (row) => '${row['name'] ?? ''}', width: 200, flex: 2),
      ZoomColumn(id: 'status', label: 'Employment', text: (row) => '${row['status'] ?? ''}', width: 110),
      ZoomColumn(id: 'title', label: 'Job title', text: (row) => '${row['job_title'] ?? ''}', width: 150),
      ZoomColumn(
        id: 'documents',
        label: 'Documents',
        text: (row) => documentStatusLabel('${row['document_status'] ?? ''}'),
        build: (row) => ExpiryTag(state: '${row['document_status'] ?? ''}'),
        width: 150,
      ),
      ZoomColumn(
        id: 'login',
        label: 'Login',
        text: (row) => row['login_user'] == true ? 'Linked' : 'No login',
        width: 100,
      ),
    ];
  }

  List<ZoomColumn<Map<String, dynamic>>> _documentColumns({bool company = false}) {
    return [
      ZoomColumn(id: 'type', label: 'Document', text: (row) => '${row['type_name'] ?? ''}', width: 180, flex: 2),
      ZoomColumn(
        id: 'who',
        label: 'Subject',
        text: (row) {
          final name = '${row['staff_name'] ?? ''}'.trim();
          if (name.isNotEmpty) {
            return name;
          }
          return company ? 'Company' : '';
        },
        width: 160,
      ),
      ZoomColumn(id: 'reference', label: 'Reference', text: (row) => '${row['reference_number'] ?? ''}', width: 140),
      ZoomColumn(
        id: 'expiry',
        label: 'Expiry',
        text: (row) => expiryLabel(row),
        build: (row) => ExpiryTag(
          state: '${row['expiry_state'] ?? ''}',
          days: row['days_remaining'] is num ? (row['days_remaining'] as num).round() : null,
          date: '${row['expiry_date'] ?? ''}',
          confirmed: '${row['review_state'] ?? 'confirmed'}' == 'confirmed',
        ),
        width: 170,
      ),
      ZoomColumn(id: 'review', label: 'Review', text: (row) => '${row['review_state'] ?? ''}', width: 120),
    ];
  }
}

String documentStatusLabel(String state) => switch (state) {
  'clear' => 'Clear',
  'expiring' => 'Expiring',
  'expired' => 'Expired',
  'missing' => 'Missing',
  'unknown_date' || 'unknown' => 'Date unknown',
  'needs_review' => 'Needs review',
  'renewal_in_progress' => 'Renewal in progress',
  'unresolved' => 'Unresolved',
  'current' => 'Current',
  'no_expiry' => 'No expiry',
  'not_applicable' => 'Not applicable',
  _ => state.isEmpty ? 'Unknown' : state,
};

/// One expiry rule for every document list. Bill payment dates are not passed here.
class ExpiryPresentation {
  const ExpiryPresentation(this.tone, this.label);

  final String tone;
  final String label;
}

ExpiryPresentation expiryPresentation({
  required String state,
  int? days,
  bool confirmed = true,
}) {
  if (state == 'no_expiry') {
    return const ExpiryPresentation('none', 'No expiry');
  }
  if (state == 'not_applicable') {
    return const ExpiryPresentation('none', 'Not applicable');
  }
  if (state == 'missing') {
    return const ExpiryPresentation('danger', 'Missing');
  }
  if (state == 'renewal_in_progress') {
    return const ExpiryPresentation('info', 'Renewal in progress');
  }
  if (!confirmed ||
      state == 'unknown' ||
      state == 'unknown_date' ||
      state == 'needs_review' ||
      days == null) {
    return const ExpiryPresentation('review', 'Expiry needs review');
  }
  if (days >= 15) {
    return ExpiryPresentation('neutral', '$days days remaining');
  }
  if (days >= 8) {
    return ExpiryPresentation('warning', '$days days remaining');
  }
  if (days >= 2) {
    return ExpiryPresentation('danger', '$days days remaining');
  }
  if (days == 1) {
    return const ExpiryPresentation('danger', '1 day remaining');
  }
  if (days == 0) {
    return const ExpiryPresentation('danger', 'Expires today');
  }
  final count = -days;
  return ExpiryPresentation(
    'danger',
    count == 1 ? 'Expired 1 day ago' : 'Expired $count days ago',
  );
}

String expiryLabel(Map<String, dynamic> row) {
  final state = '${row['expiry_state'] ?? ''}';
  final days = row['days_remaining'];
  final confirmed = '${row['review_state'] ?? 'confirmed'}' == 'confirmed';
  return expiryPresentation(
    state: state.isEmpty ? 'unknown' : state,
    days: days is num ? days.round() : null,
    confirmed: confirmed && state != 'needs_review',
  ).label;
}

class ExpiryTag extends StatelessWidget {
  const ExpiryTag({required this.state, this.days, this.date, this.confirmed = true, super.key});

  final String state;
  final int? days;
  final String? date;
  final bool confirmed;

  @override
  Widget build(BuildContext context) {
    final shown = expiryPresentation(state: state, days: days, confirmed: confirmed);
    final tone = switch (shown.tone) {
      'danger' => ZoomTone.danger,
      'warning' || 'review' => ZoomTone.warning,
      'info' => ZoomTone.info,
      _ => ZoomTone.neutral,
    };
    final when = (date ?? '').trim();
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        ZoomStatusTag(shown.label, tone: tone),
        if (when.isNotEmpty) ...[
          const SizedBox(width: 8),
          // Every caller that passes a date gives a bounded width, so the
          // date can shorten in a narrow list column instead of overflowing.
          Flexible(
            child: Text(
              when,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: ZoomType.muted,
            ),
          ),
        ],
      ],
    );
  }
}

class _StaffProfile extends StatefulWidget {
  const _StaffProfile({
    required this.profile,
    required this.checklist,
    required this.documents,
    required this.types,
    required this.registrations,
    required this.verticals,
    required this.attendance,
    required this.history,
    required this.renewals,
    required this.sample,
    required this.canEdit,
    required this.canDownload,
    required this.canExport,
    required this.sales,
    required this.token,
    required this.companyId,
    required this.onSaved,
    required this.onCreated,
    required this.onClose,
    super.key,
  });

  final Map<String, dynamic> profile;
  final List<Map<String, dynamic>> checklist;
  final List<Map<String, dynamic>> documents;
  final List<Map<String, dynamic>> types;
  final List<Map<String, dynamic>> registrations;
  final List<Map<String, dynamic>> verticals;
  final List<Map<String, dynamic>> attendance;
  final List<Map<String, dynamic>> history;
  final List<Map<String, dynamic>> renewals;
  final bool sample;
  final bool canEdit;
  final bool canDownload;
  final bool canExport;
  final SalesApi? sales;
  final String token;
  final String companyId;
  final ValueChanged<String> onSaved;
  final ValueChanged<String> onCreated;
  final VoidCallback onClose;

  @override
  State<_StaffProfile> createState() => _StaffProfileState();
}

class _StaffProfileState extends State<_StaffProfile> {
  late final TextEditingController _number = TextEditingController(text: _text('staff_number'));
  late final TextEditingController _name = TextEditingController(text: _text('name'));
  late final TextEditingController _nationality = TextEditingController(text: _text('nationality'));
  late final TextEditingController _birth = TextEditingController(text: _text('date_of_birth'));
  late final TextEditingController _department = TextEditingController(text: _text('department'));
  late final TextEditingController _title = TextEditingController(text: _text('job_title'));
  late final TextEditingController _location = TextEditingController(text: _text('work_location'));
  late final TextEditingController _hired = TextEditingController(text: _text('hired_on'));
  late final TextEditingController _left = TextEditingController(text: _text('left_on'));
  late final TextEditingController _phone = TextEditingController(text: _text('phone'));
  late final TextEditingController _email = TextEditingController(text: _text('email'));
  late final TextEditingController _address = TextEditingController(text: _text('residential_address'));
  late final TextEditingController _emergencyName = TextEditingController(text: _text('emergency_name'));
  late final TextEditingController _emergencyPhone = TextEditingController(text: _text('emergency_phone'));
  late final TextEditingController _contract = TextEditingController(text: _text('contract_reference'));
  late final TextEditingController _contractStart = TextEditingController(text: _text('contract_start'));
  late final TextEditingController _contractEnd = TextEditingController(text: _text('contract_end'));
  late String _status = _text('status').isEmpty ? 'active' : _text('status');
  late String _class = _text('residence_class');
  late String _basis = _text('residence_basis');
  late String _registration = _text('registration_id');
  late String _vertical = _text('vertical_id');
  String? _error;
  bool _busy = false;
  Map<String, dynamic>? _document;
  bool _editingDocument = false;

  String _text(String key) => '${widget.profile[key] ?? ''}';

  @override
  void dispose() {
    for (final controller in [
      _number,
      _name,
      _nationality,
      _birth,
      _department,
      _title,
      _location,
      _hired,
      _left,
      _phone,
      _email,
      _address,
      _emergencyName,
      _emergencyPhone,
      _contract,
      _contractStart,
      _contractEnd,
    ]) {
      controller.dispose();
    }
    super.dispose();
  }

  Future<void> _save() async {
    if (widget.sample) {
      widget.onSaved('Sample form only. Nothing was saved.');
      return;
    }
    if (_number.text.trim().isEmpty || _name.text.trim().isEmpty) {
      setState(() => _error = 'Enter a staff number and a legal name.');
      return;
    }
    final sales = widget.sales;
    if (sales == null) {
      return;
    }
    setState(() => _busy = true);
    final body = <String, Object?>{
      'staff_number': _number.text.trim(),
      'name': _name.text.trim(),
      'status': _status,
      'nationality': _nationality.text.trim(),
      'date_of_birth': _birth.text.trim(),
      'residence_class': _class,
      'residence_basis': _basis,
      'department': _department.text.trim(),
      'job_title': _title.text.trim(),
      'work_location': _location.text.trim(),
      'hired_on': _hired.text.trim(),
      'left_on': _left.text.trim(),
      'phone': _phone.text.trim(),
      'email': _email.text.trim(),
      'residential_address': _address.text.trim(),
      'emergency_name': _emergencyName.text.trim(),
      'emergency_phone': _emergencyPhone.text.trim(),
      'contract_reference': _contract.text.trim(),
      'contract_start': _contractStart.text.trim(),
      'contract_end': _contractEnd.text.trim(),
      if (_registration.isNotEmpty) 'registration_id': _registration,
      if (_vertical.isNotEmpty) 'vertical_id': _vertical,
      if (widget.profile['user_id'] != null) 'user_id': widget.profile['user_id'],
      if (widget.profile['organization_id'] != null)
        'organization_id': widget.profile['organization_id'],
      if (widget.profile['contact_id'] != null) 'contact_id': widget.profile['contact_id'],
    };
    try {
      final id = widget.profile['id'];
      if (id == null || '$id'.isEmpty) {
        final created = await sales.saveDocument(
          widget.token,
          widget.companyId,
          'staff',
          body,
        );
        widget.onCreated('${created['id']}');
      } else {
        await sales.saveDocument(
          widget.token,
          widget.companyId,
          'staff',
          body,
          id: '$id',
          version: widget.profile['version'] is num
              ? (widget.profile['version'] as num).round()
              : null,
        );
        widget.onSaved('Staff record saved. This does not create a login.');
      }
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

  @override
  Widget build(BuildContext context) {
    final hidden = widget.profile['personal_details'] == 'hidden';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: ZoomSpace.button,
          runSpacing: ZoomSpace.button,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            ZoomOutlineButton(label: 'Back to list', onPressed: widget.onClose),
            Text(_name.text.isEmpty ? 'New staff' : _name.text, style: ZoomType.sectionTitle),
            const ZoomStatusTag('No login', tone: ZoomTone.neutral),
            ZoomPrimaryButton(
              label: 'Save staff',
              onPressed: !widget.canEdit || _busy ? null : _save,
            ),
          ],
        ),
        const SizedBox(height: ZoomSpace.field),
        const Text(
          'Saving staff does not create a login. Missing documents stay on the checklist.',
          style: ZoomType.muted,
        ),
        if (_error != null) ...[
          const SizedBox(height: ZoomSpace.field),
          ZoomNotice(_error!, tone: ZoomTone.danger),
        ],
        const SizedBox(height: ZoomSpace.section),
        ZoomFormTabs(
          tabs: [
            for (final label in _StaffCentreState._tabs)
              ZoomFormTab(label, (_) => _tab(label, hidden)),
          ],
        ),
      ],
    );
  }

  Widget _tab(String label, bool hidden) {
    return switch (label) {
      'Overview' => _overview(),
      'Personal Details' => hidden
          ? const ZoomNotice(
              'Personal details stay hidden without permission to view personal documents.',
              tone: ZoomTone.warning,
            )
          : _personal(),
      'Employment' => _employment(),
      'Documents' => _documentsTab(),
      'Expiries & Renewals' => _expiries(),
      'Attendance/Leave' => _attendanceTab(),
      _ => _historyTab(),
    };
  }

  Widget _overview() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ZoomFieldGroup(
          fields: [
            ZoomField.text('Staff number', _number.text),
            ZoomField.text('Legal name', _name.text),
            ZoomField.text('Employment', _status),
            ZoomField.text('Documents', documentStatusLabel('${widget.profile['document_status'] ?? ''}')),
          ],
        ),
        const SizedBox(height: ZoomSpace.section),
        const Text('Required documents', style: ZoomType.sectionTitle),
        const SizedBox(height: ZoomSpace.field),
        for (final row in widget.checklist)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(
              children: [
                Expanded(child: Text('${row['name'] ?? row['document_type'] ?? ''}')),
                ExpiryTag(
                  state: '${row['state'] ?? ''}',
                  days: row['days_remaining'] is num
                      ? (row['days_remaining'] as num).round()
                      : null,
                ),
              ],
            ),
          ),
        if (widget.checklist.isEmpty)
          const Text(
            'No requirement applies yet. Set nationality class and residence basis, then save. Unknown requirements stay unresolved.',
            style: ZoomType.muted,
          ),
      ],
    );
  }

  Widget _personal() {
    return ZoomFormCard(
      title: 'Personal details',
      note: 'CPR, passport, and residence dates are entered on each document. They are not stored as one expiry.',
      children: [
        TextField(controller: _nationality, decoration: const InputDecoration(labelText: 'Nationality')),
        AccountingDateField(controller: _birth, label: 'Date of birth'),
        TextField(controller: _phone, decoration: const InputDecoration(labelText: 'Phone')),
        TextField(controller: _email, decoration: const InputDecoration(labelText: 'Email')),
        TextField(controller: _address, decoration: const InputDecoration(labelText: 'Residential address')),
        TextField(controller: _emergencyName, decoration: const InputDecoration(labelText: 'Emergency contact')),
        TextField(controller: _emergencyPhone, decoration: const InputDecoration(labelText: 'Emergency phone')),
      ],
    );
  }

  Widget _employment() {
    return ZoomFormCard(
      title: 'Employment',
      note: 'Leave the contract end empty for an indefinite contract. Zoom does not invent an end date.',
      children: [
        TextField(controller: _number, decoration: const InputDecoration(labelText: 'Staff number')),
        TextField(controller: _name, decoration: const InputDecoration(labelText: 'Legal name')),
        DropdownButtonFormField<String>(
          initialValue: _status,
          decoration: const InputDecoration(labelText: 'Employment status'),
          items: const [
            DropdownMenuItem(value: 'active', child: Text('Active')),
            DropdownMenuItem(value: 'suspended', child: Text('Suspended')),
            DropdownMenuItem(value: 'left', child: Text('Left')),
          ],
          onChanged: (value) {
            if (value != null) {
              setState(() => _status = value);
            }
          },
        ),
        DropdownButtonFormField<String>(
          initialValue: _class,
          decoration: const InputDecoration(labelText: 'Residence class'),
          items: const [
            DropdownMenuItem(value: '', child: Text('Not set')),
            DropdownMenuItem(value: 'bahraini', child: Text('Bahraini')),
            DropdownMenuItem(value: 'gcc', child: Text('GCC')),
            DropdownMenuItem(value: 'other', child: Text('Other')),
          ],
          onChanged: (value) {
            if (value != null) {
              setState(() => _class = value);
            }
          },
        ),
        DropdownButtonFormField<String>(
          initialValue: _basis,
          decoration: const InputDecoration(labelText: 'Residence basis'),
          items: const [
            DropdownMenuItem(value: '', child: Text('Not set')),
            DropdownMenuItem(value: 'citizen', child: Text('Citizen')),
            DropdownMenuItem(value: 'gcc_national', child: Text('GCC national')),
            DropdownMenuItem(value: 'sponsored', child: Text('Sponsored')),
            DropdownMenuItem(value: 'investor', child: Text('Investor')),
            DropdownMenuItem(value: 'other', child: Text('Other')),
          ],
          onChanged: (value) {
            if (value != null) {
              setState(() => _basis = value);
            }
          },
        ),
        TextField(controller: _department, decoration: const InputDecoration(labelText: 'Department')),
        TextField(controller: _title, decoration: const InputDecoration(labelText: 'Job title')),
        TextField(controller: _location, decoration: const InputDecoration(labelText: 'Work location')),
        AccountingDateField(controller: _hired, label: 'Joining date'),
        AccountingDateField(controller: _left, label: 'Leaving date'),
        TextField(controller: _contract, decoration: const InputDecoration(labelText: 'Contract reference')),
        AccountingDateField(controller: _contractStart, label: 'Contract start'),
        AccountingDateField(controller: _contractEnd, label: 'Contract end'),
        DropdownButtonFormField<String>(
          initialValue: widget.registrations.any((row) => '${row['id']}' == _registration)
              ? _registration
              : '',
          isExpanded: true,
          decoration: const InputDecoration(labelText: 'Commercial registration'),
          items: [
            const DropdownMenuItem(value: '', child: Text('Not linked')),
            for (final row in widget.registrations)
              DropdownMenuItem(
                value: '${row['id']}',
                child: Text('${row['cr_number']} ${row['legal_name'] ?? ''}'),
              ),
          ],
          onChanged: (value) {
            if (value != null) {
              setState(() => _registration = value);
            }
          },
        ),
        DropdownButtonFormField<String>(
          initialValue: widget.verticals.any((row) => '${row['id']}' == _vertical) ? _vertical : '',
          isExpanded: true,
          decoration: const InputDecoration(labelText: 'Vertical'),
          items: [
            const DropdownMenuItem(value: '', child: Text('Not set')),
            for (final row in widget.verticals)
              DropdownMenuItem(
                value: '${row['id']}',
                child: Text('${row['name'] ?? row['code'] ?? ''}'),
              ),
          ],
          onChanged: (value) {
            if (value != null) {
              setState(() => _vertical = value);
            }
          },
        ),
        const Text(
          'A linked user must already belong to this company. Linking one does not create a login.',
          style: ZoomType.muted,
        ),
      ],
    );
  }

  Widget _documentsTab() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ZoomButtonRow(
          children: [
            ZoomPrimaryButton(
              label: 'Add document',
              onPressed: !widget.canEdit
                  ? null
                  : () => setState(() {
                      _editingDocument = true;
                      _document = {
                        'staff_id': widget.profile['id'],
                        'expiry_state': 'unknown',
                        'review_state': 'needs_review',
                      };
                    }),
            ),
            if (widget.canExport)
              ZoomOutlineButton(
                label: 'Download ZIP',
                onPressed: widget.sample || widget.documents.isEmpty ? null : _export,
              ),
          ],
        ),
        const SizedBox(height: ZoomSpace.field),
        const Text(
          'Several files, such as CPR front and back, belong to one document. A renewal is a new version and does not replace a current document before its start date.',
          style: ZoomType.muted,
        ),
        const SizedBox(height: ZoomSpace.section),
        if (_editingDocument && _document != null)
          DocumentEditor(
            document: _document!,
            types: widget.types,
            sample: widget.sample,
            canEdit: widget.canEdit,
            canDownload: widget.canDownload,
            sales: widget.sales,
            token: widget.token,
            companyId: widget.companyId,
            staffId: widget.profile['id'] is String ? widget.profile['id'] as String : null,
            onClose: () => setState(() => _editingDocument = false),
            onSaved: (message) {
              setState(() => _error = null);
              widget.onSaved(message);
            },
          )
        else
          ZoomListView<Map<String, dynamic>>(
            columns: [
              ZoomColumn(id: 'type', label: 'Document', text: (row) => '${row['type_name'] ?? row['document_type'] ?? ''}', width: 180, flex: 2),
              ZoomColumn(id: 'expiry', label: 'Expiry', text: (row) => expiryLabel(row), build: (row) => ExpiryTag(state: '${row['expiry_state'] ?? row['state'] ?? ''}', days: row['days_remaining'] is num ? (row['days_remaining'] as num).round() : null), width: 170),
              ZoomColumn(id: 'review', label: 'Review', text: (row) => '${row['review_state'] ?? ''}', width: 120),
            ],
            rows: widget.documents,
            rowKey: (row) => '${row['id']}',
            empty: 'No documents on this record yet.',
            onOpen: (row) => setState(() {
              _document = row;
              _editingDocument = true;
            }),
          ),
      ],
    );
  }

  Future<void> _export() async {
    final sales = widget.sales;
    if (sales == null) {
      return;
    }
    try {
      final bytes = await sales.postBytes(
        widget.token,
        'companies/${widget.companyId}/document-exports',
        {
          'document_ids': [
            for (final row in widget.documents) row['id'],
          ],
        },
      );
      final saved = await saveToDownloads('documents.zip', bytes);
      widget.onSaved(saved);
    } on LedgerException catch (error) {
      setState(() => _error = error.message);
    }
  }

  Widget _expiries() {
    final months = <String, List<Map<String, dynamic>>>{};
    for (final row in [...widget.documents, ...widget.renewals]) {
      final date = '${row['expiry_date'] ?? ''}';
      final month = date.length >= 7 ? date.substring(0, 7) : 'No dated expiry';
      months.putIfAbsent(month, () => []).add(row);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text(
          'Reminders use one task for the renewal. 60, 30, 14, and 7 days, the expiry date, and overdue are notifications, not extra tasks. Nothing is filed with a ministry from here.',
          style: ZoomType.muted,
        ),
        const SizedBox(height: ZoomSpace.section),
        for (final month in months.keys.toList()..sort()) ...[
          Text(month, style: ZoomType.sectionTitle),
          const SizedBox(height: ZoomSpace.field),
          for (final row in months[month]!)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Row(
                children: [
                  Expanded(child: Text('${row['type_name'] ?? row['document_type'] ?? 'Document'}')),
                  ExpiryTag(
                    state: '${row['expiry_state'] ?? row['lifecycle'] ?? ''}',
                    days: row['days_remaining'] is num ? (row['days_remaining'] as num).round() : null,
                  ),
                ],
              ),
            ),
        ],
        if (months.isEmpty)
          const Text('No dated expiries on this record.', style: ZoomType.muted),
      ],
    );
  }

  Widget _attendanceTab() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text(
          'Attendance already recorded for this person. This screen does not calculate pay.',
          style: ZoomType.muted,
        ),
        const SizedBox(height: ZoomSpace.field),
        ZoomListView<Map<String, dynamic>>(
          columns: [
            ZoomColumn(id: 'date', label: 'Date', text: (row) => '${row['work_date'] ?? ''}', width: 120),
            ZoomColumn(id: 'status', label: 'Status', text: (row) => '${row['status'] ?? ''}', width: 120),
            ZoomColumn(id: 'minutes', label: 'Minutes', text: (row) => '${row['worked_minutes'] ?? ''}', numeric: true, width: 90),
          ],
          rows: widget.attendance,
          rowKey: (row) => '${row['id'] ?? row['work_date']}',
          empty: 'No attendance in the current range.',
        ),
      ],
    );
  }

  Widget _historyTab() {
    return ZoomListView<Map<String, dynamic>>(
      columns: [
        ZoomColumn(id: 'when', label: 'When', text: (row) => '${row['occurred_at'] ?? ''}', width: 180),
        ZoomColumn(id: 'what', label: 'What', text: (row) => '${row['event_type'] ?? ''}', width: 220, flex: 2),
      ],
      rows: widget.history,
      rowKey: (row) => '${row['id'] ?? row['created_at']}',
      empty: 'No history yet.',
    );
  }
}

class DocumentEditor extends StatefulWidget {
  const DocumentEditor({
    required this.document,
    required this.types,
    required this.sample,
    required this.canEdit,
    required this.canDownload,
    required this.sales,
    required this.token,
    required this.companyId,
    required this.staffId,
    required this.onClose,
    required this.onSaved,
    super.key,
  });

  final Map<String, dynamic> document;
  final List<Map<String, dynamic>> types;
  final bool sample;
  final bool canEdit;
  final bool canDownload;
  final SalesApi? sales;
  final String token;
  final String companyId;
  final String? staffId;
  final VoidCallback onClose;
  final ValueChanged<String> onSaved;

  @override
  State<DocumentEditor> createState() => DocumentEditorState();
}

class DocumentEditorState extends State<DocumentEditor> {
  late final TextEditingController _title = TextEditingController(text: _text('title'));
  late final TextEditingController _number = TextEditingController(text: _text('reference_number'));
  late final TextEditingController _issuer = TextEditingController(text: _text('issuer_name'));
  late final TextEditingController _country = TextEditingController(text: _text('issuing_country'));
  late final TextEditingController _issue = TextEditingController(text: _text('issue_date'));
  late final TextEditingController _from = TextEditingController(text: _text('valid_from'));
  late final TextEditingController _expiry = TextEditingController(text: _text('expiry_date'));
  late final TextEditingController _reviewOn = TextEditingController(text: _text('review_on'));
  late final TextEditingController _notice = TextEditingController(text: _text('notice_deadline'));
  late final TextEditingController _notes = TextEditingController(text: _text('notes'));
  late final TextEditingController _period = TextEditingController(text: _text('reporting_period'));
  late final TextEditingController _exception = TextEditingController(
    text: _text('exception_reason'),
  );
  late String _typeId = _text('document_type_id');
  late String _expiryState = _text('expiry_state').isEmpty ? 'unknown' : _text('expiry_state');
  String? _error;
  String? _suggestion;
  bool _busy = false;
  List<Map<String, dynamic>> _history = const [];

  String _text(String key) => '${widget.document[key] ?? ''}';

  bool get _needsException {
    if (_expiryState != 'no_expiry' && _expiryState != 'not_applicable') {
      return false;
    }
    for (final row in widget.types) {
      if ('${row['id']}' == _typeId && row['requires_expiry'] == true) {
        return true;
      }
    }
    return false;
  }

  @override
  void initState() {
    super.initState();
    final id = widget.document['id'];
    if (id is String && id.isNotEmpty && !widget.sample) {
      _reload(id);
    }
  }

  @override
  void dispose() {
    for (final controller in [
      _title,
      _number,
      _issuer,
      _country,
      _issue,
      _from,
      _expiry,
      _reviewOn,
      _notice,
      _notes,
      _period,
      _exception,
    ]) {
      controller.dispose();
    }
    super.dispose();
  }

  Future<void> _reload(String id) async {
    final sales = widget.sales;
    if (sales == null) {
      return;
    }
    try {
      final body = await sales.get(
        widget.token,
        'companies/${widget.companyId}/asset-documents/$id',
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _title.text = '${body['title'] ?? _title.text}';
        _number.text = '${body['reference_number'] ?? ''}';
        _issuer.text = '${body['issuer_name'] ?? ''}';
        _country.text = '${body['issuing_country'] ?? ''}';
        _issue.text = '${body['issue_date'] ?? ''}';
        _from.text = '${body['valid_from'] ?? ''}';
        _expiry.text = '${body['expiry_date'] ?? ''}';
        _reviewOn.text = '${body['review_on'] ?? ''}';
        _notice.text = '${body['notice_deadline'] ?? ''}';
        _notes.text = '${body['notes'] ?? ''}';
        _period.text = '${body['reporting_period'] ?? ''}';
        _exception.text = '${body['exception_reason'] ?? _exception.text}';
        _typeId = '${body['document_type_id'] ?? _typeId}';
        _expiryState = '${body['expiry_state'] ?? _expiryState}';
        _history = [
          for (final row in body['history'] is List ? body['history'] as List : const [])
            if (row is Map<String, dynamic>) row,
        ];
        widget.document['version'] = body['version'];
      });
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
    }
  }

  Future<void> _save({String? predecessor}) async {
    if (widget.sample) {
      widget.onSaved('Sample document only. Nothing was saved or sent.');
      return;
    }
    final sales = widget.sales;
    if (sales == null || _typeId.isEmpty) {
      setState(() => _error = 'Choose a document type.');
      return;
    }
    if (_expiryState == 'dated' && _expiry.text.trim().isEmpty) {
      setState(() => _error = 'Enter the expiry date, or choose No expiry, Not applicable, or Unknown.');
      return;
    }
    if (_needsException && _exception.text.trim().length < 8) {
      setState(() => _error = 'This document type expects an expiry. No expiry needs a reason of at least 8 characters.');
      return;
    }
    setState(() => _busy = true);
    final body = <String, Object?>{
      'document_type_id': _typeId,
      'title': _title.text.trim(),
      'reference_number': _number.text.trim(),
      'issuer_name': _issuer.text.trim(),
      'issuing_country': _country.text.trim(),
      'issue_date': _issue.text.trim(),
      'valid_from': _from.text.trim(),
      'expiry_date': _expiryState == 'dated' ? _expiry.text.trim() : '',
      'expiry_state': _expiryState,
      'no_expiry': _expiryState == 'no_expiry',
      'review_on': _reviewOn.text.trim(),
      'notice_deadline': _notice.text.trim(),
      'notes': _notes.text.trim(),
      'reporting_period': _period.text.trim(),
      if (_exception.text.trim().isNotEmpty)
        'exception_reason': _exception.text.trim(),
      'staff_id': ?widget.staffId,
      'predecessor_id': ?predecessor,
    };
    try {
      final id = predecessor == null ? widget.document['id'] : null;
      final saved = await sales.saveDocument(
        widget.token,
        widget.companyId,
        'asset-documents',
        body,
        id: id is String && id.isNotEmpty ? id : null,
        version: widget.document['version'] is num
            ? (widget.document['version'] as num).round()
            : null,
      );
      final savedId = '${saved['id'] ?? id ?? ''}';
      if (savedId.isNotEmpty) {
        widget.document['id'] = savedId;
        if (saved['version'] != null) {
          widget.document['version'] = saved['version'];
        }
        await _reload(savedId);
      }
      widget.onSaved(
        'Document saved for review. Attach the file on this form. This is not a government check and does not prove the file is authentic.',
      );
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

  Future<void> _readFile() async {
    final sales = widget.sales;
    if (sales == null) {
      return;
    }
    final picked = await pickAttachment();
    if (picked == null) {
      return;
    }
    setState(() => _busy = true);
    try {
      final selected = widget.types.cast<Map>().where((row) => '${row['id']}' == _typeId);
      final expected = selected.isEmpty ? '' : '${selected.first['code'] ?? ''}';
      final body = await sales.suggestFile(
        widget.token,
        widget.companyId,
        fileName: picked.name,
        bytes: picked.bytes,
        contentType: _contentType(picked.name),
        expectedKind: expected,
      );
      final reading = body['reading'];
      if (reading is Map && reading['accepted'] == true) {
        final fields = reading['fields'];
        if (fields is List) {
          for (final row in fields) {
            if (row is! Map || row['needs_attention'] == true) {
              continue;
            }
            final value = '${row['value'] ?? ''}';
            if (value.isEmpty) {
              continue;
            }
            final field = row['field'];
            if (field == 'document_number') {
              _number.text = value;
            } else if (field == 'holder_name' && _title.text.trim().isEmpty) {
              _title.text = value;
            } else if (field == 'issue_date') {
              _issue.text = value;
            } else if (field == 'expiry_date') {
              _expiry.text = value;
              _expiryState = 'dated';
            } else if (field == 'branch' && _issuer.text.trim().isEmpty) {
              _issuer.text = value;
            }
          }
        }
      }
      final lines = <String>[
        if (reading is Map && reading['message'] is String) reading['message'] as String,
        if (reading is Map && reading['model_status'] is String) reading['model_status'] as String,
        'The draft does not activate the staff record and does not confirm identity.',
        'Suggestions stay unconfirmed. Nothing was sent to a cloud service.',
        if (body['note'] is String) body['note'] as String,
      ];
      if (reading is Map && reading['fields'] is List) {
        for (final row in reading['fields'] as List) {
          if (row is Map && row['needs_attention'] == true) {
            lines.add('Page ${row['source_page']}: ${row['field']} needs attention. ${row['evidence'] ?? ''}');
          }
        }
      }
      final suggestions = body['suggestions'];
      if (suggestions is List) {
        for (final row in suggestions) {
          if (row is Map) {
            lines.add('${row['field']}: ${row['value']} (${row['evidence'] ?? row['source'] ?? 'file'})');
          }
        }
      }
      final flags = body['flags'];
      if (flags is List && flags.isNotEmpty) {
        for (final row in flags) {
          if (row is Map) {
            lines.add('${row['message']}');
          }
        }
      }
      if (mounted) {
        setState(() => _suggestion = lines.join('\n'));
      }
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

  Future<void> _downloadOriginal() async {
    final sales = widget.sales;
    final id = widget.document['id'];
    if (sales == null || id is! String) {
      return;
    }
    final files = await sales.attachments(
      widget.token,
      widget.companyId,
      'asset-documents',
      id,
    );
    if (files.isEmpty) {
      setState(() => _error = 'This document has no file yet.');
      return;
    }
    final file = files.first;
    final bytes = await sales.attachmentBytes(
      widget.token,
      widget.companyId,
      '${file['id']}',
      inline: false,
    );
    final saved = await saveToDownloads('${file['file_name'] ?? 'document'}', bytes);
    widget.onSaved(saved);
  }

  @override
  Widget build(BuildContext context) {
    final id = widget.document['id'];
    return ZoomFormCard(
      title: _title.text.isEmpty ? 'Document' : _title.text,
      note: 'Uploading or confirming metadata does not verify the document with a government portal.',
      children: [
        if (_error != null) ZoomNotice(_error!, tone: ZoomTone.danger),
        DropdownButtonFormField<String>(
          initialValue: widget.types.any((row) => '${row['id']}' == _typeId) ? _typeId : null,
          isExpanded: true,
          decoration: const InputDecoration(labelText: 'Document type'),
          items: [
            for (final row in widget.types)
              DropdownMenuItem(value: '${row['id']}', child: Text('${row['name']}')),
          ],
          onChanged: widget.canEdit
              ? (value) {
                  if (value != null) {
                    setState(() => _typeId = value);
                  }
                }
              : null,
        ),
        TextField(controller: _title, decoration: const InputDecoration(labelText: 'Title')),
        TextField(controller: _number, decoration: const InputDecoration(labelText: 'Document number')),
        TextField(controller: _issuer, decoration: const InputDecoration(labelText: 'Issuing authority')),
        TextField(controller: _country, decoration: const InputDecoration(labelText: 'Issuing country')),
        AccountingDateField(controller: _issue, label: 'Issue date'),
        AccountingDateField(controller: _from, label: 'Valid from'),
        DropdownButtonFormField<String>(
          initialValue: _expiryState,
          decoration: const InputDecoration(labelText: 'Expiry'),
          items: const [
            DropdownMenuItem(value: 'dated', child: Text('Has an expiry date')),
            DropdownMenuItem(value: 'no_expiry', child: Text('No expiry')),
            DropdownMenuItem(value: 'not_applicable', child: Text('Not applicable')),
            DropdownMenuItem(value: 'unknown', child: Text('Unknown')),
          ],
          onChanged: (value) {
            if (value != null) {
              setState(() => _expiryState = value);
            }
          },
        ),
        if (_expiryState == 'dated') AccountingDateField(controller: _expiry, label: 'Expiry date'),
        if (_needsException)
          TextField(
            controller: _exception,
            decoration: const InputDecoration(
              labelText: 'Reason there is no expiry',
              helperText: 'At least 8 characters. This reason is saved with the document.',
            ),
          ),
        if (widget.types.isEmpty)
          const ZoomNotice(
            'No document types are available for this section.',
            tone: ZoomTone.warning,
          ),
        AccountingDateField(controller: _reviewOn, label: 'Review date'),
        AccountingDateField(controller: _notice, label: 'Notice deadline'),
        TextField(
          controller: _period,
          decoration: const InputDecoration(labelText: 'Reporting period YYYY-MM'),
        ),
        TextField(controller: _notes, decoration: const InputDecoration(labelText: 'Notes')),
        if (_suggestion != null)
          ZoomNotice(_suggestion!),
        ZoomButtonRow(
          children: [
            ZoomPrimaryButton(
              label: 'Save metadata',
              onPressed: !widget.canEdit || _busy ? null : () => _save(),
            ),
            ZoomOutlineButton(
              label: 'Read file locally',
              onPressed: widget.sample || _busy ? null : _readFile,
            ),
            if (id is String && id.isNotEmpty) ...[
              ZoomOutlineButton(
                label: 'Upload renewal',
                onPressed: !widget.canEdit || _busy ? null : () => _save(predecessor: id),
              ),
              if (widget.canDownload)
                ZoomOutlineButton(label: 'View document', onPressed: _downloadOriginal),
            ],
            ZoomQuietButton(label: 'Close', onPressed: widget.onClose),
          ],
        ),
        if (id is String && id.isNotEmpty && !widget.sample && widget.sales != null)
          AttachmentsPanel(
            sales: widget.sales!,
            token: widget.token,
            companyId: widget.companyId,
            sourceKind: 'asset-documents',
            sourceId: id,
            canWrite: widget.canEdit,
            canManage: widget.canEdit,
          ),
        if (_history.isNotEmpty) ...[
          const SizedBox(height: ZoomSpace.section),
          const Text('Versions', style: ZoomType.sectionTitle),
          for (final row in _history)
            Text(
              '${row['document_type'] ?? ''} ${row['expiry_date'] ?? row['valid_from'] ?? ''} ${expiryLabel(row)}'
              '${row['renewal_gap'] == null ? '' : ' · Gap until ${row['renewal_gap']}. Both versions are kept.'}',
              style: ZoomType.body,
            ),
        ],
        if (widget.sample) ...[
          const SizedBox(height: ZoomSpace.field),
          const ExpiryTag(state: 'expiring', days: 16),
          const SizedBox(height: ZoomSpace.chip),
          const ExpiryTag(state: 'no_expiry'),
          const SizedBox(height: ZoomSpace.chip),
          const ExpiryTag(state: 'unknown'),
        ],
      ],
    );
  }
}

String _contentType(String name) {
  final lower = name.toLowerCase();
  if (lower.endsWith('.png')) {
    return 'image/png';
  }
  if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) {
    return 'image/jpeg';
  }
  return 'application/pdf';
}

String _query(Map<String, String> params) {
  final text = params.entries
      .where((entry) => entry.value.isNotEmpty)
      .map(
        (entry) =>
            '${Uri.encodeQueryComponent(entry.key)}=${Uri.encodeQueryComponent(entry.value)}',
      )
      .join('&');
  return text.isEmpty ? '' : '?$text';
}
