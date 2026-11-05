import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

enum AuthFailure {
  invalidCredentials,
  unauthenticated,
  unavailable,
  timedOut,
  notFound,
  invalid,
}

class AuthException implements Exception {
  const AuthException(this.failure, this.message);

  final AuthFailure failure;
  final String message;
}

class SignedInUser {
  const SignedInUser({
    required this.token,
    required this.username,
    required this.platformAdministrator,
  });

  final String token;
  final String username;
  final bool platformAdministrator;
}

class CompanyAccess {
  const CompanyAccess({
    required this.id,
    required this.name,
    required this.role,
    this.allVerticals = false,
    this.verticalCount = 0,
    this.businessGroupName,
  });

  final String id;
  final String name;
  final String role;
  final bool allVerticals;
  final int verticalCount;
  final String? businessGroupName;

  String get accessLabel {
    if (allVerticals) {
      return 'All verticals';
    }
    return verticalCount == 1 ? '1 vertical' : '$verticalCount verticals';
  }

  String get roleLabel {
    switch (role) {
      case 'company_administrator':
        return 'Company Administrator';
      case 'accountant':
        return 'Accountant';
      case 'viewer':
        return 'Viewer';
      default:
        return 'Unknown role';
    }
  }
}

class BusinessVertical {
  const BusinessVertical({
    required this.id,
    required this.code,
    required this.name,
    this.active = true,
  });

  final String id;
  final String code;
  final String name;
  final bool active;
}

/// The verticals the member may work in, as granted by the service.
class VerticalAccess {
  const VerticalAccess({
    required this.allVerticals,
    required this.verticals,
    this.unassignedPolicy = '',
    this.allocationPolicy = '',
  });

  final bool allVerticals;
  final List<BusinessVertical> verticals;
  final String unassignedPolicy;
  final String allocationPolicy;
}

class AuthApi {
  AuthApi({
    required this.client,
    required this.baseUri,
    this.timeout = const Duration(seconds: 10),
  });

  final http.Client client;
  final Uri baseUri;
  final Duration timeout;

  Future<bool> setupNeeded() async {
    try {
      final response = await _send('GET', 'setup');
      if (response.statusCode != 200) {
        return false;
      }
      return _json(response.body)['needed'] == true;
    } on AuthException {
      return false;
    }
  }

  Future<void> createAdministrator(String username, String password) async {
    final response = await _send(
      'POST',
      'setup',
      body: jsonEncode({'username': username, 'password': password}),
    );
    if (response.statusCode == 201) {
      return;
    }
    final code = _errorCode(response.body);
    if (response.statusCode == 409 || code == 'already_configured') {
      throw const AuthException(
        AuthFailure.invalid,
        'An administrator already exists. Sign in instead.',
      );
    }
    if (code == 'invalid_username') {
      throw const AuthException(
        AuthFailure.invalid,
        'Usernames must be 1-64 characters: letters, digits, dots, underscores, or hyphens.',
      );
    }
    if (code == 'invalid_password') {
      throw const AuthException(
        AuthFailure.invalid,
        'Passwords must be 12 to 128 characters.',
      );
    }
    if (response.statusCode == 503) {
      throw const AuthException(
        AuthFailure.unavailable,
        'The administrator could not be saved. Close Zoom Accounting and open it again.',
      );
    }
    throw _status(response.statusCode);
  }

  Future<SignedInUser> login(String username, String password) async {
    final response = await _send(
      'POST',
      'login',
      body: jsonEncode({'username': username, 'password': password}),
    );
    if (response.statusCode == 401) {
      throw const AuthException(
        AuthFailure.invalidCredentials,
        'The username or password was not accepted.',
      );
    }
    if (response.statusCode != 200) {
      throw _status(response.statusCode);
    }
    final json = _json(response.body);
    final token = json['token'];
    final user = json['user'];
    if (token is! String ||
        token.isEmpty ||
        user is! Map<String, dynamic> ||
        user['username'] is! String) {
      throw const AuthException(
        AuthFailure.invalid,
        'The sign-in response was incomplete.',
      );
    }
    return SignedInUser(
      token: token,
      username: user['username'] as String,
      platformAdministrator: user['platform_administrator'] == true,
    );
  }

  Future<List<CompanyAccess>> companies(String token) async {
    final response = await _send('GET', 'companies', token: token);
    if (response.statusCode != 200) {
      throw _status(response.statusCode);
    }
    final json = _json(response.body);
    final rows = json['companies'];
    if (rows is! List<dynamic>) {
      throw const AuthException(
        AuthFailure.invalid,
        'The company list was incomplete.',
      );
    }
    return rows.map((row) {
      if (row is! Map<String, dynamic>) {
        throw const AuthException(
          AuthFailure.invalid,
          'The company list was incomplete.',
        );
      }
      return _company(row);
    }).toList();
  }

  Future<CompanyAccess> company(String token, String id) async {
    final response = await _send('GET', 'companies/$id', token: token);
    if (response.statusCode == 404) {
      throw const AuthException(
        AuthFailure.notFound,
        'That company is not assigned to this account.',
      );
    }
    if (response.statusCode != 200) {
      throw _status(response.statusCode);
    }
    return _company(_json(response.body));
  }

  Future<VerticalAccess> verticals(String token, String companyId) async {
    final response = await _send(
      'GET',
      'companies/$companyId/verticals',
      token: token,
    );
    if (response.statusCode == 404) {
      throw const AuthException(
        AuthFailure.notFound,
        'That company is not assigned to this account.',
      );
    }
    if (response.statusCode != 200) {
      throw _status(response.statusCode);
    }
    final json = _json(response.body);
    final rows = json['verticals'];
    if (rows is! List<dynamic> || json['all_verticals'] is! bool) {
      throw const AuthException(
        AuthFailure.invalid,
        'The vertical list was incomplete.',
      );
    }
    return VerticalAccess(
      allVerticals: json['all_verticals'] as bool,
      verticals: [
        for (final row in rows)
          if (row is Map<String, dynamic> &&
              row['id'] is String &&
              row['code'] is String &&
              row['name'] is String)
            BusinessVertical(
              id: row['id'] as String,
              code: row['code'] as String,
              name: row['name'] as String,
              active: row['active'] != false,
            ),
      ],
      unassignedPolicy: json['unassigned_policy'] as String? ?? '',
      allocationPolicy: json['allocation_policy'] as String? ?? '',
    );
  }

  Future<void> logout(String token) async {
    final response = await _send('POST', 'logout', token: token);
    if (response.statusCode != 204 && response.statusCode != 401) {
      throw _status(response.statusCode);
    }
  }

  Future<http.Response> _send(
    String method,
    String path, {
    String? token,
    String? body,
  }) async {
    final request = http.Request(method, baseUri.resolve(path));
    request.headers['content-type'] = 'application/json';
    if (token != null) {
      request.headers['authorization'] = 'Bearer $token';
    }
    if (body != null) {
      request.body = body;
    }
    try {
      final streamed = await client.send(request).timeout(timeout);
      return await http.Response.fromStream(streamed);
    } on TimeoutException {
      throw const AuthException(
        AuthFailure.timedOut,
        'The local service did not respond in time.',
      );
    } on http.ClientException {
      throw const AuthException(
        AuthFailure.unavailable,
        'The local service is not running.',
      );
    }
  }

  String? _errorCode(String body) {
    try {
      return _json(body)['error'] as String?;
    } on AuthException {
      return null;
    }
  }

  Map<String, dynamic> _json(String body) {
    final decoded = jsonDecode(body);
    if (decoded is! Map<String, dynamic>) {
      throw const AuthException(
        AuthFailure.invalid,
        'The local service returned an unexpected response.',
      );
    }
    return decoded;
  }

  CompanyAccess _company(Map<String, dynamic> json) {
    final id = json['id'];
    final name = json['name'];
    final role = json['role'];
    if (id is! String || name is! String || role is! String) {
      throw const AuthException(
        AuthFailure.invalid,
        'The company response was incomplete.',
      );
    }
    return CompanyAccess(
      id: id,
      name: name,
      role: role,
      allVerticals: json['all_verticals'] == true,
      verticalCount: (json['vertical_count'] as num?)?.toInt() ?? 0,
      businessGroupName: json['business_group_name'] as String?,
    );
  }

  AuthException _status(int status) {
    if (status == 401) {
      return const AuthException(AuthFailure.unauthenticated, 'Sign in again.');
    }
    if (status == 503) {
      return const AuthException(
        AuthFailure.unavailable,
        'The database is unavailable.',
      );
    }
    return const AuthException(
      AuthFailure.invalid,
      'The local service returned an unexpected response.',
    );
  }
}
