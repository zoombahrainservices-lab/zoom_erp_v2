import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zoom_accounting/auth_api.dart';
import 'package:zoom_accounting/connection_api.dart';
import 'package:zoom_accounting/main.dart';
import 'package:zoom_accounting/session_store.dart';
import 'package:zoom_accounting/work_context.dart';

const _north = {
  'id': 'vertical-north',
  'code': 'NORTH',
  'name': 'North trading',
  'active': true,
};
const _south = {
  'id': 'vertical-south',
  'code': 'SOUTH',
  'name': 'South trading',
  'active': true,
};

void main() {
  testWidgets('a single company opens directly in the granted vertical', (
    tester,
  ) async {
    final requests = <Uri>[];
    final api = _authApi((request) async {
      requests.add(request.url);
      return _routes(
        request,
        [_company('company-a', 'Test Company A', 'accountant')],
        verticals: [_north],
      );
    });

    await _signIn(tester, api);

    expect(
      tester.widget<Text>(find.byKey(const Key('company-name'))).data,
      'Test Company A',
    );
    expect(find.text('Accountant'), findsOneWidget);
    expect(find.text('North trading (NORTH)'), findsOneWidget);
    expect(
      find.textContaining('not complete company statements'),
      findsOneWidget,
    );
    final scoped = _records(requests, 'company-a');
    expect(scoped, isNotEmpty);
    expect(
      scoped.every(
        (uri) => uri.queryParameters['vertical'] == 'vertical-north',
      ),
      isTrue,
    );
  });

  testWidgets('a member without a vertical cannot open the company', (
    tester,
  ) async {
    final api = _authApi(
      (request) async => _routes(request, [
        _company('company-a', 'Test Company A', 'accountant'),
      ], verticals: const []),
    );

    await _signIn(tester, api);

    expect(find.byKey(const Key('company-name')), findsNothing);
    expect(find.byKey(const Key('company-error')), findsOneWidget);
  });

  testWidgets('switching vertical changes the scope of every request', (
    tester,
  ) async {
    final requests = <Uri>[];
    final api = _authApi((request) async {
      requests.add(request.url);
      return _routes(
        request,
        [
          _company(
            'company-a',
            'Test Company A',
            'company_administrator',
            all: true,
          ),
          _company('company-b', 'Test Company B', 'viewer'),
        ],
        verticals: [_north, _south],
        all: true,
      );
    });

    await _signIn(tester, api);
    expect(find.text('Test Company A'), findsOneWidget);
    expect(find.text('Test Company B'), findsOneWidget);
    await tester.tap(find.byKey(const Key('company-company-a')));
    await tester.pumpAndSettle();

    expect(find.text('Whole company'), findsOneWidget);
    expect(find.textContaining('Complete company books'), findsOneWidget);
    expect(_records(requests, 'company-a'), isNotEmpty);
    expect(
      _records(
        requests,
        'company-a',
      ).every((uri) => !uri.queryParameters.containsKey('vertical')),
      isTrue,
    );

    requests.clear();
    await tester.tap(find.byKey(const Key('vertical-selector')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('vertical-option-vertical-south')));
    await tester.pumpAndSettle();

    expect(find.text('South trading (SOUTH)'), findsOneWidget);
    final scoped = _records(requests, 'company-a');
    expect(scoped, isNotEmpty);
    expect(
      scoped.every(
        (uri) => uri.queryParameters['vertical'] == 'vertical-south',
      ),
      isTrue,
    );
  });

  testWidgets('a remembered vertical that is no longer granted is ignored', (
    tester,
  ) async {
    final preferences = MemoryContextPreferences();
    await preferences.write(
      'test.user.a',
      const ContextChoice(companyId: 'company-a', scopeKey: 'vertical-south'),
    );
    final api = _authApi(
      (request) async => _routes(
        request,
        [_company('company-a', 'Test Company A', 'accountant')],
        verticals: [_north],
      ),
    );

    await _signIn(tester, api, preferences: preferences);

    expect(find.text('North trading (NORTH)'), findsOneWidget);
    expect(find.text('South trading (SOUTH)'), findsNothing);
    final saved = await preferences.read('test.user.a');
    expect(saved?.scopeKey, 'vertical-north');
  });

  testWidgets('shows a generic failure for rejected credentials', (
    tester,
  ) async {
    final api = _authApi(
      (request) async => http.Response('{"error":"invalid_credentials"}', 401),
    );
    await _signIn(tester, api);

    expect(find.byKey(const Key('login-error')), findsOneWidget);
    expect(find.text('Companies'), findsNothing);
  });

  testWidgets('sign out clears the company and returns to login', (
    tester,
  ) async {
    var loggedOut = false;
    final api = _authApi((request) async {
      if (request.url.path == '/logout') {
        loggedOut = true;
        return http.Response('', 204);
      }
      return _routes(
        request,
        [
          _company('company-a', 'Test Company A', 'viewer'),
          _company('company-b', 'Test Company B', 'viewer'),
        ],
        verticals: [_north],
      );
    });

    await _signIn(tester, api);
    expect(find.text('Test Company A'), findsOneWidget);

    await tester.tap(find.byKey(const Key('sign-out')));
    await tester.pumpAndSettle();

    expect(loggedOut, isTrue);
    expect(find.byKey(const Key('login-submit')), findsOneWidget);
    expect(find.text('Test Company A'), findsNothing);
  });

  testWidgets('a reload keeps the signed-in company', (tester) async {
    final sessions = MemorySessionStore()
      ..write(
        const BrowserSession(
          server: 'http://127.0.0.1:8080',
          username: 'test.user.a',
          token: 'memory-token',
        ),
      );
    final api = _authApi(
      (request) async => _routes(
        request,
        [_company('company-a', 'Test Company A', 'accountant')],
        verticals: [_north],
      ),
    );

    await tester.pumpWidget(_app(api, null, sessions: sessions));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('login-submit')), findsNothing);
    expect(
      tester.widget<Text>(find.byKey(const Key('company-name'))).data,
      'Test Company A',
    );
    expect(sessions.session?.token, 'memory-token');
  });

  testWidgets('sign out forgets the session a reload would use', (
    tester,
  ) async {
    final sessions = MemorySessionStore();
    final api = _authApi((request) async {
      if (request.url.path == '/logout') {
        return http.Response('', 204);
      }
      return _routes(
        request,
        [
          _company('company-a', 'Test Company A', 'viewer'),
          _company('company-b', 'Test Company B', 'viewer'),
        ],
        verticals: [_north],
      );
    });

    await _signIn(tester, api, sessions: sessions);
    expect(sessions.session?.username, 'test.user.a');

    await tester.tap(find.byKey(const Key('sign-out')));
    await tester.pumpAndSettle();

    expect(sessions.session, isNull);
    expect(find.byKey(const Key('login-submit')), findsOneWidget);
  });

  testWidgets('an expired saved session returns to sign in', (tester) async {
    final sessions = MemorySessionStore()
      ..write(
        const BrowserSession(
          server: 'http://127.0.0.1:8080',
          username: 'test.user.a',
          token: 'expired-token',
        ),
      );
    final api = _authApi(
      (request) async =>
          http.Response('{"error":"authentication_required"}', 401),
    );

    await tester.pumpWidget(_app(api, null, sessions: sessions));
    await tester.pumpAndSettle();

    expect(sessions.session, isNull);
    expect(find.byKey(const Key('login-submit')), findsOneWidget);
  });

  testWidgets('a session for another server is not restored', (tester) async {
    final sessions = MemorySessionStore()
      ..write(
        const BrowserSession(
          server: 'http://other.example',
          username: 'test.user.a',
          token: 'memory-token',
        ),
      );
    var companiesCalled = false;
    final api = _authApi((request) async {
      if (request.url.path == '/companies') {
        companiesCalled = true;
      }
      return _routes(
        request,
        [_company('company-a', 'Test Company A', 'accountant')],
        verticals: [_north],
      );
    });

    await tester.pumpWidget(_app(api, null, sessions: sessions));
    await tester.pumpAndSettle();

    expect(companiesCalled, isFalse);
    expect(sessions.session, isNull);
    expect(find.byKey(const Key('login-submit')), findsOneWidget);
  });

  testWidgets('an expired session clears the selected company', (tester) async {
    final api = _authApi((request) async {
      if (request.url.path == '/login' || request.url.path == '/companies') {
        return _routes(
          request,
          [
            _company('company-a', 'Test Company A', 'viewer'),
            _company('company-b', 'Test Company B', 'viewer'),
          ],
          verticals: [_north],
        );
      }
      return http.Response('{"error":"authentication_required"}', 401);
    });

    await _signIn(tester, api);
    await tester.tap(find.byKey(const Key('company-company-a')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('login-submit')), findsOneWidget);
    expect(find.text('Sign in again.'), findsOneWidget);
    expect(find.text('Test Company A'), findsNothing);
  });

  testWidgets('a phone window opens sections from the menu', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final api = _authApi((request) async {
      return _routes(
        request,
        [_company('company-a', 'Test Company A', 'accountant')],
        verticals: [_north],
      );
    });

    await _signIn(tester, api);

    expect(find.byIcon(Icons.menu), findsOneWidget);
    expect(find.byType(NavigationRail), findsNothing);
    await tester.tap(find.byIcon(Icons.menu));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ExpansionTile, 'Sales'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('drawer-invoices')));
    await tester.pumpAndSettle();

    expect(find.text('Sales Invoices'), findsWidgets);
    expect(find.byKey(const Key('module-rail')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  test('scope options never offer complete books without every vertical', () {
    const north = BusinessVertical(id: 'n', code: 'N', name: 'North');
    final limited = scopeOptions(
      const VerticalAccess(allVerticals: false, verticals: [north]),
    );
    expect(limited.map((scope) => scope.key), ['n']);
    final full = scopeOptions(
      const VerticalAccess(allVerticals: true, verticals: [north]),
    );
    expect(full.map((scope) => scope.key), ['company', 'n', 'unassigned']);
    expect(pickScope(full, 'missing')?.key, 'company');
    expect(pickScope(limited, null)?.key, 'n');
    expect(pickScope(const [], null), isNull);
  });
}

/// Requests for the company's records, excluding the access checks.
List<Uri> _records(List<Uri> requests, String companyId) => [
  for (final uri in requests)
    if (uri.path.startsWith('/companies/$companyId/') &&
        !uri.path.endsWith('/verticals'))
      uri,
];

Map<String, Object?> _company(
  String id,
  String name,
  String role, {
  bool all = false,
}) => {
  'id': id,
  'name': name,
  'role': role,
  'all_verticals': all,
  'vertical_count': all ? 0 : 1,
};

http.Response _routes(
  http.Request request,
  List<Map<String, Object?>> companies, {
  required List<Map<String, Object?>> verticals,
  bool all = false,
}) {
  final path = request.url.path;
  if (path == '/login') {
    return http.Response(
      jsonEncode({
        'token': 'memory-token',
        'user': {
          'id': 'user-a',
          'username': 'test.user.a',
          'platform_administrator': false,
        },
      }),
      200,
    );
  }
  if (path == '/companies') {
    return http.Response(jsonEncode({'companies': companies}), 200);
  }
  for (final company in companies) {
    if (path == '/companies/${company['id']}') {
      return http.Response(jsonEncode(company), 200);
    }
    if (path == '/companies/${company['id']}/verticals') {
      return http.Response(
        jsonEncode({
          'role': company['role'],
          'all_verticals': all,
          'unassigned_visible': all,
          'verticals': verticals,
        }),
        200,
      );
    }
  }
  if (path == '/admin/context') {
    return http.Response(
      jsonEncode({
        'platform_administrator': false,
        'groups': <Object>[],
        'companies': <Object>[],
      }),
      200,
    );
  }
  return http.Response('{"error":"not_found"}', 404);
}

Future<void> _signIn(
  WidgetTester tester,
  AuthApi api, {
  ContextPreferences? preferences,
  SessionStore? sessions,
}) async {
  await tester.pumpWidget(_app(api, preferences, sessions: sessions));
  expect(find.byKey(const Key('login-submit')), findsOneWidget);
  await tester.enterText(
    find.byKey(const Key('login-username')),
    'test.user.a',
  );
  await tester.enterText(
    find.byKey(const Key('login-password')),
    'Test-User-A-pass-1',
  );
  await tester.tap(find.byKey(const Key('login-submit')));
  await tester.pumpAndSettle();
}

Widget _app(
  AuthApi authApi,
  ContextPreferences? preferences, {
  SessionStore? sessions,
}) {
  return ZoomAccountingApp(
    connectionApi: ConnectionApi(
      client: MockClient(
        (request) async => http.Response('{"status":"ok"}', 200),
      ),
      baseUri: Uri.parse('http://127.0.0.1:8080'),
    ),
    authApi: authApi,
    preferences: preferences,
    sessions: sessions,
  );
}

AuthApi _authApi(MockClientHandler handler) {
  return AuthApi(
    client: MockClient(handler),
    baseUri: Uri.parse('http://127.0.0.1:8080'),
  );
}
