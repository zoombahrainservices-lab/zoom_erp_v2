import 'dart:async';

import 'package:flutter/material.dart';

import 'accounting_setup_screen.dart';
import 'activities_screen.dart';
import 'assets_screen.dart';
import 'banking_screen.dart';
import 'accounts_screen.dart';
import 'audit_history_screen.dart';
import 'auth_api.dart';
import 'books_screen.dart';
import 'business_results_screen.dart';
import 'commercial_screen.dart';
import 'company_documents.dart';
import 'companies_screen.dart';
import 'contacts_screen.dart';
import 'design_screen.dart';
import 'home_dashboard.dart';
import 'import_api.dart';
import 'import_screen.dart';
import 'people_screen.dart';
import 'jobs_screen.dart';
import 'journals_screen.dart';
import 'ledger_api.dart';
import 'parties_screen.dart';
import 'purchases_screen.dart';
import 'receivables_screen.dart';
import 'records_screen.dart';
import 'sales_api.dart';
import 'sales_screen.dart';
import 'shell/zoom_nav.dart';
import 'shell/zoom_navigation.dart';
import 'shell/zoom_shell.dart';
import 'tax_codes_panel.dart';
import 'transactions_report_screen.dart';
import 'ui/list_memory.dart';
import 'ui/zoom_control_panel.dart';
import 'work_context.dart';
import 'zoom_design.dart';
import 'zoom_layout.dart';

/// Every page id the workspace can draw. Each registry entry's page must be
/// in this set; a test checks it.
const workspacePageIds = <String>{
  'dashboard',
  'activities',
  'quotations',
  'invoices',
  'proformas',
  'sales-orders',
  'delivery-notes',
  'asset-sales',
  'other-income',
  'customer-corrections',
  'receivables',
  'sales-activity',
  'bills',
  'expenses',
  'expense-activity',
  'supplier-corrections',
  'customers',
  'suppliers',
  'all-parties',
  'contacts',
  'customer-statements',
  'supplier-statements',
  'receivables-customers',
  'receipts',
  'supplier-payments',
  'bank-accounts',
  'bank-transactions',
  'bank-transfers',
  'statement-import',
  'reconciliation',
  'cheques',
  'banking-reports',
  'journal-entries',
  'general-ledger',
  'chart-of-accounts',
  'periods',
  'vat',
  'control-accounts',
  'jobs',
  'job-profitability',
  'fleet-overview',
  'fleet-assets',
  'fleet-categories',
  'fleet-vehicles',
  'fleet-assignments',
  'fleet-maintenance',
  'fleet-documents',
  'fleet-reports',
  'fleet-configuration',
  'report-day-book',
  'business-results',
  'trial-balance',
  'profit-and-loss',
  'balance-sheet',
  'cash-flow',
  'changes-in-equity',
  'transactions',
  'receivables-reconciliation',
  'payables-reconciliation',
  'companies',
  'business-details',
  'bank-setup',
  'audit-history',
  'account-guide',
  'design',
  'import-centre',
  'staff',
  'attendance',
  'obligations',
  'documents',
  'zoom-documents',
  'document-reminders',
};

const _bankingAreaFor = {
  'bank-accounts': 'Accounts',
  'bank-transactions': 'Transactions',
  'bank-transfers': 'Transfers',
  'statement-import': 'Statement import',
  'reconciliation': 'Reconciliation',
  'cheques': 'Cheques',
  'banking-reports': 'Reports',
};

const _reportFor = {
  'general-ledger': 'General ledger',
  'trial-balance': 'Trial balance',
  'profit-and-loss': 'Profit and loss',
  'balance-sheet': 'Balance sheet',
  'cash-flow': 'Cash flow',
  'changes-in-equity': 'Changes in equity',
  'receivables-reconciliation': 'Receivables reconciliation',
  'payables-reconciliation': 'Payables reconciliation',
};

const _salesAreaFor = {
  'quotations': 'quotations',
  'invoices': 'invoices',
  'receipts': 'receipts',
  'customer-corrections': 'corrections',
  'sales-activity': 'statement',
  'customer-statements': 'statement',
};

const _purchaseAreaFor = {
  'bills': 'bills',
  'expenses': 'expenses',
  'expense-activity': 'activity',
  'supplier-payments': 'payments',
  'supplier-corrections': 'corrections',
  'supplier-statements': 'statement',
};

/// Pages that draw their own control panel with breadcrumbs and Refresh.
const _ownHeader = <String>{
  'quotations',
  'invoices',
  'receipts',
  'proformas',
  'sales-orders',
  'delivery-notes',
  'asset-sales',
  'other-income',
  'customer-corrections',
  'bills',
  'expenses',
  'expense-activity',
  'activities',
  'receivables',
  'receivables-customers',
  'transactions',
  'jobs',
  'job-profitability',
  'fleet-overview',
  'fleet-assets',
  'fleet-categories',
  'fleet-vehicles',
  'fleet-assignments',
  'fleet-maintenance',
  'fleet-documents',
  'fleet-reports',
  'fleet-configuration',
  'customers',
  'suppliers',
  'all-parties',
  'contacts',
  'journal-entries',
  'chart-of-accounts',
  'periods',
  'vat',
  'control-accounts',
  'business-details',
  'import-centre',
  'staff',
  'attendance',
  'obligations',
  'documents',
  'zoom-documents',
  'document-reminders',
};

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
    this.onAuthenticator,
    this.companies = const [],
    this.onSwitchCompany,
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
  final VoidCallback? onAuthenticator;
  final List<CompanyAccess> companies;
  final ValueChanged<CompanyAccess>? onSwitchCompany;
  final String serverIdentity;

  @override
  State<AccountingWorkspace> createState() => _AccountingWorkspaceState();
}

class _AccountingWorkspaceState extends State<AccountingWorkspace> {
  var _entry = 'dashboard';
  var _args = const ZoomOpenArgs();
  var _visit = 0;
  var _railExpanded = true;
  final _memory = ListMemory();
  final _refresh = WorkRefresh();
  final _scroll = ScrollController();
  final _offsets = <String, double>{};
  late final AppLifecycleListener _lifecycle;
  Timer? _dateWatch;
  late DateTime _watchedDate;

  @override
  void initState() {
    super.initState();
    final now = DateTime.now();
    _watchedDate = DateTime(now.year, now.month, now.day);
    _lifecycle = AppLifecycleListener(
      onResume: () {
        _refreshIfDateMoved();
        _refresh.changed();
      },
    );
    _dateWatch = Timer.periodic(const Duration(minutes: 1), (_) {
      _refreshIfDateMoved();
    });
  }

  void _refreshIfDateMoved() {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    if (today != _watchedDate) {
      _watchedDate = today;
      _refresh.changed();
    }
  }

  @override
  void didUpdateWidget(AccountingWorkspace oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.company.id != widget.company.id ||
        oldWidget.scope?.key != widget.scope?.key) {
      _memory.clear();
      _offsets.clear();
      if (oldWidget.company.id != widget.company.id) {
        final location = locateEntry(_entry);
        if (location == null || !location.item.allowed(_access)) {
          _entry = 'dashboard';
        }
        _args = const ZoomOpenArgs();
      }
    }
  }

  @override
  void dispose() {
    _dateWatch?.cancel();
    _lifecycle.dispose();
    _refresh.dispose();
    _scroll.dispose();
    super.dispose();
  }

  ZoomAccess get _access => ZoomAccess(
    role: widget.company.role,
    allVerticals: widget.company.allVerticals,
    administers: widget.onAdministration != null,
    multipleCompanies: widget.onOverview != null,
  );

  bool get _canWrite => _access.canWrite;

  SalesApi get _sales => SalesApi(
    client: widget.api.client,
    baseUri: widget.api.baseUri,
    scope: widget.scope?.api ?? const ApiScope(),
    logisticsShipment: widget.company.logisticsShipment,
    recurringProject: widget.company.recurringProject,
  );

  /// Reads follow the selected vertical, the same as [_sales].
  LedgerApi get _ledger => LedgerApi(
    client: widget.api.client,
    baseUri: widget.api.baseUri,
    timeout: widget.api.timeout,
    scope: widget.scope?.api ?? const ApiScope(),
  );

  Future<void> _open(
    String id, [
    ZoomOpenArgs args = const ZoomOpenArgs(),
  ]) async {
    final location = locateEntry(id);
    if (location == null || !location.item.allowed(_access)) {
      return;
    }
    if (location.item.kind == ZoomEntryKind.window) {
      _openWindow(id);
      return;
    }
    final work = UnsavedWorkScope.of(context);
    if (!await confirmLeaveUnsaved(context, work) || !mounted) {
      return;
    }
    if (_scroll.hasClients) {
      _offsets[_entry] = _scroll.offset;
    }
    final fresh = args.partyId != null || args.recordId != null || args.editor;
    setState(() {
      _entry = id;
      _args = args;
      _visit += 1;
    });
    final target = fresh ? 0.0 : _offsets[id] ?? 0;
    _restoreScroll(target, _visit);
  }

  /// Lists load after they are drawn, so the saved position is tried again
  /// for a moment until the page is tall enough.
  void _restoreScroll(double target, int visit, [int attempt = 0]) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || visit != _visit || !_scroll.hasClients) {
        return;
      }
      final max = _scroll.position.maxScrollExtent;
      _scroll.jumpTo(target.clamp(0, max));
      if (target > max && attempt < 8) {
        Timer(
          const Duration(milliseconds: 150),
          () => _restoreScroll(target, visit, attempt + 1),
        );
      }
    });
  }

  void _openWindow(String id) {
    switch (id) {
      case 'all-companies':
        widget.onOverview?.call();
      case 'users':
        widget.onAdministration?.call();
      case 'authenticator':
        widget.onAuthenticator?.call();
      case 'connection':
        widget.onConnection();
    }
  }

  void _openSaleArea(String area, String? partyId, {bool editor = false}) {
    final entry = switch (area) {
      'quotations' => 'quotations',
      'receipts' => 'receipts',
      'corrections' => 'customer-corrections',
      'statement' => 'customer-statements',
      _ => 'invoices',
    };
    _open(entry, ZoomOpenArgs(partyId: partyId, editor: editor));
  }

  void _openPurchaseArea(String area, String? partyId) {
    final entry = switch (area) {
      'expenses' => 'expenses',
      'payments' => 'supplier-payments',
      'corrections' => 'supplier-corrections',
      'statement' => 'supplier-statements',
      _ => 'bills',
    };
    _open(entry, ZoomOpenArgs(partyId: partyId));
  }

  void _dashboardAction(String action) {
    if (action.startsWith('invoice:')) {
      _open('invoices', ZoomOpenArgs(recordId: action.substring(8)));
      return;
    }
    if (action.startsWith('project:')) {
      _open('jobs', ZoomOpenArgs(recordId: action.substring(8)));
      return;
    }
    if (action.startsWith('bill:')) {
      _open('bills', ZoomOpenArgs(recordId: action.substring(5)));
      return;
    }
    if (action.startsWith('expense:')) {
      _open('expenses', ZoomOpenArgs(recordId: action.substring(8)));
      return;
    }
    if (action.startsWith('obligation:') || action.startsWith('choice:')) {
      final id = action.substring(action.indexOf(':') + 1);
      _open('obligations', ZoomOpenArgs(filters: {'obligation': id}));
      return;
    }
    if (action.startsWith('document:')) {
      final parts = action.split(':');
      if (parts.length >= 3 && parts[1] == 'staff') {
        _open(
          'staff',
          ZoomOpenArgs(
            recordId: parts[2],
            filters: {'document': parts.length > 3 ? parts[3] : ''},
          ),
        );
      } else if (parts.length >= 3 && parts[1] == 'company') {
        _open('documents', ZoomOpenArgs(filters: {'document': parts[2]}));
      } else if (parts.length >= 3) {
        _open(
          'fleet-documents',
          ZoomOpenArgs(
            recordId: parts[2],
            filters: {'document': parts.length > 3 ? parts[3] : ''},
          ),
        );
      }
      return;
    }
    switch (action) {
      case 'sale':
        _open('invoices', const ZoomOpenArgs(editor: true));
      case 'estimate':
        _open('quotations', const ZoomOpenArgs(editor: true));
      case 'payment':
        _open('receipts', const ZoomOpenArgs(editor: true));
      case 'invoices':
        _open('invoices');
      case 'receipts':
        _open('receipts');
      case 'purchase':
        _open('bills');
      case 'reports':
        _open('profit-and-loss');
      case 'day-book':
        _open('report-day-book');
      case 'business-results':
        _open('business-results');
      case 'receivables':
        _open('receivables');
      case 'transactions':
        _open('transactions');
      case 'journal':
        _open('journal-entries');
      case 'parties':
        _open('all-parties');
      case 'fleet-due-today':
        _open(
          'fleet-documents',
          const ZoomOpenArgs(filters: {'bucket': 'due_today'}),
        );
      case 'fleet-due-soon':
        _open(
          'fleet-documents',
          const ZoomOpenArgs(filters: {'bucket': 'due_soon'}),
        );
      case 'fleet-overdue':
        _open(
          'fleet-documents',
          const ZoomOpenArgs(filters: {'bucket': 'overdue'}),
        );
      case 'fleet-failed':
        _open(
          'fleet-documents',
          const ZoomOpenArgs(filters: {'bucket': 'failed'}),
        );
      case 'fleet-missing':
        _open(
          'fleet-documents',
          const ZoomOpenArgs(filters: {'bucket': 'missing'}),
        );
      case 'fleet':
        _open('fleet-overview');
      case 'obligations':
        _open('obligations');
    }
  }

  @override
  Widget build(BuildContext context) {
    final access = _access;
    final location = locateEntry(_entry) ?? locateEntry('dashboard')!;
    final nav = ZoomNav(
      location: location,
      access: access,
      onOpen: _open,
      child: _content(location),
    );
    return ListMemoryScope(
      memory: _memory,
      child: WorkRefreshScope(
        refresh: _refresh,
        child: ZoomShell(
          access: access,
          location: location,
          company: widget.company,
          companies: widget.companies,
          username: widget.username,
          scope: widget.scope,
          scopeOptions: widget.access == null
              ? const <WorkScope>[]
              : scopeOptions(widget.access!),
          onScope: widget.onScope,
          onCompany: widget.onSwitchCompany,
          onCompanyList: widget.onCompanies,
          onConnection: widget.onConnection,
          onAuthenticator: widget.onAuthenticator,
          onSignOut: widget.onSignOut,
          onOpen: _open,
          onCreate: (id) => _open(id, const ZoomOpenArgs(editor: true)),
          railExpanded: _railExpanded,
          onToggleRail: () => setState(() => _railExpanded = !_railExpanded),
          body: nav,
        ),
      ),
    );
  }

  Widget _content(ZoomLocation location) {
    final pad = zoomPagePadding(context);
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final pageId = location.item.pageId;
    final page = KeyedSubtree(
      key: ValueKey(
        '$_entry-$_visit-${widget.company.id}-${widget.scope?.key ?? 'company'}',
      ),
      child: _page(location.item.id, pageId),
    );
    return SingleChildScrollView(
      key: const Key('workspace-scroll'),
      controller: _scroll,
      padding: EdgeInsets.fromLTRB(pad, pad * 0.75, pad, pad + keyboard),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!_ownHeader.contains(pageId))
            _PageHeader(onRefresh: _refresh.changed),
          if (widget.scope != null &&
              location.module.id != 'sales' &&
              pageId != 'expenses' &&
              pageId != 'expense-activity')
            Padding(
              padding: const EdgeInsets.only(bottom: ZoomSpace.field),
              child: Text(
                widget.scope!.readNote,
                key: const Key('scope-note'),
                style: ZoomType.muted,
              ),
            ),
          page,
        ],
      ),
    );
  }

  Widget _page(String entryId, String pageId) {
    final company = widget.company;
    final args = _args;
    final salesArea = _salesAreaFor[pageId];
    if (salesArea != null) {
      return SalesScreen(
        ledger: _ledger,
        sales: _sales,
        token: widget.token,
        companyId: company.id,
        companyName: company.name,
        role: company.role,
        initialArea: salesArea,
        openEditor: args.editor,
        initialOrganizationId: args.partyId,
        initialDocumentId: args.recordId,
        username: widget.username,
        serverIdentity: widget.serverIdentity,
        invoiceListPilot: company.invoiceListPilot,
        statementView: switch (pageId) {
          'sales-activity' => 'activity',
          'customer-statements' => 'statement',
          _ => null,
        },
      );
    }
    final purchaseArea = _purchaseAreaFor[pageId];
    if (purchaseArea != null) {
      return PurchasesScreen(
        ledger: _ledger,
        sales: _sales,
        token: widget.token,
        companyId: company.id,
        companyName: company.name,
        role: company.role,
        username: widget.username,
        serverIdentity: widget.serverIdentity,
        initialArea: purchaseArea,
        initialOrganizationId: args.partyId,
        initialDocumentId:
            purchaseArea == 'bills' ||
                purchaseArea == 'expenses' ||
                purchaseArea == 'payments'
            ? args.recordId
            : null,
        openEditor: args.editor,
        initialJobId: args.filters['job'],
        initialCustomerId: args.filters['customer'],
      );
    }
    final bankingArea = _bankingAreaFor[pageId];
    if (bankingArea != null || pageId == 'bank-setup') {
      return BankingScreen(
        ledger: _ledger,
        token: widget.token,
        companyId: company.id,
        sales: _sales,
        setupOnly: pageId == 'bank-setup',
        initialArea: bankingArea ?? 'Accounts',
        canWrite: _canWrite,
        canManage: company.role == 'company_administrator',
        username: widget.username,
        serverIdentity: widget.serverIdentity,
        onOpenSource: (kind) {
          if (kind == 'direct_expense') {
            _open('expenses');
          } else if (kind.contains('supplier_payment')) {
            _open('supplier-payments');
          } else if (kind.contains('supplier')) {
            _open('bills');
          } else {
            _open(kind.contains('receipt') ? 'receipts' : 'invoices');
          }
        },
      );
    }
    final report = _reportFor[pageId];
    if (report != null) {
      return BooksScreen(
        api: _ledger,
        token: widget.token,
        companyId: company.id,
        companyName: company.name,
        onSignedOut: widget.onSignOut,
        initialReport: report,
      );
    }
    switch (pageId) {
      case 'dashboard':
        return HomeDashboard(
          ledger: _ledger,
          sales: _sales,
          token: widget.token,
          companyId: company.id,
          companyName: company.name,
          role: company.role,
          onAction: _dashboardAction,
          onSignedOut: widget.onSignOut,
        );
      case 'business-results':
        return BusinessResultsScreen(
          sales: _sales,
          ledger: _ledger,
          token: widget.token,
          companyId: company.id,
          companyName: company.name,
          canWrite: _canWrite,
          initialFilters: args.filters,
          onSignedOut: widget.onSignOut,
        );
      case 'report-day-book':
        return DayBookPanel(
          ledger: _ledger,
          token: widget.token,
          companyId: company.id,
          companyName: company.name,
          scopeKey: widget.scope?.key ?? 'company',
          onSignedOut: widget.onSignOut,
        );
      case 'contacts':
        return ContactsScreen(
          ledger: _ledger,
          sales: _sales,
          token: widget.token,
          companyId: company.id,
          role: company.role,
          initialContactId: args.partyId,
          onOpenInvoice: (organizationId) =>
              _openSaleArea('invoices', organizationId, editor: false),
        );
      case 'customers' || 'suppliers' || 'all-parties':
        return PartiesScreen(
          api: _ledger,
          token: widget.token,
          companyId: company.id,
          companyName: company.name,
          role: company.role,
          sales: _sales,
          onSignedOut: widget.onSignOut,
          initialRole: switch (pageId) {
            'customers' => 'customer',
            'suppliers' => 'supplier',
            _ => 'all',
          },
          onOpenSale: (area, partyId, {required bool editor}) =>
              _openSaleArea(area, partyId, editor: editor),
          onOpenPurchase: _openPurchaseArea,
        );
      case 'companies':
        return CompaniesScreen(
          api: _ledger,
          sales: _sales,
          token: widget.token,
          companyId: company.id,
          role: company.role,
        );
      case 'chart-of-accounts':
        return AccountsScreen(
          api: _ledger,
          token: widget.token,
          companyId: company.id,
          companyName: company.name,
          role: company.role,
          embedded: true,
          onSignedOut: widget.onSignOut,
        );
      case 'journal-entries':
        return JournalsScreen(
          api: _ledger,
          token: widget.token,
          companyId: company.id,
          companyName: company.name,
          role: company.role,
          embedded: true,
          onSignedOut: widget.onSignOut,
          username: widget.username,
          serverIdentity: widget.serverIdentity,
        );
      case 'periods':
        return AccountingSetupScreen(
          api: _ledger,
          token: widget.token,
          companyId: company.id,
          companyName: company.name,
          role: company.role,
          embedded: true,
          onSignedOut: widget.onSignOut,
        );
      case 'vat':
        return TaxCodesPanel(
          ledger: _ledger,
          sales: _sales,
          token: widget.token,
          companyId: company.id,
          canManage: company.role == 'company_administrator',
        );
      case 'business-details' || 'control-accounts':
        return RecordsScreen(
          api: _ledger,
          token: widget.token,
          companyId: company.id,
          companyName: company.name,
          role: company.role,
          onSignedOut: widget.onSignOut,
          section: pageId == 'business-details' ? 'documents' : 'controls',
        );
      case 'audit-history':
        return AuditHistoryScreen(
          api: _ledger,
          token: widget.token,
          companyId: company.id,
          verticals: widget.access?.verticals ?? const [],
          onSignedOut: widget.onSignOut,
        );
      case 'account-guide':
        return const AccountGuidePage();
      case 'design':
        return const DesignScreen();
      case 'documents' || 'zoom-documents':
        return CompanyDocuments(
          sales: _sales,
          token: widget.token,
          companyId: company.id,
          companyName: company.name,
          role: company.role,
          initialDocumentId: args.filters['document'],
        );
      case 'document-reminders':
        return DocumentReminders(
          sales: _sales,
          token: widget.token,
          companyId: company.id,
          role: company.role,
        );
      case 'staff' || 'attendance' || 'obligations':
        return PeopleScreen(
          sales: _sales,
          token: widget.token,
          companyId: company.id,
          role: company.role,
          section: pageId,
          initialView: args.filters['view'] ?? 'staff',
          initialStaffId: args.recordId,
          initialObligationId: args.filters['obligation'],
          initialDocumentId: args.filters['document'],
        );
      case 'import-centre':
        return ImportScreen(
          api: ImportApi(
            client: widget.api.client,
            baseUri: widget.api.baseUri,
            scope: widget.scope?.api ?? const ApiScope(),
          ),
          token: widget.token,
          companyId: company.id,
          canWrite: _canWrite,
          initialType: args.filters['type'],
          verticalId: widget.scope?.api.verticalId,
        );
      case 'activities':
        return ActivitiesScreen(
          sales: _sales,
          token: widget.token,
          companyId: company.id,
        );
      case 'receivables' || 'receivables-customers':
        return ReceivablesScreen(
          sales: _sales,
          token: widget.token,
          companyId: company.id,
          companyName: company.name,
          role: company.role,
          customers: pageId == 'receivables-customers',
          initialPartyId: args.partyId,
        );
      case 'transactions':
        return TransactionsReportScreen(
          sales: _sales,
          ledger: _ledger,
          token: widget.token,
          companyId: company.id,
          companyName: company.name,
        );
      case 'fleet-overview' ||
          'fleet-assets' ||
          'fleet-categories' ||
          'fleet-vehicles' ||
          'fleet-assignments' ||
          'fleet-maintenance' ||
          'fleet-documents' ||
          'fleet-reports' ||
          'fleet-configuration':
        return AssetsScreen(
          sales: _sales,
          token: widget.token,
          companyId: company.id,
          role: company.role,
          section: pageId,
          initialBucket: args.filters['bucket'],
          initialAssetId: args.recordId,
          initialDocumentId: args.filters['document'],
        );
      case 'jobs' || 'job-profitability':
        return JobsScreen(
          sales: _sales,
          ledger: _ledger,
          token: widget.token,
          companyId: company.id,
          companyName: company.name,
          role: company.role,
          profitability: pageId == 'job-profitability',
          initialJobId: args.recordId,
        );
      case 'proformas' ||
          'sales-orders' ||
          'delivery-notes' ||
          'asset-sales' ||
          'other-income':
        return CommercialScreen(
          section: pageId,
          ledger: _ledger,
          sales: _sales,
          token: widget.token,
          companyId: company.id,
          companyName: company.name,
          canWrite: _canWrite,
          openEditor: args.editor,
          initialDocumentId: args.recordId,
          initialInvoiceId: args.filters['invoice'],
        );
    }
    return ZoomNotice(
      '${locateEntry(entryId)?.item.label ?? entryId} is not available yet.',
    );
  }
}

/// Breadcrumbs and Refresh for pages that do not draw their own control panel.
class _PageHeader extends StatelessWidget {
  const _PageHeader({required this.onRefresh});

  final VoidCallback onRefresh;

  @override
  Widget build(BuildContext context) {
    final nav = ZoomNav.maybeOf(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: ZoomSpace.chip),
      child: Row(
        children: [
          Expanded(
            child: nav == null
                ? const SizedBox.shrink()
                : ZoomBreadcrumbs(nav.crumbs()),
          ),
          IconButton(
            key: const Key('page-refresh'),
            tooltip: 'Refresh',
            onPressed: onRefresh,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
    );
  }
}

class AccountGuidePage extends StatelessWidget {
  const AccountGuidePage({super.key});

  @override
  Widget build(BuildContext context) {
    return ZoomFormCard(
      title: 'Account guide',
      note: 'Use the account that matches what you bought. Accounts payable is 2000. Do not choose 2100 Output VAT for the supplier.',
      children: [
        ZoomTable(
          headers: const ['Code', 'Account', 'Used for'],
          rows: const [
            ['1000', 'Cash', 'Cash payments'],
            ['1010', 'Bank', 'Bank payments'],
            ['1020', 'Transfers in transit', 'Money moving between accounts'],
            ['1300', 'Input VAT', 'VAT on supplier bills'],
            ['1400', 'Inventory', 'Inventory purchases'],
            ['1500', 'Furniture and equipment', 'Fixed-asset purchases'],
            ['2000', 'Accounts payable', 'What the supplier is owed'],
            ['2200', 'Employee reimbursements', 'Expenses owed to a person'],
            ['4000', 'Sales', 'Sales income'],
            ['4900', 'Bank interest income', 'Interest received'],
            ['5000', 'Purchases', 'Goods bought for resale'],
            ['6000', 'General expenses', 'Ordinary expenses'],
            ['6900', 'Bank charges', 'Bank fees'],
          ],
        ),
      ],
    );
  }
}
