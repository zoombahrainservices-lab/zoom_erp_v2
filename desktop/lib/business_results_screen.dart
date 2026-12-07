import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import 'date_fields.dart';
import 'jobs_api.dart';
import 'jobs_screen.dart';
import 'ledger_api.dart';
import 'local_files.dart';
import 'money.dart';
import 'record_api.dart';
import 'report_excel.dart';
import 'sales_api.dart';
import 'shell/zoom_nav.dart';
import 'ui/list_memory.dart';
import 'zoom_design.dart';

const businessResultTabs = [
  'Summary',
  'Invoices & Income',
  'Bills & Expenses',
  'Receipts & Payments',
  'Outstanding Balances',
  'Related Documents',
];

/// Excel for the report already loaded. The bytes use that payload, so the
/// file and the screen describe the same rows and totals.
Uint8List businessResultsWorkbook({
  required String companyName,
  required Map<String, dynamic> report,
}) {
  final summary = report['summary'] is Map
      ? (report['summary'] as Map).cast<String, dynamic>()
      : const <String, dynamic>{};
  final group = report['group'] is Map
      ? (report['group'] as Map).cast<String, dynamic>()
      : const <String, dynamic>{};
  final details = [
    companyName,
    '${group['badge'] ?? ''} · ${group['name'] ?? ''}',
    'Start Date ${report['from'] ?? ''}  End Date ${report['to'] ?? ''}',
    'As of Date ${report['as_of'] ?? ''}',
    '${report['profit_label'] ?? 'Attributed profit'}',
    '${report['basis'] ?? ''}',
    'Amounts in BHD',
  ];
  return buildWorkbook([
    ExcelSheet(
      name: 'Summary',
      title: 'Business results',
      details: details,
      headers: const ['Figure', 'Amount'],
      rows: [
        for (final entry in summary.entries) [entry.key, '${entry.value}'],
      ],
      amountFrom: 1,
    ),
    _sheet('Income', details, JobsApi.rows(report['income'])),
    _sheet('Expenses', details, JobsApi.rows(report['expenses'])),
    _sheet('Cash', details, JobsApi.rows(report['cash'])),
    _sheet('Outstanding', details, JobsApi.rows(report['outstanding'])),
    _sheet('Documents', details, JobsApi.rows(report['documents'])),
  ]);
}

ExcelSheet _sheet(
  String name,
  List<String> details,
  List<Map<String, dynamic>> rows,
) {
  return ExcelSheet(
    name: name,
    title: name,
    details: details,
    headers: const ['Date', 'Document', 'Party', 'Description', 'Amount'],
    rows: [
      for (final row in rows)
        [
          '${row['accounting_date'] ?? ''}',
          '${row['document_number'] ?? row['document_kind'] ?? ''}',
          '${row['party_name'] ?? ''}',
          '${row['description'] ?? row['direction'] ?? row['side'] ?? ''}',
          '${row['amount'] ?? ''}',
        ],
    ],
    amountFrom: 4,
  );
}

class BusinessResultsScreen extends StatefulWidget {
  const BusinessResultsScreen({
    required this.sales,
    required this.ledger,
    required this.token,
    required this.companyId,
    required this.companyName,
    required this.canWrite,
    this.initialFilters = const {},
    this.onSignedOut,
    super.key,
  });

  final SalesApi sales;
  final LedgerApi ledger;
  final String token;
  final String companyId;
  final String companyName;
  final bool canWrite;
  final Map<String, String> initialFilters;
  final VoidCallback? onSignedOut;

  @override
  State<BusinessResultsScreen> createState() => _BusinessResultsScreenState();
}

class _BusinessResultsScreenState extends State<BusinessResultsScreen>
    with RefreshOnChange {
  final _search = TextEditingController();
  final _from = TextEditingController();
  final _to = TextEditingController();
  final _rentalPeriod = TextEditingController();
  final _asOf = TextEditingController();
  final _invoiceNumber = TextEditingController();
  String? _propertyId;
  String? _category;
  final _groupLoads = LoadGeneration();
  final _reportLoads = LoadGeneration();
  var _started = false;
  var _loading = false;
  var _busy = false;
  String? _error;
  String? _notice;
  DateTime? _today;
  List<Map<String, dynamic>> _groups = const [];
  List<Map<String, dynamic>> _activities = const [];
  List<Map<String, dynamic>> _parties = const [];
  List<Map<String, dynamic>> _jobs = const [];
  Map<String, dynamic>? _report;
  var _tab = 0;
  var _offset = 0;

  ListState get _memory => ListMemoryScope.of(context).of('business-results');

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started) {
      return;
    }
    _started = true;
    final now = DateTime.now();
    _from.text =
        _memory.filters['from'] ?? dateToApi(DateTime(now.year, now.month, 1));
    _to.text = _memory.filters['to'] ?? dateToApi(now);
    _search.text = _memory.search;
    final opening = widget.initialFilters;
    if ((opening['property_id'] ?? '').isNotEmpty) {
      _memory.filters['property_id'] = opening['property_id']!;
      _propertyId = opening['property_id'];
    }
    final openingCategory = _categoryCode(opening['category']);
    if (openingCategory != null) {
      _category = openingCategory;
      _memory.filters['category'] = openingCategory;
    }
    if ((opening['rental_period'] ?? '').isNotEmpty) {
      _memory.filters['rental_period'] = opening['rental_period']!;
      _rentalPeriod.text = opening['rental_period']!;
    }
    if ((opening['as_of'] ?? '').isNotEmpty) {
      _memory.filters['as_of'] = opening['as_of']!;
      _asOf.text = opening['as_of']!;
    }
    _propertyId ??= _memory.filters['property_id'];
    if (_rentalPeriod.text.isEmpty) {
      _rentalPeriod.text = _memory.filters['rental_period'] ?? '';
    }
    if (_asOf.text.isEmpty) {
      _asOf.text = _memory.filters['as_of'] ?? '';
    }
    _tab = int.tryParse(_memory.filters['tab'] ?? '') ?? 0;
    _offset = int.tryParse(_memory.filters['offset'] ?? '') ?? 0;
    _loadGroups();
  }

  @override
  void dispose() {
    _search.dispose();
    _from.dispose();
    _to.dispose();
    _rentalPeriod.dispose();
    _asOf.dispose();
    _invoiceNumber.dispose();
    super.dispose();
  }

  @override
  void refreshData() {
    _loadGroups();
    if ((_memory.filters['property_id'] ?? '').isNotEmpty &&
        _rentalPeriod.text.trim().isNotEmpty) {
      _loadRental();
    } else if (_memory.filters['group_id'] != null) {
      _loadReport();
    }
  }

  Future<void> _loadGroups() async {
    final generation = _groupLoads.begin();
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final calendar = await widget.ledger.report(
        widget.token,
        widget.companyId,
        'business-calendar',
      );
      final groups = await widget.sales.get(
        widget.token,
        'companies/${widget.companyId}/business-results/groups?search=${Uri.encodeQueryComponent(_search.text.trim())}',
      );
      final activities = await widget.sales.get(
        widget.token,
        'companies/${widget.companyId}/business-results/activities',
      );
      final parties = await widget.sales.get(
        widget.token,
        'companies/${widget.companyId}/organizations?limit=100',
      );
      final jobs = await widget.sales.get(
        widget.token,
        'companies/${widget.companyId}/jobs',
      );
      if (!mounted || !_groupLoads.current(generation)) {
        return;
      }
      final today = dateFromApi('${calendar['today'] ?? ''}');
      if (today != null) {
        final month = businessResultsDatePresets(today)
            .firstWhere((preset) => preset.$1 == 'Month');
        // The first visit used the first of the month through today. The
        // Month choice is the whole month, so that visit opens the full month.
        if (_from.text == dateToApi(month.$2) &&
            _to.text == dateToApi(today) &&
            _to.text != dateToApi(month.$3)) {
          _to.text = dateToApi(month.$3);
          _memory.filters['to'] = _to.text;
        }
      }
      setState(() {
        _today = today;
        _groups = JobsApi.rows(groups['groups']);
        _activities = JobsApi.rows(activities['activities']);
        _parties = JobsApi.rows(parties['organizations']);
        _jobs = JobsApi.rows(jobs['jobs']);
        _loading = false;
        _category ??= _categoryOfGroup(_propertyId);
        if (_category == null) {
          final selected = _groupById(_memory.filters['group_id']);
          if (selected != null) {
            _selectRentalForGroup(selected);
          }
        }
      });
      if (_asOf.text.isEmpty && today != null) {
        _asOf.text = dateToApi(today);
      }
      if ((_memory.filters['property_id'] ?? '').isNotEmpty &&
          _rentalPeriod.text.trim().isNotEmpty) {
        _loadRental();
      } else if (_memory.filters['group_id'] != null && _report == null) {
        _loadReport();
      }
    } on LedgerException catch (error) {
      if (error.statusCode == 401) {
        widget.onSignedOut?.call();
        return;
      }
      if (!mounted || !_groupLoads.current(generation)) {
        return;
      }
      setState(() {
        _loading = false;
        _error = error.message;
      });
    }
  }

  List<Map<String, dynamic>> get _properties => [
    for (final row in _activities)
      if (row['rental_category_id'] != null && row['archived'] != true) row,
  ];

  String _monthStart(String value) {
    final parsed = dateFromApi(value.trim());
    if (parsed == null) {
      return value.trim();
    }
    return dateToApi(DateTime(parsed.year, parsed.month, 1));
  }

  String? _categoryCode(String? value) {
    switch ((value ?? '').trim().toLowerCase()) {
      case 'office':
      case 'office_rent':
      case 'office rental':
        return 'office';
      case 'warehouse':
      case 'warehouse_rent':
      case 'warehouse rental':
        return 'warehouse';
      default:
        return null;
    }
  }

  Map<String, dynamic>? _activityById(String? id) {
    if (id == null || id.isEmpty) {
      return null;
    }
    for (final row in _activities) {
      if ('${row['id']}' == id) {
        return row;
      }
    }
    return null;
  }

  Map<String, dynamic>? _groupById(String? id) {
    if (id == null || id.isEmpty) {
      return null;
    }
    for (final row in _groups) {
      if ('${row['id']}' == id) {
        return row;
      }
    }
    return null;
  }

  String? _categoryFromCode(String code) {
    switch (code) {
      case 'OFFICE_RENT':
        return 'office';
      case 'WAREHOUSE_RENT':
        return 'warehouse';
      default:
        return null;
    }
  }

  String? _categoryOfGroup(String? activityId) {
    final parentId = _activityById(activityId)?['rental_category_id'];
    if (parentId == null) {
      return _category;
    }
    return _categoryFromCode('${_activityById('$parentId')?['code'] ?? ''}') ??
        _category;
  }

  /// Reporting group of the Office Rent or Warehouse Rent activity that owns
  /// this rental group. Null when this row is not a rental group, or when the
  /// category itself is not in the current list.
  String? _parentReportingGroupId(Map<String, dynamic> group) {
    final parentActivityId =
        _activityById('${group['activity_id'] ?? ''}')?['rental_category_id'];
    if (parentActivityId == null) {
      return null;
    }
    for (final row in _groups) {
      if ('${row['activity_id']}' == '$parentActivityId') {
        return '${row['id']}';
      }
    }
    return null;
  }

  void _rememberCategory(String category, {String? propertyId}) {
    _category = category;
    _memory.filters['category'] = category;
    if (_rentalPeriod.text.trim().isEmpty && _from.text.trim().isNotEmpty) {
      final month = _monthStart(_from.text);
      if (dateFromApi(month) != null) {
        _rentalPeriod.text = month;
      }
    }
    if (propertyId == null) {
      if (!_propertyBelongsTo(category)) {
        _propertyId = null;
        _memory.filters.remove('property_id');
      }
      return;
    }
    _propertyId = propertyId;
    _memory.filters['property_id'] = propertyId;
  }

  bool _propertyBelongsTo(String category) {
    final id = _propertyId;
    if (id == null || id.isEmpty) {
      return false;
    }
    return _groupsInCategoryFor(category).any((row) => '${row['id']}' == id);
  }

  /// Office Rent and Warehouse Rent are the accounting groups staff select.
  /// Choosing one must show the rental groups saved under that category.
  void _selectRentalForGroup(Map<String, dynamic> group) {
    final activity = _activityById('${group['activity_id'] ?? ''}');
    if (activity == null) {
      return;
    }
    final ownCategory = _categoryFromCode('${activity['code'] ?? ''}');
    if (ownCategory != null) {
      _rememberCategory(ownCategory);
      return;
    }
    final parent = _activityById('${activity['rental_category_id'] ?? ''}');
    final parentCategory = _categoryFromCode('${parent?['code'] ?? ''}');
    if (parentCategory == null) {
      return;
    }
    _rememberCategory(parentCategory, propertyId: '${activity['id']}');
  }

  List<Map<String, dynamic>> _groupsInCategoryFor(String? category) {
    String? categoryId;
    for (final row in _activities) {
      final code = '${row['code'] ?? ''}';
      if (category == 'warehouse' && code == 'WAREHOUSE_RENT') {
        categoryId = '${row['id']}';
      }
      if (category == 'office' && code == 'OFFICE_RENT') {
        categoryId = '${row['id']}';
      }
    }
    if (categoryId == null) {
      return const [];
    }
    return [
      for (final row in _properties)
        if ('${row['rental_category_id']}' == categoryId) row,
    ];
  }

  List<Map<String, dynamic>> get _groupsInCategory =>
      _groupsInCategoryFor(_category);

  List<Widget> _groupTiles() {
    final childrenByParent = <String, List<Map<String, dynamic>>>{};
    final nested = <String>{};
    for (final group in _groups) {
      final parentId = _parentReportingGroupId(group);
      if (parentId == null) {
        continue;
      }
      nested.add('${group['id']}');
      childrenByParent.putIfAbsent(parentId, () => []).add(group);
    }
    return [
      for (final group in _groups)
        if (!nested.contains('${group['id']}')) ...[
          _groupTile(group),
          // Rental groups are their own activities. Staff look for a group
          // they added to Office Rent under that category, not further down
          // the flat list.
          for (final child in childrenByParent['${group['id']}'] ?? const [])
            _groupTile(child, nested: true),
        ],
    ];
  }

  Widget _groupTile(Map<String, dynamic> group, {bool nested = false}) {
    final selected = _memory.filters['group_id'] == '${group['id']}';
    return ListTile(
      key: Key('business-group-${group['id']}'),
      selected: selected,
      contentPadding: EdgeInsets.fromLTRB(nested ? 32 : 16, 0, 16, 0),
      title: Text('${group['name'] ?? ''}'),
      subtitle: Text(
        nested ? '${_groupSubtitle(group)} · Rental group' : _groupSubtitle(group),
      ),
      onTap: () => _choose(group),
    );
  }

  Future<void> _loadRental() async {
    final property = _propertyId;
    final period = _monthStart(_rentalPeriod.text);
    if (period.isEmpty ||
        ((property == null || property.isEmpty) && _category == null)) {
      setState(
        () => _error =
            'Choose Office Rental or Warehouse Rental, then All or one rental group, and the rental month.',
      );
      return;
    }
    final generation = _reportLoads.begin();
    if (property == null || property.isEmpty) {
      _memory.filters.remove('property_id');
    } else {
      _memory.filters['property_id'] = property;
    }
    if (_category == null) {
      _memory.filters.remove('category');
    } else {
      _memory.filters['category'] = _category!;
    }
    _memory.filters['rental_period'] = period;
    _memory.filters['as_of'] = _asOf.text.trim();
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    final query = {
      if (property != null && property.isNotEmpty) 'group_id': property,
      if ((property == null || property.isEmpty) && _category != null)
        'category': _category!,
      'period': period,
      if (_asOf.text.trim().isNotEmpty) 'as_of': _asOf.text.trim(),
    };
    final path =
        'companies/${widget.companyId}/rental-result?${Uri(queryParameters: query).query}';
    try {
      final report = await widget.sales.get(widget.token, path);
      if (!mounted || !_reportLoads.current(generation)) {
        return;
      }
      setState(() {
        _report = report;
        _busy = false;
      });
    } on LedgerException catch (error) {
      if (error.statusCode == 401) {
        widget.onSignedOut?.call();
        return;
      }
      if (!mounted || !_reportLoads.current(generation)) {
        return;
      }
      setState(() {
        _busy = false;
        _error = error.message;
      });
    }
  }

  Future<void> _classifyInvoice() async {
    final property = _propertyId;
    final number = _invoiceNumber.text.trim();
    if (property == null || number.isEmpty || _rentalPeriod.text.trim().isEmpty) {
      setState(
        () => _error =
            'Choose the rental group and rental month, then type the invoice number.',
      );
      return;
    }
    final start = _monthStart(_rentalPeriod.text);
    final parsed = dateFromApi(start);
    final end = parsed == null
        ? start
        : dateToApi(DateTime(parsed.year, parsed.month + 1, 0));
    try {
      final report = await widget.sales.command(
        widget.token,
        widget.companyId,
        'rental-income-links',
        {
          'invoice_number': number,
          'property_activity_id': property,
          'period_start': start,
          'period_end': end,
        },
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _report = report;
        _notice = 'Invoice $number linked. Its journal was not changed.';
        _invoiceNumber.clear();
      });
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() => _error = error.message);
    }
  }

  Future<void> _loadReport() async {
    final invalid = validateReportRange(_from.text, _to.text);
    if (invalid != null) {
      setState(() => _error = invalid);
      return;
    }
    final groupId = _memory.filters['group_id'];
    if (groupId == null || groupId.isEmpty) {
      setState(() => _error = 'Choose a group.');
      return;
    }
    final generation = _reportLoads.begin();
    _memory.filters['from'] = _from.text.trim();
    _memory.filters['to'] = _to.text.trim();
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    final query = {
      'group_id': groupId,
      'from': _from.text.trim(),
      'to': _to.text.trim(),
      'organization_id': _memory.filters['organization_id'],
      'job_id': _memory.filters['job_id'],
      'search': _search.text.trim(),
      'limit': '100',
      'offset': '$_offset',
    };
    final path =
        'companies/${widget.companyId}/business-results?${Uri(queryParameters: {for (final entry in query.entries)
          if (entry.value != null && entry.value!.isNotEmpty) entry.key: entry.value!}).query}';
    try {
      final report = await widget.sales.get(widget.token, path);
      if (!mounted || !_reportLoads.current(generation)) {
        return;
      }
      setState(() {
        _report = report;
        _busy = false;
      });
    } on LedgerException catch (error) {
      if (error.statusCode == 401) {
        widget.onSignedOut?.call();
        return;
      }
      if (!mounted || !_reportLoads.current(generation)) {
        return;
      }
      setState(() {
        _busy = false;
        _error = error.message;
      });
    }
  }

  void _choose(Map<String, dynamic> group) {
    _memory.filters['group_id'] = '${group['id']}';
    _memory.filters.remove('activity_id');
    _offset = 0;
    _memory.filters['offset'] = '0';
    _tab = 1;
    _memory.filters['tab'] = '1';
    _selectRentalForGroup(group);
    setState(() {});
    _loadReport();
  }

  void _setFilter(String key, String? value) {
    if (value == null || value.isEmpty) {
      _memory.filters.remove(key);
    } else {
      _memory.filters[key] = value;
    }
    _offset = 0;
    _memory.filters['offset'] = '0';
    setState(() {});
  }

  Future<Map<String, dynamic>?> _fullReport() async {
    final groupId = _memory.filters['group_id'];
    if (groupId == null || groupId.isEmpty) {
      return null;
    }
    final query = {
      'group_id': groupId,
      'from': _from.text.trim(),
      'to': _to.text.trim(),
      'organization_id': _memory.filters['organization_id'],
      'job_id': _memory.filters['job_id'],
      'search': _search.text.trim(),
      'export': 'true',
    };
    final path =
        'companies/${widget.companyId}/business-results?${Uri(queryParameters: {for (final entry in query.entries)
          if (entry.value != null && entry.value!.isNotEmpty) entry.key: entry.value!}).query}';
    return widget.sales.get(widget.token, path);
  }

  Future<Map<String, dynamic>?> _loadExport() async {
    try {
      return await _fullReport();
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
      return null;
    }
  }

  Future<void> _exportExcel() async {
    final report = await _loadExport();
    if (report == null) {
      return;
    }
    final bytes = businessResultsWorkbook(
      companyName: widget.companyName,
      report: report,
    );
    final saved = await saveToDownloads(
      'business-results-${report['from']}-to-${report['to']}.xlsx',
      bytes,
    );
    if (mounted) {
      setState(() => _notice = saved);
    }
  }

  Future<void> _exportPdf() async {
    final report = await _loadExport();
    if (report == null) {
      return;
    }
    final summary = report['summary'] is Map
        ? (report['summary'] as Map).cast<String, dynamic>()
        : const <String, dynamic>{};
    final group = report['group'] is Map ? report['group'] as Map : const {};
    final document = pw.Document();
    document.addPage(
      pw.MultiPage(
        pageFormat: PdfPageFormat.a4,
        margin: const pw.EdgeInsets.all(24),
        build: (context) => [
          pw.Text('Business results', style: const pw.TextStyle(fontSize: 16)),
          pw.Text(widget.companyName),
          pw.Text('${group['badge'] ?? ''} · ${group['name'] ?? ''}'),
          pw.Text(
            'Start Date ${report['from']}  End Date ${report['to']}  As of Date ${report['as_of']}',
          ),
          pw.Text('${report['profit_label'] ?? ''}'),
          pw.Text('${report['basis'] ?? ''}'),
          pw.SizedBox(height: 8),
          pw.TableHelper.fromTextArray(
            headers: const ['Figure', 'BHD'],
            data: [
              for (final entry in summary.entries)
                [entry.key, '${entry.value}'],
            ],
            cellStyle: const pw.TextStyle(fontSize: 8),
          ),
        ],
      ),
    );
    final bytes = await document.save();
    final path = await openForPrint(
      'business-results-${report['from']}-to-${report['to']}.pdf',
      bytes,
    );
    if (mounted) {
      setState(() => _notice = 'Opened for printing: $path');
    }
  }

  Widget _rentalSelectors() {
    final groups = _groupsInCategory;
    final known = groups.any((row) => row['id'] == _propertyId);
    final groupValue = known ? _propertyId : null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text(
          'Office Rental covers every unit in one rental group. Each warehouse is its own rental group. This is separate from the accounting start and end dates below.',
          style: ZoomType.muted,
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            SizedBox(
              width: 220,
              child: DropdownButtonFormField<String>(
                key: ValueKey('rental-category-$_category'),
                initialValue: _category,
                isExpanded: true,
                decoration: const InputDecoration(labelText: 'Rental'),
                items: const [
                  DropdownMenuItem(value: 'office', child: Text('Office Rental')),
                  DropdownMenuItem(
                    value: 'warehouse',
                    child: Text('Warehouse Rental'),
                  ),
                ],
                onChanged: (value) => setState(() {
                  _category = value;
                  _propertyId = null;
                }),
              ),
            ),
            SizedBox(
              width: 240,
              child: DropdownButtonFormField<String?>(
                key: ValueKey('rental-property-$groupValue-${groups.length}'),
                initialValue: groupValue,
                isExpanded: true,
                decoration: const InputDecoration(labelText: 'Rental group'),
                items: [
                  const DropdownMenuItem(value: null, child: Text('All')),
                  for (final group in groups)
                    DropdownMenuItem(
                      value: '${group['id']}',
                      child: Text('${group['name']}'),
                    ),
                ],
                onChanged: _category == null
                    ? null
                    : (value) => setState(() => _propertyId = value),
              ),
            ),
            SizedBox(
              width: 170,
              child: TextField(
                key: const Key('rental-period'),
                controller: _rentalPeriod,
                decoration: const InputDecoration(
                  labelText: 'Rental month',
                  helperText: '2026-12-01',
                ),
              ),
            ),
            SizedBox(
              width: 170,
              child: TextField(
                key: const Key('rental-as-of'),
                controller: _asOf,
                decoration: const InputDecoration(
                  labelText: 'As of',
                  helperText: 'Collections and balances',
                ),
              ),
            ),
            FilledButton(
              key: const Key('rental-show'),
              onPressed: _busy ? null : _loadRental,
              child: const Text('Show rental result'),
            ),
          ],
        ),
      ],
    );
  }

  List<Widget> _rentalDetails(Map<String, dynamic> report) {
    final summary = report['summary'] is Map
        ? (report['summary'] as Map).cast<String, dynamic>()
        : const <String, dynamic>{};
    final property = report['property'] is Map ? report['property'] as Map : const {};
    final tenants = JobsApi.rows(report['tenants']);
    return [
      Text(
        '${property['category_label'] ?? property['category_name'] ?? ''} · ${property['name'] ?? ''} · ${report['period_label'] ?? ''}',
        style: ZoomType.sectionTitle,
      ),
      Text(
        'Rental month ${report['period']}. Collections and balances are as of ${report['as_of']}.',
        key: const Key('rental-as-of-label'),
        style: ZoomType.muted,
      ),
      Text('${report['basis'] ?? ''}', style: ZoomType.muted),
      const SizedBox(height: 8),
      Text(
        'Tenant rent earned BHD ${summary['tenant_rent_earned'] ?? ''}',
        key: const Key('rental-earned'),
      ),
      Text(
        'Landlord rent cost BHD ${summary['landlord_rent_cost'] ?? ''}',
        key: const Key('rental-landlord-cost'),
      ),
      Text(
        'Rental margin before other costs BHD ${summary['rental_margin_before_other_costs'] ?? ''}',
        key: const Key('rental-margin-before'),
      ),
      Text(
        'Other property costs BHD ${summary['other_property_costs'] ?? ''}',
        key: const Key('rental-other-cost'),
      ),
      Text(
        'Margin after other costs BHD ${summary['margin_after_other_costs'] ?? ''}',
        key: const Key('rental-margin-after'),
      ),
      Text(
        'Outstanding BHD ${summary['tenant_outstanding'] ?? ''}',
        key: const Key('rental-outstanding'),
      ),
      Text(
        'Net cash BHD ${summary['net_cash'] ?? ''}',
        key: const Key('rental-net-cash'),
      ),
      for (final group in JobsApi.rows(report['groups']))
        Text(
          '${group['name'] ?? ''} · landlord ${group['summary'] is Map ? (group['summary'] as Map)['landlord_rent_cost'] ?? '' : ''} · earned ${group['summary'] is Map ? (group['summary'] as Map)['tenant_rent_earned'] ?? '' : ''}',
          key: Key('rental-group-${group['id']}'),
        ),
      const SizedBox(height: 8),
      Wrap(
        spacing: 8,
        children: [
          for (var index = 0; index < businessResultTabs.length; index += 1)
            ChoiceChip(
              label: Text(businessResultTabs[index]),
              selected: _tab == index,
              onSelected: (_) {
                _memory.filters['tab'] = '$index';
                setState(() => _tab = index);
              },
            ),
        ],
      ),
      const SizedBox(height: 12),
      if (_tab == 0 || _tab == 1)
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: DataTable(
            columns: const [
              DataColumn(label: Text('Tenant')),
              DataColumn(label: Text('Unit')),
              DataColumn(label: Text('Invoice')),
              DataColumn(label: Text('Earned')),
              DataColumn(label: Text('Received')),
              DataColumn(label: Text('Outstanding')),
            ],
            rows: [
              for (final row in tenants)
                DataRow(
                  cells: [
                    DataCell(Text('${row['organization_name'] ?? ''}')),
                    DataCell(Text('${row['unit_label'] ?? ''}')),
                    DataCell(Text('${row['invoice_number'] ?? ''}')),
                    DataCell(Text('${row['earned'] ?? ''}')),
                    DataCell(Text('${row['received'] ?? ''}')),
                    DataCell(Text('${row['outstanding'] ?? ''}')),
                  ],
                ),
            ],
          ),
        ),
      if (_tab == 2) _table(JobsApi.rows(report['expenses'])),
      if (_tab == 3) _table(JobsApi.rows(report['cash'])),
      if (_tab == 4) _table(JobsApi.rows(report['outstanding'])),
      if (_tab == 5) _table(JobsApi.rows(report['documents'])),
      if (widget.canWrite) ...[
        const SizedBox(height: 12),
        const Text(
          'To classify an issued invoice that does not already carry a rental period, type its number. The match is the number only.',
          style: ZoomType.muted,
        ),
        Wrap(
          spacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            SizedBox(
              width: 220,
              child: TextField(
                key: const Key('rental-invoice-number'),
                controller: _invoiceNumber,
                decoration: const InputDecoration(labelText: 'Invoice number'),
              ),
            ),
            FilledButton(
              key: const Key('rental-classify'),
              onPressed: _busy ? null : _classifyInvoice,
              child: const Text('Classify invoice'),
            ),
          ],
        ),
      ],
    ];
  }

  @override
  Widget build(BuildContext context) {
    final report = _report;
    // The workspace page sits in a vertical scroller, which gives this screen
    // no finite height. The group list and the report pane need one.
    final height = (MediaQuery.sizeOf(context).height - 196).clamp(
      480.0,
      1200.0,
    );
    final summary = report?['summary'] is Map
        ? (report!['summary'] as Map).cast<String, dynamic>()
        : const <String, dynamic>{};
    final selected = _memory.filters['group_id'];
    final inShell = ZoomNav.maybeOf(context) != null;
    return SizedBox(
      height: height,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 280,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (!inShell) ...[
                    const Text('Business results', style: ZoomType.pageTitle),
                    const SizedBox(height: 4),
                  ],
                  const Text(
                    'Activity, customer, and project are different views of the same records. Their totals are not added together.',
                    style: ZoomType.muted,
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    key: const Key('business-results-search'),
                    controller: _search,
                    decoration: const InputDecoration(
                      labelText: 'Search groups',
                      isDense: true,
                    ),
                    onSubmitted: (_) {
                      _memory.search = _search.text.trim();
                      _loadGroups();
                    },
                  ),
                  const SizedBox(height: 8),
                  if (_loading) const LinearProgressIndicator(),
                  Expanded(
                    child: ListView(
                      primary: false,
                      children: _groupTiles(),
                    ),
                  ),
                  if (widget.canWrite)
                    Wrap(
                      spacing: 8,
                      children: [
                        TextButton(
                          onPressed: _busy ? null : () => _addActivity(),
                          child: const Text('Add activity'),
                        ),
                        TextButton(
                          onPressed: _busy ? null : () => _addGroup(),
                          child: const Text('Add group'),
                        ),
                      ],
                    ),
                ],
              ),
            ),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _rentalSelectors(),
                  const SizedBox(height: 8),
                  AccountingDateRange(
                    from: _from,
                    to: _to,
                    enabled: !_busy,
                    today: _today,
                    presets: businessResultsDatePresets,
                    onPreset: (_) {
                      _offset = 0;
                      _memory.filters['offset'] = '0';
                      _loadReport();
                    },
                  ),
                  const SizedBox(height: 8),
                  _filterRow(),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    children: [
                      FilledButton(
                        key: const Key('business-results-apply'),
                        onPressed: _busy ? null : _loadReport,
                        child: const Text('Apply'),
                      ),
                      OutlinedButton(
                        key: const Key('business-results-refresh'),
                        onPressed: _busy ? null : _loadReport,
                        child: const Text('Refresh'),
                      ),
                      OutlinedButton(
                        onPressed: report == null ? null : _exportExcel,
                        child: const Text('Excel'),
                      ),
                      OutlinedButton(
                        onPressed: report == null ? null : _exportPdf,
                        child: const Text('PDF'),
                      ),
                      if (widget.canWrite)
                        OutlinedButton(
                          key: const Key('business-results-resolve'),
                          onPressed: _busy ? null : _resolveSelected,
                          child: const Text('Edit group'),
                        ),
                      if (widget.canWrite)
                        OutlinedButton(
                          key: const Key('business-results-preview'),
                          onPressed: _busy ? null : _previewClassification,
                          child: const Text('Classification preview'),
                        ),
                    ],
                  ),
                  if (_error != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      _error!,
                      style: const TextStyle(color: ZoomColors.danger),
                    ),
                  ],
                  if (_notice != null) Text(_notice!),
                  if (_busy) const LinearProgressIndicator(),
                  const SizedBox(height: 8),
                  Expanded(
                    child: ListView(
                      // A new group gets a new list, so the previous book's
                      // scroll position cannot leave this pane blank.
                      key: ValueKey('business-details-$selected-$_tab'),
                      primary: false,
                      children: [
                        if (report == null)
                          const Text(
                            'Choose a group, or a property and rental month.',
                          )
                        else if (report['report_kind'] == 'rental_period')
                          ..._rentalDetails(report)
                        else ...[
                          Text(
                            '${report['group'] is Map ? (report['group'] as Map)['badge'] : ''} · ${report['group'] is Map ? (report['group'] as Map)['name'] : ''}',
                            style: ZoomType.sectionTitle,
                          ),
                          Text('${report['profit_label'] ?? ''}'),
                          Text(
                            'Start Date ${report['from']} through End Date ${report['to']}, including the whole end day. Outstanding is as of ${report['as_of']}.',
                            style: ZoomType.muted,
                          ),
                          if (report['truncated'] == true)
                            const Text(
                              'The row list is capped. The totals above include every matching line.',
                            ),
                          const SizedBox(height: 8),
                          Wrap(
                            spacing: 8,
                            children: [
                              for (
                                var index = 0;
                                index < businessResultTabs.length;
                                index += 1
                              )
                                ChoiceChip(
                                  label: Text(businessResultTabs[index]),
                                  selected: _tab == index,
                                  onSelected: (_) {
                                    _memory.filters['tab'] = '$index';
                                    setState(() => _tab = index);
                                  },
                                ),
                            ],
                          ),
                          const SizedBox(height: 12),
                          if (_tab == 0) _summary(summary),
                          if (_tab == 1) _table(JobsApi.rows(report['income'])),
                          if (_tab == 2)
                            _table(JobsApi.rows(report['expenses'])),
                          if (_tab == 3) _table(JobsApi.rows(report['cash'])),
                          if (_tab == 4)
                            _table(JobsApi.rows(report['outstanding'])),
                          if (_tab == 5)
                            _table(JobsApi.rows(report['documents'])),
                          _pager(report),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _summary(Map<String, dynamic> summary) {
    return BusinessResultSummary(
      summary: summary,
      profitLabel: '${_report?['profit_label'] ?? 'Attributed profit'}',
      cashLabel: '${_report?['cash_label'] ?? ''}',
      onOpenTab: (index) {
        _memory.filters['tab'] = '$index';
        setState(() => _tab = index);
      },
    );
  }

  Widget _filterRow() {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        _choiceFilter(
          'business-filter-customer',
          'Customer',
          'organization_id',
          _parties,
          'name',
        ),
        _choiceFilter(
          'business-filter-project',
          'Project',
          'job_id',
          _jobs,
          'code',
        ),
      ],
    );
  }

  Widget _choiceFilter(
    String key,
    String label,
    String filterKey,
    List<Map<String, dynamic>> rows,
    String textKey,
  ) {
    final selected = _memory.filters[filterKey];
    final value = rows.any((row) => row['id'] == selected) ? selected : null;
    return SizedBox(
      width: 220,
      child: DropdownButtonFormField<String?>(
        key: Key('$key-${value ?? ''}'),
        initialValue: value,
        isExpanded: true,
        decoration: InputDecoration(labelText: label, isDense: true),
        items: [
          const DropdownMenuItem<String?>(value: null, child: Text('Any')),
          for (final row in rows)
            DropdownMenuItem<String?>(
              value: '${row['id']}',
              child: Text('${row[textKey] ?? ''}'),
            ),
        ],
        onChanged: _busy ? null : (value) => _setFilter(filterKey, value),
      ),
    );
  }

  Widget _table(List<Map<String, dynamic>> rows) {
    if (rows.isEmpty) {
      return const Text('Nothing in this view for the selected dates.');
    }
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: DataTable(
        columns: const [
          DataColumn(label: Text('Date')),
          DataColumn(label: Text('Document')),
          DataColumn(label: Text('Party')),
          DataColumn(label: Text('Amount')),
          DataColumn(label: Text('')),
        ],
        rows: [
          for (final row in rows)
            DataRow(
              cells: [
                DataCell(
                  Text('${row['accounting_date'] ?? ''}'),
                  onTap: () => _openDocument(row),
                ),
                DataCell(
                  Text(
                    '${row['document_number'] ?? row['document_kind'] ?? ''}',
                    style: const TextStyle(
                      color: ZoomColors.ink,
                      decoration: TextDecoration.underline,
                    ),
                  ),
                  onTap: () => _openDocument(row),
                ),
                DataCell(
                  Text('${row['party_name'] ?? ''}'),
                  onTap: () => _openDocument(row),
                ),
                DataCell(
                  Text('${row['amount'] ?? ''}'),
                  onTap: () => _openDocument(row),
                ),
                DataCell(
                  row['source_line_id'] == null || !widget.canWrite
                      ? const SizedBox.shrink()
                      : TextButton(
                          onPressed: () => _allocate(row),
                          child: const Text('Allocate'),
                        ),
                ),
              ],
            ),
        ],
      ),
    );
  }

  void _openDocument(Map<String, dynamic> row) {
    final nav = ZoomNav.maybeOf(context);
    final id = '${row['document_id'] ?? ''}';
    if (nav == null || id.isEmpty) {
      return;
    }
    final args = ZoomOpenArgs(recordId: id);
    switch ('${row['document_kind']}') {
      case 'sales_invoice':
        nav.open('invoices', args);
      case 'sales_quotation':
        nav.open('quotations', args);
      case 'supplier_bill':
        nav.open('bills', args);
      case 'direct_expense':
        nav.open('expenses', args);
      case 'customer_credit' || 'customer_charge':
        nav.open('customer-corrections', args);
      case 'supplier_credit' || 'supplier_charge':
        nav.open('supplier-corrections', args);
      case 'journal':
        nav.open('journal-entries');
    }
  }

  String _groupSubtitle(Map<String, dynamic> group) {
    final badge = '${group['badge'] ?? ''}';
    final unlinked =
        (group['kind'] == 'external_company' &&
            group['organization_id'] == null) ||
        (group['kind'] == 'project' && group['job_id'] == null);
    return unlinked ? '$badge · Unlinked' : badge;
  }

  Widget _pager(Map<String, dynamic> report) {
    final paging = report['paging'] is Map
        ? (report['paging'] as Map).cast<String, dynamic>()
        : const <String, dynamic>{};
    if (paging['export'] == true) {
      return const SizedBox.shrink();
    }
    final totalKey = switch (_tab) {
      1 => 'income_total',
      2 => 'expense_total',
      3 => 'cash_total',
      4 => 'outstanding_total',
      _ => null,
    };
    if (totalKey == null) {
      return const SizedBox.shrink();
    }
    final total = int.tryParse('${paging[totalKey]}') ?? 0;
    if (total == 0) {
      return const SizedBox.shrink();
    }
    final start = total == 0 ? 0 : _offset + 1;
    final shown = (start + 99) > total ? total : _offset + 100;
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Wrap(
        spacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text('Showing $start–$shown of $total'),
          OutlinedButton(
            onPressed: _offset == 0
                ? null
                : () {
                    _offset = (_offset - 100).clamp(0, _offset);
                    _memory.filters['offset'] = '$_offset';
                    _loadReport();
                  },
            child: const Text('Previous'),
          ),
          OutlinedButton(
            onPressed: _offset + 100 >= total
                ? null
                : () {
                    _offset += 100;
                    _memory.filters['offset'] = '$_offset';
                    _loadReport();
                  },
            child: const Text('Next'),
          ),
        ],
      ),
    );
  }

  Future<void> _resolveSelected() async {
    final id = _memory.filters['group_id'];
    final group = _groups.cast<Map<String, dynamic>?>().firstWhere(
      (group) => group?['id'] == id,
      orElse: () => null,
    );
    if (group == null) {
      setState(() => _error = 'Choose a group to resolve.');
      return;
    }
    if (group['kind'] == 'activity') {
      setState(
        () => _error = 'Rename an activity from Add activity. An activity group follows its activity.',
      );
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => _ResolveGroupDialog(
        sales: widget.sales,
        ledger: widget.ledger,
        token: widget.token,
        companyId: widget.companyId,
        group: group,
      ),
    );
    if (confirmed == true) {
      _loadGroups();
    }
  }

  Future<void> _previewClassification() async {
    final invalid = validateReportRange(_from.text, _to.text);
    if (invalid != null) {
      setState(() => _error = invalid);
      return;
    }
    try {
      final preview = await widget.sales.get(
        widget.token,
        'companies/${widget.companyId}/business-results/classification-preview?from=${_from.text.trim()}&to=${_to.text.trim()}',
      );
      if (!mounted) {
        return;
      }
      final apply = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Classification preview'),
          content: SizedBox(
            width: 640,
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('${preview['rule']}'),
                  const SizedBox(height: 12),
                  const Text(
                    'Confirmation stores a joint classification from the existing single share or document header. Posted journals are not changed.',
                  ),
                  const SizedBox(height: 12),
                  _classificationList('Proposed records', preview['proposals']),
                  const SizedBox(height: 12),
                  _classificationList(
                    'Ambiguous or unallocated, not combined',
                    preview['ambiguous'],
                  ),
                  const SizedBox(height: 8),
                  Text('${preview['ambiguous_note'] ?? ''}'),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Close'),
            ),
            FilledButton(
              onPressed: JobsApi.rows(preview['proposals']).isEmpty
                  ? null
                  : () => Navigator.of(context).pop(true),
              child: const Text('Confirm proposals'),
            ),
          ],
        ),
      );
      if (apply != true || !mounted) {
        return;
      }
      final lines = [
        for (final row in JobsApi.rows(preview['proposals']))
          {
            'source_kind': row['source_kind'],
            'source_line_id': row['source_line_id'],
          },
      ];
      await widget.sales.command(
        widget.token,
        widget.companyId,
        'business-results/classification-apply',
        {'confirm': true, 'lines': lines},
      );
      if (mounted) {
        setState(
          () => _notice = 'Confirmed the unambiguous classifications. Posted entries were not changed.',
        );
        _loadReport();
      }
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
    }
  }

  Future<void> _allocate(Map<String, dynamic> row) async {
    final saved = await showDialog<bool>(
      context: context,
      builder: (context) => _AllocationDialog(
        sales: widget.sales,
        token: widget.token,
        companyId: widget.companyId,
        sourceKind: '${row['source_kind']}',
        sourceLineId: '${row['source_line_id']}',
        activities: _activities,
        parties: _parties
            .where((party) => party['is_customer'] == true)
            .toList(),
        jobs: _jobs,
      ),
    );
    if (saved == true) {
      _loadReport();
    }
  }

  Future<void> _addActivity() async {
    final name = TextEditingController();
    final categories = [
      for (final row in _activities)
        if (row['code'] == 'OFFICE_RENT' || row['code'] == 'WAREHOUSE_RENT')
          row,
    ];
    String? categoryId;
    final saved = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialog) => AlertDialog(
          title: const Text('Add activity'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: name,
                decoration: const InputDecoration(labelText: 'Name'),
              ),
              const SizedBox(height: 8),
              DropdownButtonFormField<String?>(
                initialValue: categoryId,
                decoration: const InputDecoration(
                  labelText: 'Rental group category',
                  helperText:
                      'Leave blank for an ordinary activity. Choose Office Rental or Warehouse Rental for a rental group.',
                ),
                items: [
                  const DropdownMenuItem(value: null, child: Text('Not a property')),
                  for (final category in categories)
                    DropdownMenuItem(
                      value: '${category['id']}',
                      child: Text('${category['name']}'),
                    ),
                ],
                onChanged: (value) => setDialog(() => categoryId = value),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Add'),
            ),
          ],
        ),
      ),
    );
    if (saved != true || !mounted) {
      name.dispose();
      return;
    }
    try {
      final created = await widget.sales.command(
        widget.token,
        widget.companyId,
        'business-results/activities',
        {
          'name': name.text.trim(),
          'rental_category_id': ?categoryId,
        },
      );
      if (!mounted) {
        name.dispose();
        return;
      }
      if (categoryId != null) {
        final category = categories.cast<Map<String, dynamic>?>().firstWhere(
          (row) => '${row?['id']}' == categoryId,
          orElse: () => null,
        );
        final rentalCategory = _categoryFromCode('${category?['code'] ?? ''}');
        final createdId = '${created['id'] ?? ''}';
        if (rentalCategory != null) {
          _rememberCategory(
            rentalCategory,
            propertyId: createdId.isEmpty ? null : createdId,
          );
        }
      }
      _notice = categoryId == null
          ? 'Activity added. No financial record was created.'
          : 'Rental group added under the chosen category. No financial record was created.';
      await _loadGroups();
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
    }
    name.dispose();
  }

  Future<void> _addGroup() async {
    final name = TextEditingController();
    var kind = 'external_company';
    final saved = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Add reporting group'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            DropdownButtonFormField<String>(
              initialValue: kind,
              items: const [
                DropdownMenuItem(
                  value: 'external_company',
                  child: Text('External Company'),
                ),
                DropdownMenuItem(value: 'project', child: Text('Project')),
              ],
              onChanged: (value) => kind = value ?? kind,
            ),
            TextField(
              controller: name,
              decoration: const InputDecoration(labelText: 'Name'),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Add'),
          ),
        ],
      ),
    );
    if (saved != true || !mounted) {
      name.dispose();
      return;
    }
    try {
      await widget.sales.command(
        widget.token,
        widget.companyId,
        'business-results/groups',
        {'kind': kind, 'name': name.text.trim()},
      );
      _notice = 'Group added. No party, job, or financial record was created.';
      await _loadGroups();
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
    }
    name.dispose();
  }
}

Widget _classificationList(String title, Object? rows) {
  final lines = JobsApi.rows(rows);
  return Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text('$title: ${lines.length}'),
      for (final row in lines)
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(
            '${row['accounting_date']}  ${row['document_number']}  ${row['description']}\n'
            'Income ${row['revenue']}   Cost ${row['cost']}\n'
            'Evidence: activity ${row['activity_percent']}%, customer ${row['customer_percent']}%, project ${row['project_percent']}%',
          ),
        ),
    ],
  );
}

String? _idOrNull(Object? value) {
  if (value == null) {
    return null;
  }
  final text = '$value';
  return text.isEmpty ? null : text;
}

class _ResolveGroupDialog extends StatefulWidget {
  const _ResolveGroupDialog({
    required this.sales,
    required this.ledger,
    required this.token,
    required this.companyId,
    required this.group,
  });

  final SalesApi sales;
  final LedgerApi ledger;
  final String token;
  final String companyId;
  final Map<String, dynamic> group;

  @override
  State<_ResolveGroupDialog> createState() => _ResolveGroupDialogState();
}

class _ResolveGroupDialogState extends State<_ResolveGroupDialog> {
  List<Map<String, dynamic>> _choices = const [];
  String? _selected;
  String? _error;
  var _busy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final name = '${widget.group['name'] ?? ''}';
    final path = widget.group['kind'] == 'project'
        ? 'companies/${widget.companyId}/jobs?search=${Uri.encodeQueryComponent(name)}'
        : 'companies/${widget.companyId}/organizations?q=${Uri.encodeQueryComponent(name)}&limit=100';
    try {
      final json = await widget.sales.get(widget.token, path);
      if (!mounted) {
        return;
      }
      setState(() {
        _choices = JobsApi.rows(
          widget.group['kind'] == 'project'
              ? json['jobs']
              : json['organizations'],
        );
      });
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
    }
  }

  Future<void> _confirm() async {
    final selected = _selected;
    if (selected == null) {
      setState(
        () => _error =
            'Choose the existing record. Nothing is linked until you confirm.',
      );
      return;
    }
    setState(() => _busy = true);
    try {
      await widget.sales.saveDocument(
        widget.token,
        widget.companyId,
        'business-results/groups',
        widget.group['kind'] == 'project'
            ? {'job_id': selected}
            : {'organization_id': selected},
        id: '${widget.group['id']}',
      );
      if (mounted) {
        Navigator.of(context).pop(true);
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

  Future<void> _createJob() async {
    final name = '${widget.group['name'] ?? ''}';
    final created = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (context) => JobEditDialog(
        jobs: JobsApi(widget.sales),
        records: RecordApi(widget.sales),
        ledger: widget.ledger,
        token: widget.token,
        companyId: widget.companyId,
        job: {'code': name, 'name': name},
      ),
    );
    if (created == null || !mounted) {
      return;
    }
    setState(() => _selected = '${created['id']}');
    await _confirm();
  }

  @override
  Widget build(BuildContext context) {
    final project = widget.group['kind'] == 'project';
    final linked = project
        ? widget.group['job_id'] != null
        : widget.group['organization_id'] != null;
    return AlertDialog(
      title: Text('Resolve ${widget.group['name']}'),
      content: SizedBox(
        width: 480,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(linked ? 'This group is linked.' : 'Unlinked'),
            const SizedBox(height: 8),
            const Text(
              'Confirm the existing record. A similar name is not linked on its own.',
            ),
            const SizedBox(height: 8),
            RadioGroup<String>(
              groupValue: _selected,
              onChanged: (value) => setState(() => _selected = value),
              child: Column(
                children: [
                  for (final choice in _choices)
                    RadioListTile<String>(
                      value: '${choice['id']}',
                      title: Text(
                        project
                            ? '${choice['code']} · ${choice['name']}'
                            : '${choice['name']}',
                      ),
                    ),
                ],
              ),
            ),
            if (_choices.isEmpty) const Text('No matching record was found.'),
            if (_error != null)
              Text(_error!, style: const TextStyle(color: ZoomColors.danger)),
          ],
        ),
      ),
      actions: [
        if (project)
          TextButton(
            onPressed: _busy ? null : _createJob,
            child: const Text('Create job'),
          ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _busy ? null : _confirm,
          child: const Text('Confirm link'),
        ),
      ],
    );
  }
}

class _AllocationDialog extends StatefulWidget {
  const _AllocationDialog({
    required this.sales,
    required this.token,
    required this.companyId,
    required this.sourceKind,
    required this.sourceLineId,
    required this.activities,
    required this.parties,
    required this.jobs,
  });

  final SalesApi sales;
  final String token;
  final String companyId;
  final String sourceKind;
  final String sourceLineId;
  final List<Map<String, dynamic>> activities;
  final List<Map<String, dynamic>> parties;
  final List<Map<String, dynamic>> jobs;

  @override
  State<_AllocationDialog> createState() => _AllocationDialogState();
}

class _AllocationShare {
  String? activityId;
  String? customerId;
  String? jobId;
  final percent = TextEditingController(text: '100');
}

class _AllocationDialogState extends State<_AllocationDialog> {
  final _rows = [_AllocationShare()];
  var _version = 0;
  var _legacy = '';
  String? _error;
  var _busy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    for (final row in _rows) {
      row.percent.dispose();
    }
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final json = await widget.sales.get(
        widget.token,
        'companies/${widget.companyId}/result-allocations?source_kind=${widget.sourceKind}&source_line_id=${widget.sourceLineId}',
      );
      if (!mounted) {
        return;
      }
      final existing = JobsApi.rows(json['rows']);
      setState(() {
        _version = json['version'] as int? ?? 0;
        _legacy =
            '${json['legacy'] is Map ? (json['legacy'] as Map)['note'] : ''}';
        if (existing.isNotEmpty) {
          for (final row in _rows) {
            row.percent.dispose();
          }
          _rows
            ..clear()
            ..addAll([
              for (final row in existing)
                _AllocationShare()
                  ..activityId = _idOrNull(row['activity_id'])
                  ..customerId = _idOrNull(row['organization_id'])
                  ..jobId = _idOrNull(row['job_id'])
                  ..percent.text = '${row['percent']}',
            ]);
        }
      });
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
    }
  }

  double get _used => _rows.fold<double>(0, (sum, row) {
    return sum + (double.tryParse(row.percent.text.trim()) ?? 0);
  });

  Future<void> _save() async {
    if (_used <= 0 || _used > 100.0001) {
      setState(
        () => _error =
            'The shares of one line cannot add up to more than 100 percent.',
      );
      return;
    }
    setState(() => _busy = true);
    try {
      await widget.sales.command(
        widget.token,
        widget.companyId,
        'result-allocations',
        {
          'source_kind': widget.sourceKind,
          'source_line_id': widget.sourceLineId,
          'expected_version': _version,
          'idempotency_key': 'allocate-${widget.sourceLineId}-$_version',
          'rows': [
            for (final row in _rows)
              {
                'activity_id': row.activityId,
                'organization_id': row.customerId,
                'job_id': row.jobId,
                'percent': row.percent.text.trim(),
              },
          ],
        },
      );
      if (mounted) {
        Navigator.of(context).pop(true);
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
    final remaining = (100 - _used).toStringAsFixed(3);
    return AlertDialog(
      title: const Text('Allocate this line'),
      content: SizedBox(
        width: 560,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(_legacy),
              Text('Remaining unallocated: $remaining%'),
              for (final row in _rows) ...[
                DropdownButtonFormField<String?>(
                  key: ObjectKey(row),
                  initialValue: row.activityId,
                  decoration: const InputDecoration(labelText: 'Activity'),
                  items: [
                    const DropdownMenuItem(
                      value: null,
                      child: Text('No activity'),
                    ),
                    for (final activity in widget.activities)
                      DropdownMenuItem(
                        value: '${activity['id']}',
                        child: Text('${activity['name']}'),
                      ),
                    if (row.activityId != null &&
                        !widget.activities.any(
                          (item) => '${item['id']}' == row.activityId,
                        ))
                      DropdownMenuItem(
                        value: row.activityId,
                        child: Text(row.activityId!),
                      ),
                  ],
                  onChanged: (value) => setState(() => row.activityId = value),
                ),
                DropdownButtonFormField<String?>(
                  key: ValueKey('customer-$row'),
                  initialValue: row.customerId,
                  decoration: const InputDecoration(
                    labelText: 'Customer attribution',
                  ),
                  items: [
                    const DropdownMenuItem(
                      value: null,
                      child: Text('No customer'),
                    ),
                    for (final party in widget.parties)
                      DropdownMenuItem(
                        value: '${party['id']}',
                        child: Text('${party['name']}'),
                      ),
                    if (row.customerId != null &&
                        !widget.parties.any(
                          (item) => '${item['id']}' == row.customerId,
                        ))
                      DropdownMenuItem(
                        value: row.customerId,
                        child: Text(row.customerId!),
                      ),
                  ],
                  onChanged: (value) => setState(() => row.customerId = value),
                ),
                DropdownButtonFormField<String?>(
                  key: ValueKey('project-$row'),
                  initialValue: row.jobId,
                  decoration: const InputDecoration(labelText: 'Project'),
                  items: [
                    const DropdownMenuItem(
                      value: null,
                      child: Text('No project'),
                    ),
                    for (final job in widget.jobs)
                      DropdownMenuItem(
                        value: '${job['id']}',
                        child: Text('${job['code']}'),
                      ),
                    if (row.jobId != null &&
                        !widget.jobs.any(
                          (item) => '${item['id']}' == row.jobId,
                        ))
                      DropdownMenuItem(
                        value: row.jobId,
                        child: Text(row.jobId!),
                      ),
                  ],
                  onChanged: (value) => setState(() => row.jobId = value),
                ),
                TextField(
                  key: ValueKey('percent-$row'),
                  controller: row.percent,
                  decoration: const InputDecoration(labelText: 'Percent'),
                  onChanged: (_) => setState(() {}),
                ),
                const Divider(),
              ],
              TextButton(
                onPressed: () => setState(() => _rows.add(_AllocationShare())),
                child: const Text('Add a combined split'),
              ),
              if (_error != null)
                Text(_error!, style: const TextStyle(color: ZoomColors.danger)),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _busy ? null : _save,
          child: const Text('Save allocation'),
        ),
      ],
    );
  }
}

/// Activity summary: gross profit, the bridge that builds it, cash, and what
/// is still to collect. Every amount comes from the report payload.
class BusinessResultSummary extends StatelessWidget {
  const BusinessResultSummary({
    required this.summary,
    required this.profitLabel,
    required this.cashLabel,
    required this.onOpenTab,
    super.key,
  });

  final Map<String, dynamic> summary;
  final String profitLabel;
  final String cashLabel;
  final ValueChanged<int> onOpenTab;

  @override
  Widget build(BuildContext context) {
    final income = _resultMoney(summary['posted_income']);
    final costs = _resultMoney(summary['posted_costs']);
    final profit = _resultMoney(summary['attributed_profit']);
    final received = _resultMoney(summary['cash_received']);
    final paid = _resultMoney(summary['cash_paid']);
    final netCash = received - paid;
    final toCollect = _resultMoney(summary['customer_outstanding']);
    final toPay = _resultMoney(summary['supplier_outstanding']);
    final openingCustomer = _resultMoney(
      summary['opening_customer_outstanding'],
    );
    final openingSupplier = _resultMoney(
      summary['opening_supplier_outstanding'],
    );
    final profitTone = profit.isNegative
        ? ZoomColors.danger
        : ZoomColors.success;
    final cashTone = netCash.isNegative
        ? ZoomColors.danger
        : ZoomColors.success;
    final margin = '${summary['margin'] ?? ''}'.trim();
    final marginLabel = margin.isEmpty || margin == '—' ? '—' : '$margin%';

    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= 760;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _panel(
              child: wide
                  ? Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(flex: 3, child: _profitBlock(profitTone)),
                        const SizedBox(width: 16),
                        Expanded(child: _marginBlock(marginLabel, profitTone)),
                        const SizedBox(width: 16),
                        Expanded(
                          flex: 2,
                          child: _headline(
                            key: const Key('business-summary-collect'),
                            label: 'Still to collect',
                            value: _bhd(summary['customer_outstanding']),
                            detail:
                                'What customers still owe as of the end date.',
                            onTap: () => onOpenTab(4),
                          ),
                        ),
                      ],
                    )
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _profitBlock(profitTone),
                        const SizedBox(height: 12),
                        _marginBlock(marginLabel, profitTone),
                        const SizedBox(height: 12),
                        _headline(
                          key: const Key('business-summary-collect'),
                          label: 'Still to collect',
                          value: _bhd(summary['customer_outstanding']),
                          detail:
                              'What customers still owe as of the end date.',
                          onTap: () => onOpenTab(4),
                        ),
                      ],
                    ),
            ),
            const SizedBox(height: 12),
            _panel(
              title: 'Profit bridge',
              subtitle: 'Gross profit is gross income minus the direct costs posted to this group. Overhead that is not assigned here is left out, so this is not company net profit.',
              child: _bars([
                _Bar(
                  key: const Key('business-summary-income'),
                  label: 'Gross income',
                  amount: _bhd(summary['posted_income']),
                  value: income,
                  peak: _peak([income, costs, profit]),
                  color: ZoomColors.action,
                  caption: 'Posted in the period. Output VAT is excluded.',
                  onTap: () => onOpenTab(1),
                ),
                _Bar(
                  key: const Key('business-summary-costs'),
                  label: 'Direct costs',
                  amount: _bhd(summary['posted_costs']),
                  value: costs,
                  peak: _peak([income, costs, profit]),
                  color: ZoomColors.warning,
                  caption: 'Posted costs. Asset purchases are excluded.',
                  onTap: () => onOpenTab(2),
                ),
                _Bar(
                  key: const Key('business-summary-profit-bar'),
                  label: 'Gross profit',
                  amount: _bhd(summary['attributed_profit']),
                  value: profit,
                  peak: _peak([income, costs, profit]),
                  color: profitTone,
                  caption: profitLabel,
                  onTap: () => onOpenTab(1),
                ),
              ]),
            ),
            const SizedBox(height: 12),
            _figures(wide, [
              _metric(
                label: 'Gross income',
                value: _bhd(summary['posted_income']),
                detail: 'Open invoices and income',
                onTap: () => onOpenTab(1),
              ),
              _metric(
                label: 'Direct costs',
                value: _bhd(summary['posted_costs']),
                detail: 'Open bills and expenses',
                onTap: () => onOpenTab(2),
              ),
              _metric(
                label: 'Still to pay',
                value: _bhd(summary['supplier_outstanding']),
                detail: 'What this group still owes suppliers',
                onTap: () => onOpenTab(4),
              ),
              _metric(
                key: const Key('business-summary-cash'),
                label: 'Net cash',
                value: 'BHD ${displayBhd(netCash)}',
                detail: 'Received minus paid. Cash is not profit.',
                valueColor: cashTone,
                onTap: () => onOpenTab(3),
              ),
            ]),
            const SizedBox(height: 12),
            _panel(
              title: 'Cash and what is still open',
              subtitle: cashLabel,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _bars([
                    _Bar(
                      label: 'Cash received',
                      amount: _bhd(summary['cash_received']),
                      value: received,
                      peak: _peak([received, paid, netCash]),
                      color: ZoomColors.action,
                      caption:
                          'Of source ${_plain(summary['cash_received_source'])}; outside this group ${_plain(summary['cash_received_outside'])}.',
                      onTap: () => onOpenTab(3),
                    ),
                    _Bar(
                      label: 'Cash paid',
                      amount: _bhd(summary['cash_paid']),
                      value: paid,
                      peak: _peak([received, paid, netCash]),
                      color: ZoomColors.warning,
                      caption:
                          'Of source ${_plain(summary['cash_paid_source'])}; outside this group ${_plain(summary['cash_paid_outside'])}.',
                      onTap: () => onOpenTab(3),
                    ),
                    _Bar(
                      label: 'Net cash',
                      amount: 'BHD ${displayBhd(netCash)}',
                      value: netCash,
                      peak: _peak([received, paid, netCash]),
                      color: cashTone,
                      caption: 'Cash received minus cash paid in this group.',
                      onTap: () => onOpenTab(3),
                    ),
                  ]),
                  const SizedBox(height: 16),
                  Text(
                    'Balances as of the end date',
                    style: ZoomType.sectionTitle,
                  ),
                  const SizedBox(height: 8),
                  _bars([
                    _Bar(
                      label: 'Customers, opening',
                      amount: _bhd(summary['opening_customer_outstanding']),
                      value: openingCustomer,
                      peak: _peak([
                        openingCustomer,
                        toCollect,
                        openingSupplier,
                        toPay,
                      ]),
                      color: ZoomColors.muted,
                      caption:
                          'Movement ${_plain(summary['customer_movement'])}.',
                      onTap: () => onOpenTab(4),
                    ),
                    _Bar(
                      label: 'Customers, still to collect',
                      amount: _bhd(summary['closing_customer_outstanding']),
                      value: toCollect,
                      peak: _peak([
                        openingCustomer,
                        toCollect,
                        openingSupplier,
                        toPay,
                      ]),
                      color: ZoomColors.info,
                      caption: 'Closing balance. This is what is still to get.',
                      onTap: () => onOpenTab(4),
                    ),
                    _Bar(
                      label: 'Suppliers, opening',
                      amount: _bhd(summary['opening_supplier_outstanding']),
                      value: openingSupplier,
                      peak: _peak([
                        openingCustomer,
                        toCollect,
                        openingSupplier,
                        toPay,
                      ]),
                      color: ZoomColors.muted,
                      caption:
                          'Movement ${_plain(summary['supplier_movement'])}.',
                      onTap: () => onOpenTab(4),
                    ),
                    _Bar(
                      label: 'Suppliers, still to pay',
                      amount: _bhd(summary['closing_supplier_outstanding']),
                      value: toPay,
                      peak: _peak([
                        openingCustomer,
                        toCollect,
                        openingSupplier,
                        toPay,
                      ]),
                      color: ZoomColors.warning,
                      caption: 'Closing balance owed to suppliers.',
                      onTap: () => onOpenTab(4),
                    ),
                  ]),
                ],
              ),
            ),
            if (_flag(summary['capital_excluded'])) ...[
              const SizedBox(height: 12),
              ZoomNotice(
                'Capital excluded ${_plain(summary['capital_excluded'])}. Asset purchases are not treated as a cost of this group.',
                tone: ZoomTone.info,
              ),
            ],
            if ('${summary['combination_review_count'] ?? '0'}' != '0') ...[
              const SizedBox(height: 12),
              ZoomNotice(
                'Unconfirmed combinations: ${summary['combination_review_count']}. Their source cost ${summary['combination_review_cost']} is excluded until an explicit joint allocation is saved.',
                tone: ZoomTone.danger,
              ),
            ],
            if (_flag(summary['unallocated_income']) ||
                _flag(summary['unallocated_cost'])) ...[
              const SizedBox(height: 12),
              ZoomNotice(
                'Coverage is incomplete. Unallocated income ${summary['unallocated_income']}, unallocated cost ${summary['unallocated_cost']}. The gross profit above does not deduct that overhead.',
                tone: ZoomTone.warning,
              ),
            ],
          ],
        );
      },
    );
  }

  Widget _profitBlock(Color tone) {
    return _headline(
      key: const Key('business-summary-profit'),
      label: 'Gross profit',
      value: _bhd(summary['attributed_profit']),
      detail: '$profitLabel. Gross income minus direct costs.',
      valueColor: tone,
      large: true,
    );
  }

  Widget _marginBlock(String marginLabel, Color tone) {
    return _headline(
      key: const Key('business-summary-margin'),
      label: 'Margin',
      value: marginLabel,
      detail: 'Gross profit divided by gross income.',
      valueColor: tone,
    );
  }

  Widget _headline({
    required Key key,
    required String label,
    required String value,
    required String detail,
    Color? valueColor,
    bool large = false,
    VoidCallback? onTap,
  }) {
    return InkWell(
      key: key,
      onTap: onTap,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: ZoomType.muted),
          const SizedBox(height: 4),
          Text(
            value,
            style: TextStyle(
              color: valueColor ?? ZoomColors.ink,
              fontSize: large ? 28 : 22,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 4),
          Text(detail, style: ZoomType.muted),
        ],
      ),
    );
  }

  Widget _metric({
    Key? key,
    required String label,
    required String value,
    required String detail,
    required VoidCallback onTap,
    Color? valueColor,
  }) {
    return Material(
      color: ZoomColors.surface,
      borderRadius: BorderRadius.circular(8),
      child: InkWell(
        key: key,
        onTap: onTap,
        borderRadius: BorderRadius.circular(8),
        child: Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: ZoomColors.line),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(label, style: ZoomType.muted),
              const SizedBox(height: 4),
              Text(
                value,
                style: TextStyle(
                  color: valueColor ?? ZoomColors.ink,
                  fontSize: 18,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 4),
              Text(detail, style: ZoomType.muted),
            ],
          ),
        ),
      ),
    );
  }

  Widget _figures(bool wide, List<Widget> children) {
    if (!wide) {
      return Column(
        children: [
          for (var index = 0; index < children.length; index += 1) ...[
            if (index > 0) const SizedBox(height: 8),
            children[index],
          ],
        ],
      );
    }
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (var index = 0; index < children.length; index += 1) ...[
          if (index > 0) const SizedBox(width: 8),
          Expanded(child: children[index]),
        ],
      ],
    );
  }

  Widget _panel({String? title, String? subtitle, required Widget child}) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: ZoomColors.surface,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: ZoomColors.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (title != null) Text(title, style: ZoomType.sectionTitle),
          if (subtitle != null && subtitle.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(subtitle, style: ZoomType.muted),
          ],
          if (title != null || (subtitle != null && subtitle.isNotEmpty))
            const SizedBox(height: 12),
          child,
        ],
      ),
    );
  }

  Widget _bars(List<_Bar> rows) {
    return Column(children: rows);
  }
}

class _Bar extends StatelessWidget {
  const _Bar({
    required this.label,
    required this.amount,
    required this.value,
    required this.peak,
    required this.color,
    required this.onTap,
    this.caption,
    super.key,
  });

  final String label;
  final String amount;
  final BigInt value;
  final BigInt peak;
  final Color color;
  final String? caption;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final share = peak == BigInt.zero
        ? 0.0
        : (value.abs().toDouble() / peak.abs().toDouble()).clamp(0.0, 1.0);
    final shown = value == BigInt.zero ? 0.0 : (share < 0.02 ? 0.02 : share);
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: InkWell(
        onTap: onTap,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(child: Text(label, style: ZoomType.body)),
                const SizedBox(width: 12),
                Text(
                  amount,
                  style: TextStyle(color: color, fontWeight: FontWeight.w700),
                ),
              ],
            ),
            if (caption != null) Text(caption!, style: ZoomType.muted),
            const SizedBox(height: 4),
            LayoutBuilder(
              builder: (context, constraints) {
                return Stack(
                  children: [
                    Container(
                      height: 10,
                      decoration: BoxDecoration(
                        color: ZoomColors.lineSoft,
                        borderRadius: BorderRadius.circular(5),
                      ),
                    ),
                    Container(
                      width: constraints.maxWidth * shown,
                      height: 10,
                      decoration: BoxDecoration(
                        color: color,
                        borderRadius: BorderRadius.circular(5),
                      ),
                    ),
                  ],
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}

BigInt _peak(List<BigInt> values) {
  var peak = BigInt.zero;
  for (final value in values) {
    final size = value.abs();
    if (size > peak) {
      peak = size;
    }
  }
  return peak;
}

BigInt _resultMoney(Object? value) {
  var text = '${value ?? ''}'.trim().replaceAll(',', '');
  if (text.isEmpty || text == '—' || text == '-') {
    return BigInt.zero;
  }
  final negative = text.startsWith('-');
  if (negative) {
    text = text.substring(1);
  }
  try {
    final parsed = parseBhd(text);
    return negative ? -parsed : parsed;
  } on MoneyException {
    return BigInt.zero;
  }
}

String _bhd(Object? value) {
  final text = _plain(value);
  if (text == '—') {
    return text;
  }
  return 'BHD ${groupAmount(text)}';
}

String _plain(Object? value) {
  final text = '${value ?? ''}'.trim();
  if (text.isEmpty) {
    return '—';
  }
  return text;
}

bool _flag(Object? value) {
  final text = '${value ?? ''}'.trim();
  return text.isNotEmpty && text != '0' && text != '0.000' && text != '—';
}
