import 'package:flutter/material.dart';

import 'accounting_setup_screen.dart';
import 'banking_screen.dart';
import 'accounts_screen.dart';
import 'audit_history_screen.dart';
import 'auth_api.dart';
import 'books_screen.dart';
import 'companies_screen.dart';
import 'connection_screen.dart';
import 'date_fields.dart';
import 'design_screen.dart';
import 'home_dashboard.dart';
import 'journals_screen.dart';
import 'ledger_api.dart';
import 'parties_screen.dart';
import 'purchases_screen.dart';
import 'records_screen.dart';
import 'sales_api.dart';
import 'tax_codes_panel.dart';
import 'sales_screen.dart';
import 'work_context.dart';
import 'zoom_layout.dart';

class AccountingWorkspace extends StatefulWidget {
  const AccountingWorkspace({
    required this.company,
    required this.username,
    required this.api,
    required this.token,
    required this.onCompanies,
    required this.onSignOut,
    required this.onConnection,
    this.access,
    this.scope,
    this.onScope,
    this.onOverview,
    this.onAdministration,
    this.serverIdentity = '',
    super.key,
  });

  final CompanyAccess company;
  final String username;
  final LedgerApi api;
  final String token;
  final VoidCallback onCompanies;
  final VoidCallback onSignOut;
  final VoidCallback onConnection;
  final VerticalAccess? access;
  final WorkScope? scope;
  final ValueChanged<WorkScope>? onScope;
  final VoidCallback? onOverview;
  final VoidCallback? onAdministration;
  final String serverIdentity;

  @override
  State<AccountingWorkspace> createState() => _AccountingWorkspaceState();
}

class _AccountingWorkspaceState extends State<AccountingWorkspace> {
  var _section = 0;
  var _setup = 'Design';
  var _salesArea = 'invoices';
  var _salesEditor = false;
  var _salesToken = 0;

  static const _sections = [
    'Home',
    'Companies',
    'Parties',
    'Sale',
    'Purchase',
    'Banking',
    'Reports',
    'Setup',
  ];

  SalesApi get _sales => SalesApi(
    client: widget.api.client,
    baseUri: widget.api.baseUri,
    scope: widget.scope?.api ?? const ApiScope(),
  );

  void _selectSection(int index) {
    if (index == _section) {
      return;
    }
    _leaveFor(() {
      _section = index;
      if (index == 3) {
        _salesEditor = false;
      }
    });
  }

  static const _navIcons = [
    Icons.home_outlined,
    Icons.apartment_outlined,
    Icons.groups_outlined,
    Icons.receipt_long_outlined,
    Icons.shopping_cart_outlined,
    Icons.account_balance_outlined,
    Icons.bar_chart_outlined,
    Icons.tune,
  ];

  Widget _rail() {
    return LayoutBuilder(
      builder: (context, constraints) {
        return SingleChildScrollView(
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: constraints.maxHeight),
            child: IntrinsicHeight(
              child: NavigationRail(
                backgroundColor: zoomDarkBlue,
                selectedIndex: _section,
                onDestinationSelected: _selectSection,
                labelType: NavigationRailLabelType.all,
                selectedIconTheme: const IconThemeData(color: Colors.white),
                unselectedIconTheme: const IconThemeData(
                  color: Color(0xFFD6E7EF),
                ),
                selectedLabelTextStyle: const TextStyle(color: Colors.white),
                unselectedLabelTextStyle: const TextStyle(
                  color: Color(0xFFD6E7EF),
                ),
                leading: const Padding(
                  padding: EdgeInsets.symmetric(vertical: 16),
                  child: Text(
                    'Zoom',
                    style: TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                destinations: [
                  for (var index = 0; index < _sections.length; index += 1)
                    NavigationRailDestination(
                      icon: Icon(_navIcons[index]),
                      label: Text(_sections[index]),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _drawer() {
    return Drawer(
      child: SafeArea(
        child: ListView(
          children: [
            const ListTile(
              title: Text(
                'Zoom',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
            ),
            for (var index = 0; index < _sections.length; index += 1)
              ListTile(
                selected: index == _section,
                leading: Icon(_navIcons[index]),
                title: Text(_sections[index]),
                onTap: () {
                  Navigator.pop(context);
                  _selectSection(index);
                },
              ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final phone = zoomPhone(context);
    final pad = zoomPagePadding(context);
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final content = Column(
      children: [
        _TopBar(
          company: widget.company,
          username: widget.username,
          page: _sections[_section],
          scope: widget.scope,
          options: widget.access == null
              ? const <WorkScope>[]
              : scopeOptions(widget.access!),
          onScope: widget.onScope,
          onCompanies: widget.onCompanies,
          onSignOut: widget.onSignOut,
          onConnection: widget.onConnection,
          menu: phone
              ? Builder(
                  builder: (context) => IconButton(
                    tooltip: 'Menu',
                    onPressed: () => Scaffold.of(context).openDrawer(),
                    icon: const Icon(Icons.menu),
                  ),
                )
              : null,
        ),
        const Divider(height: 1),
        if (widget.scope != null)
          Padding(
            padding: EdgeInsets.fromLTRB(pad, 12, pad, 0),
            child: Text(widget.scope!.readNote),
          ),
        Expanded(
          child: SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(pad, pad, pad, pad + keyboard),
            child: _page(),
          ),
        ),
      ],
    );
    return Scaffold(
      backgroundColor: const Color(0xFFF4F8FA),
      drawer: phone ? _drawer() : null,
      body: SafeArea(
        child: phone
            ? content
            : Row(
                children: [
                  _rail(),
                  const VerticalDivider(width: 1),
                  Expanded(child: content),
                ],
              ),
      ),
    );
  }

  Widget _page() {
    switch (_section) {
      case 1:
        return CompaniesScreen(
          api: widget.api,
          token: widget.token,
          companyId: widget.company.id,
        );
      case 2:
        return PartiesScreen(
          api: widget.api,
          token: widget.token,
          companyId: widget.company.id,
          companyName: widget.company.name,
          role: widget.company.role,
          onSignedOut: widget.onSignOut,
        );
      case 3:
        return SalesScreen(
          key: ValueKey('sales-$_salesToken'),
          ledger: widget.api,
          sales: _sales,
          token: widget.token,
          companyId: widget.company.id,
          companyName: widget.company.name,
          role: widget.company.role,
          initialArea: _salesArea,
          openEditor: _salesEditor,
          username: widget.username,
          serverIdentity: widget.serverIdentity,
        );
      case 4:
        return PurchasesScreen(
          ledger: widget.api,
          sales: _sales,
          token: widget.token,
          companyId: widget.company.id,
          companyName: widget.company.name,
          role: widget.company.role,
          username: widget.username,
          serverIdentity: widget.serverIdentity,
        );
      case 5:
        return BankingScreen(
          ledger: widget.api,
          token: widget.token,
          companyId: widget.company.id,
          sales: _sales,
          canWrite:
              widget.company.role == 'company_administrator' ||
              widget.company.role == 'accountant',
          canManage: widget.company.role == 'company_administrator',
          username: widget.username,
          serverIdentity: widget.serverIdentity,
          onOpenSource: (kind) {
            if (kind.contains('supplier') || kind == 'direct_expense') {
              _leaveFor(() => _section = 4);
              return;
            }
            _openSales(kind.contains('receipt') ? 'receipts' : 'invoices');
          },
        );
      case 6:
        return BooksScreen(
          api: widget.api,
          token: widget.token,
          companyId: widget.company.id,
          companyName: widget.company.name,
          onSignedOut: widget.onSignOut,
        );
      case 7:
        return _setupPage();
      default:
        return HomeDashboard(
          ledger: widget.api,
          sales: _sales,
          token: widget.token,
          companyId: widget.company.id,
          companyName: widget.company.name,
          role: widget.company.role,
          onAction: (action) {
            _leaveFor(() {
              switch (action) {
                case 'sale':
                  _openSales('invoices', editor: true);
                case 'estimate':
                  _openSales('quotations', editor: true);
                case 'payment':
                  _openSales('receipts', editor: true);
                case 'invoices':
                  _openSales('invoices');
                case 'receipts':
                  _openSales('receipts');
                case 'purchase':
                  _section = 4;
                case 'reports':
                  _section = 6;
                case 'journal':
                  _section = 7;
                  _setup = 'Adjustments';
                case 'parties':
                  _section = 2;
              }
            });
          },
          onSignedOut: widget.onSignOut,
        );
    }
  }

  void _openSales(String area, {bool editor = false}) {
    _section = 3;
    _salesArea = area;
    _salesEditor = editor;
    _salesToken += 1;
  }

  Future<void> _leaveFor(VoidCallback change) async {
    final work = UnsavedWorkScope.of(context);
    if (!await confirmLeaveUnsaved(context, work) || !mounted) {
      return;
    }
    setState(change);
  }

  Widget _setupPage() {
    final page = switch (_setup) {
      'Accounts' => AccountsScreen(
        api: widget.api,
        token: widget.token,
        companyId: widget.company.id,
        companyName: widget.company.name,
        role: widget.company.role,
        embedded: true,
        onSignedOut: widget.onSignOut,
      ),
      'Adjustments' => JournalsScreen(
        key: ValueKey('adjustments-${widget.scope?.key ?? 'company'}'),
        api: widget.api,
        token: widget.token,
        companyId: widget.company.id,
        companyName: widget.company.name,
        role: widget.company.role,
        embedded: true,
        onSignedOut: widget.onSignOut,
        username: widget.username,
        serverIdentity: widget.serverIdentity,
      ),
      'Design' => const DesignScreen(),
      'Audit history' => AuditHistoryScreen(
        api: widget.api,
        token: widget.token,
        companyId: widget.company.id,
        verticals: widget.access?.verticals ?? const [],
        onSignedOut: widget.onSignOut,
      ),
      'Tax codes' => TaxCodesPanel(
        ledger: widget.api,
        sales: _sales,
        token: widget.token,
        companyId: widget.company.id,
        canManage: widget.company.role == 'company_administrator',
      ),
      'Banking' => BankingScreen(
        ledger: widget.api,
        token: widget.token,
        companyId: widget.company.id,
        setupOnly: true,
      ),
      'Business details' => RecordsScreen(
        api: widget.api,
        token: widget.token,
        companyId: widget.company.id,
        companyName: widget.company.name,
        role: widget.company.role,
        onSignedOut: widget.onSignOut,
      ),
      _ => AccountingSetupScreen(
        api: widget.api,
        token: widget.token,
        companyId: widget.company.id,
        companyName: widget.company.name,
        role: widget.company.role,
        embedded: true,
        onSignedOut: widget.onSignOut,
      ),
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ZoomChoiceBar(
          options: [
            'Design',
            'Year',
            'Accounts',
            'Adjustments',
            'Business details',
            'Tax codes',
            'Banking',
            if (canViewAuditHistory(widget.company)) 'Audit history',
          ],
          selected: _setup,
          onSelected: (value) {
            if (value == _setup) {
              return;
            }
            _leaveFor(() => _setup = value);
          },
        ),
        const SizedBox(height: 16),
        page,
      ],
    );
  }
}

class _TopBar extends StatelessWidget {
  const _TopBar({
    required this.company,
    required this.username,
    required this.page,
    required this.scope,
    required this.options,
    required this.onScope,
    required this.onCompanies,
    required this.onSignOut,
    required this.onConnection,
    this.menu,
  });

  final CompanyAccess company;
  final String username;
  final String page;
  final WorkScope? scope;
  final List<WorkScope> options;
  final ValueChanged<WorkScope>? onScope;
  final VoidCallback onCompanies;
  final VoidCallback onSignOut;
  final VoidCallback onConnection;
  final Widget? menu;

  @override
  Widget build(BuildContext context) {
    return Container(
      color: Colors.white,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: zoomPhone(context)
          ? Row(
              children: [
                if (menu != null) menu!,
                Expanded(
                  child: Text(
                    company.name,
                    key: const Key('company-name'),
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: zoomDarkBlue,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                PopupMenuButton<String>(
                  tooltip: 'Account',
                  icon: const Icon(Icons.account_circle_outlined),
                  onSelected: (value) {
                    switch (value) {
                      case 'companies':
                        onCompanies();
                      case 'connection':
                        onConnection();
                      case 'sign-out':
                        onSignOut();
                    }
                  },
                  itemBuilder: (context) => const [
                    PopupMenuItem(value: 'companies', child: Text('All companies')),
                    PopupMenuItem(
                      value: 'connection',
                      child: Text('About and connection'),
                    ),
                    PopupMenuItem(
                      key: Key('sign-out'),
                      value: 'sign-out',
                      child: Text('Sign out'),
                    ),
                  ],
                ),
              ],
            )
          : Row(
        children: [
          if (menu != null) menu!,
          Flexible(
            child: Text(
              company.name,
              key: const Key('company-name'),
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: zoomDarkBlue,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          const SizedBox(width: 12),
          Flexible(
            child: Text(
              page,
              key: const Key('workspace-page'),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (scope != null) ...[
            const SizedBox(width: 12),
            PopupMenuButton<String>(
              key: const Key('vertical-selector'),
              tooltip: 'Business vertical',
              onSelected: (value) {
                final choice = options.where((option) => option.key == value);
                if (choice.isNotEmpty) {
                  onScope?.call(choice.first);
                }
              },
              itemBuilder: (context) => [
                for (final option in options)
                  PopupMenuItem(
                    key: Key('vertical-option-${option.key}'),
                    value: option.key,
                    child: Text(option.label),
                  ),
              ],
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                child: Text(scope!.label),
              ),
            ),
          ],
          const Spacer(),
          Flexible(
            child: Text(
              company.roleLabel,
              key: const Key('company-role'),
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.right,
            ),
          ),
          const SizedBox(width: 8),
          PopupMenuButton<String>(
            tooltip: 'Account',
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              child: Text(username.isEmpty ? 'Account' : username),
            ),
            onSelected: (value) {
              switch (value) {
                case 'companies':
                  onCompanies();
                case 'connection':
                  onConnection();
                case 'sign-out':
                  onSignOut();
              }
            },
            itemBuilder: (context) => [
              const PopupMenuItem(
                value: 'companies',
                child: Text('All companies'),
              ),
              const PopupMenuItem(
                value: 'connection',
                child: Text('About and connection'),
              ),
              const PopupMenuItem(
                key: Key('sign-out'),
                value: 'sign-out',
                child: Text('Sign out'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
