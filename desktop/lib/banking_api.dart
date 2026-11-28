import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'ledger_api.dart';

class BankingApi {
  BankingApi({
    required this.client,
    required this.baseUri,
    this.timeout = const Duration(seconds: 20),
    this.scope = const ApiScope(),
  });

  final http.Client client;
  final Uri baseUri;
  final Duration timeout;
  final ApiScope scope;

  Future<Map<String, dynamic>> getJson(String token, String path) async {
    return _okMap(await _send('GET', path, token));
  }

  Future<Map<String, dynamic>> postJson(
    String token,
    String path,
    Map<String, dynamic> body,
  ) async {
    return _okMap(
      await _send('POST', path, token, body: jsonEncode(body), write: true),
    );
  }

  Future<void> postEmpty(String token, String path) async {
    final response = await _send('POST', path, token, body: '{}', write: true);
    if (response.statusCode == 204) {
      return;
    }
    _okMap(response, write: true);
  }

  Future<List<int>> download(String token, String path) async {
    final response = await _send('GET', path, token);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      _okMap(response);
    }
    return response.bodyBytes;
  }

  Future<Map<String, String>> ledgerLabels(
    String token,
    String companyId,
  ) async {
    final page = await getJson(token, 'companies/$companyId/bank-accounts');
    final rows = page['accounts'];
    if (rows is! List) {
      return const {};
    }
    return {
      for (final row in rows)
        if (row is Map && row['ledger_account_id'] is String)
          row['ledger_account_id'] as String:
              row['display_name'] as String? ?? 'Bank account',
    };
  }

  Map<String, dynamic> _okMap(http.Response response, {bool write = false}) {
    if (response.statusCode == 401) {
      throw const LedgerException('Sign in again.', statusCode: 401);
    }
    if (response.statusCode == 503) {
      throw LedgerException(
        write
            ? 'The result is uncertain. Retry the same action.'
            : 'The information could not be loaded.',
        statusCode: 503,
        uncertain: write,
      );
    }
    if (response.statusCode == 204 || response.body.isEmpty) {
      if (response.statusCode >= 200 && response.statusCode < 300) {
        return const {};
      }
    }
    final decoded = response.body.isEmpty
        ? <String, dynamic>{}
        : jsonDecode(response.body);
    if (decoded is! Map<String, dynamic>) {
      throw const LedgerException(
        'The accounting server returned an unexpected response.',
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final message = decoded['message'];
      throw LedgerException(
        message is String && message.isNotEmpty
            ? message
            : 'The request was not accepted.',
        statusCode: response.statusCode,
        code: decoded['error'] is String ? decoded['error'] as String : null,
        field: decoded['field'] is String ? decoded['field'] as String : null,
        uncertain: write && response.statusCode == 503,
      );
    }
    return decoded;
  }

  Future<http.Response> _send(
    String method,
    String path,
    String token, {
    String? body,
    bool write = false,
  }) async {
    final request = http.Request(
      method,
      scopedUri(baseUri, method, path, scope),
    );
    request.headers['authorization'] = 'Bearer $token';
    if (body != null) {
      request.headers['content-type'] = 'application/json';
      request.body = body;
    }
    try {
      final streamed = await client.send(request).timeout(timeout);
      return await http.Response.fromStream(streamed);
    } on TimeoutException {
      throw LedgerException(
        write
            ? 'The result is uncertain. Retry the same action.'
            : 'The accounting server did not respond in time.',
        uncertain: write,
      );
    } on http.ClientException {
      throw const LedgerException('The accounting server is not reachable.');
    }
  }
}
