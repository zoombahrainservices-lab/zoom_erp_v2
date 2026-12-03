import 'package:flutter/material.dart';

/// What the signed-in member may see. The server still checks every request;
/// this only decides which menu entries are offered.
class ZoomAccess {
  const ZoomAccess({
    required this.role,
    required this.allVerticals,
    this.administers = false,
    this.multipleCompanies = false,
  });

  final String role;
  final bool allVerticals;
  final bool administers;
  final bool multipleCompanies;

  bool get canWrite => role == 'company_administrator' || role == 'accountant';
  bool get isAdministrator => role == 'company_administrator';
  bool get canViewAudit => allVerticals && canWrite;
}

/// How a menu entry opens. A page is drawn inside the shell. A window opens
/// its own screen on top, as Administration and Authenticator already do.
enum ZoomEntryKind { page, window }

class ZoomMenuItem {
  const ZoomMenuItem({
    required this.id,
    required this.label,
    this.group,
    this.kind = ZoomEntryKind.page,
    this.visible,
    this.page,
    this.creates = false,
    this.shown = true,
  });

  /// Unique across the registry.
  final String id;
  final String label;

  /// Submenu heading, such as Financial or Receivables.
  final String? group;
  final ZoomEntryKind kind;
  final bool Function(ZoomAccess access)? visible;

  /// The page drawn for this entry when another entry shares it. Reports →
  /// Job profitability draws the same page as Operations → Job profitability.
  final String? page;

  /// Writers see a plus control that opens the creation form.
  final bool creates;

  /// False when a record opens this page and the sidebar should not list it.
  final bool shown;

  String get pageId => page ?? id;

  bool allowed(ZoomAccess access) => visible?.call(access) ?? true;
}

class ZoomModule {
  const ZoomModule({
    required this.id,
    required this.label,
    required this.icon,
    required this.items,
  });

  final String id;
  final String label;
  final IconData icon;
  final List<ZoomMenuItem> items;

  List<ZoomMenuItem> itemsFor(ZoomAccess access) => [
    for (final item in items)
      if (item.shown && item.allowed(access)) item,
  ];
}

class ZoomLocation {
  const ZoomLocation(this.module, this.item);

  final ZoomModule module;
  final ZoomMenuItem item;

  List<String> get breadcrumbs => [
    module.label,
    if (item.group != null && item.group != module.label) item.group!,
    item.label,
  ];
}

bool _writer(ZoomAccess access) => access.canWrite;
bool _audit(ZoomAccess access) => access.canViewAudit;
bool _administers(ZoomAccess access) => access.administers;
bool _manyCompanies(ZoomAccess access) => access.multipleCompanies;
bool _companyFiles(ZoomAccess access) =>
    access.role == 'company_administrator' || access.role == 'accountant';

/// The only definition of the application's modules and menus. Menus,
/// breadcrumbs, the app switcher, and active states all read from here.
///
/// Inventory, purchase orders, payment terms, foreign currency, VAT returns,
/// and in-app backups are not built, so they have no entries.
const zoomModules = <ZoomModule>[
  ZoomModule(
    id: 'overview',
    label: 'Overview',
    icon: Icons.home_outlined,
    items: [
      ZoomMenuItem(id: 'dashboard', label: 'Dashboard'),
      ZoomMenuItem(id: 'business-results', label: 'Business results'),
      ZoomMenuItem(id: 'activities', label: 'My activities'),
    ],
  ),
  ZoomModule(
    id: 'sales',
    label: 'Sales',
    icon: Icons.receipt_long_outlined,
    items: [
      ZoomMenuItem(id: 'invoices', label: 'Sales Invoices', creates: true),
      ZoomMenuItem(
        id: 'quotations',
        label: 'Estimates / Quotations',
        creates: true,
      ),
      ZoomMenuItem(id: 'proformas', label: 'Proforma Invoices', creates: true),
      ZoomMenuItem(
        id: 'payments-received',
        label: 'Payments Received',
        page: 'receipts',
        creates: true,
      ),
      ZoomMenuItem(id: 'sales-orders', label: 'Sales Orders', creates: true),
      ZoomMenuItem(
        id: 'delivery-notes',
        label: 'Delivery Notes',
        creates: true,
      ),
      ZoomMenuItem(
        id: 'customer-corrections',
        label: 'Sales Returns / Credit Notes',
        creates: true,
      ),
      ZoomMenuItem(
        id: 'asset-sales',
        label: 'Fixed Asset Sales',
        creates: true,
      ),
      ZoomMenuItem(id: 'other-income', label: 'Other Income', creates: true),
      ZoomMenuItem(id: 'receivables', label: 'Unpaid and overdue'),
      ZoomMenuItem(id: 'sales-activity', label: 'Sales activity'),
    ],
  ),
  ZoomModule(
    id: 'purchases',
    label: 'Purchases',
    icon: Icons.shopping_cart_outlined,
    items: [
      ZoomMenuItem(id: 'bills', label: 'Supplier bills'),
      ZoomMenuItem(id: 'expenses', label: 'Expenses'),
      ZoomMenuItem(id: 'expense-activity', label: 'Expense activity'),
      ZoomMenuItem(id: 'supplier-corrections', label: 'Supplier credits'),
      ZoomMenuItem(id: 'obligations', label: 'Account reminders'),
    ],
  ),
  ZoomModule(
    id: 'projects',
    label: 'Projects',
    icon: Icons.assignment_outlined,
    items: [ZoomMenuItem(id: 'jobs', label: 'Projects')],
  ),
  ZoomModule(
    id: 'parties',
    label: 'Parties',
    icon: Icons.groups_outlined,
    items: [
      ZoomMenuItem(id: 'customers', label: 'Customers'),
      ZoomMenuItem(id: 'suppliers', label: 'Suppliers'),
      ZoomMenuItem(id: 'all-parties', label: 'All contacts'),
      ZoomMenuItem(id: 'customer-statements', label: 'Customer statements'),
      ZoomMenuItem(id: 'supplier-statements', label: 'Supplier statements'),
      ZoomMenuItem(
        id: 'overdue-customers',
        label: 'Overdue customers',
        page: 'receivables-customers',
      ),
    ],
  ),
  ZoomModule(
    id: 'contacts',
    label: 'Contacts',
    icon: Icons.contacts_outlined,
    items: [ZoomMenuItem(id: 'contacts', label: 'Contacts')],
  ),
  ZoomModule(
    id: 'banking',
    label: 'Banking',
    icon: Icons.account_balance_outlined,
    items: [
      ZoomMenuItem(id: 'receipts', label: 'Receipts'),
      ZoomMenuItem(id: 'supplier-payments', label: 'Supplier payments'),
      ZoomMenuItem(id: 'bank-accounts', label: 'Bank accounts'),
      ZoomMenuItem(id: 'bank-transactions', label: 'Bank transactions'),
      ZoomMenuItem(id: 'bank-transfers', label: 'Transfers'),
      ZoomMenuItem(id: 'statement-import', label: 'Statement import'),
      ZoomMenuItem(id: 'reconciliation', label: 'Reconciliation'),
      ZoomMenuItem(id: 'cheques', label: 'Cheques'),
      ZoomMenuItem(id: 'banking-reports', label: 'Banking reports'),
    ],
  ),
  ZoomModule(
    id: 'accounting',
    label: 'Accounting',
    icon: Icons.menu_book_outlined,
    items: [
      ZoomMenuItem(id: 'journal-entries', label: 'Journal entries'),
      ZoomMenuItem(
        id: 'journal-items',
        label: 'Journal items',
        page: 'general-ledger',
      ),
      ZoomMenuItem(id: 'chart-of-accounts', label: 'Chart of accounts'),
      ZoomMenuItem(id: 'periods', label: 'Fiscal periods'),
      ZoomMenuItem(id: 'vat', label: 'VAT codes'),
      ZoomMenuItem(
        id: 'control-accounts',
        label: 'Control accounts and openings',
      ),
    ],
  ),
  ZoomModule(
    id: 'import-hub',
    label: 'Import Hub',
    icon: Icons.drive_folder_upload_outlined,
    items: [
      ZoomMenuItem(
        id: 'import-hub',
        label: 'Import Hub',
        page: 'import-centre',
        visible: _writer,
      ),
    ],
  ),
  ZoomModule(
    id: 'documents',
    label: 'Documents',
    icon: Icons.folder_outlined,
    items: [
      ZoomMenuItem(
        id: 'documents',
        label: 'Company Documents',
        visible: _companyFiles,
      ),
      ZoomMenuItem(id: 'staff', label: 'Staff'),
      ZoomMenuItem(id: 'attendance', label: 'Attendance', shown: false),
      ZoomMenuItem(id: 'fleet-vehicles', label: 'Vehicles'),
      ZoomMenuItem(id: 'document-reminders', label: 'Reminders'),
      ZoomMenuItem(id: 'fleet-assignments', label: 'Assignments', shown: false),
      ZoomMenuItem(
        id: 'fleet-maintenance',
        label: 'Maintenance & inspections',
        shown: false,
      ),
      ZoomMenuItem(id: 'fleet-documents', label: 'Renewals', shown: false),
    ],
  ),
  ZoomModule(
    id: 'assets-fleet',
    label: 'Assets & Fleet',
    icon: Icons.local_shipping_outlined,
    items: [
      ZoomMenuItem(id: 'fleet-overview', label: 'Overview'),
      ZoomMenuItem(id: 'fleet-assets', label: 'All assets'),
      ZoomMenuItem(id: 'fleet-reports', label: 'Reports'),
    ],
  ),
  ZoomModule(
    id: 'operations',
    label: 'Operations',
    icon: Icons.insights_outlined,
    items: [ZoomMenuItem(id: 'job-profitability', label: 'Job profitability')],
  ),
  ZoomModule(
    id: 'reports',
    label: 'Reports',
    icon: Icons.bar_chart_outlined,
    items: [
      ZoomMenuItem(
        id: 'report-business-results',
        label: 'Business results',
        group: 'Management',
        page: 'business-results',
      ),
      ZoomMenuItem(
        id: 'report-day-book',
        label: 'Day book (ledger)',
        group: 'Financial',
      ),
      ZoomMenuItem(
        id: 'general-ledger',
        label: 'General ledger',
        group: 'Financial',
      ),
      ZoomMenuItem(
        id: 'trial-balance',
        label: 'Trial balance',
        group: 'Financial',
      ),
      ZoomMenuItem(
        id: 'profit-and-loss',
        label: 'Profit and loss',
        group: 'Financial',
      ),
      ZoomMenuItem(
        id: 'balance-sheet',
        label: 'Balance sheet',
        group: 'Financial',
      ),
      ZoomMenuItem(id: 'cash-flow', label: 'Cash flow', group: 'Financial'),
      ZoomMenuItem(
        id: 'changes-in-equity',
        label: 'Changes in equity',
        group: 'Financial',
      ),
      ZoomMenuItem(
        id: 'transactions',
        label: 'Transaction register',
        group: 'Transactions',
      ),
      ZoomMenuItem(
        id: 'report-receivables',
        label: 'Unpaid and overdue invoices',
        group: 'Receivables',
        page: 'receivables',
      ),
      ZoomMenuItem(
        id: 'receivables-customers',
        label: 'Overdue customers and ageing',
        group: 'Receivables',
      ),
      ZoomMenuItem(
        id: 'receivables-reconciliation',
        label: 'Receivables reconciliation',
        group: 'Receivables',
      ),
      ZoomMenuItem(
        id: 'payables-ageing',
        label: 'Payables ageing',
        group: 'Payables',
        page: 'supplier-statements',
      ),
      ZoomMenuItem(
        id: 'payables-reconciliation',
        label: 'Payables reconciliation',
        group: 'Payables',
      ),
      ZoomMenuItem(
        id: 'report-job-profitability',
        label: 'Job profitability',
        group: 'Management',
        page: 'job-profitability',
      ),
      ZoomMenuItem(
        id: 'all-companies',
        label: 'All companies',
        group: 'Management',
        kind: ZoomEntryKind.window,
        visible: _manyCompanies,
      ),
    ],
  ),
  ZoomModule(
    id: 'settings',
    label: 'Settings',
    icon: Icons.tune,
    items: [
      ZoomMenuItem(id: 'companies', label: 'Companies'),
      ZoomMenuItem(
        id: 'fleet-categories',
        label: 'Asset categories',
        visible: _administers,
      ),
      ZoomMenuItem(
        id: 'fleet-configuration',
        label: 'Fleet configuration',
        visible: _administers,
      ),
      ZoomMenuItem(id: 'business-details', label: 'Branding and documents'),
      ZoomMenuItem(id: 'bank-setup', label: 'Bank setup', visible: _writer),
      ZoomMenuItem(
        id: 'users',
        label: 'Users and permissions',
        kind: ZoomEntryKind.window,
        visible: _administers,
      ),
      ZoomMenuItem(
        id: 'audit-history',
        label: 'Audit history',
        visible: _audit,
      ),
      ZoomMenuItem(
        id: 'authenticator',
        label: 'Authenticator',
        kind: ZoomEntryKind.window,
      ),
      ZoomMenuItem(
        id: 'connection',
        label: 'About and connection',
        kind: ZoomEntryKind.window,
      ),
      ZoomMenuItem(id: 'account-guide', label: 'Account guide'),
      ZoomMenuItem(id: 'design', label: 'Design'),
    ],
  ),
];

List<ZoomModule> modulesFor(ZoomAccess access) => [
  for (final module in zoomModules)
    if (module.itemsFor(access).isNotEmpty) module,
];

/// Finds an entry by its id, or by the page it draws.
///
/// An id always wins. A page id is used when a record or another screen opens
/// that page directly, such as Sales opening Import Hub as `import-centre`.
ZoomLocation? locateEntry(String id) {
  ZoomLocation? byPage;
  for (final module in zoomModules) {
    for (final item in module.items) {
      if (item.id == id) {
        return ZoomLocation(module, item);
      }
      if (byPage == null && item.page == id) {
        byPage = ZoomLocation(module, item);
      }
    }
  }
  return byPage;
}

/// The first entry a member may open in a module.
ZoomMenuItem? firstEntry(ZoomModule module, ZoomAccess access) {
  final items = module.itemsFor(access);
  for (final item in items) {
    if (item.kind == ZoomEntryKind.page) {
      return item;
    }
  }
  return items.isEmpty ? null : items.first;
}
