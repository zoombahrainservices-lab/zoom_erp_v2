import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'ledger_api.dart';

/// Administration and the group overview. Every change is checked by the
/// service against the signed-in user's own authority.
class AdminApi {
  AdminApi({
    required this.client,
    required this.baseUri,
    this.timeout = const Duration(seconds: 10),
  });

  final http.Client client;
  final Uri baseUri;
  final Duration timeout;

  Future<Map<String, dynamic>> context(String token) =>
      _call('GET', 'admin/context', token);

  Future<Map<String, dynamic>> overview(String token) =>
      _call('GET', 'group-overview', token);

  Future<Map<String, dynamic>> members(String token, String companyId) =>
      _call('GET', 'admin/companies/$companyId/members', token);

  Future<List<Map<String, dynamic>>> verticals(
    String token,
    String companyId,
  ) async {
    final json = await _call(
      'GET',
      'admin/companies/$companyId/verticals',
      token,
    );
    final rows = json['verticals'];
    if (rows is! List<dynamic>) {
      throw const LedgerException('The vertical list was incomplete.');
    }
    return rows.cast<Map<String, dynamic>>();
  }

  Future<void> setMembership(
    String token,
    String companyId, {
    required String username,
    required String role,
    required bool allVerticals,
    required List<String> verticalIds,
  }) => _call(
    'PUT',
    'admin/companies/$companyId/members',
    token,
    body: {
      'username': username,
      'role': role,
      'all_verticals': allVerticals,
      'vertical_ids': verticalIds,
    },
  );

  Future<void> revokeMembership(
    String token,
    String companyId,
    String userId,
  ) => _call('DELETE', 'admin/companies/$companyId/members/$userId', token);

  Future<void> createVertical(
    String token,
    String companyId,
    String code,
    String name,
  ) => _call(
    'POST',
    'admin/companies/$companyId/verticals',
    token,
    body: {'code': code, 'name': name},
  );

  Future<void> updateVertical(
    String token,
    String companyId,
    String verticalId, {
    required String name,
    required bool active,
  }) => _call(
    'PUT',
    'admin/companies/$companyId/verticals/$verticalId',
    token,
    body: {'name': name, 'active': active},
  );

  Future<void> createUser(String token, String username, String password) =>
      _call(
        'POST',
        'admin/users',
        token,
        body: {'username': username, 'password': password},
      );

  Future<void> createGroup(String token, String name) =>
      _call('POST', 'admin/groups', token, body: {'name': name});

  Future<void> linkCompany(String token, String groupId, String companyId) =>
      _call(
        'POST',
        'admin/groups/$groupId/companies',
        token,
        body: {'company_id': companyId},
      );

  Future<void> setGroupAdministrator(
    String token,
    String groupId,
    String username, {
    required bool grant,
  }) => _call(
    'PUT',
    'admin/groups/$groupId/administrators',
    token,
    body: {'username': username, 'grant': grant},
  );

  Future<void> createCompany(String token, String name, String? groupId) =>
      _call(
        'POST',
        'admin/companies',
        token,
        body: {'name': name, 'business_group_id': groupId},
      );

  Future<Map<String, dynamic>> _call(
    String method,
    String path,
    String token, {
    Map<String, Object?>? body,
  }) async {
    final request = http.Request(method, baseUri.resolve(path));
    request.headers['authorization'] = 'Bearer $token';
    if (body != null) {
      request.headers['content-type'] = 'application/json';
      request.body = jsonEncode(body);
    }
    final http.Response response;
    try {
      response = await http.Response.fromStream(
        await client.send(request).timeout(timeout),
      );
    } on TimeoutException {
      throw LedgerException(
        writeOutcome(body != null),
        uncertain: body != null,
      );
    } on http.ClientException {
      throw const LedgerException('The accounting server is not reachable.');
    }
    if (response.statusCode == 401) {
      throw const LedgerException('Sign in again.', statusCode: 401);
    }
    Object? decoded;
    try {
      decoded = response.body.isEmpty ? null : jsonDecode(response.body);
    } on FormatException {
      decoded = null;
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final message = decoded is Map<String, dynamic>
          ? decoded['message']
          : null;
      throw LedgerException(
        message is String && message.isNotEmpty
            ? message
            : response.statusCode == 404
            ? 'That user, company, or group was not found.'
            : 'The request was not accepted.',
        statusCode: response.statusCode,
      );
    }
    return decoded is Map<String, dynamic> ? decoded : {};
  }
}

String writeOutcome(bool write) => write
    ? 'The result is uncertain. Check the change before retrying.'
    : 'The accounting server did not respond in time.';
