import 'package:flutter/material.dart';

import 'auth_api.dart';
import 'date_fields.dart';
import 'ledger_api.dart';
import 'ledger_page.dart';
import 'local_files.dart';
import 'zoom_design.dart';

const auditCategories = {
  '': 'All activity',
  'sales': 'Sales',
  'purchases': 'Purchases',
  'banking': 'Banking',
  'journals': 'Journals and periods',
  'attachments': 'Attachments',
  'access': 'Users and access',
  'setup': 'Setup',
};

const _kinds = {
  'sales_quotation': 'Quotation',
  'sales_invoice': 'Sales invoice',
  'customer_receipt': 'Customer receipt',
  'customer_credit': 'Customer credit note',
  'customer_charge': 'Customer additional charge',
  'customer_refund': 'Customer refund',
  'supplier_bill': 'Supplier bill',
  'supplier_payment': 'Supplier payment',
  'supplier_credit': 'Supplier credit',
  'supplier_charge': 'Supplier additional charge',
  'supplier_refund': 'Supplier refund',
  'direct_expense': 'Direct expense',
  'party_opening': 'Opening balance',
  'bank_transfer': 'Bank transfer',
  'journal': 'Journal',
};

/// The service applies the same rule: administrators and accountants who
/// can see every vertical.
bool canViewAuditHistory(CompanyAccess company) =>
    company.allVerticals &&
    (company.role == 'company_administrator' || company.role == 'accountant');

/// The UTC instant at which a local calendar day starts.
String auditDayStart(DateTime day) =>
    DateTime(day.year, day.month, day.day).toUtc().toIso8601String();

String _eventLabel(Map<String, dynamic> event) {
  final type = '${event['event_type'] ?? ''}'.replaceAll('_', ' ');
  final label = type.isEmpty
      ? 'Event'
      : '${type[0].toUpperCase()}${type.substring(1)}';
  final outcome = '${event['outcome'] ?? 'success'}';
  return outcome == 'success' ? label : '$label ($outcome)';
}

String _documentLabel(Object? value) {
  if (value is! Map<String, dynamic>) {
    return '';
  }
  final kind = '${value['kind'] ?? ''}';
  final name = _kinds[kind] ?? kind.replaceAll('_', ' ');
  final number = value['number'];
  return number is String && number.isNotEmpty
      ? '$name $number'
      : '$name (draft)';
}

String _journalLabel(Object? value) {
  if (value is! Map<String, dynamic>) {
    return '';
  }
  final number = value['number'] ?? value['posted_number'];
  return number == null ? 'Journal draft' : 'Journal $number';
}

List<String> _auditRow(Map<String, dynamic> event) {
  final document = _documentLabel(event['document']);
  final journal = _journalLabel(event['journal']);
  final vertical = event['vertical'];
  final links = [
    if (event['original'] != null)
      'Corrects ${_documentLabel(event['original'])}',
    if (event['reversed_by'] != null)
      'Reversed by ${_journalLabel(event['reversed_by'])}',
  ];
  final target = event['target_user'];
  final detail = [
    if (target is String && target.isNotEmpty) 'User $target',
    if (event['detail'] is String) event['detail'] as String,
  ];
  return [
    instantToDisplay('${event['occurred_at'] ?? ''}'),
    _eventLabel(event),
    '${event['actor'] ?? 'Not recorded'}',
    [document, journal].where((part) => part.isNotEmpty).join('\n'),
    vertical is Map<String, dynamic>
        ? '${vertical['code'] ?? ''} ${vertical['name'] ?? ''}'.trim()
        : '',
    '${event['reason'] ?? ''}',
    links.join('\n'),
    detail.join('\n'),
  ];
}

class AuditHistoryScreen extends StatefulWidget {
  const AuditHistoryScreen({
    required this.api,
    required this.token,
    required this.companyId,
    this.verticals = const [],
    this.save = saveToDownloads,
    this.onSignedOut,
    super.key,
  });

  final LedgerApi api;
  final String token;
  final String companyId;
  final List<BusinessVertical> verticals;
  final Future<String> Function(String filename, List<int> bytes) save;
  final VoidCallback? onSignedOut;

  @override
  State<AuditHistoryScreen> createState() => _AuditHistoryScreenState();
}

class _AuditHistoryScreenState extends State<AuditHistoryScreen> {
  final _from = TextEditingController();
  final _to = TextEditingController();
  final _actor = TextEditingController();
  final _search = TextEditingController();
  var _category = '';
  var _vertical = '';
  final _events = <Map<String, dynamic>>[];
  Map<String, String> _shown = const {};
  String? _cursor;
  var _loading = false;
  var _loaded = false;
  var _exporting = false;
  String? _error;
  String? _notice;
  var _generation = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _from.dispose();
    _to.dispose();
    _actor.dispose();
    _search.dispose();
    super.dispose();
  }

  Map<String, String>? _filter() {
    final fromText = _from.text.trim();
    final toText = _to.text.trim();
    final from = fromText.isEmpty ? null : dateFromApi(fromText);
    final to = toText.isEmpty ? null : dateFromApi(toText);
    if ((fromText.isNotEmpty && from == null) ||
        (toText.isNotEmpty && to == null)) {
      setState(() => _error = 'Enter the dates as DD/MM/YYYY.');
      return null;
    }
    if (from != null && to != null && to.isBefore(from)) {
      setState(() => _error = 'The end date is before the start date.');
      return null;
    }
    return {
      if (from != null) 'from': auditDayStart(from),
      if (to != null)
        'to': auditDayStart(DateTime(to.year, to.month, to.day + 1)),
      if (_category.isNotEmpty) 'category': _category,
      if (_vertical.isNotEmpty) 'vertical': _vertical,
      if (_actor.text.trim().isNotEmpty) 'actor': _actor.text.trim(),
      if (_search.text.trim().isNotEmpty) 'search': _search.text.trim(),
    };
  }

  Future<void> _load({bool more = false}) async {
    final filter = more ? _shown : _filter();
    if (filter == null) {
      return;
    }
    if (!more) {
      _generation += 1;
    }
    final generation = _generation;
    final cursor = more ? _cursor : null;
    setState(() {
      _loading = true;
      _error = null;
      _notice = null;
      if (!more) {
        _events.clear();
        _cursor = null;
        _shown = filter;
      }
    });
    try {
      final page = await widget.api.auditEvents(
        widget.token,
        widget.companyId,
        filter,
        cursor: cursor,
      );
      if (!mounted || generation != _generation) {
        return;
      }
      final rows = page['events'];
      setState(() {
        _loading = false;
        _loaded = true;
        _events.addAll([
          if (rows is List)
            for (final row in rows)
              if (row is Map<String, dynamic>) row,
        ]);
        _cursor = page['next_cursor'] as String?;
      });
    } on LedgerException catch (error) {
      if (!mounted || generation != _generation) {
        return;
      }
      if (error.statusCode == 401 && widget.onSignedOut != null) {
        widget.onSignedOut!();
        return;
      }
      setState(() {
        _loading = false;
        _loaded = true;
        _error = _message(error);
      });
    }
  }

  /// A route the running service does not have answers 404 without an error
  /// code; a company the account cannot open answers with one.
  String _message(LedgerException error) =>
      error.statusCode == 404 && error.code == null
      ? 'The running service is older than this application and has no audit history yet.'
      : error.message;

  Future<void> _export() async {
    final filter = _filter();
    if (filter == null) {
      return;
    }
    setState(() {
      _exporting = true;
      _error = null;
      _notice = null;
    });
    try {
      final bytes = await widget.api.auditCsv(
        widget.token,
        widget.companyId,
        filter,
      );
      final saved = await widget.save('audit-history.csv', bytes);
      if (mounted) {
        setState(() => _notice = saved);
      }
    } on LedgerException catch (error) {
      if (error.statusCode == 401 && widget.onSignedOut != null) {
        widget.onSignedOut!();
        return;
      }
      if (mounted) {
        setState(() => _error = _message(error));
      }
    } on LocalFileException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
    } finally {
      if (mounted) {
        setState(() => _exporting = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final busy = _loading || _exporting;
    return LedgerPage(
      title: 'Audit history',
      embedded: true,
      children: [
        const Text(
          'Recorded activity for this company, newest first. Times are in '
          "this computer's time zone. Entries cannot be edited or deleted. "
          'Activity from before an action was recorded is not shown.',
          style: ZoomType.muted,
        ),
        const SizedBox(height: ZoomSpace.section),
        ZoomFormCard(
          title: 'Filter',
          note: 'Leave the dates empty to include all recorded activity.',
          children: [
            AccountingDateRange(from: _from, to: _to, enabled: !busy),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: DropdownButtonFormField<String>(
                    key: const Key('audit-category'),
                    initialValue: _category,
                    decoration: const InputDecoration(labelText: 'Activity'),
                    items: [
                      for (final entry in auditCategories.entries)
                        DropdownMenuItem(
                          value: entry.key,
                          child: Text(entry.value),
                        ),
                    ],
                    onChanged: busy
                        ? null
                        : (value) => setState(() => _category = value ?? ''),
                  ),
                ),
                if (widget.verticals.isNotEmpty) ...[
                  const SizedBox(width: ZoomSpace.button),
                  Expanded(
                    child: DropdownButtonFormField<String>(
                      key: const Key('audit-vertical'),
                      initialValue: _vertical,
                      decoration: const InputDecoration(labelText: 'Vertical'),
                      items: [
                        const DropdownMenuItem(
                          value: '',
                          child: Text('All verticals'),
                        ),
                        const DropdownMenuItem(
                          value: 'unassigned',
                          child: Text('No vertical'),
                        ),
                        for (final vertical in widget.verticals)
                          DropdownMenuItem(
                            value: vertical.id,
                            child: Text('${vertical.code} ${vertical.name}'),
                          ),
                      ],
                      onChanged: busy
                          ? null
                          : (value) => setState(() => _vertical = value ?? ''),
                    ),
                  ),
                ],
              ],
            ),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: TextField(
                    key: const Key('audit-actor'),
                    controller: _actor,
                    enabled: !busy,
                    decoration: const InputDecoration(labelText: 'Username'),
                    onSubmitted: (_) => _load(),
                  ),
                ),
                const SizedBox(width: ZoomSpace.button),
                Expanded(
                  child: TextField(
                    key: const Key('audit-search'),
                    controller: _search,
                    enabled: !busy,
                    decoration: const InputDecoration(
                      labelText: 'Document, journal, or detail',
                    ),
                    onSubmitted: (_) => _load(),
                  ),
                ),
              ],
            ),
            ZoomButtonRow(
              children: [
                ZoomToolbarButton(
                  key: const Key('audit-show'),
                  label: _loading ? 'Loading...' : 'Show',
                  onPressed: busy ? null : _load,
                ),
                ZoomOutlineButton(
                  key: const Key('audit-export'),
                  label: _exporting ? 'Exporting...' : 'Export CSV',
                  onPressed: busy ? null : _export,
                ),
              ],
            ),
          ],
        ),
        LedgerErrorText(_error),
        if (_notice != null)
          Padding(
            padding: const EdgeInsets.only(top: ZoomSpace.button),
            child: Text(
              _notice!,
              key: const Key('audit-notice'),
              style: ZoomType.body,
            ),
          ),
        const SizedBox(height: ZoomSpace.section),
        if (_loading && _events.isEmpty)
          const LinearProgressIndicator()
        else if (_loaded && (_error == null || _events.isNotEmpty))
          ZoomTable(
            key: const Key('audit-table'),
            headers: const [
              'When',
              'Event',
              'User',
              'Document or journal',
              'Vertical',
              'Reason',
              'Linked records',
              'Detail',
            ],
            rows: [for (final event in _events) _auditRow(event)],
            empty: 'No recorded activity matches these filters.',
          ),
        if (_cursor != null) ...[
          const SizedBox(height: ZoomSpace.button),
          Align(
            alignment: Alignment.centerLeft,
            child: ZoomOutlineButton(
              key: const Key('audit-more'),
              label: _loading ? 'Loading...' : 'Show more',
              onPressed: busy ? null : () => _load(more: true),
            ),
          ),
        ],
      ],
    );
  }
}
