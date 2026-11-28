import 'package:flutter/material.dart';

import 'admin_api.dart';
import 'connection_screen.dart';
import 'ledger_api.dart';
import 'zoom_design.dart';

const _roles = {
  'company_administrator': 'Company Administrator',
  'accountant': 'Accountant',
  'viewer': 'Viewer',
};

/// Users, business groups, companies, verticals, and memberships. The
/// service decides what each administrator may change; this screen only
/// offers it.
class AdminScreen extends StatefulWidget {
  const AdminScreen({
    required this.api,
    required this.token,
    required this.onSignedOut,
    super.key,
  });

  final AdminApi api;
  final String token;
  final VoidCallback onSignedOut;

  @override
  State<AdminScreen> createState() => _AdminScreenState();
}

class _AdminScreenState extends State<AdminScreen> {
  Map<String, dynamic>? _context;
  String? _companyId;
  Map<String, dynamic>? _members;
  List<Map<String, dynamic>> _verticals = const [];
  var _busy = false;
  String? _error;
  String? _status;

  final _newUser = TextEditingController();
  final _newPassword = TextEditingController();
  final _confirmPassword = TextEditingController();
  final _groupName = TextEditingController();
  final _companyName = TextEditingController();
  final _groupAdmin = TextEditingController();
  final _member = TextEditingController();
  final _verticalCode = TextEditingController();
  final _verticalName = TextEditingController();
  String? _linkCompany;
  String? _linkGroup;
  String? _companyGroup;
  String? _adminGroup;
  var _memberRole = 'viewer';
  var _memberAll = false;
  final _memberVerticals = <String>{};

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    for (final controller in [
      _newUser,
      _newPassword,
      _confirmPassword,
      _groupName,
      _companyName,
      _groupAdmin,
      _member,
      _verticalCode,
      _verticalName,
    ]) {
      controller.dispose();
    }
    super.dispose();
  }

  bool get _platform => _context?['platform_administrator'] == true;

  List<Map<String, dynamic>> get _groups => _rows(_context?['groups']);

  List<Map<String, dynamic>> get _companies => _rows(_context?['companies']);

  Map<String, dynamic>? get _company {
    for (final company in _companies) {
      if (company['id'] == _companyId) {
        return company;
      }
    }
    return null;
  }

  bool get _companyWide => _company?['authority'] != 'company_selected';

  Future<void> _load() async {
    await _run(() async {
      final context = await widget.api.context(widget.token);
      if (!mounted) {
        return;
      }
      setState(() => _context = context);
      final companyId = _companyId;
      if (companyId != null) {
        await _loadCompany(companyId);
      }
    });
  }

  Future<void> _loadCompany(String companyId) async {
    final members = await widget.api.members(widget.token, companyId);
    final verticals = await widget.api.verticals(widget.token, companyId);
    if (!mounted || companyId != _companyId) {
      return;
    }
    setState(() {
      _members = members;
      _verticals = verticals;
      _memberVerticals.removeWhere(
        (id) => !verticals.any((vertical) => vertical['id'] == id),
      );
    });
  }

  Future<void> _run(Future<void> Function() action, {String? done}) async {
    if (_busy) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _status = null;
    });
    try {
      await action();
      if (mounted) {
        setState(() => _status = done);
      }
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      if (error.statusCode == 401) {
        widget.onSignedOut();
        return;
      }
      setState(() => _error = error.message);
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<bool> _confirm(String title, String message) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Back'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Continue'),
          ),
        ],
      ),
    );
    return confirmed == true;
  }

  Future<void> _createUser() async {
    if (_newPassword.text != _confirmPassword.text) {
      setState(() => _error = 'The passwords did not match.');
      return;
    }
    await _run(() async {
      await widget.api.createUser(
        widget.token,
        _newUser.text.trim(),
        _newPassword.text,
      );
      _newUser.clear();
      _newPassword.clear();
      _confirmPassword.clear();
    }, done: 'User created. They have no company access until it is granted.');
  }

  Future<void> _saveMembership() async {
    final companyId = _companyId;
    if (companyId == null) {
      return;
    }
    await _run(() async {
      await widget.api.setMembership(
        widget.token,
        companyId,
        username: _member.text.trim(),
        role: _memberRole,
        allVerticals: _memberAll,
        verticalIds: _memberAll ? const [] : _memberVerticals.toList(),
      );
      await _loadCompany(companyId);
    }, done: 'Access saved.');
  }

  Future<void> _revoke(Map<String, dynamic> member) async {
    final companyId = _companyId;
    if (companyId == null ||
        !await _confirm(
          'Remove access',
          '${member['username']} will lose access to this company on their next request.',
        )) {
      return;
    }
    await _run(() async {
      await widget.api.revokeMembership(
        widget.token,
        companyId,
        member['user_id'] as String,
      );
      await _loadCompany(companyId);
    }, done: 'Access removed.');
  }

  Future<void> _addVertical() async {
    final companyId = _companyId;
    if (companyId == null) {
      return;
    }
    await _run(() async {
      await widget.api.createVertical(
        widget.token,
        companyId,
        _verticalCode.text.trim(),
        _verticalName.text.trim(),
      );
      _verticalCode.clear();
      _verticalName.clear();
      await _loadCompany(companyId);
    }, done: 'Vertical added. No one has access to it until it is granted.');
  }

  Future<void> _toggleVertical(Map<String, dynamic> vertical) async {
    final companyId = _companyId;
    if (companyId == null) {
      return;
    }
    await _run(() async {
      await widget.api.updateVertical(
        widget.token,
        companyId,
        vertical['id'] as String,
        name: vertical['name'] as String,
        active: vertical['active'] != true,
      );
      await _loadCompany(companyId);
    });
  }

  Future<void> _createGroup() => _run(() async {
    await widget.api.createGroup(widget.token, _groupName.text.trim());
    _groupName.clear();
    await _reloadContext();
  }, done: 'Business group created.');

  Future<void> _link() async {
    final company = _linkCompany;
    final group = _linkGroup;
    if (company == null ||
        group == null ||
        !await _confirm(
          'Link company',
          'Linking records the company as part of this business group. It cannot be moved to another group from here, and it gives no one access to its books.',
        )) {
      return;
    }
    await _run(() async {
      await widget.api.linkCompany(widget.token, group, company);
      _linkCompany = null;
      await _reloadContext();
    }, done: 'Company linked.');
  }

  Future<void> _setGroupAdmin({required bool grant}) async {
    final group = _adminGroup;
    if (group == null) {
      return;
    }
    await _run(
      () async {
        await widget.api.setGroupAdministrator(
          widget.token,
          group,
          _groupAdmin.text.trim(),
          grant: grant,
        );
        _groupAdmin.clear();
      },
      done: grant
          ? 'Group administrator added.'
          : 'Group administrator removed.',
    );
  }

  Future<void> _createCompany() => _run(() async {
    await widget.api.createCompany(
      widget.token,
      _companyName.text.trim(),
      _companyGroup,
    );
    _companyName.clear();
    await _reloadContext();
  }, done: 'Company created. Grant access before anyone can use it.');

  Future<void> _reloadContext() async {
    final context = await widget.api.context(widget.token);
    if (mounted) {
      setState(() => _context = context);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Administration'),
        backgroundColor: Colors.white,
        foregroundColor: zoomDarkBlue,
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              'Administration rights never include reading a company\'s accounting records. '
              'You cannot change your own access.',
            ),
            if (_busy) ...[
              const SizedBox(height: 12),
              const LinearProgressIndicator(),
            ],
            if (_error != null) ...[
              const SizedBox(height: 12),
              Text(
                _error!,
                key: const Key('admin-error'),
                style: const TextStyle(color: Color(0xFF8A2B2B)),
              ),
            ],
            if (_status != null) ...[
              const SizedBox(height: 12),
              Text(_status!, key: const Key('admin-status')),
            ],
            if (_context != null) ...[
              _section('Company access', _companyAccess()),
              _section('New user', _userForm()),
              if (_platform || _groups.isNotEmpty)
                _section('New company', _companyForm()),
              if (_platform) _section('Business groups', _groupForms()),
            ],
          ],
        ),
      ),
    );
  }

  Widget _section(String title, List<Widget> children) {
    return Padding(
      padding: const EdgeInsets.only(top: 24),
      child: Card(
        color: Colors.white,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                title,
                style: const TextStyle(
                  color: zoomDarkBlue,
                  fontSize: 18,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 12),
              ...children,
            ],
          ),
        ),
      ),
    );
  }

  List<Widget> _companyAccess() {
    if (_companies.isEmpty) {
      return const [Text('You do not administer any company.')];
    }
    final members = _rows(_members?['members']);
    return [
      DropdownButtonFormField<String>(
        key: const Key('admin-company'),
        initialValue: _companyId,
        decoration: const InputDecoration(labelText: 'Company'),
        items: [
          for (final company in _companies)
            DropdownMenuItem(
              value: company['id'] as String,
              child: Text(company['name'] as String),
            ),
        ],
        onChanged: _busy
            ? null
            : (value) {
                setState(() {
                  _companyId = value;
                  _members = null;
                  _verticals = const [];
                  _memberVerticals.clear();
                });
                if (value != null) {
                  _run(() => _loadCompany(value));
                }
              },
      ),
      if (_companyId != null) ...[
        const SizedBox(height: 16),
        const Text(
          'Effective access',
          style: TextStyle(fontWeight: FontWeight.w700),
        ),
        for (final member in members)
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(
              '${member['username']} - ${_roles[member['role']] ?? member['role']}'
              '${member['disabled'] == true ? ' (disabled)' : ''}',
            ),
            subtitle: Text(
              '${member['all_verticals'] == true ? 'All verticals, including unassigned records' : 'Verticals: ${(member['verticals'] as List<dynamic>? ?? const []).join(', ').ifEmpty('none')}'}\n'
              'Can: ${(member['permissions'] as List<dynamic>? ?? const []).join(', ').ifEmpty('nothing')}\n'
              '${member['complete_books'] == true ? 'Sees complete company books' : 'Does not see complete company books'}',
            ),
            isThreeLine: true,
            trailing: TextButton(
              onPressed: _busy ? null : () => _revoke(member),
              child: const Text('Remove'),
            ),
          ),
        const Divider(),
        const Text(
          'Grant or change access',
          style: TextStyle(fontWeight: FontWeight.w700),
        ),
        TextField(
          key: const Key('admin-member-username'),
          controller: _member,
          decoration: const InputDecoration(labelText: 'Username'),
        ),
        DropdownButtonFormField<String>(
          initialValue: _memberRole,
          decoration: const InputDecoration(labelText: 'Role'),
          items: [
            for (final role in _roles.entries)
              DropdownMenuItem(value: role.key, child: Text(role.value)),
          ],
          onChanged: (value) => setState(() => _memberRole = value ?? 'viewer'),
        ),
        CheckboxListTile(
          contentPadding: EdgeInsets.zero,
          value: _memberAll,
          title: const Text('All verticals'),
          subtitle: const Text(
            'Includes unassigned company-level records and complete company books.',
          ),
          onChanged: _companyWide
              ? (value) => setState(() => _memberAll = value == true)
              : null,
        ),
        if (!_memberAll)
          Wrap(
            spacing: 8,
            children: [
              for (final vertical in _verticals)
                if (vertical['active'] == true)
                  FilterChip(
                    label: Text('${vertical['code']} - ${vertical['name']}'),
                    selected: _memberVerticals.contains(vertical['id']),
                    onSelected: (selected) => setState(() {
                      if (selected) {
                        _memberVerticals.add(vertical['id'] as String);
                      } else {
                        _memberVerticals.remove(vertical['id']);
                      }
                    }),
                  ),
            ],
          ),
        const SizedBox(height: 8),
        Align(
          alignment: Alignment.centerLeft,
          child: FilledButton(
            key: const Key('admin-save-membership'),
            onPressed: _busy ? null : _saveMembership,
            child: const Text('Save access'),
          ),
        ),
        if (_companyWide) ...[
          const Divider(),
          const Text(
            'Business verticals',
            style: TextStyle(fontWeight: FontWeight.w700),
          ),
          for (final vertical in _verticals)
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text('${vertical['code']} - ${vertical['name']}'),
              subtitle: Text(
                vertical['active'] == true ? 'Active' : 'Inactive: existing records stay visible; no new records.',
              ),
              value: vertical['active'] == true,
              onChanged: _busy ? null : (_) => _toggleVertical(vertical),
            ),
          Row(
            children: [
              SizedBox(
                width: 140,
                child: TextField(
                  controller: _verticalCode,
                  decoration: const InputDecoration(labelText: 'Code'),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: TextField(
                  controller: _verticalName,
                  decoration: const InputDecoration(labelText: 'Name'),
                ),
              ),
              const SizedBox(width: 12),
              FilledButton(
                onPressed: _busy ? null : _addVertical,
                child: const Text('Add vertical'),
              ),
            ],
          ),
        ],
      ],
    ];
  }

  List<Widget> _userForm() {
    return [
      TextField(
        key: const Key('admin-new-username'),
        controller: _newUser,
        decoration: const InputDecoration(labelText: 'Username'),
      ),
      TextField(
        key: const Key('admin-new-password'),
        controller: _newPassword,
        obscureText: true,
        decoration: const InputDecoration(
          labelText: 'Password (12-128 characters)',
        ),
      ),
      TextField(
        key: const Key('admin-confirm-password'),
        controller: _confirmPassword,
        obscureText: true,
        decoration: const InputDecoration(labelText: 'Confirm password'),
      ),
      const SizedBox(height: 8),
      Align(
        alignment: Alignment.centerLeft,
        child: FilledButton(
          onPressed: _busy ? null : _createUser,
          child: const Text('Create user'),
        ),
      ),
    ];
  }

  List<Widget> _companyForm() {
    return [
      TextField(
        controller: _companyName,
        decoration: const InputDecoration(labelText: 'Legal company name'),
      ),
      DropdownButtonFormField<String?>(
        initialValue: _companyGroup,
        decoration: const InputDecoration(labelText: 'Business group'),
        items: [
          if (_platform)
            const DropdownMenuItem(value: null, child: Text('Not linked')),
          for (final group in _groups)
            DropdownMenuItem(
              value: group['id'] as String,
              child: Text(group['name'] as String),
            ),
        ],
        onChanged: (value) => setState(() => _companyGroup = value),
      ),
      const SizedBox(height: 8),
      Align(
        alignment: Alignment.centerLeft,
        child: FilledButton(
          onPressed: _busy ? null : _createCompany,
          child: const Text('Create company'),
        ),
      ),
    ];
  }

  List<Widget> _groupForms() {
    final unlinked = [
      for (final company in _companies)
        if (company['business_group_id'] == null) company,
    ];
    return [
      for (final group in _groups) Text(group['name'] as String),
      Row(
        children: [
          Expanded(
            child: TextField(
              controller: _groupName,
              decoration: const InputDecoration(labelText: 'New group name'),
            ),
          ),
          const SizedBox(width: 12),
          FilledButton(
            onPressed: _busy ? null : _createGroup,
            child: const Text('Create group'),
          ),
        ],
      ),
      const SizedBox(height: 16),
      const Text(
        'Link an existing company',
        style: TextStyle(fontWeight: FontWeight.w700),
      ),
      DropdownButtonFormField<String>(
        initialValue: _linkCompany,
        decoration: const InputDecoration(labelText: 'Unlinked company'),
        items: [
          for (final company in unlinked)
            DropdownMenuItem(
              value: company['id'] as String,
              child: Text(company['name'] as String),
            ),
        ],
        onChanged: (value) => setState(() => _linkCompany = value),
      ),
      DropdownButtonFormField<String>(
        initialValue: _linkGroup,
        decoration: const InputDecoration(labelText: 'Group'),
        items: [
          for (final group in _groups)
            DropdownMenuItem(
              value: group['id'] as String,
              child: Text(group['name'] as String),
            ),
        ],
        onChanged: (value) => setState(() => _linkGroup = value),
      ),
      const SizedBox(height: 8),
      Align(
        alignment: Alignment.centerLeft,
        child: FilledButton(
          onPressed: _busy ? null : _link,
          child: const Text('Link company'),
        ),
      ),
      const SizedBox(height: 16),
      const Text(
        'Group administrators',
        style: TextStyle(fontWeight: FontWeight.w700),
      ),
      const Text(
        'Group administrators manage access for the group\'s companies. They get no accounting access themselves.',
      ),
      DropdownButtonFormField<String>(
        initialValue: _adminGroup,
        decoration: const InputDecoration(labelText: 'Group'),
        items: [
          for (final group in _groups)
            DropdownMenuItem(
              value: group['id'] as String,
              child: Text(group['name'] as String),
            ),
        ],
        onChanged: (value) => setState(() => _adminGroup = value),
      ),
      TextField(
        controller: _groupAdmin,
        decoration: const InputDecoration(labelText: 'Username'),
      ),
      const SizedBox(height: 8),
      Row(
        children: [
          FilledButton(
            onPressed: _busy ? null : () => _setGroupAdmin(grant: true),
            child: const Text('Add'),
          ),
          const SizedBox(width: 12),
          TextButton(
            onPressed: _busy ? null : () => _setGroupAdmin(grant: false),
            child: const Text('Remove'),
          ),
        ],
      ),
    ];
  }
}

/// Companies side by side, each in its own currency. Nothing is added up.
class GroupOverviewScreen extends StatefulWidget {
  const GroupOverviewScreen({
    required this.api,
    required this.token,
    required this.onSignedOut,
    super.key,
  });

  final AdminApi api;
  final String token;
  final VoidCallback onSignedOut;

  @override
  State<GroupOverviewScreen> createState() => _GroupOverviewScreenState();
}

class _GroupOverviewScreenState extends State<GroupOverviewScreen> {
  Map<String, dynamic>? _overview;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final overview = await widget.api.overview(widget.token);
      if (mounted) {
        setState(() => _overview = overview);
      }
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      if (error.statusCode == 401) {
        widget.onSignedOut();
        return;
      }
      setState(() => _error = error.message);
    }
  }

  @override
  Widget build(BuildContext context) {
    final overview = _overview;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Group overview'),
        backgroundColor: Colors.white,
        foregroundColor: zoomDarkBlue,
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_error != null)
              Text(_error!, style: const TextStyle(color: Color(0xFF8A2B2B)))
            else if (overview == null)
              const Text('Loading...')
            else ...[
              Text(
                overview['note'] as String? ?? '',
                key: const Key('overview-note'),
              ),
              const SizedBox(height: 4),
              Text('Receivables as of ${overview['as_of'] ?? ''}'),
              const SizedBox(height: 16),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: DataTable(
                  showCheckboxColumn: false,
                  headingRowHeight: 40,
                  dataRowMinHeight: 40,
                  dataRowMaxHeight: 56,
                  headingRowColor: const WidgetStatePropertyAll(
                    ZoomColors.heading,
                  ),
                  headingTextStyle: ZoomType.tableHeader,
                  dataTextStyle: ZoomType.tableCell,
                  border: TableBorder.all(color: ZoomColors.line),
                  columns: const [
                    DataColumn(label: Text('Company')),
                    DataColumn(label: Text('Group')),
                    DataColumn(label: Text('Your access')),
                    DataColumn(label: Text('Currency')),
                    DataColumn(
                      label: Text('Receivables outstanding'),
                      numeric: true,
                    ),
                    DataColumn(
                      label: Text('Unallocated receipts'),
                      numeric: true,
                    ),
                  ],
                  rows: [
                    for (final company in _rows(overview['companies']))
                      DataRow(
                        cells: [
                          DataCell(Text(company['name'] as String? ?? '')),
                          DataCell(
                            Text(
                              company['business_group_name'] as String? ??
                                  'Not linked',
                            ),
                          ),
                          DataCell(
                            Text(
                              '${_roles[company['role']] ?? company['role']}, '
                              '${company['all_verticals'] == true ? 'all verticals' : 'selected verticals'}',
                            ),
                          ),
                          DataCell(
                            Text(company['currency_code'] as String? ?? '-'),
                          ),
                          DataCell(
                            Text(
                              company['receivables_outstanding'] as String? ??
                                  (company['withheld_reason'] as String? ??
                                      '-'),
                            ),
                          ),
                          DataCell(
                            Text(
                              company['unallocated_receipts'] as String? ?? '-',
                            ),
                          ),
                        ],
                      ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

List<Map<String, dynamic>> _rows(Object? value) {
  if (value is! List<dynamic>) {
    return const [];
  }
  return value.whereType<Map<String, dynamic>>().toList();
}

extension on String {
  String ifEmpty(String fallback) => isEmpty ? fallback : this;
}
