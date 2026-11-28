import 'package:flutter/material.dart';

import 'ledger_api.dart';
import 'record_removal.dart';
import 'sales_api.dart';
import 'party_detail_screen.dart';
import 'party_form.dart';
import 'shell/zoom_nav.dart';
import 'ui/zoom_control_panel.dart';
import 'ui/zoom_list_view.dart';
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
    this.sales,
    this.onOpenSale,
    this.onOpenPurchase,
    this.initialRole = 'all',
    super.key,
  });

  /// `all`, `customer`, `supplier`, or `both`.
  final String initialRole;

  final LedgerApi api;
  final String token;
  final String companyId;
  final String companyName;
  final String role;
  final SalesApi? sales;
  final VoidCallback? onSignedOut;
  final void Function(String area, String partyId, {required bool editor})?
  onOpenSale;
  final void Function(String area, String partyId)? onOpenPurchase;

  @override
  State<PartiesScreen> createState() => _PartiesScreenState();
}

class _PartiesScreenState extends State<PartiesScreen> {
  static const _pageSize = 25;

  final _search = TextEditingController();
  List<Map<String, dynamic>> _parties = const [];
  Map<String, Map<String, dynamic>> _balances = const {};
  String? _balanceAsOf;
  String? _balanceNote;
  String? _nextCursor;
  var _total = 0;
  final _previousCursors = <String?>[];
  String? _cursor;
  var _role = 'all';
  var _archived = false;
  final _selectedParties = <String>{};
  late String _companyCode;
  var _loading = true;
  var _loaded = false;
  String? _error;
  var _generation = 0;
  Map<String, dynamic>? _selected;
  var _balanceGeneration = 0;

  bool get _canManage => widget.role == 'company_administrator';

  bool get _canRemove =>
      widget.role == 'company_administrator' || widget.role == 'accountant';

  bool get _canReview =>
      widget.role == 'company_administrator' || widget.role == 'accountant';

  @override
  void initState() {
    super.initState();
    _companyCode = verticalForCompany(widget.companyName).code;
    _role = widget.initialRole;
    _load();
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  void _selectRole(String role) {
    final next = switch (role) {
      'Customers' => 'customer',
      'Suppliers' => 'supplier',
      'Both' => 'both',
      _ => 'all',
    };
    if (next == _role) {
      return;
    }
    setState(() => _role = next);
    _cursor = null;
    _previousCursors.clear();
    _load();
  }

  Future<void> _load() async {
    final generation = ++_generation;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final page = await widget.api.organizationPage(
        widget.token,
        widget.companyId,
        query: _search.text.trim(),
        role: _role == 'all' ? null : _role,
        cursor: _cursor,
        limit: _pageSize,
        archived: _archived,
      );
      if (!mounted || generation != _generation) {
        return;
      }
      setState(() {
        _parties = [
          for (final party in page.organizations)
            if (party['active'] != false) party,
        ];
        _nextCursor = page.nextCursor;
        _total = page.total;
        _loading = false;
        _loaded = true;
        _balances = const {};
      });
      await _loadBalances(generation, page.organizations);
    } on LedgerException catch (error) {
      if (!mounted || generation != _generation) {
        return;
      }
      _fail(error);
    }
  }

  Future<void> _loadBalances(
    int generation,
    List<Map<String, dynamic>> parties,
  ) async {
    final ids = [
      for (final party in parties)
        if (party['id'] is String) party['id'] as String,
    ];
    if (ids.isEmpty) {
      return;
    }
    final request = ++_balanceGeneration;
    try {
      final summary = await widget.api.organizationBalances(
        widget.token,
        widget.companyId,
        asOf: _today(),
        ids: ids,
      );
      if (!mounted ||
          generation != _generation ||
          request != _balanceGeneration) {
        return;
      }
      final rows = summary['balances'];
      final balances = <String, Map<String, dynamic>>{};
      if (rows is List) {
        for (final row in rows) {
          if (row is Map<String, dynamic> && row['organization_id'] is String) {
            balances[row['organization_id'] as String] = row;
          } else if (row is Map && row['organization_id'] is String) {
            balances[row['organization_id'] as String] = row
                .cast<String, dynamic>();
          }
        }
      }
      final scope = summary['scope'];
      setState(() {
        _balances = balances;
        _balanceAsOf = '${summary['as_of'] ?? ''}';
        _balanceNote = scope is Map ? '${scope['note'] ?? ''}' : null;
      });
    } on LedgerException catch (error) {
      if (!mounted ||
          generation != _generation ||
          request != _balanceGeneration) {
        return;
      }
      if (error.statusCode == 401) {
        _fail(error);
        return;
      }
      setState(() {
        _balanceAsOf = _today();
        _balanceNote = 'Balances could not be loaded.';
      });
    }
  }

  String _today() {
    final now = DateTime.now();
    final month = now.month.toString().padLeft(2, '0');
    final day = now.day.toString().padLeft(2, '0');
    return '${now.year}-$month-$day';
  }

  Future<void> _reviewDuplicates() async {
    final removed = await showDialog<bool>(
      context: context,
      builder: (context) => _DuplicateReviewDialog(
        load: () =>
            widget.api.organizationDuplicates(widget.token, widget.companyId),
        remove: _removeDuplicate,
      ),
    );
    if (removed == true && mounted) {
      _load();
    }
  }

  Future<void> _removeDuplicate(String organizationId) async {
    await widget.api.deactivateOrganization(
      widget.token,
      widget.companyId,
      organizationId,
    );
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
      _loading = false;
      _loaded = true;
      _error = error.message;
    });
  }

  Future<void> _addParty() async {
    await showDialog<void>(
      context: context,
      builder: (dialogContext) {
        final size = MediaQuery.sizeOf(dialogContext);
        final width = (size.width - 48).clamp(280.0, 640.0);
        final height = (size.height * 0.88).clamp(320.0, 860.0);
        return Dialog(
          key: const Key('party-add-dialog'),
          child: SizedBox(
            width: width,
            height: height,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text('New party', style: ZoomType.pageTitle),
                  const SizedBox(height: ZoomSpace.field),
                  Expanded(
                    child: SingleChildScrollView(
                      child: PartyEditor(
                        showCompany: true,
                        companyCode: _companyCode,
                        save: (party) => widget.api.createOrganization(
                          widget.token,
                          widget.companyId,
                          party,
                        ),
                        adoptExisting: (existing, requested) =>
                            widget.api.updateOrganization(
                              widget.token,
                              widget.companyId,
                              '${existing['id']}',
                              adoptedPartyRequest(existing, requested),
                            ),
                        onCancel: () => Navigator.pop(dialogContext),
                        onSaved: (_) {
                          Navigator.pop(dialogContext);
                          _load();
                        },
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Future<void> _open(Map<String, dynamic> party) async {
    final id = party['id'];
    if (id is! String) {
      return;
    }
    setState(() => _selected = Map<String, dynamic>.from(party));
  }

  String _balanceText(Map<String, dynamic> party) {
    final id = party['id'];
    final balance = id is String ? _balances[id] : null;
    if (balance == null) {
      return _loading ? '…' : '—';
    }
    final parts = <String>[];
    if (party['is_customer'] == true) {
      parts.add('Receivable ${balance['customer_receivable'] ?? '0.000'}');
    }
    if (party['is_supplier'] == true) {
      parts.add('Payable ${balance['supplier_payable'] ?? '0.000'}');
    }
    for (final entry in [
      ('customer_advances', 'Advance'),
      ('supplier_advances', 'Advance'),
      ('customer_credits', 'Available credit'),
      ('supplier_credits', 'Available credit'),
    ]) {
      final amount = '${balance[entry.$1] ?? '0.000'}';
      if (amount != '0.000' && amount.isNotEmpty) {
        final label = entry.$1.startsWith('customer')
            ? 'Customer ${entry.$2.toLowerCase()}'
            : 'Supplier ${entry.$2.toLowerCase()}';
        parts.add('$label $amount');
      }
    }
    return parts.isEmpty ? '—' : parts.join(' · ');
  }

  @override
  Widget build(BuildContext context) {
    final selected = _selected;
    if (selected != null && selected['id'] is String) {
      final nav = ZoomNav.maybeOf(context);
      void back() {
        setState(() => _selected = null);
        _load();
      }

      final detail = PartyDetailScreen(
        api: widget.api,
        sales: widget.sales,
        token: widget.token,
        companyId: widget.companyId,
        companyName: widget.companyName,
        role: widget.role,
        organizationId: selected['id'] as String,
        initialParty: selected,
        onSignedOut: widget.onSignedOut,
        onBack: back,
        onOpenSale: widget.onOpenSale,
        onOpenPurchase: widget.onOpenPurchase,
      );
      if (nav == null) {
        return detail;
      }
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ZoomBreadcrumbs(
            nav.crumbs(record: '${selected['name'] ?? 'Party'}', onBack: back),
          ),
          const SizedBox(height: ZoomSpace.chip),
          detail,
        ],
      );
    }
    final query = _search.text.trim();
    final empty = query.isEmpty && _role == 'all'
        ? 'No parties yet.'
        : 'No parties match this search.';
    final nav = ZoomNav.maybeOf(context);
    const roles = [
      ('customer', 'Customers'),
      ('supplier', 'Suppliers'),
      ('both', 'Customers and suppliers'),
    ];
    final first = _previousCursors.length * _pageSize + 1;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ZoomControlPanel(
          crumbs: nav?.crumbs() ?? const [],
          primaryLabel: _canManage ? 'Add party' : null,
          primaryKey: const Key('party-add'),
          onPrimary: _addParty,
          actions: [
            if (_canManage && nav != null)
              ZoomActionItem(
                key: const Key('party-import'),
                label: 'Import records',
                onPressed: () => nav.open(
                  'import-centre',
                  ZoomOpenArgs(
                    filters: {
                      if (_role == 'supplier') 'type': 'suppliers',
                      if (_role == 'customer') 'type': 'customers',
                    },
                  ),
                ),
              ),
            if (_canReview)
              ZoomActionItem(
                key: const Key('party-duplicate-review'),
                label: 'Check for duplicates',
                onPressed: _reviewDuplicates,
              ),
            if (nav != null) ...[
              ZoomActionItem(
                key: const Key('party-open-receivables'),
                label: 'Overdue customers',
                onPressed: () => nav.open('receivables-customers'),
              ),
              ZoomActionItem(
                label: 'Customer statements',
                onPressed: () => nav.open('customer-statements'),
              ),
              ZoomActionItem(
                label: 'Supplier statements',
                onPressed: () => nav.open('supplier-statements'),
              ),
            ],
          ],
          onRefresh: _load,
          refreshing: _loading,
          pager: _loaded && _parties.isNotEmpty
              ? ZoomPager(
                  first: first,
                  last: first + _parties.length - 1,
                  total: _total > 0 ? _total : null,
                  onPrevious: _loading || _previousCursors.isEmpty
                      ? null
                      : () {
                          _cursor = _previousCursors.removeLast();
                          _load();
                        },
                  onNext: _loading || _nextCursor == null
                      ? null
                      : () {
                          _previousCursors.add(_cursor);
                          _cursor = _nextCursor;
                          _load();
                        },
                )
              : null,
          search: ZoomSearchBar(
            text: _search.text,
            hint: 'Party ID, name, email, phone, or tax identifier',
            facets: [
              if (_role != 'all')
                ZoomFacet(
                  label: 'Role',
                  value: roles.firstWhere((role) => role.$1 == _role).$2,
                  onRemove: () => _selectRole('all'),
                ),
              if (_archived)
                ZoomFacet(
                  label: 'Status',
                  value: 'Archived',
                  onRemove: () {
                    setState(() => _archived = false);
                    _cursor = null;
                    _load();
                  },
                ),
            ],
            filters: [
              for (final role in roles)
                ZoomMenuOption(
                  id: role.$1,
                  label: role.$2,
                  selected: _role == role.$1,
                  group: 'Role',
                ),
              ZoomMenuOption(
                id: 'archived',
                label: 'Archived',
                selected: _archived,
                group: 'Status',
              ),
            ],
            onFilter: (id) {
              if (id == 'archived') {
                setState(() => _archived = !_archived);
                _cursor = null;
                _load();
                return;
              }
              _selectRole(_role == id ? 'all' : id);
            },
            onSearch: (text) {
              if (text.trim() == _search.text.trim()) {
                return;
              }
              _search.text = text;
              _cursor = null;
              _previousCursors.clear();
              _load();
            },
          ),
        ),
        const SizedBox(height: ZoomSpace.chip),
        if (_balanceAsOf != null && _balanceAsOf!.isNotEmpty) ...[
          const SizedBox(height: ZoomSpace.chip),
          Text(
            'Balances as of $_balanceAsOf. ${_balanceNote ?? ''}',
            key: const Key('party-balance-scope'),
            style: ZoomType.muted,
          ),
        ],
        const SizedBox(height: ZoomSpace.button),
        ZoomListView<Map<String, dynamic>>(
          key: const Key('party-table'),
          columns: [
            ZoomColumn(
              id: 'reference',
              label: 'Party ID',
              text: (party) => partyReferenceLabel(party).isEmpty
                  ? '—'
                  : partyReferenceLabel(party),
              width: 150,
            ),
            ZoomColumn(
              id: 'name',
              label: 'Party',
              text: (party) => party['name'] as String? ?? '',
              width: 200,
              flex: 2,
            ),
            ZoomColumn(
              id: 'role',
              label: 'Role',
              text: partyRoleLabel,
              width: 110,
            ),
            ZoomColumn(
              id: 'email',
              label: 'Email',
              text: partyEmailLabel,
              width: 160,
              optional: true,
            ),
            ZoomColumn(
              id: 'phone',
              label: 'Phone',
              text: partyPhoneLabel,
              width: 120,
              optional: true,
            ),
            ZoomColumn(
              id: 'credit',
              label: 'Credit limit',
              text: partyCreditLabel,
              numeric: true,
              width: 110,
              optional: true,
            ),
            ZoomColumn(
              id: 'balance',
              label: 'Balance',
              text: _balanceText,
              numeric: true,
              width: 200,
              flex: 2,
            ),
          ],
          rows: _parties,
          rowKey: (party) => '${party['id']}',
          onOpen: _open,
          loading: _loading && !_loaded,
          error: _error,
          onRetry: _load,
          empty: empty,
          emptyHint: _canManage && query.isEmpty
              ? 'Add the customers and suppliers you trade with.'
              : null,
          bulkActions: _canRemove
              ? [
                  ZoomBulkAction('Review removal', (keys) {
                    confirmRecordRemoval(
                      context: context,
                      post: (path, body) => widget.api.recordAction(
                        widget.token,
                        widget.companyId,
                        path,
                        body,
                      ),
                      kind: 'organization',
                      ids: keys.toList(),
                      onFinished: _load,
                    );
                  }),
                ]
              : const [],
          selected: _selectedParties,
          onSelectionChanged: (next) => setState(() {
            _selectedParties
              ..clear()
              ..addAll(next);
          }),
          rowActions: _canRemove
              ? (party) => [
                  ZoomRowAction(
                    label: party['archived'] == true
                        ? 'Restore'
                        : 'Archive or delete',
                    onSelected: () => confirmRecordRemoval(
                      context: context,
                      post: (path, body) => widget.api.recordAction(
                        widget.token,
                        widget.companyId,
                        path,
                        body,
                      ),
                      kind: 'organization',
                      ids: ['${party['id']}'],
                      preferredAction: party['archived'] == true
                          ? 'restore'
                          : null,
                      onFinished: _load,
                    ),
                  ),
                ]
              : null,
        ),
      ],
    );
  }
}

Map<String, dynamic> _partyMap(Object? value) {
  if (value is Map<String, dynamic>) {
    return value;
  }
  if (value is Map) {
    return value.cast<String, dynamic>();
  }
  return const {};
}

Set<String> _matchReasons(Object? value) {
  return '$value'
      .split(',')
      .map((part) => part.trim().toLowerCase())
      .where((part) => part.isNotEmpty)
      .toSet();
}

String _matchSummary(Set<String> reasons) {
  const labels = {
    'name': 'name',
    'phone': 'phone',
    'email': 'email',
    'tax identifier': 'tax identifier',
  };
  final parts = [
    for (final reason in ['name', 'phone', 'email', 'tax identifier'])
      if (reasons.contains(reason)) labels[reason]!,
  ];
  if (parts.isEmpty) {
    return 'These parties match.';
  }
  if (parts.length == 1) {
    return 'Same ${parts.first}.';
  }
  final last = parts.removeLast();
  return 'Same ${parts.join(', ')} and $last.';
}

class _DuplicateReviewDialog extends StatefulWidget {
  const _DuplicateReviewDialog({required this.load, required this.remove});

  final Future<Map<String, dynamic>> Function() load;
  final Future<void> Function(String organizationId) remove;

  @override
  State<_DuplicateReviewDialog> createState() => _DuplicateReviewDialogState();
}

class _DuplicateReviewDialogState extends State<_DuplicateReviewDialog> {
  List<Map<String, dynamic>> _pairs = const [];
  var _loading = true;
  var _removed = false;
  String? _busyId;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final page = await widget.load();
      if (!mounted) {
        return;
      }
      final rows = page['duplicates'];
      setState(() {
        _pairs = [
          for (final row in rows is List ? rows : const [])
            if (row is Map && _bothActive(row)) _partyMap(row),
        ];
        _loading = false;
      });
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

  bool _bothActive(Map<dynamic, dynamic> row) {
    return _partyMap(row['left'])['active'] != false &&
        _partyMap(row['right'])['active'] != false;
  }

  Future<void> _remove(Map<String, dynamic> party) async {
    final id = party['id'];
    if (id is! String || _busyId != null) {
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Remove this party?'),
        content: Text(
          '${partySelectorLabel(party)} leaves the party list. The other party stays. Invoices and bills already posted are kept.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) {
      return;
    }
    setState(() {
      _busyId = id;
      _error = null;
    });
    try {
      await widget.remove(id);
      if (!mounted) {
        return;
      }
      setState(() {
        _busyId = null;
        _removed = true;
        _pairs = [
          for (final pair in _pairs)
            if (_partyMap(pair['left'])['id'] != id &&
                _partyMap(pair['right'])['id'] != id)
              pair,
        ];
      });
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busyId = null;
        _error = error.message;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    return Dialog(
      child: SizedBox(
        width: (size.width - 48).clamp(320.0, 760.0),
        height: (size.height * 0.8).clamp(280.0, 640.0),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text('Duplicate parties', style: ZoomType.pageTitle),
              const SizedBox(height: ZoomSpace.field),
              Expanded(child: _body()),
              const SizedBox(height: ZoomSpace.button),
              Align(
                alignment: Alignment.centerRight,
                child: ZoomQuietButton(
                  label: 'Close',
                  onPressed: _busyId == null
                      ? () => Navigator.pop(context, _removed)
                      : null,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _body() {
    if (_loading) {
      return const Text('Checking parties...', style: ZoomType.body);
    }
    if (_error != null && _pairs.isEmpty) {
      return Text(_error!, style: ZoomType.body);
    }
    if (_pairs.isEmpty) {
      return const Text(
        'No parties share a name, phone, email, or tax identifier.',
        style: ZoomType.body,
      );
    }
    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text(
            'Remove the extra party. Invoices and bills already posted stay on record.',
            style: ZoomType.body,
          ),
          if (_error != null) ...[
            const SizedBox(height: ZoomSpace.button),
            Text(_error!, style: ZoomType.body),
          ],
          const SizedBox(height: ZoomSpace.section),
          for (final pair in _pairs) ...[
            _pair(pair),
            const SizedBox(height: ZoomSpace.section),
          ],
        ],
      ),
    );
  }

  Widget _pair(Map<String, dynamic> pair) {
    final reasons = _matchReasons(pair['reasons']);
    final left = _partyMap(pair['left']);
    final right = _partyMap(pair['right']);
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border.all(color: ZoomColors.line),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(_matchSummary(reasons), style: ZoomType.sectionTitle),
            const SizedBox(height: ZoomSpace.button),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: _partyColumn(left, reasons)),
                const SizedBox(width: ZoomSpace.section),
                Expanded(child: _partyColumn(right, reasons)),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _partyColumn(Map<String, dynamic> party, Set<String> reasons) {
    final id = party['id'];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          partyReferenceLabel(party).isEmpty
              ? 'Party'
              : partyReferenceLabel(party),
          style: ZoomType.muted,
        ),
        Text(party['name'] as String? ?? '', style: ZoomType.sectionTitle),
        Text(partyRoleLabel(party), style: ZoomType.body),
        const SizedBox(height: ZoomSpace.button),
        _detail('Name', '${party['name'] ?? '—'}', reasons.contains('name')),
        _detail('Phone', partyPhoneLabel(party), reasons.contains('phone')),
        _detail('Email', partyEmailLabel(party), reasons.contains('email')),
        if (reasons.contains('tax identifier'))
          _detail('Tax identifier', 'Matches', true),
        const SizedBox(height: ZoomSpace.button),
        ZoomDangerButton(
          key: Key('party-remove-$id'),
          label: 'Remove',
          onPressed: _busyId == null ? () => _remove(party) : null,
        ),
      ],
    );
  }

  Widget _detail(String label, String value, bool matched) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Text(
        '$label: $value',
        style: matched
            ? ZoomType.body.copyWith(
                color: ZoomColors.ink,
                fontWeight: FontWeight.w700,
              )
            : ZoomType.body,
      ),
    );
  }
}
