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

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFFF4F8FA),
      body: SafeArea(
        child: Row(
          children: [
            LayoutBuilder(
              builder: (context, constraints) {
                return SingleChildScrollView(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      minHeight: constraints.maxHeight,
                    ),
                    child: IntrinsicHeight(
                      child: NavigationRail(
                        backgroundColor: zoomDarkBlue,
                        selectedIndex: _section,
                        onDestinationSelected: (index) {
                          if (index == _section) {
                            return;
                          }
                          _leaveFor(() {
                            _section = index;
                            if (index == 3) {
                              _salesEditor = false;
                            }
                          });
                        },
                        labelType: NavigationRailLabelType.all,
                        selectedIconTheme: const IconThemeData(
                          color: Colors.white,
                        ),
                        unselectedIconTheme: const IconThemeData(
                          color: Color(0xFFD6E7EF),
                        ),
                        selectedLabelTextStyle: const TextStyle(
                          color: Colors.white,
                        ),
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
                        destinations: const [
                          NavigationRailDestination(
                            icon: Icon(Icons.home_outlined),
                            label: Text('Home'),
                          ),
                          NavigationRailDestination(
                            icon: Icon(Icons.apartment_outlined),
                            label: Text('Companies'),
                          ),
                          NavigationRailDestination(
                            icon: Icon(Icons.groups_outlined),
                            label: Text('Parties'),
                          ),
                          NavigationRailDestination(
                            icon: Icon(Icons.receipt_long_outlined),
                            label: Text('Sale'),
                          ),
                          NavigationRailDestination(
                            icon: Icon(Icons.shopping_cart_outlined),
                            label: Text('Purchase'),
                          ),
                          NavigationRailDestination(
                            icon: Icon(Icons.account_balance_outlined),
                            label: Text('Banking'),
                          ),
                          NavigationRailDestination(
                            icon: Icon(Icons.bar_chart_outlined),
                            label: Text('Reports'),
                          ),
                          NavigationRailDestination(
                            icon: Icon(Icons.tune),
                            label: Text('Setup'),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
            const VerticalDivider(width: 1),
            Expanded(
              child: Column(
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
                  ),
                  const Divider(height: 1),
                  if (widget.scope != null)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(24, 12, 24, 0),
                      child: Text(widget.scope!.readNote),
                    ),
                  Expanded(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.all(24),
                      child: _page(),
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
        );
      case 4:
        return PurchasesScreen(
          ledger: widget.api,
          sales: _sales,
          token: widget.token,
          companyId: widget.company.id,
          companyName: widget.company.name,
          role: widget.company.role,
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

  @override
  Widget build(BuildContext context) {
    return Container(
      color: Colors.white,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(
        children: [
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
