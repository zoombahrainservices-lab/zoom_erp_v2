import 'dart:typed_data';

import 'package:flutter/material.dart';

import 'attachments_panel.dart';
import 'date_fields.dart';
import 'file_drop.dart';
import 'fleet_catalog.dart';
import 'ledger_api.dart';
import 'local_files.dart';
import 'sales_api.dart';
import 'shell/zoom_nav.dart';
import 'staff_centre.dart';
import 'ui/list_memory.dart';
import 'ui/zoom_control_panel.dart';
import 'ui/zoom_list_view.dart';
import 'ui/zoom_record_form.dart';
import 'zoom_design.dart';

/// Assets, vehicles, documents, assignments, and maintenance. Figures and
/// statuses come from the server. Creating an asset does not post a journal.
class AssetsScreen extends StatefulWidget {
  const AssetsScreen({
    required this.sales,
    required this.token,
    required this.companyId,
    required this.role,
    required this.section,
    this.initialBucket,
    this.initialAssetId,
    this.initialDocumentId,
    this.pickFile,
    this.pickFiles,
    super.key,
  });

  final SalesApi sales;
  final String token;
  final String companyId;
  final String role;
  final String section;
  final String? initialBucket;
  final String? initialAssetId;
  final String? initialDocumentId;
  final Future<PickedLocalFile?> Function()? pickFile;
  final Future<List<PickedLocalFile>> Function()? pickFiles;

  @override
  State<AssetsScreen> createState() => _AssetsScreenState();
}

class _AssetsScreenState extends State<AssetsScreen> with RefreshOnChange {
  final _search = TextEditingController();
  final _generation = LoadGeneration();
  Map<String, dynamic> _payload = const {};
  List<Map<String, dynamic>> _rows = const [];
  Map<String, dynamic>? _open;
  Map<String, dynamic>? _openDocument;
  List<Map<String, dynamic>> _documentTypes = const [];
  String _sheet = 'Details';
  var _loading = true;
  String? _error;

  bool get _canWrite =>
      widget.role == 'company_administrator' || widget.role == 'accountant';
  bool get _admin => widget.role == 'company_administrator';

  @override
  void initState() {
    super.initState();
    if (widget.section != 'fleet-categories') {
      _load();
    }
  }

  @override
  void didUpdateWidget(AssetsScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.section != widget.section ||
        oldWidget.companyId != widget.companyId ||
        oldWidget.initialBucket != widget.initialBucket ||
        oldWidget.initialDocumentId != widget.initialDocumentId) {
      _open = null;
      _openDocument = null;
      _documentTypes = const [];
      if (widget.section != 'fleet-categories') {
        _load();
      }
    }
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  void refreshData() => _load();

  String get _path {
    final query = <String, String>{};
    final search = _search.text.trim();
    if (search.isNotEmpty) {
      query['search'] = search;
    }
    if (widget.section == 'fleet-vehicles') {
      query['vehicles'] = 'yes';
    }
    final bucket = widget.initialBucket;
    if (widget.section == 'fleet-documents' && bucket != null && bucket.isNotEmpty) {
      query['bucket'] = bucket;
    }
    final suffix = query.isEmpty ? '' : '?${Uri(queryParameters: query).query}';
    return switch (widget.section) {
      'fleet-overview' => 'companies/${widget.companyId}/asset-dashboard',
      'fleet-documents' =>
        bucket == null || bucket.isEmpty
            ? 'companies/${widget.companyId}/asset-documents$suffix'
            : 'companies/${widget.companyId}/asset-renewals$suffix',
      'fleet-assignments' => 'companies/${widget.companyId}/asset-assignments$suffix',
      'fleet-maintenance' => 'companies/${widget.companyId}/asset-maintenance',
      'fleet-reports' => 'companies/${widget.companyId}/asset-reports',
      'fleet-configuration' => 'companies/${widget.companyId}/asset-settings',
      _ => 'companies/${widget.companyId}/assets$suffix',
    };
  }

  Future<Map<String, dynamic>> _read() async {
    try {
      return await widget.sales.get(widget.token, _path);
    } on LedgerException catch (error) {
      if (error.statusCode != 503) {
        rethrow;
      }
      return widget.sales.get(widget.token, _path);
    }
  }

  Future<void> _load() async {
    final generation = _generation.begin();
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final payload = await _read();
      if (!mounted || !_generation.current(generation)) {
        return;
      }
      var documentTypes = _documentTypes;
      if (widget.section == 'fleet-documents') {
        try {
          final types = await widget.sales.get(
            widget.token,
            'companies/${widget.companyId}/asset-document-types',
          );
          documentTypes = _maps(types['types']);
        } on LedgerException {
          documentTypes = _documentTypes;
        }
      }
      if (!mounted || !_generation.current(generation)) {
        return;
      }
      final key = switch (widget.section) {
        'fleet-documents' =>
          widget.initialBucket == null ? 'documents' : 'items',
        'fleet-assignments' => 'assignments',
        'fleet-maintenance' => 'maintenance',
        _ => 'assets',
      };
      setState(() {
        _payload = payload;
        _rows = _maps(payload[key]);
        _documentTypes = documentTypes;
        _loading = false;
      });
      final documentId = widget.initialDocumentId;
      if (documentId != null && documentId.isNotEmpty && _openDocument == null) {
        await _openFleetDocument(documentId);
      }
      final open = widget.initialAssetId;
      if (open != null && _open == null && _openDocument == null) {
        await _openAsset(open);
      }
    } on LedgerException catch (error) {
      if (!mounted || !_generation.current(generation)) {
        return;
      }
      setState(() {
        _loading = false;
        _error = error.message;
      });
    }
  }

  Future<void> _openFleetDocument(String id) async {
    try {
      final document = await widget.sales.get(
        widget.token,
        'companies/${widget.companyId}/asset-documents/$id',
      );
      if (!mounted) {
        return;
      }
      var types = _documentTypes;
      if (types.isEmpty) {
        try {
          final listed = await widget.sales.get(
            widget.token,
            'companies/${widget.companyId}/asset-document-types',
          );
          types = _maps(listed['types']);
        } on LedgerException {
          types = const [];
        }
      }
      if (!mounted) {
        return;
      }
      setState(() {
        _openDocument = document;
        _documentTypes = types;
      });
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
    }
  }

  void _openRenewal(Map<String, dynamic> row) {
    final assetId = row['asset_id'];
    if (assetId is String && assetId.isNotEmpty) {
      _openAsset(assetId);
      return;
    }
    final staffId = row['staff_id'];
    if (staffId is String && staffId.isNotEmpty) {
      ZoomNav.maybeOf(context)?.open('staff', ZoomOpenArgs(recordId: staffId));
    }
  }

  Future<void> _openAsset(String id) async {
    try {
      final asset = await widget.sales.get(
        widget.token,
        'companies/${widget.companyId}/assets/$id',
      );
      if (mounted) {
        setState(() => _open = asset);
      }
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
    }
  }

  Future<void> _edit({Map<String, dynamic>? asset, bool vehicle = false}) async {
    late final Map<String, dynamic> categories;
    try {
      categories = await widget.sales.get(
        widget.token,
        'companies/${widget.companyId}/asset-categories',
      );
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
      return;
    }
    if (!mounted) {
      return;
    }
    final saved = await showDialog<bool>(
      context: context,
      builder: (context) => _AssetDialog(
        sales: widget.sales,
        token: widget.token,
        companyId: widget.companyId,
        asset: asset,
        categories: _maps(categories['categories']),
        vehicleOnly: vehicle || asset?['category_kind'] == 'vehicle',
        pickFile: widget.pickFile,
        pickFiles: widget.pickFiles,
      ),
    );
    if (saved == true) {
      announceChange();
      await _load();
    }
  }

  Future<void> _newDocument() async {
    late final Map<String, dynamic> types;
    late final Map<String, dynamic> assets;
    try {
      types = await widget.sales.get(
        widget.token,
        'companies/${widget.companyId}/asset-document-types',
      );
      assets = await widget.sales.get(
        widget.token,
        'companies/${widget.companyId}/assets',
      );
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
      return;
    }
    if (!mounted) {
      return;
    }
    final saved = await showDialog<bool>(
      context: context,
      builder: (context) => _DocumentDialog(
        sales: widget.sales,
        token: widget.token,
        companyId: widget.companyId,
        types: _maps(types['types']).where(_fleetDocumentType).toList(),
        assets: _maps(assets['assets']),
      ),
    );
    if (saved == true) {
      announceChange();
      await _load();
    }
  }

  Future<void> _newAssignment() async {
    late final Map<String, dynamic> assets;
    late final Map<String, dynamic> people;
    try {
      assets = await widget.sales.get(
        widget.token,
        'companies/${widget.companyId}/assets',
      );
      people = await widget.sales.get(
        widget.token,
        'companies/${widget.companyId}/people',
      );
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
      return;
    }
    if (!mounted) {
      return;
    }
    final saved = await showDialog<bool>(
      context: context,
      builder: (context) => _AssignmentDialog(
        sales: widget.sales,
        token: widget.token,
        companyId: widget.companyId,
        assets: _maps(assets['assets']),
        people: _maps(people['people']),
      ),
    );
    if (saved == true) {
      announceChange();
      await _load();
    }
  }

  Future<void> _newMaintenance() async {
    late final Map<String, dynamic> assets;
    try {
      assets = await widget.sales.get(
        widget.token,
        'companies/${widget.companyId}/assets',
      );
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
      return;
    }
    if (!mounted) {
      return;
    }
    final saved = await showDialog<bool>(
      context: context,
      builder: (context) => _MaintenanceDialog(
        sales: widget.sales,
        token: widget.token,
        companyId: widget.companyId,
        assets: _maps(assets['assets']),
      ),
    );
    if (saved == true) {
      announceChange();
      await _load();
    }
  }

  bool _fleetDocumentType(Map<String, dynamic> type) {
    final applies = '${type['applies_to']}';
    return applies == 'asset' || applies == 'vehicle' || applies == 'equipment';
  }

  @override
  Widget build(BuildContext context) {
    if (widget.section == 'fleet-categories') {
      return _CategoryPanel(
        sales: widget.sales,
        token: widget.token,
        companyId: widget.companyId,
        canEdit: _admin,
      );
    }
    final open = _open;
    if (open != null && widget.section != 'fleet-configuration') {
      return _detail(open);
    }
    final title = switch (widget.section) {
      'fleet-vehicles' => 'Vehicles',
      'fleet-assignments' => 'Assignments',
      'fleet-maintenance' => 'Maintenance & Inspections',
      'fleet-documents' => 'Documents & Renewals',
      'fleet-reports' => 'Reports',
      'fleet-configuration' => 'Configuration',
      'fleet-overview' => 'Overview',
      _ => 'All Assets',
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ZoomControlPanel(
          crumbs: [
            ZoomCrumb(switch (widget.section) {
              'fleet-overview' || 'fleet-assets' || 'fleet-reports' => 'Assets & Fleet',
              'fleet-categories' || 'fleet-configuration' => 'Settings',
              _ => 'Documents',
            }),
            ZoomCrumb(title),
          ],
          secondaryLabel:
              _canWrite &&
                  (widget.section == 'fleet-assets' ||
                      widget.section == 'fleet-vehicles')
              ? 'Import assets'
              : null,
          onSecondary: ZoomNav.maybeOf(context) == null
              ? null
              : () => ZoomNav.maybeOf(context)?.open(
                  'import-centre',
                  const ZoomOpenArgs(filters: {'type': 'assets'}),
                ),
          primaryLabel: _canWrite && _creates ? _newLabel : null,
          primaryKey: const Key('fleet-new'),
          onPrimary: _canWrite && _creates
              ? () {
                  if (widget.section == 'fleet-documents') {
                    _newDocument();
                  } else if (widget.section == 'fleet-assignments') {
                    _newAssignment();
                  } else if (widget.section == 'fleet-maintenance') {
                    _newMaintenance();
                  } else {
                    _edit(vehicle: widget.section == 'fleet-vehicles');
                  }
                }
              : null,
          search: widget.section == 'fleet-overview' ||
                  widget.section == 'fleet-reports' ||
                  widget.section == 'fleet-configuration'
              ? null
              : ZoomSearchBar(
                  text: _search.text,
                  hint: 'Search reference, name, plate, or VIN',
                  onSearch: (value) {
                    _search.text = value;
                    _load();
                  },
                ),
          onRefresh: _load,
          refreshing: _loading,
        ),
        if (_error != null) ZoomNotice(_error!, tone: ZoomTone.danger),
        if (_openDocument != null)
          DocumentEditor(
            document: _openDocument!,
            types: _documentTypes,
            sample: false,
            canEdit: _canWrite,
            canDownload:
                widget.role == 'company_administrator' ||
                widget.role == 'accountant',
            sales: widget.sales,
            token: widget.token,
            companyId: widget.companyId,
            staffId: null,
            onClose: () => setState(() => _openDocument = null),
            onSaved: (_) => _load(),
          ),
        if (widget.section == 'fleet-overview') _overview(),
        if (widget.section == 'fleet-reports') _reports(),
        if (widget.section == 'fleet-configuration') _configuration(),
        if (_lists)
          ZoomListView<Map<String, dynamic>>(
            columns: _columns(),
            rows: _rows,
            loading: _loading,
            empty: 'Nothing to show.',
            onOpen: (row) {
              if (widget.section == 'fleet-documents') {
                _openRenewal(row);
                return;
              }
              final id = row['asset_id'] ?? row['id'];
              if (id is String && id.isNotEmpty) {
                _openAsset(id);
              }
            },
          ),
        const SizedBox(height: 8),
        const ZoomNotice(
          'Reminders stay inside Zoom while the server is running. Nothing is emailed or sent by WhatsApp. An uploaded file is not proof that a certificate is authentic.',
        ),
      ],
    );
  }

  bool get _creates => widget.section != 'fleet-reports' && widget.section != 'fleet-configuration';

  String get _newLabel => switch (widget.section) {
    'fleet-vehicles' => 'New vehicle',
    'fleet-documents' => 'New document',
    'fleet-assignments' => 'New assignment',
    'fleet-maintenance' => 'New maintenance',
    _ => 'New asset',
  };
  bool get _lists =>
      widget.section == 'fleet-assets' ||
      widget.section == 'fleet-vehicles' ||
      widget.section == 'fleet-documents' ||
      widget.section == 'fleet-assignments' ||
      widget.section == 'fleet-maintenance';

  List<ZoomColumn<Map<String, dynamic>>> _columns() {
    if (widget.section == 'fleet-vehicles') {
      return [
        ZoomColumn(id: 'reference', label: 'Reference', width: 110, text: (row) => '${row['reference'] ?? ''}'),
        ZoomColumn(id: 'name', label: 'Name', width: 160, text: (row) => '${row['name'] ?? ''}'),
        ZoomColumn(id: 'plate', label: 'Plate', width: 120, text: (row) => '${row['plate_number'] ?? ''}'),
        ZoomColumn(id: 'category', label: 'Registration', width: 130, text: (row) => '${row['registration_category'] ?? ''}'),
        ZoomColumn(id: 'vin', label: 'VIN', width: 160, text: (row) => '${row['chassis_vin'] ?? ''}'),
        ZoomColumn(
          id: 'status',
          label: 'Status',
          width: 120,
          text: (row) => '${row['status'] ?? ''}',
          build: (row) => ZoomStatusTag.state('${row['status'] ?? ''}'),
        ),
      ];
    }
    if (widget.section == 'fleet-documents') {
      return [
        ZoomColumn(id: 'type', label: 'Document', width: 160, text: (row) => '${row['document_type'] ?? ''}'),
        ZoomColumn(id: 'reference', label: 'Reference', width: 140, text: (row) => '${row['reference_number'] ?? ''}'),
        ZoomColumn(
          id: 'expiry',
          label: 'Expiry',
          width: 220,
          text: (row) => '${row['expiry_label'] ?? row['expiry_date'] ?? ''}',
          build: (row) => ExpiryTag(
            state: '${row['expiry_state'] ?? 'dated'}',
            days: row['days_remaining'] is num ? (row['days_remaining'] as num).round() : null,
            date: '${row['expiry_date'] ?? ''}',
            confirmed: '${row['review_state'] ?? 'confirmed'}' == 'confirmed',
          ),
        ),
        ZoomColumn(
          id: 'summary',
          label: 'Summary',
          width: 140,
          text: (row) => '${row['summary'] ?? ''}',
          build: (row) => ZoomStatusTag.state('${row['summary'] ?? ''}'),
        ),
      ];
    }
    if (widget.section == 'fleet-assignments') {
      return [
        ZoomColumn(id: 'asset', label: 'Asset', width: 140, text: (row) => '${row['asset_reference'] ?? ''}'),
        ZoomColumn(id: 'person', label: 'Person', width: 140, text: (row) => '${row['assignee_username'] ?? ''}'),
        ZoomColumn(id: 'out', label: 'Handed over', width: 160, text: (row) => '${row['handed_over_at'] ?? ''}'),
        ZoomColumn(id: 'in', label: 'Returned', width: 160, text: (row) => '${row['returned_at'] ?? 'Still out'}'),
      ];
    }
    if (widget.section == 'fleet-maintenance') {
      return [
        ZoomColumn(id: 'asset', label: 'Asset', width: 140, text: (row) => '${row['asset_reference'] ?? ''}'),
        ZoomColumn(id: 'provider', label: 'Provider', width: 160, text: (row) => '${row['provider_name'] ?? ''}'),
        ZoomColumn(id: 'planned', label: 'Planned', width: 120, text: (row) => '${row['planned_on'] ?? ''}'),
        ZoomColumn(
          id: 'result',
          label: 'Result',
          width: 120,
          text: (row) => '${row['result'] ?? ''}',
          build: (row) => ZoomStatusTag.state('${row['result'] ?? ''}'),
        ),
      ];
    }
    return [
      ZoomColumn(
        id: 'reference',
        label: 'Reference',
        width: 120,
        text: (row) => '${row['asset_reference'] ?? row['reference'] ?? ''}',
      ),
      ZoomColumn(
        id: 'name',
        label: 'Name',
        width: 180,
        text: (row) =>
            '${row['asset_name'] ?? row['name'] ?? row['document_type'] ?? row['provider_name'] ?? ''}',
      ),
      ZoomColumn(
        id: 'status',
        label: 'Status',
        width: 140,
        text: (row) =>
            '${row['summary'] ?? row['status'] ?? row['result'] ?? ''}',
        build: (row) => ZoomStatusTag.state(
          '${row['summary'] ?? row['status'] ?? row['result'] ?? ''}',
        ),
      ),
      ZoomColumn(
        id: 'detail',
        label: 'Detail',
        width: 160,
        text: (row) =>
            '${row['plate_number'] ?? row['lifecycle'] ?? row['location'] ?? ''}',
      ),
    ];
  }

  Widget _overview() {
    final counts = _payload['counts'];
    final map = counts is Map ? Map<String, dynamic>.from(counts) : const <String, dynamic>{};
    final cards = [
      ('Due today', map['due_today'], 'due_today'),
      ('Due soon', map['due_soon'], 'due_soon'),
      ('Overdue', map['overdue'], 'overdue'),
      ('Failed', map['failed'], 'failed'),
      ('Missing', map['missing'], 'missing'),
    ];
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
        child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Use New asset to add a vehicle or any other item. A vehicle is an asset in the Vehicles category.',
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final card in cards)
                ActionChip(
                  label: Text('${card.$1}: ${card.$2 ?? 0}'),
                  onPressed: () => ZoomNav.maybeOf(context)?.open(
                    'fleet-documents',
                    ZoomOpenArgs(filters: {'bucket': card.$3}),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _reports() {
    final note = _payload['cost_note'] ?? _payload['depreciation'];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('${_payload['renewals'] ?? _payload}', style: ZoomType.body),
        const SizedBox(height: 8),
        ZoomNotice(
          note is Map ? '${note['note'] ?? note}' : '$note',
        ),
      ],
    );
  }

  Widget _configuration() {
    if (!_admin) {
      return const ZoomNotice(
        'Configuration is limited to a company administrator.',
        tone: ZoomTone.warning,
      );
    }
    final offsets = _payload['reminder_offsets'];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'Reminder offsets: ${offsets ?? '60, 30, 14, 7, 0, and overdue'}.',
          style: ZoomType.body,
        ),
        const SizedBox(height: 8),
        const ZoomNotice(
          'Registration renewal eligibility, document expiry, inspection interval, and reminder lead times are separate settings. Bahrain defaults are recorded with their source and are not a live government connection.',
        ),
      ],
    );
  }

  Widget _detail(Map<String, dynamic> asset) {
    final reference = '${asset['reference'] ?? ''}';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ZoomRecordForm(
          crumbs: [
            ZoomCrumb('Documents', onTap: () => setState(() => _open = null)),
            ZoomCrumb(reference),
          ],
          title: reference,
          kind: 'Asset',
          titleTag: ZoomStatusTag.state('${asset['status'] ?? ''}'),
          related: [
            TextButton(
              onPressed: () => ZoomNav.maybeOf(context)?.open('fleet-documents'),
              child: const Text('Documents'),
            ),
            TextButton(
              onPressed: () => ZoomNav.maybeOf(context)?.open('fleet-assignments'),
              child: const Text('Assignments'),
            ),
            TextButton(
              onPressed: () => ZoomNav.maybeOf(context)?.open('fleet-maintenance'),
              child: const Text('Maintenance'),
            ),
          ],
          actions: [
            if (_canWrite)
              ZoomPrimaryButton(label: 'Edit', onPressed: () => _edit(asset: asset)),
          ],
          children: [
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final label in ['Details', 'Vehicle', 'Warnings', 'Files'])
                  ChoiceChip(
                    label: Text(label),
                    selected: _sheet == label,
                    onSelected: (_) => setState(() => _sheet = label),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            if (_sheet == 'Details') _facts(asset),
            if (_sheet == 'Vehicle') ...[
              _vehicle(asset),
              if (asset['vehicle'] is Map)
                _VehicleDocuments(
                  key: ValueKey('vehicle-files-${asset['id']}'),
                  sales: widget.sales,
                  token: widget.token,
                  companyId: widget.companyId,
                  assetId: '${asset['id']}',
                ),
            ],
            if (_sheet == 'Warnings') _warnings(asset),
            if (_sheet == 'Files')
              AttachmentsPanel(
                sales: widget.sales,
                token: widget.token,
                companyId: widget.companyId,
                sourceKind: 'assets',
                sourceId: '${asset['id']}',
                canWrite: _canWrite,
                canManage: _admin,
              ),
          ],
        ),
      ],
    );
  }

  Widget _facts(Map<String, dynamic> asset) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('${asset['name'] ?? ''}', style: ZoomType.sectionTitle),
        const SizedBox(height: 4),
        Text(
          '${asset['category_name'] ?? ''} · ${asset['ownership_class'] ?? ''} · ${asset['location'] ?? ''}',
          style: ZoomType.body,
        ),
        const SizedBox(height: 8),
        Text('${asset['description'] ?? ''}', style: ZoomType.body),
        const SizedBox(height: 8),
        const ZoomNotice(
          'This register does not post a journal. Book value and depreciation are not calculated.',
        ),
      ],
    );
  }

  Widget _vehicle(Map<String, dynamic> asset) {
    final vehicle = asset['vehicle'];
    if (vehicle is! Map) {
      return const Text('This asset has no vehicle record.');
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Plate ${asset['plate_number'] ?? ''}', style: ZoomType.body),
        Text('VIN ${asset['chassis_vin'] ?? ''}', style: ZoomType.body),
        Text(
          'Category ${asset['registration_category'] ?? ''}. A plate is not the vehicle identity.',
          style: ZoomType.muted,
        ),
        Text(
          'Odometer ${asset['odometer'] ?? ''} ${asset['odometer_unit'] ?? ''}',
          style: ZoomType.body,
        ),
      ],
    );
  }

  Widget _warnings(Map<String, dynamic> asset) {
    final warnings = _maps(asset['warnings']);
    if (warnings.isEmpty) {
      return const Text('No current document or inspection warning.');
    }
    return Column(
      children: [
        for (final warning in warnings)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: ZoomNotice(
              '${warning['message'] ?? warning['kind']}',
              tone: ZoomTone.warning,
            ),
          ),
      ],
    );
  }
}

class _VehicleDocuments extends StatefulWidget {
  const _VehicleDocuments({
    required this.sales,
    required this.token,
    required this.companyId,
    required this.assetId,
    super.key,
  });

  final SalesApi sales;
  final String token;
  final String companyId;
  final String assetId;

  @override
  State<_VehicleDocuments> createState() => _VehicleDocumentsState();
}

class _VehicleDocumentsState extends State<_VehicleDocuments> {
  List<Map<String, dynamic>> _rows = const [];
  var _loading = true;
  var _busy = false;
  String? _error;
  String? _notice;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final rows = await widget.sales.attachments(
        widget.token,
        widget.companyId,
        'assets',
        widget.assetId,
      );
      if (mounted) {
        setState(() {
          _rows = rows;
          _loading = false;
        });
      }
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = error.message;
        });
      }
    }
  }

  Future<void> _download(Map<String, dynamic> row) async {
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      final bytes = await widget.sales.attachmentBytes(
        widget.token,
        widget.companyId,
        '${row['id']}',
        inline: false,
      );
      final saved = await saveChosenCopy(
        '${row['file_name'] ?? 'document'}',
        bytes,
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        if (saved != null) {
          _notice = 'Saved a copy. The original file was not changed.';
        }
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
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 16),
        const Text('Documents', style: ZoomType.sectionTitle),
        if (_error != null) ZoomNotice(_error!, tone: ZoomTone.danger),
        if (_notice != null) ZoomNotice(_notice!),
        if (_loading)
          const Text('Loading documents.')
        else if (_rows.isEmpty)
          const Text(
            'No file is stored on this vehicle yet. Use Edit to upload the registration or insurance.',
          )
        else
          for (final row in _rows) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: Text(
                    _fileLabel(row),
                    style: ZoomType.body,
                  ),
                ),
                ZoomOutlineButton(
                  key: Key('vehicle-download-${row['id']}'),
                  label: 'Download',
                  onPressed: _busy ? null : () => _download(row),
                ),
              ],
            ),
          ],
      ],
    );
  }

  String _fileLabel(Map<String, dynamic> row) {
    final name = '${row['file_name'] ?? 'Document'}';
    final kind = '${row['description'] ?? ''}'.trim();
    return kind.isEmpty ? name : '$kind · $name';
  }
}

class _StagedVehicleFile {
  const _StagedVehicleFile({
    required this.name,
    required this.bytes,
    required this.contentType,
  });

  final String name;
  final Uint8List bytes;
  final String contentType;
}

class _ReviewedVehicleDoc {
  _ReviewedVehicleDoc({
    required this.fileName,
    required this.kind,
    required this.role,
    required this.message,
    required this.status,
    required this.accepted,
    required this.fields,
    required this.choices,
    required this.pages,
  });

  final String fileName;
  final String kind;
  final String role;
  String message;
  final String status;
  final bool accepted;
  final List<Map<String, dynamic>> fields;
  final List<Map<String, dynamic>> choices;
  final List<int> pages;
  var confirmed = false;
  int? chosen;
}

class _AssetDialog extends StatefulWidget {
  const _AssetDialog({
    required this.sales,
    required this.token,
    required this.companyId,
    required this.categories,
    this.asset,
    this.vehicleOnly = false,
    this.pickFile,
    this.pickFiles,
  });

  final SalesApi sales;
  final String token;
  final String companyId;
  final List<Map<String, dynamic>> categories;
  final Map<String, dynamic>? asset;
  final bool vehicleOnly;
  final Future<PickedLocalFile?> Function()? pickFile;
  final Future<List<PickedLocalFile>> Function()? pickFiles;

  @override
  State<_AssetDialog> createState() => _AssetDialogState();
}

class _AssetDialogState extends State<_AssetDialog> {
  final _reference = TextEditingController();
  final _name = TextEditingController();
  final _location = TextEditingController();
  final _plate = TextEditingController();
  final _vin = TextEditingController();
  final _makeCustom = TextEditingController();
  final _modelCustom = TextEditingController();
  final _insurerCustom = TextEditingController();
  final _year = TextEditingController();
  String? _makeChoice;
  String? _modelChoice;
  String? _insurerChoice;
  final _serial = TextEditingController();
  final _acquired = TextEditingController();
  final _registrationNo = TextEditingController();
  final _registrationIssued = TextEditingController();
  final _registrationExpiry = TextEditingController();
  final _policyNo = TextEditingController();
  final _insuranceIssued = TextEditingController();
  final _insuranceExpiry = TextEditingController();
  final _owner = TextEditingController();
  final _insured = TextEditingController();
  final _inspectionNo = TextEditingController();
  final _inspectionDate = TextEditingController();
  final _inspectionDue = TextEditingController();
  final _inspectionResult = TextEditingController();
  String? _category;
  var _ownership = 'owned';
  var _registrationCategory = 'Private';
  var _fuel = 'Petrol';
  final List<_StagedVehicleFile> _staged = [];
  final List<_ReviewedVehicleDoc> _aside = [];
  List<_ReviewedVehicleDoc> _docs = [];
  List<Map<String, dynamic>> _conflicts = [];
  final _locked = <String>{};
  final _origin = <String, String>{};
  final _sources = <String, String>{};
  var _applying = false;
  Map<String, dynamic>? _service;
  String? _progress;
  List<Map<String, dynamic>> _stored = const [];
  String? _persistedId;
  int? _persistedVersion;
  var _registrationRecorded = false;
  var _insuranceRecorded = false;
  var _inspectionRecorded = false;
  String? _notice;

  @override
  void initState() {
    super.initState();
    final asset = widget.asset;
    _reference.text = '${asset?['reference'] ?? ''}';
    _name.text = '${asset?['name'] ?? ''}';
    _location.text = '${asset?['location'] ?? ''}';
    _plate.text = '${asset?['plate_number'] ?? ''}';
    _vin.text = '${asset?['chassis_vin'] ?? ''}';
    _category = asset?['category_id'] as String?;
    _ownership = '${asset?['ownership_class'] ?? 'owned'}';
    final known = '${asset?['registration_category'] ?? ''}';
    if (known.isNotEmpty) {
      _registrationCategory = known;
    }
    final vehicle = asset?['vehicle'];
    if (vehicle is Map) {
      final make = '${vehicle['make'] ?? ''}'.trim();
      final model = '${vehicle['model'] ?? ''}'.trim();
      if (make.isNotEmpty) {
        _makeChoice = make;
        _locked.add('make');
      }
      if (model.isNotEmpty) {
        _modelChoice = model;
        _locked.add('model');
      }
      final year = '${vehicle['manufacture_year'] ?? ''}'.trim();
      if (year.isNotEmpty && year.toLowerCase() != 'null') {
        _year.text = year;
      }
      final fuel = '${vehicle['fuel_type'] ?? ''}'.trim();
      if (fuel.isNotEmpty) {
        _fuel = fuel;
      }
    }
    if (widget.vehicleOnly && _category == null) {
      for (final category in widget.categories) {
        if (category['kind'] == 'vehicle') {
          _category = '${category['id']}';
          break;
        }
      }
    }
    final id = asset?['id'];
    if (id is String && id.isNotEmpty && _vehicle) {
      _loadStored(id);
    }
    _keep('name', _name);
    _keep('plate_number', _plate);
    _keep('chassis_vin', _vin);
    _keep('manufacture_year', _year);
    _keep('registration_number', _registrationNo);
    _keep('registration_issue', _registrationIssued);
    _keep('registration_expiry', _registrationExpiry);
    _keep('registered_owner', _owner);
    _keep('insurer', _insurerCustom);
    _keep('policy_number', _policyNo);
    _keep('insurance_issue', _insuranceIssued);
    _keep('insurance_expiry', _insuranceExpiry);
    _keep('insured_party', _insured);
    _keep('inspection_certificate', _inspectionNo);
    _keep('inspection_date', _inspectionDate);
    _keep('inspection_due', _inspectionDue);
    _keep('inspection_result', _inspectionResult);
    final savedCategory = '${asset?['registration_category'] ?? ''}'.trim();
    if (savedCategory.isNotEmpty) {
      _locked.add('registration_category');
    }
  }

  void _keep(String field, TextEditingController controller) {
    if (controller.text.trim().isNotEmpty) {
      _locked.add(field);
    }
    controller.addListener(() {
      if (_applying) {
        return;
      }
      _locked.add(field);
    });
  }
  var _busy = false;
  String? _error;

  @override
  void dispose() {
    _reference.dispose();
    _name.dispose();
    _location.dispose();
    _plate.dispose();
    _vin.dispose();
    _makeCustom.dispose();
    _modelCustom.dispose();
    _insurerCustom.dispose();
    _year.dispose();
    _serial.dispose();
    _acquired.dispose();
    _registrationNo.dispose();
    _registrationIssued.dispose();
    _registrationExpiry.dispose();
    _policyNo.dispose();
    _insuranceIssued.dispose();
    _insuranceExpiry.dispose();
    _owner.dispose();
    _insured.dispose();
    _inspectionNo.dispose();
    _inspectionDate.dispose();
    _inspectionDue.dispose();
    _inspectionResult.dispose();
    super.dispose();
  }

  bool get _vehicle {
    if (widget.vehicleOnly) {
      return true;
    }
    for (final category in widget.categories) {
      if (category['id'] == _category) {
        return category['kind'] == 'vehicle';
      }
    }
    return false;
  }

  String _picked(String? choice, TextEditingController custom) {
    if (choice == null || choice.isEmpty) {
      return '';
    }
    if (choice == addChoice) {
      return custom.text.trim();
    }
    return choice;
  }

  Map<String, List<String>> get _makerCatalog {
    if (_vehicle) {
      return vehicleModels;
    }
    if (_assetKind == 'computer') {
      return computerModels;
    }
    return equipmentModels;
  }

  String? get _assetKind {
    for (final category in widget.categories) {
      if (category['id'] == _category) {
        return '${category['kind']}';
      }
    }
    return null;
  }

  String? get _assetId {
    final current = widget.asset?['id'];
    if (current is String && current.isNotEmpty) {
      return current;
    }
    final persisted = _persistedId;
    if (persisted != null && persisted.isNotEmpty) {
      return persisted;
    }
    return null;
  }

  int? get _currentVersion {
    if (_persistedVersion != null) {
      return _persistedVersion;
    }
    final version = widget.asset?['version'];
    if (version is int) {
      return version;
    }
    if (version is num) {
      return version.round();
    }
    return null;
  }

  Future<void> _loadStored(String assetId) async {
    try {
      final rows = await widget.sales.attachments(
        widget.token,
        widget.companyId,
        'assets',
        assetId,
      );
      if (mounted) {
        setState(() => _stored = rows);
      }
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
    }
  }

  Future<void> _pickVehicleFiles() async {
    try {
      final List<PickedLocalFile> picked;
      if (widget.pickFiles != null) {
        picked = await widget.pickFiles!();
      } else if (widget.pickFile != null) {
        final one = await widget.pickFile!();
        picked = [if (one != null) one];
      } else {
        picked = await pickVehicleDocuments();
      }
      if (picked.isEmpty || !mounted) {
        return;
      }
      await _addVehicleFiles(picked);
    } on LocalFileException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
    }
  }

  void _noteUnsupported(String name) {
    _aside.removeWhere((doc) => doc.fileName == name);
    _aside.add(
      _ReviewedVehicleDoc(
        fileName: name,
        kind: 'unsupported',
        role: 'rejected',
        message:
            'Unsupported format. Use a PDF, JPG, or PNG. A CV, spreadsheet, or program is not accepted.',
        status: 'Unsupported format',
        accepted: false,
        fields: const [],
        choices: const [],
        pages: const [],
      ),
    );
  }

  void _showAside() {
    _docs = [
      ..._docs.where((doc) => doc.kind != 'unsupported'),
      ..._aside,
    ];
  }

  Future<void> _addVehicleFiles(List<PickedLocalFile> incoming) async {
    final accepted = <_StagedVehicleFile>[];
    for (final file in incoming) {
      final type = uploadContentType(file.name);
      if (type != 'application/pdf' &&
          type != 'image/jpeg' &&
          type != 'image/png') {
        _noteUnsupported(file.name);
        continue;
      }
      accepted.add(
        _StagedVehicleFile(
          name: file.name,
          bytes: file.bytes,
          contentType: type,
        ),
      );
    }
    if (accepted.isEmpty) {
      setState(() {
        _showAside();
        _error = null;
      });
      return;
    }
    setState(() {
      _staged.addAll(accepted);
      _busy = true;
      _error = null;
      _notice = null;
      _progress = 'Reading ${_staged.length} file${_staged.length == 1 ? '' : 's'}…';
    });
    await _reviewStaged();
  }

  Future<void> _reviewStaged() async {
    try {
      final body = await widget.sales.suggestVehicleFiles(
        widget.token,
        widget.companyId,
        [
          for (final file in _staged)
            (name: file.name, bytes: file.bytes, contentType: file.contentType),
        ],
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _progress = null;
        _service = body['service'] is Map
            ? Map<String, dynamic>.from(body['service'] as Map)
            : _service;
        _docs = _docsFrom(body['documents']);
        _showAside();
        _conflicts = [
          for (final row in body['conflicts'] is List ? body['conflicts'] as List : const [])
            if (row is Map) Map<String, dynamic>.from(row),
        ];
        _applyProposals(body['proposals']);
      });
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() {
          _busy = false;
          _progress = null;
          _error = error.message;
        });
      }
    }
  }

  Future<void> _retryModel() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final body = await widget.sales.localModel(widget.token, widget.companyId);
      if (!mounted) {
        return;
      }
      setState(() => _service = body);
      if (_staged.isEmpty) {
        setState(() => _busy = false);
        return;
      }
      await _reviewStaged();
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = error.message;
        });
      }
    }
  }

  List<_ReviewedVehicleDoc> _docsFrom(Object? raw) {
    if (raw is! List) {
      return const [];
    }
    return [
      for (final row in raw)
        if (row is Map)
          _ReviewedVehicleDoc(
            fileName: '${row['file_name'] ?? ''}',
            kind: '${row['kind'] ?? ''}',
            role: '${row['role'] ?? ''}',
            message: '${row['message'] ?? ''}',
            status: '${row['status'] ?? ''}',
            accepted: row['accepted'] == true,
            pages: [
              for (final page in row['pages'] is List ? row['pages'] as List : const [])
                if (page is int) page else if (page is num) page.round(),
            ],
            fields: [
              for (final field in row['fields'] is List ? row['fields'] as List : const [])
                if (field is Map) Map<String, dynamic>.from(field),
            ],
            choices: [
              for (final choice in row['choices'] is List ? row['choices'] as List : const [])
                if (choice is Map) Map<String, dynamic>.from(choice),
            ],
          ),
    ];
  }

  void _applyProposals(Object? raw) {
    final proposed = <String>{};
    if (raw is List) {
      for (final row in raw) {
        if (row is! Map) {
          continue;
        }
        final field = '${row['field'] ?? ''}';
        final value = '${row['value'] ?? ''}'.trim();
        if (field.isEmpty || value.isEmpty) {
          continue;
        }
        proposed.add(field);
        _writeField(
          field,
          value,
          '${row['file_name'] ?? ''}',
          row['page'] is int ? row['page'] as int : int.tryParse('${row['page']}') ?? 1,
        );
      }
    }
    if (proposed.contains('registered_owner') && _origin.containsKey('name')) {
      proposed.add('name');
    }
    for (final field in _origin.keys.toList()) {
      if (_locked.contains(field) || proposed.contains(field)) {
        continue;
      }
      _writeField(field, '', _origin[field] ?? '', 0, force: true);
      _origin.remove(field);
      _sources.remove(field);
    }
  }

  void _writeField(
    String field,
    String value,
    String fileName,
    int page, {
    bool force = false,
  }) {
    if (!force && _locked.contains(field)) {
      return;
    }
    final current = _fieldText(field);
    final previous = _origin[field];
    if (!force &&
        current.isNotEmpty &&
        current != value &&
        previous != null &&
        previous != fileName) {
      return;
    }
    if (!force && current.isNotEmpty && previous == null && value.isNotEmpty) {
      return;
    }
    _applying = true;
    _setField(field, value);
    _applying = false;
    if (value.isEmpty) {
      _origin.remove(field);
      _sources.remove(field);
      return;
    }
    _origin[field] = fileName;
    _sources[field] = page > 0 ? '$fileName · page $page' : fileName;
    if (field == 'registered_owner' &&
        _name.text.trim() == value &&
        !_locked.contains('name')) {
      _origin['name'] = fileName;
      _sources['name'] = _sources[field]!;
    }
  }

  String _fieldText(String field) {
    switch (field) {
      case 'name':
        return _name.text.trim();
      case 'plate_number':
        return _plate.text.trim();
      case 'chassis_vin':
        return _vin.text.trim();
      case 'manufacture_year':
        return _year.text.trim();
      case 'registration_number':
        return _registrationNo.text.trim();
      case 'registration_issue':
        return _registrationIssued.text.trim();
      case 'registration_expiry':
        return _registrationExpiry.text.trim();
      case 'registration_category':
        return _registrationCategory;
      case 'make':
        return _picked(_makeChoice, _makeCustom);
      case 'model':
        return _picked(_modelChoice, _modelCustom);
      case 'registered_owner':
        return _owner.text.trim();
      case 'insurer':
        return _picked(_insurerChoice, _insurerCustom);
      case 'policy_number':
        return _policyNo.text.trim();
      case 'insurance_issue':
        return _insuranceIssued.text.trim();
      case 'insurance_expiry':
        return _insuranceExpiry.text.trim();
      case 'insured_party':
        return _insured.text.trim();
      case 'inspection_certificate':
        return _inspectionNo.text.trim();
      case 'inspection_date':
        return _inspectionDate.text.trim();
      case 'inspection_due':
        return _inspectionDue.text.trim();
      case 'inspection_result':
        return _inspectionResult.text.trim();
      default:
        return '';
    }
  }

  void _setField(String field, String value) {
    switch (field) {
      case 'name':
        _name.text = value;
      case 'plate_number':
        _plate.text = value;
      case 'chassis_vin':
        _vin.text = value;
      case 'manufacture_year':
        _year.text = value;
      case 'registration_number':
        _registrationNo.text = value;
      case 'registration_issue':
        _registrationIssued.text = value;
      case 'registration_expiry':
        _registrationExpiry.text = value;
      case 'registration_category':
        {
          const known = [
            'Private',
            'Commercial',
            'Taxi',
            'Bus',
            'Motorcycle',
            'Public transport',
          ];
          for (final option in known) {
            if (option.toLowerCase() == value.toLowerCase()) {
              _registrationCategory = option;
            }
          }
        }
      case 'make':
        {
          if (value.isEmpty) {
            _makeChoice = null;
            _makeCustom.clear();
          } else {
            _setCatalog(vehicleModels, value, make: true);
          }
        }
      case 'model':
        {
          if (value.isEmpty) {
            _modelChoice = null;
            _modelCustom.clear();
          } else {
            _setCatalog(vehicleModels, value, make: false);
          }
        }
      case 'registered_owner':
        {
          _owner.text = value;
          if (value.isNotEmpty &&
              _name.text.trim().isEmpty &&
              !_locked.contains('name')) {
            _name.text = value;
          }
        }
      case 'insurer':
        {
          if (value.isEmpty) {
            _insurerChoice = null;
            _insurerCustom.clear();
          } else {
            _setInsurer(value);
          }
        }
      case 'policy_number':
        _policyNo.text = value;
      case 'insurance_issue':
        _insuranceIssued.text = value;
      case 'insurance_expiry':
        _insuranceExpiry.text = value;
      case 'insured_party':
        _insured.text = value;
      case 'inspection_certificate':
        _inspectionNo.text = value;
      case 'inspection_date':
        _inspectionDate.text = value;
      case 'inspection_due':
        _inspectionDue.text = value;
      case 'inspection_result':
        _inspectionResult.text = value;
    }
  }

  void _confirmDoc(int index) {
    final doc = _docs[index];
    setState(() {
      doc.confirmed = true;
      for (final field in doc.fields) {
        final name = '${field['field'] ?? ''}';
        final value = '${field['value'] ?? ''}'.trim();
        if (name.isEmpty || value.isEmpty) {
          continue;
        }
        final page = field['page'] is int ? field['page'] as int : 1;
        _writeField(name, value, doc.fileName, page);
      }
    });
  }

  void _chooseDoc(int index, int choice) {
    final doc = _docs[index];
    final selected = doc.choices[choice];
    final plate = '${selected['plate'] ?? ''}'.trim();
    final vin = '${selected['chassis_vin'] ?? ''}'.trim();
    final formPlate = _plate.text.trim();
    final formVin = _vin.text.trim();
    if (formPlate.isNotEmpty &&
        plate.isNotEmpty &&
        formPlate.toLowerCase() != plate.toLowerCase() &&
        formVin.isNotEmpty &&
        vin.isNotEmpty &&
        formVin.toLowerCase() != vin.toLowerCase()) {
      setState(() {
        doc.message = 'These documents may belong to different vehicles.';
      });
      return;
    }
    setState(() {
      doc.chosen = choice;
      if (plate.isNotEmpty) {
        _writeField('plate_number', plate, doc.fileName, doc.pages.isEmpty ? 1 : doc.pages.first);
      }
      if (vin.isNotEmpty) {
        _writeField('chassis_vin', vin, doc.fileName, doc.pages.isEmpty ? 1 : doc.pages.first);
      }
      for (final field in doc.fields) {
        final name = '${field['field'] ?? ''}';
        if (name == 'plate_number' || name == 'chassis_vin') {
          continue;
        }
        final value = '${field['value'] ?? ''}'.trim();
        if (value.isEmpty) {
          continue;
        }
        final page = field['page'] is int ? field['page'] as int : 1;
        _writeField(name, value, doc.fileName, page);
      }
    });
  }

  void _pickConflict(String field, Map<String, dynamic> option) {
    setState(() {
      _locked.remove(field);
      _writeField(
        field,
        '${option['value'] ?? ''}'.trim(),
        '${option['file_name'] ?? ''}',
        option['page'] is int ? option['page'] as int : 1,
        force: true,
      );
      _locked.add(field);
      _conflicts.removeWhere((row) => row['field'] == field);
    });
  }

  Future<void> _removeStaged(int index) async {
    final removed = _staged.removeAt(index);
    for (final field in _origin.keys.toList()) {
      if (_origin[field] == removed.name && !_locked.contains(field)) {
        _applying = true;
        _setField(field, '');
        _applying = false;
        _origin.remove(field);
        _sources.remove(field);
      }
    }
    _docs.removeWhere((doc) => doc.fileName == removed.name);
    if (_staged.isEmpty) {
      setState(() {
        _docs = [];
        _conflicts = [];
        _progress = null;
      });
      return;
    }
    setState(() {
      _busy = true;
      _progress = 'Reading ${_staged.length} file${_staged.length == 1 ? '' : 's'}…';
    });
    await _reviewStaged();
  }

  void _setInsurer(String value) {
    final printed = value.toLowerCase();
    for (final name in bahrainInsurers) {
      final known = name.toLowerCase();
      if (known == printed ||
          (printed.length >= 6 && known.contains(printed)) ||
          (known.length >= 6 && printed.contains(known))) {
        _insurerChoice = name;
        _insurerCustom.clear();
        return;
      }
    }
    _insurerChoice = addChoice;
    _insurerCustom.text = value;
  }

  void _setCatalog(
    Map<String, List<String>> catalog,
    String value, {
    required bool make,
  }) {
    if (make) {
      for (final name in catalog.keys) {
        if (name.toLowerCase() == value.toLowerCase()) {
          _makeChoice = name;
          _makeCustom.clear();
          _modelChoice = null;
          _modelCustom.clear();
          return;
        }
      }
      _makeChoice = addChoice;
      _makeCustom.text = value;
      _modelChoice = null;
      _modelCustom.clear();
      return;
    }
    final models = modelsFor(catalog, _makeChoice);
    for (final name in models) {
      if (name.toLowerCase() == value.toLowerCase()) {
        _modelChoice = name;
        _modelCustom.clear();
        return;
      }
    }
    _modelChoice = addChoice;
    _modelCustom.text = value;
  }

  Widget _documentUpload() {
    final service = _serviceLine;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text('Upload vehicle documents', style: ZoomType.sectionTitle),
        ZoomFileDrop(
          enabled: !_busy,
          multiple: true,
          extensions: const ['pdf', 'png', 'jpg', 'jpeg'],
          detail: 'PDF, JPG, or PNG. Add several files, or add another later.',
          onRejectedNames: (names) {
            setState(() {
              for (final name in names) {
                _noteUnsupported(name);
              }
              _showAside();
              _error = null;
            });
          },
          onFiles: _addVehicleFiles,
          child: Column(
            children: [
              ZoomOutlineButton(
                key: const Key('vehicle-upload-documents'),
                label: 'Upload vehicle documents',
                onPressed: _busy ? null : _pickVehicleFiles,
              ),
              if (_progress != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(_progress!, style: ZoomType.muted),
                ),
              if (service != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(service, key: const Key('vehicle-model-status')),
                ),
              ZoomOutlineButton(
                key: const Key('vehicle-retry-model'),
                label: 'Retry connection',
                onPressed: _busy ? null : _retryModel,
              ),
              const Padding(
                padding: EdgeInsets.only(top: 4),
                child: Text(
                  'Retry connection re-reads the files already added.',
                  style: ZoomType.muted,
                ),
              ),
            ],
          ),
        ),
        for (var index = 0; index < _docs.length; index++) _docCard(index),
        for (final conflict in _conflicts) _conflictCard(conflict),
        for (final entry in _sources.entries)
          Text(
            '${_fieldLabel(entry.key)} · ${entry.value}',
            style: ZoomType.muted,
          ),
      ],
    );
  }

  String? get _serviceLine {
    final service = _service;
    if (service == null) {
      return null;
    }
    final detail = '${service['detail'] ?? ''}'.trim();
    if (detail.isNotEmpty) {
      return detail;
    }
    final state = '${service['state'] ?? ''}';
    final model = '${service['model'] ?? ''}'.trim();
    switch (state) {
      case 'ready':
        return 'Local AI ready. Model $model answered a check.';
      case 'timed_out':
        return 'Local AI timed out. Model $model did not answer in time.';
      case 'unavailable':
        return 'Local AI unavailable. No model answered a check on this computer.';
      default:
        return null;
    }
  }

  void _removeUnsupported(String fileName) {
    setState(() {
      _aside.removeWhere((item) => item.fileName == fileName);
      _docs.removeWhere(
        (item) => item.kind == 'unsupported' && item.fileName == fileName,
      );
    });
  }

  String _resultHeading(_ReviewedVehicleDoc doc) {
    final message = doc.message.toLowerCase();
    if (doc.role == 'held' || message.contains('different vehicles')) {
      return 'Vehicle mismatch';
    }
    if (doc.kind == 'unsupported' || message.contains('unsupported format')) {
      return 'Unsupported format';
    }
    if (message.contains('unreadable scan') ||
        message.contains('no text') ||
        message.contains('text layer')) {
      return 'Unreadable scan';
    }
    if (doc.role == 'review') {
      return 'Needs review';
    }
    if (doc.role == 'rejected') {
      return 'Unrelated document';
    }
    if (doc.fields.isEmpty && _filledFor(doc).isEmpty) {
      return 'Needs attention';
    }
    return 'Read';
  }

  String _kindLabel(String kind) {
    switch (kind) {
      case 'vehicle_registration':
        return 'vehicle registration';
      case 'vehicle_insurance':
        return 'motor insurance';
      case 'vehicle_inspection':
        return 'inspection certificate';
      case 'cv':
        return 'staff CV';
      case 'unsupported':
        return 'unsupported format';
      case 'unknown':
        return 'an unidentified page';
      default:
        return kind.isEmpty ? 'unknown document' : kind.replaceAll('_', ' ');
    }
  }

  List<String> _filledFor(_ReviewedVehicleDoc doc) {
    final lines = <String>[];
    final seen = <String>{};
    for (final field in doc.fields) {
      final name = '${field['field'] ?? ''}';
      final value = '${field['value'] ?? ''}'.trim();
      if (name.isEmpty || value.isEmpty || !seen.add(name)) {
        continue;
      }
      final page = field['page'] ?? 1;
      lines.add('${_fieldLabel(name)} $value · page $page');
    }
    for (final entry in _sources.entries) {
      final source = entry.value;
      if (source != doc.fileName && !source.startsWith('${doc.fileName} ·')) {
        continue;
      }
      if (!seen.add(entry.key)) {
        continue;
      }
      final value = _fieldText(entry.key);
      if (value.isEmpty) {
        continue;
      }
      lines.add('${_fieldLabel(entry.key)} $value · $source');
    }
    return lines;
  }

  Widget _docCard(int index) {
    final doc = _docs[index];
    final staged = _staged.indexWhere((file) => file.name == doc.fileName);
    final filled = _filledFor(doc);
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(doc.fileName, style: ZoomType.body),
          Text(_resultHeading(doc), key: Key('vehicle-file-result-$index')),
          Text('Read as ${_kindLabel(doc.kind)}.'),
          if (doc.status.isNotEmpty) Text(doc.status, style: ZoomType.muted),
          Text(
            filled.isEmpty
                ? 'No fields were filled.'
                : 'Filled: ${filled.join('; ')}.',
          ),
          if (doc.message.isNotEmpty) Text(doc.message),
          if (doc.role == 'confirm' && !doc.confirmed)
            ZoomOutlineButton(
              key: Key('vehicle-use-doc-$index'),
              label: 'Use these details',
              onPressed: _busy ? null : () => _confirmDoc(index),
            ),
          if (doc.role == 'choose' && doc.chosen == null)
            for (var choice = 0; choice < doc.choices.length; choice++)
              ZoomOutlineButton(
                key: Key('vehicle-choice-$index-$choice'),
                label:
                    'Use plate ${doc.choices[choice]['plate'] ?? ''} chassis ${doc.choices[choice]['chassis_vin'] ?? ''}',
                onPressed: _busy ? null : () => _chooseDoc(index, choice),
              ),
          if (doc.kind == 'unsupported')
            ZoomQuietButton(
              key: Key('vehicle-remove-unsupported-$index'),
              label: 'Remove',
              onPressed: _busy ? null : () => _removeUnsupported(doc.fileName),
            )
          else if (staged >= 0)
            ZoomQuietButton(
              key: Key('vehicle-remove-$staged'),
              label: 'Remove',
              onPressed: _busy ? null : () => _removeStaged(staged),
            ),
        ],
      ),
    );
  }

  Widget _conflictCard(Map<String, dynamic> conflict) {
    final field = '${conflict['field'] ?? ''}';
    final options = conflict['options'];
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('${_fieldLabel(field)} has two printed values. Choose one.'),
          if (options is List)
            for (final option in options)
              if (option is Map)
                ZoomOutlineButton(
                  label:
                      '${option['value']} · ${option['file_name']} · page ${option['page']}',
                  onPressed: _busy
                      ? null
                      : () => _pickConflict(field, Map<String, dynamic>.from(option)),
                ),
        ],
      ),
    );
  }

  String _fieldLabel(String field) {
    switch (field) {
      case 'plate_number':
        return 'Plate number';
      case 'chassis_vin':
        return 'Chassis';
      case 'registration_number':
        return 'Registration number';
      case 'registration_issue':
        return 'Registration issue';
      case 'registration_expiry':
        return 'Registration expiry';
      case 'registered_owner':
        return 'Registered owner';
      case 'policy_number':
        return 'Policy number';
      case 'insurer':
        return 'Insurer';
      case 'insured_party':
        return 'Insured party';
      case 'insurance_issue':
        return 'Insurance issue';
      case 'insurance_expiry':
        return 'Insurance expiry';
      case 'inspection_certificate':
        return 'Inspection certificate';
      case 'inspection_date':
        return 'Inspection date';
      case 'inspection_due':
        return 'Inspection due';
      case 'inspection_result':
        return 'Inspection result';
      default:
        return field;
    }
  }

  String? _storeDescription(String fileName) {
    final docs = _docs.where((doc) => doc.fileName == fileName);
    var licence = false;
    var insurance = false;
    var inspection = false;
    var maintenance = false;
    for (final doc in docs) {
      if (doc.role == 'rejected' || doc.role == 'held' || doc.role == 'review') {
        continue;
      }
      if (doc.role == 'confirm' && !doc.confirmed) {
        continue;
      }
      if (doc.role == 'choose' && doc.chosen == null) {
        continue;
      }
      if (!doc.accepted) {
        continue;
      }
      if (doc.kind == 'vehicle_registration') {
        licence = true;
      } else if (doc.kind == 'vehicle_insurance') {
        insurance = true;
      } else if (doc.kind == 'vehicle_inspection') {
        inspection = true;
      } else if (doc.role == 'maintenance') {
        maintenance = true;
      }
    }
    if (licence) {
      return 'Vehicle licence';
    }
    if (insurance) {
      return 'Insurance';
    }
    if (inspection) {
      return 'Inspection';
    }
    if (maintenance) {
      return 'Maintenance';
    }
    return null;
  }

  Future<void> _downloadStored(Map<String, dynamic> row) async {
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      final bytes = await widget.sales.attachmentBytes(
        widget.token,
        widget.companyId,
        '${row['id']}',
        inline: false,
      );
      final saved = await saveChosenCopy(
        '${row['file_name'] ?? 'document'}',
        bytes,
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        if (saved != null) {
          _notice = 'Saved a copy. The original file was not changed.';
        }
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

  Future<void> _uploadCopy(
    String assetId,
    String description,
    PickedProof file,
  ) {
    return widget.sales.uploadAttachment(
      widget.token,
      widget.companyId,
      sourceKind: 'assets',
      sourceId: assetId,
      fileName: file.name,
      bytes: file.bytes,
      contentType: uploadContentType(file.name),
      category: 'supporting',
      description: description,
    );
  }

  Future<bool> _savePaper({
    required String assetId,
    required String typeCode,
    required String reference,
    required String issuer,
    required String issued,
    required String expiry,
    String inspectionDate = '',
    String nextDue = '',
    String result = '',
    String notes = '',
  }) async {
    if (reference.isEmpty &&
        issuer.isEmpty &&
        issued.isEmpty &&
        expiry.isEmpty &&
        inspectionDate.isEmpty &&
        nextDue.isEmpty &&
        notes.isEmpty) {
      return false;
    }
    final types = await widget.sales.get(
      widget.token,
      'companies/${widget.companyId}/asset-document-types',
    );
    String? typeId;
    for (final type in _maps(types['types'])) {
      if (type['code'] == typeCode) {
        typeId = '${type['id']}';
      }
    }
    if (typeId == null) {
      return false;
    }
    await widget.sales.command(
      widget.token,
      widget.companyId,
      'asset-documents',
      {
        'asset_id': assetId,
        'document_type_id': typeId,
        'reference_number': reference,
        'issuer_name': issuer,
        'issue_date': issued,
        'expiry_date': expiry,
        'no_expiry': false,
        if (inspectionDate.isNotEmpty) 'inspection_date': inspectionDate,
        if (nextDue.isNotEmpty) 'next_inspection_due': nextDue,
        if (result.isNotEmpty) 'inspection_result': result,
        if (notes.isNotEmpty) 'notes': notes,
      },
    );
    return true;
  }

  String? _missingEssentials() {
    final missing = <String>[
      if (_reference.text.trim().isEmpty) 'fleet reference',
      if (_name.text.trim().isEmpty) 'vehicle name',
      if (_plate.text.trim().isEmpty) 'plate number',
      if (_vin.text.trim().isEmpty) 'chassis',
      if (_owner.text.trim().isEmpty) 'registered owner',
    ];
    if (missing.isEmpty) {
      return null;
    }
    final list = missing.join(', ');
    return 'Enter the $list before saving. Insurance, inspection, and the other details can wait.';
  }

  Future<void> _save() async {
    if (_vehicle) {
      final missing = _missingEssentials();
      if (missing != null) {
        setState(() => _error = missing);
        return;
      }
    }
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    final existing = _assetId;
    final version = _currentVersion;
    final body = <String, Object?>{
      'reference': _reference.text.trim(),
      'name': _name.text.trim(),
      'category_id': _category,
      'location': _location.text.trim(),
      'ownership_class': _ownership,
      'status': widget.asset?['status'] ?? 'available',
      if (existing != null && version != null) 'version': version,
      if (!_vehicle) 'serial_number': _serial.text.trim(),
      if (!_vehicle) 'acquisition_date': _acquired.text.trim(),
      if (!_vehicle) 'manufacturer': _picked(_makeChoice, _makeCustom),
      if (!_vehicle) 'model': _picked(_modelChoice, _modelCustom),
      if (_vehicle)
        'vehicle': {
          'plate_number': _plate.text.trim(),
          'registration_category': _registrationCategory,
          'chassis_vin': _vin.text.trim(),
          'make': _picked(_makeChoice, _makeCustom),
          'model': _picked(_modelChoice, _modelCustom),
          if (int.tryParse(_year.text.trim()) != null)
            'manufacture_year': int.parse(_year.text.trim()),
          'fuel_type': _fuel,
        },
    };
    try {
      final Map<String, dynamic> saved;
      if (existing != null) {
        saved = await widget.sales.saveDocument(
          widget.token,
          widget.companyId,
          'assets',
          body,
          id: existing,
          version: version,
        );
      } else {
        saved = await widget.sales.command(
          widget.token,
          widget.companyId,
          'assets',
          body,
        );
      }
      final assetId = '${saved['id'] ?? existing ?? ''}';
      _persistedId = assetId;
      final savedVersion = saved['version'];
      if (savedVersion is int) {
        _persistedVersion = savedVersion;
      } else if (savedVersion is num) {
        _persistedVersion = savedVersion.round();
      }
      if (_vehicle && assetId.isNotEmpty) {
        final owner = _owner.text.trim();
        if (!_registrationRecorded) {
          _registrationRecorded = await _savePaper(
            assetId: assetId,
            typeCode: 'vehicle_registration',
            reference: _registrationNo.text.trim(),
            issuer: '',
            issued: _registrationIssued.text.trim(),
            expiry: _registrationExpiry.text.trim(),
            notes: owner.isEmpty ? '' : 'Registered owner: $owner',
          );
        }
        final insured = _insured.text.trim();
        if (!_insuranceRecorded) {
          _insuranceRecorded = await _savePaper(
            assetId: assetId,
            typeCode: 'vehicle_insurance',
            reference: _policyNo.text.trim(),
            issuer: _picked(_insurerChoice, _insurerCustom),
            issued: _insuranceIssued.text.trim(),
            expiry: _insuranceExpiry.text.trim(),
            notes: insured.isEmpty ? '' : 'Insured party: $insured',
          );
        }
        final result = _inspectionResult.text.trim().toLowerCase();
        const allowedResults = {'pending', 'passed', 'failed', 'conditional'};
        if (!_inspectionRecorded) {
          _inspectionRecorded = await _savePaper(
            assetId: assetId,
            typeCode: 'technical_inspection',
            reference: _inspectionNo.text.trim(),
            issuer: '',
            issued: '',
            expiry: '',
            inspectionDate: _inspectionDate.text.trim(),
            nextDue: _inspectionDue.text.trim(),
            result: allowedResults.contains(result) ? result : '',
          );
        }
        final pending = List<_StagedVehicleFile>.of(_staged);
        final storedNames = <String>{};
        for (final file in pending) {
          if (storedNames.contains(file.name)) {
            continue;
          }
          final description = _storeDescription(file.name);
          if (description == null) {
            continue;
          }
          await _uploadCopy(
            assetId,
            description,
            PickedProof(name: file.name, bytes: file.bytes),
          );
          storedNames.add(file.name);
          _staged.remove(file);
        }
      }
      if (mounted) {
        Navigator.pop(context, true);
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

  Widget _storedFile(Map<String, dynamic> row) {
    final name = '${row['file_name'] ?? 'Document'}';
    final kind = '${row['description'] ?? ''}'.trim();
    return Row(
      children: [
        Expanded(
          child: Text(
            kind.isEmpty ? name : '$kind · $name',
            style: ZoomType.body,
          ),
        ),
        ZoomOutlineButton(
          key: Key('vehicle-form-download-${row['id']}'),
          label: 'Download',
          onPressed: _busy ? null : () => _downloadStored(row),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(
        _vehicle
            ? (widget.asset == null ? 'New vehicle' : 'Edit vehicle')
            : (widget.asset == null ? 'New asset' : 'Edit asset'),
      ),
      content: SizedBox(
        width: 520,
        height: MediaQuery.sizeOf(context).height > 280
            ? MediaQuery.sizeOf(context).height - 180
            : MediaQuery.sizeOf(context).height,
        child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: _formFields([
            if (_error != null) ZoomNotice(_error!, tone: ZoomTone.danger),
            if (_notice != null) ZoomNotice(_notice!),
            TextField(
              controller: _reference,
              decoration: InputDecoration(
                labelText: _vehicle ? 'Fleet reference' : 'Asset reference',
              ),
            ),
            TextField(
              controller: _name,
              decoration: InputDecoration(
                labelText: _vehicle ? 'Vehicle name' : 'Name',
              ),
            ),
            if (!widget.vehicleOnly)
              _SearchChoice(
                label: 'Category',
                value: _category,
                options: [
                  for (final category in widget.categories)
                    (id: '${category['id']}', label: '${category['name']}'),
                ],
                onChanged: (value, _) => setState(() => _category = value),
              ),
            _SearchChoice(
              label: 'Owned, leased, or rented',
              value: _ownership,
              options: const [
                (id: 'owned', label: 'Owned'),
                (id: 'leased', label: 'Leased'),
                (id: 'rented', label: 'Rented'),
              ],
              onChanged: (value, _) => setState(() => _ownership = value),
            ),
            TextField(
              controller: _location,
              decoration: const InputDecoration(labelText: 'Location'),
            ),
            if (!_vehicle) ...[
              _CatalogChoice(
                label: 'Manufacturer',
                addLabel: 'Add a manufacturer',
                options: catalogNames(_makerCatalog),
                choice: _makeChoice,
                custom: _makeCustom,
                onChoice: (value) => setState(() {
                  _makeChoice = value;
                  _modelChoice = null;
                  _modelCustom.clear();
                }),
              ),
              _CatalogChoice(
                label: 'Model',
                addLabel: 'Add a model',
                options: modelsFor(_makerCatalog, _makeChoice),
                choice: _modelChoice,
                custom: _modelCustom,
                onChoice: (value) => setState(() => _modelChoice = value),
              ),
              TextField(
                controller: _serial,
                decoration: const InputDecoration(labelText: 'Serial number'),
              ),
              AccountingDateField(
                controller: _acquired,
                label: 'Acquisition date',
              ),
            ],
            if (_vehicle) ...[
              const Text('Vehicle', style: ZoomType.sectionTitle),
              _documentUpload(),
              TextField(
                controller: _plate,
                decoration: const InputDecoration(
                  labelText: 'Plate number',
                  helperText: 'A plate can change. It is not the vehicle identity.',
                ),
              ),
              _SearchChoice(
                label: 'Registration category',
                value: _registrationCategory,
                options: const [
                  (id: 'Private', label: 'Private'),
                  (id: 'Commercial', label: 'Commercial'),
                  (id: 'Taxi', label: 'Taxi'),
                  (id: 'Bus', label: 'Bus'),
                  (id: 'Motorcycle', label: 'Motorcycle'),
                  (id: 'Public transport', label: 'Public transport'),
                ],
                onChanged: (value, _) => setState(() => _registrationCategory = value),
              ),
              TextField(
                controller: _vin,
                decoration: const InputDecoration(labelText: 'Chassis / VIN'),
              ),
              _CatalogChoice(
                label: 'Company',
                addLabel: 'Add a company',
                options: catalogNames(vehicleModels),
                choice: _makeChoice,
                custom: _makeCustom,
                onChoice: (value) => setState(() {
                  _makeChoice = value;
                  _modelChoice = null;
                  _modelCustom.clear();
                }),
              ),
              _CatalogChoice(
                key: ValueKey('model-$_makeChoice'),
                label: 'Model',
                addLabel: 'Add a model',
                options: modelsFor(vehicleModels, _makeChoice),
                choice: _modelChoice,
                custom: _modelCustom,
                onChoice: (value) => setState(() => _modelChoice = value),
              ),
              _YearField(controller: _year),
              _SearchChoice(
                label: 'Fuel',
                value: _fuel,
                options: const [
                  (id: 'Petrol', label: 'Petrol'),
                  (id: 'Diesel', label: 'Diesel'),
                  (id: 'Electric', label: 'Electric'),
                  (id: 'Hybrid', label: 'Hybrid'),
                ],
                onChanged: (value, _) => setState(() => _fuel = value),
              ),
              const Text('Registration', style: ZoomType.sectionTitle),
              TextField(
                controller: _owner,
                decoration: const InputDecoration(labelText: 'Registered owner'),
              ),
              TextField(
                controller: _registrationNo,
                decoration: const InputDecoration(labelText: 'Registration number'),
              ),
              AccountingDateField(
                controller: _registrationIssued,
                label: 'Registration issue date',
              ),
              AccountingDateField(
                controller: _registrationExpiry,
                label: 'Registration expiry',
              ),
              const Text('Insurance', style: ZoomType.sectionTitle),
              _CatalogChoice(
                label: 'Insurance company',
                addLabel: 'Add an insurance company',
                options: bahrainInsurers,
                choice: _insurerChoice,
                custom: _insurerCustom,
                onChoice: (value) => setState(() => _insurerChoice = value),
              ),
              TextField(
                controller: _policyNo,
                decoration: const InputDecoration(labelText: 'Policy number'),
              ),
              AccountingDateField(
                controller: _insuranceIssued,
                label: 'Insurance issue date',
              ),
              AccountingDateField(
                controller: _insuranceExpiry,
                label: 'Insurance expiry',
              ),
              TextField(
                controller: _insured,
                decoration: const InputDecoration(labelText: 'Insured party'),
              ),
              const Text('Inspection', style: ZoomType.sectionTitle),
              TextField(
                controller: _inspectionNo,
                decoration: const InputDecoration(labelText: 'Inspection certificate'),
              ),
              AccountingDateField(
                controller: _inspectionDate,
                label: 'Inspection date',
              ),
              AccountingDateField(
                controller: _inspectionDue,
                label: 'Next inspection',
              ),
              TextField(
                controller: _inspectionResult,
                decoration: const InputDecoration(
                  labelText: 'Inspection result',
                  helperText: 'Filled only when the certificate prints a result.',
                ),
              ),
              if (_stored.isNotEmpty) ...[
                const Text('Stored on this vehicle', style: ZoomType.sectionTitle),
                for (final row in _stored) _storedFile(row),
              ],
            ],
            ZoomNotice(
              _vehicle
                  ? 'Upload the registration, insurance, inspection, or a repair invoice in one place. Add another file later without losing what you typed. A CV or another file is not accepted. Check the fields before saving. A successful read does not prove the document is genuine, does not mark an inspection as passed unless that result is printed, and does not create an accounting entry.'
                  : 'Saving the asset does not create an accounting entry.',
            ),
          ]),
        ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        ZoomPrimaryButton(
          label: 'Save',
          onPressed: _busy || _category == null ? null : _save,
        ),
      ],
    );
  }
}

class _DocumentDialog extends StatefulWidget {
  const _DocumentDialog({
    required this.sales,
    required this.token,
    required this.companyId,
    required this.types,
    required this.assets,
  });

  final SalesApi sales;
  final String token;
  final String companyId;
  final List<Map<String, dynamic>> types;
  final List<Map<String, dynamic>> assets;

  @override
  State<_DocumentDialog> createState() => _DocumentDialogState();
}

class _DocumentDialogState extends State<_DocumentDialog> {
  String? _type;
  String? _asset;
  final _reference = TextEditingController();
  final _exception = TextEditingController();
  final _issuer = TextEditingController();
  final _issue = TextEditingController();
  final _validFrom = TextEditingController();
  final _expiry = TextEditingController();
  final _inspection = TextEditingController();
  final _next = TextEditingController();
  final _retest = TextEditingController();
  var _noExpiry = false;
  var _busy = false;
  String? _error;

  @override
  void dispose() {
    for (final controller in [
      _reference,
      _issuer,
      _issue,
      _validFrom,
      _expiry,
      _inspection,
      _next,
      _retest,
      _exception,
    ]) {
      controller.dispose();
    }
    super.dispose();
  }

  bool get _requiresExpiry {
    for (final type in widget.types) {
      if ('${type['id']}' == _type && type['requires_expiry'] == true) {
        return true;
      }
    }
    return false;
  }

  Future<void> _save() async {
    if (_asset == null) {
      setState(() => _error = 'Choose the asset this document belongs to. Company files are added under Zoom documents.');
      return;
    }
    if (_noExpiry && _requiresExpiry && _exception.text.trim().length < 8) {
      setState(() => _error = 'This document type expects an expiry. No expiry needs a reason of at least 8 characters.');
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
        'asset-documents',
        {
          'asset_id': _asset,
          'document_type_id': _type,
          'reference_number': _reference.text.trim(),
          'issuer_name': _issuer.text.trim(),
          'issue_date': _issue.text.trim(),
          'valid_from': _validFrom.text.trim(),
          'expiry_date': _noExpiry ? '' : _expiry.text.trim(),
          'no_expiry': _noExpiry,
          'expiry_state': _noExpiry
              ? 'no_expiry'
              : (_expiry.text.trim().isEmpty ? 'unknown' : 'dated'),
          if (_exception.text.trim().isNotEmpty)
            'exception_reason': _exception.text.trim(),
          'inspection_date': _inspection.text.trim(),
          'next_inspection_due': _next.text.trim(),
          'retest_deadline': _retest.text.trim(),
        },
      );
      if (mounted) {
        Navigator.pop(context, true);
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

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('New document'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: _formFields([
            if (_error != null) ZoomNotice(_error!, tone: ZoomTone.danger),
            if (widget.types.isEmpty)
              const ZoomNotice(
                'No asset document types are available. Company files are added under Zoom documents.',
                tone: ZoomTone.warning,
              ),
            const ZoomNotice(
              'This form is for an asset certificate. Company files, such as the commercial registration, are added under Zoom documents.',
            ),
            _SearchChoice(
              label: 'Document type',
              value: _type,
              options: [
                for (final type in widget.types)
                  (id: '${type['id']}', label: '${type['name']}'),
              ],
              onChanged: (value, _) => setState(() => _type = value),
            ),
            _SearchChoice(
              label: 'Asset',
              value: _asset,
              options: [
                for (final asset in widget.assets)
                  (id: '${asset['id']}', label: '${asset['reference']} ${asset['name']}'),
              ],
              onChanged: (value, _) => setState(() => _asset = value),
            ),
            TextField(controller: _reference, decoration: const InputDecoration(labelText: 'Reference')),
            TextField(controller: _issuer, decoration: const InputDecoration(labelText: 'Issuer')),
            AccountingDateField(controller: _issue, label: 'Issue date'),
            AccountingDateField(controller: _validFrom, label: 'Valid from'),
            AccountingDateField(controller: _expiry, label: 'Expiry date'),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('No expiry'),
              value: _noExpiry,
              onChanged: (value) => setState(() => _noExpiry = value ?? false),
            ),
            if (_noExpiry && _requiresExpiry)
              TextField(
                controller: _exception,
                decoration: const InputDecoration(
                  labelText: 'Reason there is no expiry',
                  helperText: 'At least 8 characters.',
                ),
              ),
            AccountingDateField(controller: _inspection, label: 'Inspection date'),
            AccountingDateField(controller: _next, label: 'Next inspection due'),
            AccountingDateField(controller: _retest, label: 'Retest deadline'),
            const ZoomNotice(
              'These dates stay separate. Saving does not confirm the document or pass an inspection.',
            ),
          ]),
        ),
      ),
      actions: [
        TextButton(onPressed: _busy ? null : () => Navigator.pop(context), child: const Text('Cancel')),
        ZoomPrimaryButton(
          label: 'Save',
          onPressed: _busy || _type == null || _asset == null ? null : _save,
        ),
      ],
    );
  }
}

class _AssignmentDialog extends StatefulWidget {
  const _AssignmentDialog({
    required this.sales,
    required this.token,
    required this.companyId,
    required this.assets,
    required this.people,
  });

  final SalesApi sales;
  final String token;
  final String companyId;
  final List<Map<String, dynamic>> assets;
  final List<Map<String, dynamic>> people;

  @override
  State<_AssignmentDialog> createState() => _AssignmentDialogState();
}

class _AssignmentDialogState extends State<_AssignmentDialog> {
  String? _asset;
  String? _person;
  final _when = TextEditingController();
  final _location = TextEditingController();
  final _condition = TextEditingController();
  final _reading = TextEditingController();
  final _notes = TextEditingController();
  final _reason = TextEditingController();
  var _readingUnit = 'km';
  var _busy = false;
  String? _error;

  @override
  void dispose() {
    _when.dispose();
    _location.dispose();
    _condition.dispose();
    _reading.dispose();
    _notes.dispose();
    _reason.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    setState(() => _busy = true);
    try {
      await widget.sales.command(
        widget.token,
        widget.companyId,
        'asset-assignments',
        {
          'asset_id': _asset,
          'assignee_user_id': _person,
          'handed_over_at': _handedOver(_when.text.trim()),
          'location': _location.text.trim(),
          'condition_out': _condition.text.trim(),
          if (_reading.text.trim().isNotEmpty) 'reading_out': _reading.text.trim(),
          if (_reading.text.trim().isNotEmpty) 'reading_unit': _readingUnit,
          'notes': _notes.text.trim(),
          'override_reason': _reason.text.trim(),
        },
      );
      if (mounted) {
        Navigator.pop(context, true);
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

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Hand over'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: _formFields([
            if (_error != null) ZoomNotice(_error!, tone: ZoomTone.danger),
            _SearchChoice(
              label: 'Asset',
              value: _asset,
              options: [
                for (final asset in widget.assets)
                  (id: '${asset['id']}', label: '${asset['reference']} ${asset['name'] ?? ''}'),
              ],
              onChanged: (value, _) => setState(() => _asset = value),
            ),
            _SearchChoice(
              label: 'Person',
              value: _person,
              options: [
                for (final person in widget.people)
                  (id: '${person['id']}', label: '${person['username']}'),
              ],
              onChanged: (value, _) => setState(() => _person = value),
            ),
            AccountingDateField(controller: _when, label: 'Handed over on'),
            TextField(
              controller: _location,
              decoration: const InputDecoration(labelText: 'Location or job'),
            ),
            TextField(
              controller: _condition,
              decoration: const InputDecoration(labelText: 'Condition when handed over'),
            ),
            TextField(
              controller: _reading,
              decoration: const InputDecoration(labelText: 'Odometer or hours'),
            ),
            _SearchChoice(
              label: 'Reading unit',
              value: _readingUnit,
              options: const [
                (id: 'km', label: 'Kilometres'),
                (id: 'mi', label: 'Miles'),
                (id: 'hours', label: 'Hours'),
              ],
              onChanged: (value, _) => setState(() => _readingUnit = value),
            ),
            TextField(
              controller: _notes,
              decoration: const InputDecoration(labelText: 'Notes'),
            ),
            TextField(
              controller: _reason,
              decoration: const InputDecoration(
                labelText: 'Override reason',
                helperText: 'Required only when a blocking warning is turned on.',
              ),
            ),
          ]),
        ),
      ),
      actions: [
        TextButton(onPressed: _busy ? null : () => Navigator.pop(context), child: const Text('Cancel')),
        ZoomPrimaryButton(
          label: 'Save',
          onPressed: _busy || _asset == null || _person == null ? null : _save,
        ),
      ],
    );
  }
}

class _MaintenanceDialog extends StatefulWidget {
  const _MaintenanceDialog({
    required this.sales,
    required this.token,
    required this.companyId,
    required this.assets,
  });

  final SalesApi sales;
  final String token;
  final String companyId;
  final List<Map<String, dynamic>> assets;

  @override
  State<_MaintenanceDialog> createState() => _MaintenanceDialogState();
}

class _MaintenanceDialogState extends State<_MaintenanceDialog> {
  String? _asset;
  final _provider = TextEditingController();
  final _work = TextEditingController();
  final _defects = TextEditingController();
  final _planned = TextEditingController();
  final _completed = TextEditingController();
  final _nextDue = TextEditingController();
  final _estimate = TextEditingController();
  var _result = 'pending';
  var _busy = false;
  String? _error;

  @override
  void dispose() {
    _provider.dispose();
    _work.dispose();
    _defects.dispose();
    _planned.dispose();
    _completed.dispose();
    _nextDue.dispose();
    _estimate.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    setState(() => _busy = true);
    try {
      await widget.sales.command(
        widget.token,
        widget.companyId,
        'asset-maintenance',
        {
          'asset_id': _asset,
          'provider_name': _provider.text.trim(),
          'work_performed': _work.text.trim(),
          'defects': _defects.text.trim(),
          'planned_on': _planned.text.trim(),
          'completed_on': _completed.text.trim(),
          'next_due': _nextDue.text.trim(),
          'estimate_amount': _estimate.text.trim(),
          'result': _result,
        },
      );
      if (mounted) {
        Navigator.pop(context, true);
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

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Maintenance'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: _formFields([
            if (_error != null) ZoomNotice(_error!, tone: ZoomTone.danger),
            _SearchChoice(
              label: 'Asset',
              value: _asset,
              options: [
                for (final asset in widget.assets)
                  (id: '${asset['id']}', label: '${asset['reference']} ${asset['name'] ?? ''}'),
              ],
              onChanged: (value, _) => setState(() => _asset = value),
            ),
            TextField(controller: _provider, decoration: const InputDecoration(labelText: 'Workshop or provider')),
            AccountingDateField(controller: _planned, label: 'Planned date'),
            AccountingDateField(controller: _completed, label: 'Completed date'),
            TextField(controller: _work, decoration: const InputDecoration(labelText: 'Work performed')),
            TextField(controller: _defects, decoration: const InputDecoration(labelText: 'Defects')),
            AccountingDateField(controller: _nextDue, label: 'Next due'),
            TextField(
              controller: _estimate,
              decoration: const InputDecoration(
                labelText: 'Estimate',
                helperText: 'An estimate is not a posted cost.',
              ),
            ),
            _SearchChoice(
              label: 'Result',
              value: _result,
              options: const [
                (id: 'pending', label: 'Pending'),
                (id: 'passed', label: 'Passed'),
                (id: 'failed', label: 'Failed'),
                (id: 'conditional', label: 'Conditional'),
              ],
              onChanged: (value, _) => setState(() => _result = value),
            ),
          ]),
        ),
      ),
      actions: [
        TextButton(onPressed: _busy ? null : () => Navigator.pop(context), child: const Text('Cancel')),
        ZoomPrimaryButton(label: 'Save', onPressed: _busy || _asset == null ? null : _save),
      ],
    );
  }
}

class _CatalogChoice extends StatelessWidget {
  const _CatalogChoice({
    required this.label,
    required this.addLabel,
    required this.options,
    required this.choice,
    required this.custom,
    required this.onChoice,
    super.key,
  });

  final String label;
  final String addLabel;
  final List<String> options;
  final String? choice;
  final TextEditingController custom;
  final ValueChanged<String?> onChoice;

  @override
  Widget build(BuildContext context) {
    final known = choice == addChoice || options.contains(choice);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SearchChoice(
          label: label,
          value: known ? choice : null,
          addLabel: addLabel,
          options: [
            for (final option in options) (id: option, label: option),
          ],
          onChanged: (id, typed) {
            if (id == addChoice) {
              custom.text = typed;
            }
            onChoice(id);
          },
        ),
        if (choice == addChoice) ...[
          const SizedBox(height: ZoomSpace.field),
          TextField(
            controller: custom,
            decoration: InputDecoration(labelText: addLabel),
          ),
        ],
      ],
    );
  }
}

class _SearchChoice extends StatefulWidget {
  const _SearchChoice({
    required this.label,
    required this.options,
    required this.value,
    required this.onChanged,
    this.addLabel,
  });

  final String label;
  final List<({String id, String label})> options;
  final String? value;
  final void Function(String id, String typed) onChanged;
  final String? addLabel;

  @override
  State<_SearchChoice> createState() => _SearchChoiceState();
}

class _SearchChoiceState extends State<_SearchChoice> {
  final _text = TextEditingController();
  final _focus = FocusNode();
  var _open = false;

  @override
  void initState() {
    super.initState();
    _text.text = _selectedLabel;
    _focus.addListener(_onFocus);
  }

  @override
  void didUpdateWidget(_SearchChoice oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_focus.hasFocus && oldWidget.value != widget.value) {
      _text.text = _selectedLabel;
    }
  }

  @override
  void dispose() {
    _focus.removeListener(_onFocus);
    _focus.dispose();
    _text.dispose();
    super.dispose();
  }

  String get _selectedLabel {
    for (final option in widget.options) {
      if (option.id == widget.value) {
        return option.label;
      }
    }
    if (widget.value == addChoice) {
      return widget.addLabel ?? '';
    }
    return '';
  }

  void _onFocus() {
    if (_focus.hasFocus) {
      _text.clear();
      setState(() => _open = true);
    } else {
      _text.text = _selectedLabel;
      setState(() => _open = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final query = _text.text.trim().toLowerCase();
    final matches = [
      for (final option in widget.options)
        if (query.isEmpty || option.label.toLowerCase().contains(query)) option,
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          controller: _text,
          focusNode: _focus,
          onChanged: (_) => setState(() {}),
          decoration: InputDecoration(
            labelText: widget.label,
            hintText: 'Search',
            prefixIcon: const Icon(Icons.search),
          ),
        ),
        if (_open) ...[
          const SizedBox(height: 4),
          DecoratedBox(
            decoration: BoxDecoration(
              color: Colors.white,
              border: Border.all(color: const Color(0xFFD0D7DC)),
              borderRadius: BorderRadius.circular(4),
            ),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 180),
              child: ListView(
                shrinkWrap: true,
                primary: false,
                children: [
                  if (matches.isEmpty)
                    const ListTile(
                      dense: true,
                      title: Text('No matches'),
                    ),
                  for (final option in matches)
                    ListTile(
                      dense: true,
                      title: Text(option.label, overflow: TextOverflow.ellipsis),
                      onTap: () {
                        widget.onChanged(option.id, _text.text.trim());
                        _focus.unfocus();
                      },
                    ),
                  if (widget.addLabel != null)
                    ListTile(
                      dense: true,
                      title: Text(
                        query.isEmpty
                            ? widget.addLabel!
                            : '${widget.addLabel}: ${_text.text.trim()}',
                        overflow: TextOverflow.ellipsis,
                      ),
                      onTap: () {
                        widget.onChanged(addChoice, _text.text.trim());
                        _focus.unfocus();
                      },
                    ),
                ],
              ),
            ),
          ),
        ],
      ],
    );
  }
}

class _YearField extends StatelessWidget {
  const _YearField({required this.controller});

  final TextEditingController controller;

  Future<void> _pick(BuildContext context) async {
    final current = int.tryParse(controller.text.trim());
    final picked = await showDatePicker(
      context: context,
      initialDate: DateTime(current ?? DateTime.now().year),
      firstDate: DateTime(1900),
      lastDate: DateTime(DateTime.now().year + 1, 12, 31),
      initialDatePickerMode: DatePickerMode.year,
      helpText: 'Manufacture year',
    );
    if (picked != null) {
      controller.text = '${picked.year}';
    }
  }

  @override
  Widget build(BuildContext context) {
    return TextField(
      controller: controller,
      readOnly: true,
      decoration: const InputDecoration(
        labelText: 'Manufacture year',
        hintText: 'Choose a year',
        suffixIcon: Icon(Icons.calendar_today_outlined),
      ),
      onTap: () => _pick(context),
    );
  }
}

String _handedOver(String value) {
  if (RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(value)) {
    return '${value}T08:00:00+03:00';
  }
  return value;
}

List<Widget> _formFields(List<Widget> fields) {
  return [
    for (var index = 0; index < fields.length; index += 1) ...[
      if (index > 0) const SizedBox(height: ZoomSpace.field),
      fields[index],
    ],
  ];
}

List<Map<String, dynamic>> _maps(Object? value) {
  if (value is! List) {
    return const [];
  }
  return [
    for (final row in value)
      if (row is Map<String, dynamic>) row,
  ];
}

const _categoryKinds = <String, String>{
  'vehicle': 'Vehicle',
  'computer': 'Computer',
  'furniture': 'Furniture',
  'tool': 'Tool',
  'machinery': 'Machinery',
  'equipment': 'Equipment',
  'other': 'Other',
};

class _CategoryPanel extends StatefulWidget {
  const _CategoryPanel({
    required this.sales,
    required this.token,
    required this.companyId,
    required this.canEdit,
  });

  final SalesApi sales;
  final String token;
  final String companyId;
  final bool canEdit;

  @override
  State<_CategoryPanel> createState() => _CategoryPanelState();
}

class _CategoryPanelState extends State<_CategoryPanel> {
  final _code = TextEditingController();
  final _name = TextEditingController();
  var _kind = 'other';
  var _shared = false;
  var _active = true;
  String? _editingId;
  var _busy = false;
  String? _error;
  List<Map<String, dynamic>> _rows = const [];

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
      _busy = true;
      _error = null;
    });
    try {
      final body = await widget.sales.get(
        widget.token,
        'companies/${widget.companyId}/asset-categories',
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _rows = _maps(body['categories']);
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

  void _edit(Map<String, dynamic> row) {
    setState(() {
      _editingId = '${row['id']}';
      _code.text = '${row['code'] ?? ''}';
      _name.text = '${row['name'] ?? ''}';
      final kind = '${row['kind'] ?? 'other'}';
      _kind = _categoryKinds.containsKey(kind) ? kind : 'other';
      _shared = row['shared_use'] == true;
      _active = row['active'] != false;
      _error = null;
    });
  }

  void _clear() {
    setState(() {
      _editingId = null;
      _code.clear();
      _name.clear();
      _kind = 'other';
      _shared = false;
      _active = true;
      _error = null;
    });
  }

  Future<void> _save() async {
    final code = _code.text.trim();
    final name = _name.text.trim();
    if (code.isEmpty || name.isEmpty) {
      setState(() => _error = 'Enter a category code and name.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final body = <String, Object?>{
      'code': code,
      'name': name,
      'kind': _kind,
      'shared_use': _shared,
      'active': _active,
    };
    try {
      if (_editingId == null) {
        await widget.sales.command(
          widget.token,
          widget.companyId,
          'asset-categories',
          body,
        );
      } else {
        await widget.sales.saveDocument(
          widget.token,
          widget.companyId,
          'asset-categories',
          body,
          id: _editingId,
        );
      }
      if (!mounted) {
        return;
      }
      _clear();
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
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ZoomControlPanel(
          crumbs: const [
            ZoomCrumb('Settings'),
            ZoomCrumb('Asset categories'),
          ],
          onRefresh: _busy ? null : _load,
          refreshing: _busy,
        ),
        const SizedBox(height: ZoomSpace.section),
        const Text(
          'A category groups assets such as computers, tools, or equipment. Vehicles stay on the Vehicles page. Adding a category does not create an asset or post a journal.',
          style: ZoomType.muted,
        ),
        const SizedBox(height: ZoomSpace.section),
        if (_error != null) ...[
          ZoomNotice(_error!, tone: ZoomTone.danger),
          const SizedBox(height: ZoomSpace.field),
        ],
        if (widget.canEdit)
          ZoomFormCard(
            title: _editingId == null ? 'Add category' : 'Edit category',
            children: [
              TextField(
                key: const Key('fleet-category-code'),
                controller: _code,
                decoration: const InputDecoration(labelText: 'Code'),
              ),
              TextField(
                key: const Key('fleet-category-name'),
                controller: _name,
                decoration: const InputDecoration(labelText: 'Name'),
              ),
              DropdownButtonFormField<String>(
                key: ValueKey('fleet-category-kind-$_kind'),
                initialValue: _kind,
                isExpanded: true,
                decoration: const InputDecoration(labelText: 'Kind'),
                items: [
                  for (final entry in _categoryKinds.entries)
                    DropdownMenuItem(value: entry.key, child: Text(entry.value)),
                ],
                onChanged: _busy
                    ? null
                    : (value) {
                        if (value != null) {
                          setState(() => _kind = value);
                        }
                      },
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Shared use'),
                value: _shared,
                onChanged: _busy
                    ? null
                    : (value) => setState(() => _shared = value ?? false),
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Active'),
                value: _active,
                onChanged: _busy
                    ? null
                    : (value) => setState(() => _active = value ?? false),
              ),
              ZoomButtonRow(
                children: [
                  ZoomPrimaryButton(
                    key: const Key('fleet-category-save'),
                    label: _editingId == null ? 'Save category' : 'Update category',
                    onPressed: _busy ? null : _save,
                  ),
                  if (_editingId != null)
                    ZoomOutlineButton(label: 'Cancel', onPressed: _busy ? null : _clear),
                ],
              ),
            ],
          )
        else
          const ZoomNotice(
            'A company administrator adds and changes categories.',
            tone: ZoomTone.warning,
          ),
        const SizedBox(height: ZoomSpace.section),
        ZoomListView<Map<String, dynamic>>(
          columns: [
            ZoomColumn(
              id: 'code',
              label: 'Code',
              width: 120,
              text: (row) => '${row['code'] ?? ''}',
            ),
            ZoomColumn(
              id: 'name',
              label: 'Name',
              width: 180,
              flex: 2,
              text: (row) => '${row['name'] ?? ''}',
            ),
            ZoomColumn(
              id: 'kind',
              label: 'Kind',
              width: 120,
              text: (row) => _categoryKinds['${row['kind']}'] ?? '${row['kind'] ?? ''}',
            ),
            ZoomColumn(
              id: 'shared',
              label: 'Shared',
              width: 90,
              text: (row) => row['shared_use'] == true ? 'Yes' : 'No',
            ),
            ZoomColumn(
              id: 'active',
              label: 'Active',
              width: 90,
              text: (row) => row['active'] == false ? 'No' : 'Yes',
            ),
          ],
          rows: _rows,
          rowKey: (row) => '${row['id']}',
          loading: _busy && _rows.isEmpty,
          empty: 'No categories yet.',
          onOpen: widget.canEdit ? _edit : null,
        ),
      ],
    );
  }
}
