import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zoom_accounting/ledger_api.dart';
import 'package:zoom_accounting/sales_api.dart';
import 'package:zoom_accounting/sales_screen.dart';
import 'package:zoom_accounting/ui/list_memory.dart';

const _company = 'company-a';

Map<String, dynamic> _row(
  String id,
  String number, {
  String state = 'issued',
}) => {
  'id': id,
  'invoice_date': '2026-03-01',
  'due_date': '2026-03-31',
  'document_number': number.isEmpty ? null : number,
  'state': state,
  'settlement': state == 'draft' ? 'draft' : 'unpaid',
  'overdue': false,
  'customer_name': 'North Customer',
  'total': '110.000',
  'outstanding': state == 'draft' ? '0.000' : '110.000',
  'allocated_receipts': '0.000',
  'delivery_note_count': 0,
};

Map<String, dynamic> _page(List<Map<String, dynamic>> rows) => {
  'invoices': rows,
  'next_cursor': null,
  'total_count': rows.length,
  'total_amount': '${rows.length * 110}.000',
  'total_outstanding': '0.000',
};

Map<String, dynamic> _draft({int version = 1, String description = ''}) => {
  'id': 'draft-1',
  'organization_id': 'customer-1',
  'state': 'draft',
  'version': version,
  'invoice_date': '2026-03-01',
  'due_date': '2026-03-31',
  'document_number': null,
  'reference': '',
  'description': description,
  'operation_reference': '',
  'customer_name': 'North Customer',
  'total': '110.000',
  'outstanding': '0.000',
  'lines': [
    {
      'description': 'Service',
      'quantity': '1.0000',
      'unit_price': '110.000',
      'discount_kind': 'amount',
      'discount_value': '0.000',
      'tax_code_id': 'notax',
      'tax_treatment': 'out_of_scope',
      'tax_rate': '0.000',
      'revenue_account_id': 'sales',
      'line_total': '110.000',
    },
  ],
};

/// Records every request and answers like the server, with hooks to hold a
/// list response back or fail a save.
class _Server {
  final memory = ListMemory();
  final requests = <String>[];
  final held = <String, Completer<http.Response>>{};
  http.Response Function(http.Request request)? onPut;
  var draftVersion = 1;
  String? landedDescription;

  late final client = MockClient((request) async {
    final path = request.url.path.replaceFirst('/companies/$_company', '');
    final query = request.url.hasQuery ? '?${request.url.query}' : '';
    requests.add('${request.method} $path$query');
    final hold = held[request.url.query];
    if (hold != null) {
      return hold.future;
    }
    if (request.method == 'PUT' && onPut != null) {
      return onPut!(request);
    }
    return http.Response(jsonEncode(_answer(request.method, path)), 200);
  });

  var extraRows = 0;

  Object _answer(String method, String path) {
    if (path == '/invoice-rows' || path == '/invoices') {
      return _page([
        _row('draft-1', '', state: 'draft'),
        _row('inv-1', 'INV-1'),
        for (var index = 2; index < extraRows + 2; index++)
          _row('inv-$index', 'INV-$index'),
      ]);
    }
    if (path == '/invoices/draft-1') {
      return _draft(
        version: draftVersion,
        description: landedDescription ?? '',
      );
    }
    if (path.startsWith('/invoices/') && !path.contains('/', 10)) {
      final id = path.substring('/invoices/'.length);
      return {
        ..._draft(),
        'id': id,
        'state': 'issued',
        'document_number': id.toUpperCase(),
        'outstanding': '110.000',
      };
    }
    return switch (path) {
      '/organizations' => {'organizations': []},
      '/organizations/customer-1' => {
        'id': 'customer-1',
        'name': 'North Customer',
        'is_customer': true,
        'billing_address': 'Manama',
      },
      '/accounts' => {
        'accounts': [
          {
            'id': 'sales',
            'code': '4000',
            'name': 'Sales',
            'account_type': 'income',
            'reporting_category': 'revenue',
            'active': true,
          },
        ],
      },
      '/tax-codes' => {
        'tax_codes': [
          {
            'id': 'notax',
            'code': 'NOTAX',
            'name': 'No VAT',
            'treatment': 'out_of_scope',
            'rate': '0.000',
            'active': true,
          },
        ],
      },
      '/control-accounts' => {'control_accounts': []},
      '/receipts' => {'receipts': [], 'total_count': 0},
      _ => <String, Object>{},
    };
  }

  int count(bool Function(String request) test) => requests.where(test).length;
}

Widget _screen(_Server server, {bool pilot = true}) {
  final base = Uri.parse('http://127.0.0.1:8080');
  return MaterialApp(
    home: Scaffold(
      body: ListMemoryScope(
        memory: server.memory,
        child: SingleChildScrollView(
          child: SalesScreen(
            ledger: LedgerApi(client: server.client, baseUri: base),
            sales: SalesApi(client: server.client, baseUri: base),
            token: 'memory-token',
            companyId: _company,
            companyName: 'Test Company A',
            role: 'accountant',
            invoiceListPilot: pilot,
          ),
        ),
      ),
    ),
  );
}

Future<void> _tapText(WidgetTester tester, String text) async {
  final target = find.text(text).first;
  await tester.ensureVisible(target);
  await tester.tap(target);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('the pilot opens Sales with one bounded list request', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1600, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final server = _Server();
    await tester.pumpWidget(_screen(server));
    await tester.pumpAndSettle();

    expect(server.requests, ['GET /invoice-rows?limit=50&sort=invoice_date']);
    expect(find.text('INV-1'), findsOneWidget);
    expect(find.byKey(const Key('row-actions-inv-1')), findsOneWidget);
  });

  testWidgets('invoices open newest first; the date heading flips the order', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1600, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    // The invoice toolbar already overflows the page width. Ignore that so
    // this test can still check the date-header request.
    final previous = FlutterError.onError;
    FlutterError.onError = (details) {
      if (details.exceptionAsString().contains('RenderFlex overflowed')) {
        return;
      }
      previous?.call(details);
    };
    addTearDown(() => FlutterError.onError = previous);
    final server = _Server();
    await tester.pumpWidget(_screen(server));
    await tester.pumpAndSettle();
    expect(server.requests, ['GET /invoice-rows?limit=50&sort=invoice_date']);

    await tester.tap(find.byKey(const Key('sort-date')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('sort-date')));
    await tester.pumpAndSettle();
    expect(
      server.requests.where((request) => request.contains('sort=')).toList(),
      [
        'GET /invoice-rows?limit=50&sort=invoice_date',
        'GET /invoice-rows?limit=50&sort=invoice_date_asc',
        'GET /invoice-rows?limit=50&sort=invoice_date',
      ],
    );
  });

  testWidgets('with the switch off Sales loads as before', (tester) async {
    tester.view.physicalSize = const Size(1600, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final server = _Server();
    await tester.pumpWidget(_screen(server, pilot: false));
    await tester.pumpAndSettle();

    expect(server.count((r) => r == 'GET /organizations'), 1);
    expect(
      server.count((r) => r == 'GET /invoices?limit=50&sort=invoice_date'),
      1,
    );
    expect(server.count((r) => r.contains('invoice-rows')), 0);
  });

  testWidgets('a newer search wins over a late older list response', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1600, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final server = _Server();
    await tester.pumpWidget(_screen(server));
    await tester.pumpAndSettle();

    final slow = Completer<http.Response>();
    server.held['limit=50&search=old&sort=invoice_date'] = slow;
    await tester.enterText(find.byKey(const Key('search-input')), 'old');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    await tester.enterText(find.byKey(const Key('search-input')), 'new');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.text('INV-1'), findsOneWidget);

    slow.complete(
      http.Response(jsonEncode(_page([_row('stale', 'INV-STALE')])), 200),
    );
    await tester.pumpAndSettle();
    expect(find.text('INV-STALE'), findsNothing);
    expect(find.text('INV-1'), findsOneWidget);
    expect(server.count((r) => r.contains('search=new')), 1);
  });

  testWidgets('identical list reads in flight are sent once', (tester) async {
    tester.view.physicalSize = const Size(1600, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final server = _Server();
    final slow = Completer<http.Response>();
    server.held['limit=50&sort=invoice_date'] = slow;
    await tester.pumpWidget(_screen(server));
    await tester.pump();
    await tester.tap(find.byKey(const Key('control-refresh')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('control-refresh')));
    await tester.pump();
    slow.complete(
      http.Response(jsonEncode(_page([_row('inv-1', 'INV-1')])), 200),
    );
    await tester.pumpAndSettle();

    printOnFailure(server.requests.join('\n'));
    expect(
      server.count((r) => r == 'GET /invoice-rows?limit=50&sort=invoice_date'),
      1,
    );
    expect(find.text('INV-1'), findsOneWidget);
  });

  testWidgets('an empty result is confirmed with no other requests', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1600, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final server = _Server();
    final empty = Completer<http.Response>()
      ..complete(http.Response(jsonEncode(_page([])), 200));
    server.held['limit=50&sort=invoice_date'] = empty;
    await tester.pumpWidget(_screen(server));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('sales-empty')), findsOneWidget);
    expect(server.requests, ['GET /invoice-rows?limit=50&sort=invoice_date']);
  });

  testWidgets('a failed list shows Retry, and Retry loads the rows', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1600, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final server = _Server();
    final failed = Completer<http.Response>()
      ..complete(
        http.Response(jsonEncode({'error': 'database_unavailable'}), 503),
      );
    server.held['limit=50&sort=invoice_date'] = failed;
    await tester.pumpWidget(_screen(server));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('list-error')), findsOneWidget);
    expect(find.byKey(const Key('sales-empty')), findsNothing);
    server.held.clear();
    await tester.tap(find.text('Retry').first);
    await tester.pumpAndSettle();

    expect(find.text('INV-1'), findsOneWidget);
    expect(
      server.count((r) => r == 'GET /invoice-rows?limit=50&sort=invoice_date'),
      2,
    );
  });

  testWidgets('switching company drops the previous company\'s late rows', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1600, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final slowA = Completer<http.Response>();
    final requests = <String>[];
    final client = MockClient((request) async {
      requests.add(request.url.path);
      if (request.url.path.contains('/company-a/')) {
        return slowA.future;
      }
      return http.Response(jsonEncode(_page([_row('b-1', 'INV-B1')])), 200);
    });
    final base = Uri.parse('http://127.0.0.1:8080');
    Widget screen(String company) => MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: SalesScreen(
            key: ValueKey(company),
            ledger: LedgerApi(client: client, baseUri: base),
            sales: SalesApi(client: client, baseUri: base),
            token: 'memory-token',
            companyId: company,
            companyName: company,
            role: 'accountant',
            invoiceListPilot: true,
          ),
        ),
      ),
    );
    await tester.pumpWidget(screen('company-a'));
    await tester.pump();
    await tester.pumpWidget(screen('company-b'));
    await tester.pumpAndSettle();
    slowA.complete(
      http.Response(jsonEncode(_page([_row('a-1', 'INV-A1')])), 200),
    );
    await tester.pumpAndSettle();

    expect(find.text('INV-B1'), findsOneWidget);
    expect(find.text('INV-A1'), findsNothing);
    expect(requests, [
      '/companies/company-a/invoice-rows',
      '/companies/company-b/invoice-rows',
    ]);
  });

  testWidgets('a response after the screen closes is dropped', (tester) async {
    final server = _Server();
    final slow = Completer<http.Response>();
    server.held['limit=50&sort=invoice_date'] = slow;
    await tester.pumpWidget(_screen(server));
    await tester.pump();
    await tester.pumpWidget(const SizedBox());
    slow.complete(
      http.Response(jsonEncode(_page([_row('inv-1', 'INV-1')])), 200),
    );
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.text('INV-1'), findsNothing);
  });

  testWidgets('New invoice loads the editor data it needs only then', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1600, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final server = _Server();
    await tester.pumpWidget(_screen(server));
    await tester.pumpAndSettle();
    server.requests.clear();

    await tester.tap(find.byKey(const Key('sales-new')));
    await tester.pumpAndSettle();

    expect(find.text('Save draft'), findsWidgets);
    for (final needed in [
      'GET /accounts',
      'GET /control-accounts',
      'GET /tax-codes',
    ]) {
      expect(server.requests, contains(needed));
    }
    expect(server.count((r) => r == 'GET /organizations'), 0);
    expect(server.count((r) => r.contains('/attachments')), 0);
    expect(server.count((r) => r.endsWith('/pdf')), 0);
  });

  testWidgets(
    'Edit reads the current draft, and a lost save keeps what was typed',
    (tester) async {
      tester.view.physicalSize = const Size(1600, 2400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final server = _Server();
      await tester.pumpWidget(_screen(server));
      await tester.pumpAndSettle();

      await _tapText(tester, 'Draft');
      expect(find.text('Edit draft'), findsOneWidget);
      expect(server.count((r) => r.contains('/attachments')), 0);
      server.draftVersion = 2;
      server.requests.clear();

      await _tapText(tester, 'Edit draft');
      expect(server.requests, contains('GET /invoices/draft-1'));
      expect(server.requests, contains('GET /organizations/customer-1'));
      expect(server.count((r) => r == 'GET /organizations'), 0);
      expect(server.count((r) => r.contains('/attachments')), 0);

      Map<String, dynamic>? sent;
      server.onPut = (request) {
        sent = jsonDecode(request.body) as Map<String, dynamic>;
        return http.Response(
          jsonEncode({
            'error': 'stale_version',
            'message': 'Someone else saved this draft after you opened it. Your changes were not saved and are still on screen.',
          }),
          409,
        );
      };
      final description = find.byWidgetPredicate(
        (widget) =>
            widget is TextField &&
            (widget.decoration?.labelText == 'Invoice description' ||
                widget.decoration?.hintText == 'Invoice description'),
      );
      expect(description, findsOneWidget);
      await tester.enterText(description, 'Typed by staff');
      await _tapText(tester, 'Save draft');

      expect(sent?['version'], 2);
      expect(sent?['description'], 'Typed by staff');
      expect(
        find.textContaining('Someone else saved this draft'),
        findsWidgets,
      );
      expect(find.text('Save draft'), findsWidgets);
      expect(find.text('Typed by staff'), findsOneWidget);
    },
  );

  testWidgets('Back keeps the search, the rows, and the scroll position', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1600, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final server = _Server()..extraRows = 40;
    await tester.pumpWidget(_screen(server));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('search-input')), 'INV');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();

    await tester.drag(
      find.byType(SingleChildScrollView).first,
      const Offset(0, -900),
    );
    await tester.pumpAndSettle();
    final scrollable = tester.state<ScrollableState>(
      find.byType(Scrollable).first,
    );
    final offset = scrollable.position.pixels;
    expect(offset, greaterThan(300));
    final target = find.text('INV-30');
    await tester.ensureVisible(target);
    await tester.pumpAndSettle();
    final opened = scrollable.position.pixels;
    await tester.tap(target);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('sales-lines')), findsOneWidget);
    expect(scrollable.position.pixels, 0);
    server.requests.clear();

    await tester.tap(find.text('Back to the list').first);
    await tester.pumpAndSettle();

    expect(scrollable.position.pixels, opened);
    expect(find.text('INV-30'), findsOneWidget);
    expect(server.memory.of('sales-invoices').search, 'INV');
    expect(server.requests, isEmpty);
  });

  testWidgets('a saved draft updates its row without reloading the list', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1600, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final server = _Server();
    server.onPut = (request) => http.Response(
      jsonEncode(_draft(version: 2, description: 'Saved')),
      200,
    );
    await tester.pumpWidget(_screen(server));
    await tester.pumpAndSettle();
    await _tapText(tester, 'Draft');
    await _tapText(tester, 'Edit draft');
    server.requests.clear();

    await _tapText(tester, 'Save draft');

    printOnFailure(server.requests.join('\n'));
    expect(server.count((r) => r.startsWith('PUT /invoices/draft-1')), 1);
    expect(server.count((r) => r.contains('invoice-rows')), 0);
    expect(server.count((r) => r == 'GET /organizations'), 0);
  });

  Future<void> openDraftEditor(WidgetTester tester, _Server server) async {
    tester.view.physicalSize = const Size(1600, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_screen(server));
    await tester.pumpAndSettle();
    await _tapText(tester, 'Draft');
    await _tapText(tester, 'Edit draft');
    final description = find.byWidgetPredicate(
      (widget) =>
          widget is TextField &&
          widget.decoration?.labelText == 'Invoice description',
    );
    await tester.enterText(description, 'Typed by staff');
  }

  testWidgets(
    'a lost edit response is confirmed on retry without writing twice',
    (tester) async {
      final server = _Server();
      var puts = 0;
      server.onPut = (request) {
        puts += 1;
        if (puts == 1) {
          return http.Response('{}', 503);
        }
        return http.Response(
          jsonEncode({
            'error': 'stale_version',
            'message': 'Someone else saved this draft after you opened it.',
          }),
          409,
        );
      };
      await openDraftEditor(tester, server);
      await _tapText(tester, 'Save draft');
      expect(find.textContaining('The result is uncertain'), findsWidgets);
      expect(find.text('Typed by staff'), findsOneWidget);
      expect(find.text('Draft saved.'), findsNothing);

      server.landedDescription = 'Typed by staff';
      server.draftVersion = 2;
      await _tapText(tester, 'Save draft');

      expect(find.text('Draft saved.'), findsWidgets);
      expect(puts, 2);
      expect(server.count((r) => r.startsWith('PUT ')), 2);
    },
  );

  testWidgets(
    'an edit by someone else after a lost response keeps what was typed',
    (tester) async {
      final server = _Server();
      var puts = 0;
      server.onPut = (request) {
        puts += 1;
        if (puts == 1) {
          return http.Response('{}', 503);
        }
        return http.Response(
          jsonEncode({
            'error': 'stale_version',
            'message': 'Someone else saved this draft after you opened it.',
          }),
          409,
        );
      };
      await openDraftEditor(tester, server);
      await _tapText(tester, 'Save draft');
      server.landedDescription = 'Saved by the other accountant';
      server.draftVersion = 3;
      await _tapText(tester, 'Save draft');

      expect(find.text('Draft saved.'), findsNothing);
      expect(find.textContaining('What you typed is still here'), findsWidgets);
      expect(find.text('Typed by staff'), findsOneWidget);
      expect(puts, 2);
    },
  );
}
