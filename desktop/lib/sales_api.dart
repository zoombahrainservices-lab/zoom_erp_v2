import 'dart:convert';

import 'package:http/http.dart' as http;

import 'ledger_api.dart';

class SalesApi {
  SalesApi({
    required this.client,
    required this.baseUri,
    this.timeout = const Duration(seconds: 10),
    this.scope = const ApiScope(),
  });

  final http.Client client;
  final Uri baseUri;
  final Duration timeout;
  final ApiScope scope;

  Future<List<Map<String, dynamic>>> taxCodes(
    String token,
    String companyId,
  ) async {
    final json = await _json('GET', 'companies/$companyId/tax-codes', token);
    return _rows(json['tax_codes'], 'The tax code list was incomplete.');
  }

  Future<Map<String, dynamic>> createTaxCode(
    String token,
    String companyId,
    Map<String, Object?> body,
  ) {
    return _json(
      'POST',
      'companies/$companyId/tax-codes',
      token,
      body: body,
      write: true,
    );
  }

  Future<Map<String, dynamic>> get(String token, String path) {
    return _json('GET', path, token);
  }

  Future<Map<String, dynamic>> listDocuments(
    String token,
    String companyId,
    String collection,
  ) {
    return _json('GET', 'companies/$companyId/$collection', token);
  }

  Future<Map<String, dynamic>> document(
    String token,
    String companyId,
    String collection,
    String id,
  ) {
    return _json('GET', 'companies/$companyId/$collection/$id', token);
  }

  Future<Map<String, dynamic>> saveDocument(
    String token,
    String companyId,
    String collection,
    Map<String, Object?> body, {
    String? id,
    int? version,
  }) {
    final payload = {...body};
    if (version != null) {
      payload['version'] = version;
    }
    if (id == null) {
      payload['vertical_id'] = scope.verticalId;
      return _json(
        'POST',
        'companies/$companyId/$collection',
        token,
        body: payload,
        write: true,
      );
    }
    return _json(
      'PUT',
      'companies/$companyId/$collection/$id',
      token,
      body: payload,
      write: true,
    );
  }

  Future<Map<String, dynamic>> command(
    String token,
    String companyId,
    String path,
    Map<String, Object?> body,
  ) {
    return _json(
      'POST',
      'companies/$companyId/$path',
      token,
      body: path == 'receipts'
          ? {...body, 'vertical_id': scope.verticalId}
          : body,
      write: true,
    );
  }

  Future<List<int>> pdf(
    String token,
    String companyId,
    String collection,
    String id,
  ) async {
    final response = await _send(
      'GET',
      'companies/$companyId/$collection/$id/pdf',
      token,
    );
    if (response.statusCode == 200) {
      return response.bodyBytes;
    }
    _reject(response, write: false);
  }

  Future<Map<String, dynamic>> statement(
    String token,
    String companyId,
    String organizationId,
    String from,
    String to,
  ) {
    return _json(
      'GET',
      'companies/$companyId/customers/$organizationId/statement?from=$from&to=$to',
      token,
    );
  }

  Future<Map<String, dynamic>> aging(
    String token,
    String companyId,
    String asOf,
  ) {
    return _json(
      'GET',
      'companies/$companyId/reports/receivables-aging?as_of=$asOf',
      token,
    );
  }

  Future<List<Map<String, dynamic>>> contacts(
    String token,
    String companyId,
    String organizationId,
  ) async {
    final json = await _json(
      'GET',
      'companies/$companyId/organizations/$organizationId/contacts',
      token,
    );
    return _rows(json['contacts'], 'The contact list was incomplete.');
  }

  Future<Map<String, dynamic>> _json(
    String method,
    String path,
    String token, {
    Map<String, Object?>? body,
    bool write = false,
  }) async {
    final response = await _send(method, path, token, body: body);
    return _okMap(response, write: write);
  }

  Future<http.Response> _send(
    String method,
    String path,
    String token, {
    Map<String, Object?>? body,
  }) {
    final request = http.Request(
      method,
      scopedUri(baseUri, method, path, scope),
    );
    request.headers['authorization'] = 'Bearer $token';
    if (body != null) {
      request.headers['content-type'] = 'application/json';
      request.body = jsonEncode(body);
    }
    return client
        .send(request)
        .timeout(timeout)
        .then(http.Response.fromStream)
        .onError((_, _) {
          throw LedgerException(
            writeMessage(body != null),
            statusCode: 503,
            uncertain: body != null,
          );
        });
  }

  Map<String, dynamic> _okMap(http.Response response, {required bool write}) {
    if (response.statusCode == 401) {
      throw const LedgerException('Sign in again.', statusCode: 401);
    }
    if (response.statusCode == 503) {
      throw LedgerException(
        writeMessage(write),
        statusCode: 503,
        uncertain: write,
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      _reject(response, write: write);
    }
    if (response.body.isEmpty) {
      return {};
    }
    final decoded = jsonDecode(response.body);
    if (decoded is! Map<String, dynamic>) {
      throw const LedgerException(
        'The local service returned an unexpected response.',
      );
    }
    return decoded;
  }

  Never _reject(http.Response response, {required bool write}) {
    Map<String, dynamic>? decoded;
    try {
      final value = jsonDecode(response.body);
      if (value is Map<String, dynamic>) {
        decoded = value;
      }
    } on FormatException {
      decoded = null;
    }
    final message = decoded?['message'];
    throw LedgerException(
      message is String && message.isNotEmpty ? message : writeMessage(write),
      statusCode: response.statusCode,
      uncertain: write && response.statusCode == 503,
    );
  }

  List<Map<String, dynamic>> _rows(Object? value, String message) {
    if (value is! List<dynamic>) {
      throw LedgerException(message);
    }
    return value.cast<Map<String, dynamic>>();
  }
}

String writeMessage(bool write) {
  return write
      ? 'The result is uncertain. Retry the same action.'
      : 'The information could not be loaded.';
}
