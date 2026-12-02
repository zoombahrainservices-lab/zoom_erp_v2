import 'package:flutter_test/flutter_test.dart';
import 'package:zoom_accounting/shell/zoom_navigation.dart';
import 'package:zoom_accounting/workspace.dart';

void main() {
  const viewer = ZoomAccess(role: 'viewer', allVerticals: false);
  const admin = ZoomAccess(
    role: 'company_administrator',
    allVerticals: true,
    administers: true,
    multipleCompanies: true,
  );

  test('the workspace draws every page entry', () {
    for (final module in zoomModules) {
      for (final item in module.items) {
        if (item.kind == ZoomEntryKind.page) {
          expect(workspacePageIds, contains(item.pageId), reason: item.id);
        }
      }
    }
  });

  test('every entry id is unique', () {
    final ids = [
      for (final module in zoomModules)
        for (final item in module.items) item.id,
    ];
    expect(ids.toSet().length, ids.length);
  });

  test('modules follow the agreed order and leave out inventory', () {
    expect(
      [for (final module in zoomModules) module.label],
      [
        'Overview',
        'Sales',
        'Purchases',
        'Projects',
        'Parties',
        'Contacts',
        'Banking',
        'Accounting',
        'Import Hub',
        'Documents',
        'Assets & Fleet',
        'Operations',
        'Reports',
        'Settings',
      ],
    );
  });

  test('restricted entries follow the member role', () {
    List<String> settings(ZoomAccess access) => [
      for (final item
          in zoomModules
              .singleWhere((module) => module.id == 'settings')
              .itemsFor(access))
        item.id,
    ];
    expect(settings(viewer), isNot(contains('users')));
    final documents = zoomModules.singleWhere((module) => module.id == 'documents');
    expect(
      documents.itemsFor(viewer).map((item) => item.id),
      ['staff', 'fleet-vehicles', 'document-reminders'],
    );
    expect(
      documents.itemsFor(admin).map((item) => item.id),
      ['documents', 'staff', 'fleet-vehicles', 'document-reminders'],
    );
    const accountant = ZoomAccess(role: 'accountant', allVerticals: true);
    expect(
      documents.itemsFor(accountant).map((item) => item.id),
      contains('documents'),
    );
    expect(settings(admin), contains('fleet-configuration'));
    expect(settings(viewer), isNot(contains('fleet-configuration')));
    expect(settings(viewer), isNot(contains('audit-history')));
    expect(settings(viewer), isNot(contains('bank-setup')));
    expect(settings(admin), containsAll(['users', 'audit-history']));
    final reports = zoomModules.singleWhere((module) => module.id == 'reports');
    expect(
      reports.itemsFor(viewer).map((item) => item.id),
      isNot(contains('all-companies')),
    );
  });

  test('breadcrumbs include the report group', () {
    expect(locateEntry('trial-balance')!.breadcrumbs, [
      'Reports',
      'Financial',
      'Trial balance',
    ]);
    expect(locateEntry('invoices')!.breadcrumbs, [
      'Sales',
      'Sales Invoices',
    ]);
  });

  test('staff and vehicles open from Documents', () {
    expect(zoomModules.map((module) => module.id), isNot(contains('people')));
    expect(zoomModules.map((module) => module.id), isNot(contains('fleet')));
    expect(locateEntry('staff')!.breadcrumbs, ['Documents', 'Staff']);
    expect(locateEntry('fleet-vehicles')!.breadcrumbs, [
      'Documents',
      'Vehicles',
    ]);
    expect(locateEntry('documents')!.breadcrumbs, [
      'Documents',
      'Company Documents',
    ]);
    expect(locateEntry('fleet-overview')!.breadcrumbs, [
      'Assets & Fleet',
      'Overview',
    ]);
    expect(locateEntry('fleet-configuration')!.breadcrumbs, [
      'Settings',
      'Fleet configuration',
    ]);
  });

  test('shared pages resolve to one page id', () {
    expect(
      locateEntry('report-job-profitability')!.item.pageId,
      'job-profitability',
    );
    expect(locateEntry('journal-items')!.item.pageId, 'general-ledger');
    expect(locateEntry('import-centre')!.item.id, 'import-hub');
    expect(locateEntry('import-centre')!.item.pageId, 'import-centre');
    expect(locateEntry('receipts')!.item.id, 'receipts');
    expect(locateEntry('general-ledger')!.item.id, 'general-ledger');
  });
}
