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
  mfaRequired,
  throttled,
}

sealed class LoginResult {
  const LoginResult();
}

class LoginCompleted extends LoginResult {
  const LoginCompleted(this.user);

  final SignedInUser user;
}

class LoginNeedsMfa extends LoginResult {
  const LoginNeedsMfa(this.challenge);

  final String challenge;
}

class AuthException implements Exception {
  const AuthException(this.failure, this.message);

  final AuthFailure failure;
  final String message;
}

class MfaState {
  const MfaState({required this.enrolled, required this.pending});

  final bool enrolled;
  final bool pending;
}

class MfaEnrollment {
  const MfaEnrollment({required this.secret, required this.otpauthUri});

  final String secret;
  final String otpauthUri;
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
    this.invoiceListPilot = false,
    this.logisticsShipment = false,
    this.recurringProject = false,
  });

  final String id;
  final String name;
  final String role;
  final bool allVerticals;
  final int verticalCount;
  final String? businessGroupName;

  /// The server's switch for the lighter Sales invoice list.
  final bool invoiceListPilot;

  /// Logistics shipments and recurring projects are offered only when this
  /// server says it can save them.
  final bool logisticsShipment;
  final bool recurringProject;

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

  Future<LoginResult> login(String username, String password) async {
    final response = await _send(
      'POST',
      'login',
      body: jsonEncode({'username': username, 'password': password}),
    );
    return _loginResult(response);
  }

  Future<SignedInUser> completeMfa(String challenge, String code) async {
    final response = await _send(
      'POST',
      'login/mfa',
      body: jsonEncode({'challenge': challenge, 'code': code}),
    );
    final result = _loginResult(response);
    if (result is! LoginCompleted) {
      throw const AuthException(
        AuthFailure.invalid,
        'The sign-in response was incomplete.',
      );
    }
    return result.user;
  }

  Future<MfaState> mfaState(String token) async {
    final response = await _send('GET', 'session/mfa', token: token);
    if (response.statusCode != 200) {
      throw _status(response.statusCode);
    }
    final json = _json(response.body);
    return MfaState(
      enrolled: json['enrolled'] == true,
      pending: json['pending'] == true,
    );
  }

  Future<MfaEnrollment> beginMfa(String token) async {
    final response = await _send('POST', 'session/mfa', token: token);
    final code = _errorCode(response.body);
    if (response.statusCode == 403 || code == 'mfa_local_only') {
      throw const AuthException(
        AuthFailure.mfaRequired,
        'Turn on the authenticator on the accounting server computer. A remote connection cannot enroll it.',
      );
    }
    if (response.statusCode == 409 || code == 'mfa_already_enrolled') {
      throw const AuthException(
        AuthFailure.invalid,
        'An authenticator is already turned on for this account.',
      );
    }
    if (response.statusCode != 200) {
      throw _status(response.statusCode);
    }
    final json = _json(response.body);
    final secret = json['secret'];
    final uri = json['otpauth_uri'];
    if (secret is! String || uri is! String) {
      throw const AuthException(
        AuthFailure.invalid,
        'The authenticator setup response was incomplete.',
      );
    }
    return MfaEnrollment(secret: secret, otpauthUri: uri);
  }

  Future<List<String>> confirmMfa(String token, String code) async {
    final response = await _send(
      'POST',
      'session/mfa/confirm',
      token: token,
      body: jsonEncode({'code': code}),
    );
    if (_errorCode(response.body) == 'invalid_code' ||
        response.statusCode == 401) {
      throw const AuthException(
        AuthFailure.invalidCredentials,
        'The authenticator code was not accepted.',
      );
    }
    if (response.statusCode != 200) {
      throw _status(response.statusCode);
    }
    final codes = _json(response.body)['recovery_codes'];
    if (codes is! List) {
      throw const AuthException(
        AuthFailure.invalid,
        'The authenticator setup response was incomplete.',
      );
    }
    return codes.map((code) => '$code').toList();
  }

  LoginResult _loginResult(http.Response response) {
    final code = _errorCode(response.body);
    if (code == 'invalid_code') {
      throw const AuthException(
        AuthFailure.invalidCredentials,
        'The authenticator code was not accepted.',
      );
    }
    if (response.statusCode == 401 || code == 'invalid_credentials') {
      throw const AuthException(
        AuthFailure.invalidCredentials,
        'The username or password was not accepted.',
      );
    }
    if (response.statusCode == 403 || code == 'mfa_enrollment_required') {
      throw const AuthException(
        AuthFailure.mfaRequired,
        'This connection requires an authenticator. Sign in on the accounting server and turn it on before using this address.',
      );
    }
    if (response.statusCode == 429 || code == 'too_many_attempts') {
      throw const AuthException(
        AuthFailure.throttled,
        'Too many attempts. Wait and try again.',
      );
    }
    if (response.statusCode != 200) {
      throw _status(response.statusCode);
    }
    final json = _json(response.body);
    if (json['mfa_required'] == true) {
      final challenge = json['challenge'];
      if (challenge is! String || challenge.isEmpty) {
        throw const AuthException(
          AuthFailure.invalid,
          'The sign-in response was incomplete.',
        );
      }
      return LoginNeedsMfa(challenge);
    }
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
    return LoginCompleted(
      SignedInUser(
        token: token,
        username: user['username'] as String,
        platformAdministrator: user['platform_administrator'] == true,
      ),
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
        'The accounting server did not respond in time.',
      );
    } on http.ClientException {
      throw const AuthException(
        AuthFailure.unavailable,
        'The accounting server is not reachable.',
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
        'The accounting server returned an unexpected response.',
      );
    }
    return decoded;
  }

  bool _feature(Map<String, dynamic> json, String name) {
    final features = json['features'];
    return features is Map && features[name] == true;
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
      invoiceListPilot: switch (json['features']) {
        {'invoice_list_pilot': true} => true,
        _ => false,
      },
      logisticsShipment: _feature(json, 'logistics_shipment'),
      recurringProject: _feature(json, 'recurring_project'),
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
      'The accounting server returned an unexpected response.',
    );
  }
}
