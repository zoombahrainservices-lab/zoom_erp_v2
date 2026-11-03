import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zoom_accounting/auth_api.dart';
import 'package:zoom_accounting/connection_api.dart';
import 'package:zoom_accounting/main.dart';

void main() {
  testWidgets('signs in and shows only the authorized company', (tester) async {
    final api = _authApi((request) async {
      if (request.url.path == '/login') {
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
      if (request.url.path == '/companies') {
        return http.Response(
          jsonEncode({
            'companies': [
              {
                'id': 'company-a',
                'name': 'Test Company A',
                'role': 'accountant',
              },
            ],
          }),
          200,
        );
      }
      if (request.url.path == '/companies/company-a') {
        return http.Response(
          jsonEncode({
            'id': 'company-a',
            'name': 'Test Company A',
            'role': 'accountant',
          }),
          200,
        );
      }
      return http.Response('{"error":"not_found"}', 404);
    });

    await tester.pumpWidget(_app(api));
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

    expect(find.text('Test Company A'), findsOneWidget);
    expect(find.text('Test Company B'), findsNothing);

    await tester.tap(find.byKey(const Key('company-company-a')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('company-name')), findsOneWidget);
    expect(find.text('Accountant'), findsOneWidget);
  });

  testWidgets('shows a generic failure for rejected credentials', (
    tester,
  ) async {
    final api = _authApi(
      (request) async => http.Response('{"error":"invalid_credentials"}', 401),
    );
    await tester.pumpWidget(_app(api));
    await tester.enterText(
      find.byKey(const Key('login-username')),
      'test.user.a',
    );
    await tester.enterText(
      find.byKey(const Key('login-password')),
      'wrong-password',
    );
    await tester.tap(find.byKey(const Key('login-submit')));
    await tester.pumpAndSettle();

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
      if (request.url.path == '/login') {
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
      return http.Response(
        jsonEncode({
          'companies': [
            {'id': 'company-a', 'name': 'Test Company A', 'role': 'viewer'},
          ],
        }),
        200,
      );
    });

    await tester.pumpWidget(_app(api));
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
    expect(find.text('Test Company A'), findsOneWidget);

    await tester.tap(find.byKey(const Key('sign-out')));
    await tester.pumpAndSettle();

    expect(loggedOut, isTrue);
    expect(find.byKey(const Key('login-submit')), findsOneWidget);
    expect(find.text('Test Company A'), findsNothing);
  });

  testWidgets('an expired session clears the selected company', (tester) async {
    final api = _authApi((request) async {
      if (request.url.path == '/login') {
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
      if (request.url.path == '/companies') {
        return http.Response(
          jsonEncode({
            'companies': [
              {'id': 'company-a', 'name': 'Test Company A', 'role': 'viewer'},
            ],
          }),
          200,
        );
      }
      return http.Response('{"error":"authentication_required"}', 401);
    });

    await tester.pumpWidget(_app(api));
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
    await tester.tap(find.byKey(const Key('company-company-a')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('login-submit')), findsOneWidget);
    expect(find.text('Sign in again.'), findsOneWidget);
    expect(find.text('Test Company A'), findsNothing);
  });
}

Widget _app(AuthApi authApi) {
  return ZoomAccountingApp(
    connectionApi: ConnectionApi(
      client: MockClient(
        (request) async => http.Response('{"status":"ok"}', 200),
      ),
      baseUri: Uri.parse('http://127.0.0.1:8080'),
    ),
    authApi: authApi,
  );
}

AuthApi _authApi(MockClientHandler handler) {
  return AuthApi(
    client: MockClient(handler),
    baseUri: Uri.parse('http://127.0.0.1:8080'),
  );
}
