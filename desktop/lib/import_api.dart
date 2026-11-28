import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http_parser/http_parser.dart';

import 'ledger_api.dart';

/// Local import sessions. Uploading a file does not create a business record.
class ImportApi {
  ImportApi({
    required this.client,
    required this.baseUri,
    this.timeout = const Duration(seconds: 60),
    this.scope = const ApiScope(),
  });

  final http.Client client;
  final Uri baseUri;
  final Duration timeout;
  final ApiScope scope;

  Future<Map<String, dynamic>> capabilities(String token, String companyId) {
    return _json('GET', 'companies/$companyId/imports/capabilities', token);
  }

  Future<Map<String, dynamic>> sessions(
    String token,
    String companyId, {
    String? type,
  }) {
    final suffix = type == null || type.isEmpty ? '' : '?type=$type';
    return _json('GET', 'companies/$companyId/imports$suffix', token);
  }

  Future<Map<String, dynamic>> start(
    String token,
    String companyId, {
    required String importType,
    required String sourceSystem,
    String? verticalId,
    bool historical = false,
    String? cutoffDate,
  }) {
    return _json(
      'POST',
      'companies/$companyId/imports',
      token,
      body: jsonEncode({
        'import_type': importType,
        'vertical_id': verticalId,
        'group_context': verticalId == null || verticalId.isEmpty,
        'source_system': sourceSystem,
        'historical': historical,
        'cutoff_date': cutoffDate,
      }),
      write: true,
    );
  }

  Stream<List<int>> _uploadChunks(
    List<int> bytes,
    void Function(int sent, int total)? onProgress,
  ) async* {
    const size = 64 * 1024;
    var sent = 0;
    if (bytes.isEmpty) {
      onProgress?.call(0, 0);
      return;
    }
    for (var offset = 0; offset < bytes.length; offset += size) {
      final end = offset + size < bytes.length ? offset + size : bytes.length;
      final chunk = bytes.sublist(offset, end);
      sent += chunk.length;
      onProgress?.call(sent, bytes.length);
      yield chunk;
    }
  }

  Future<Map<String, dynamic>> open(
    String token,
    String companyId,
    String sessionId,
  ) {
    return _json('GET', 'companies/$companyId/imports/$sessionId', token);
  }

  Future<Map<String, dynamic>> upload(
    String token,
    String companyId,
    String sessionId, {
    required String fileName,
    required List<int> bytes,
    String intent = 'both',
    void Function(int sent, int total)? onProgress,
  }) async {
    final request = http.MultipartRequest(
      'POST',
      scopedUri(
        baseUri,
        'POST',
        'companies/$companyId/imports/$sessionId/file',
        scope,
      ),
    );
    request.headers['authorization'] = 'Bearer $token';
    request.fields['intent'] = intent;
    request.files.add(
      http.MultipartFile(
        'file',
        _uploadChunks(bytes, onProgress),
        bytes.length,
        filename: fileName,
        contentType: MediaType('application', 'octet-stream'),
      ),
    );
    try {
      final streamed = await client.send(request).timeout(timeout);
      return _ok(await http.Response.fromStream(streamed), write: true);
    } on TimeoutException {
      throw const LedgerException(
        'The result is uncertain. Open the import again before uploading it a second time.',
        uncertain: true,
      );
    } on http.ClientException {
      throw const LedgerException('The accounting server is not reachable.');
    }
  }

  Future<Map<String, dynamic>> analyze(
    String token,
    String companyId,
    String sessionId, {
    String? dateOrder,
    String accountCode = '',
    List<Map<String, String>> taxCodes = const [],
    bool remember = false,
  }) {
    return _json(
      'POST',
      'companies/$companyId/imports/$sessionId/analyze',
      token,
      body: jsonEncode({
        'date_order': dateOrder == null || dateOrder.isEmpty ? null : dateOrder,
        'account_code': accountCode,
        'tax_codes': taxCodes,
        'remember': remember,
      }),
      write: true,
    );
  }

  Future<Map<String, dynamic>> selection(
    String token,
    String companyId,
    String sessionId,
    List<Map<String, Object?>> sheets,
  ) {
    return _json(
      'POST',
      'companies/$companyId/imports/$sessionId/selection',
      token,
      body: jsonEncode({'sheets': sheets}),
      write: true,
    );
  }

  Future<Map<String, dynamic>> preview(
    String token,
    String companyId,
    String sessionId,
    String sheetId,
  ) {
    return _json(
      'GET',
      'companies/$companyId/imports/$sessionId/sheets/$sheetId',
      token,
    );
  }

  Future<Map<String, dynamic>> suggestions(
    String token,
    String companyId,
    String sessionId,
  ) {
    return _json(
      'GET',
      'companies/$companyId/imports/$sessionId/suggestions',
      token,
    );
  }

  Future<Map<String, dynamic>> mapping(
    String token,
    String companyId,
    String sessionId,
    Map<String, Object?> options,
  ) {
    return _json(
      'POST',
      'companies/$companyId/imports/$sessionId/mapping',
      token,
      body: jsonEncode(options),
      write: true,
    );
  }

  Future<Map<String, dynamic>> profiles(
    String token,
    String companyId,
    String sessionId,
  ) {
    return _json(
      'GET',
      'companies/$companyId/imports/$sessionId/profiles',
      token,
    );
  }

  Future<Map<String, dynamic>> reviewProfile(
    String token,
    String companyId,
    String sessionId,
    String profileId,
  ) {
    return _json(
      'POST',
      'companies/$companyId/imports/$sessionId/profiles/$profileId',
      token,
      body: '{}',
      write: true,
    );
  }

  Future<Map<String, dynamic>> updateDocument(
    String token,
    String companyId,
    String sessionId,
    String documentId, {
    required String action,
    Map<String, Object?> fields = const {},
    List<String> clears = const [],
    Map<String, Object?> flags = const {},
    String? targetId,
    bool replaceTarget = false,
  }) {
    return _json(
      'POST',
      'companies/$companyId/imports/$sessionId/documents/$documentId',
      token,
      body: jsonEncode({
        'action': action,
        'fields': fields,
        'clears': clears,
        'flags': flags,
        'target_id': targetId,
        'replace_target': replaceTarget,
      }),
      write: true,
    );
  }

  Future<Map<String, dynamic>> expenseCategories(
    String token,
    String companyId,
    String sessionId,
    List<Map<String, Object?>> decisions,
  ) {
    return _json(
      'POST',
      'companies/$companyId/imports/$sessionId/expense-categories',
      token,
      body: jsonEncode({'decisions': decisions}),
      write: true,
    );
  }

  /// Saves one party choice on the open import, then checks that same session.
  /// The file is not uploaded again.
  Future<Map<String, dynamic>> decideParty(
    String token,
    String companyId,
    String sessionId, {
    required List<String> documentIds,
    required String field,
    required String decision,
    String? partyId,
    String? role,
    bool create = false,
    Map<String, String> fields = const {},
  }) async {
    for (final documentId in documentIds) {
      await updateDocument(
        token,
        companyId,
        sessionId,
        documentId,
        action: 'create',
        fields: fields,
        flags: {
          'party_decision': decision,
          'party_field': field,
          if (partyId != null && partyId.isNotEmpty) 'party_id': partyId,
          if (role != null && role.isNotEmpty) 'party_role': role,
          if (create) 'create_party': true,
        },
      );
    }
    return validate(token, companyId, sessionId);
  }

  Future<Map<String, dynamic>> validate(
    String token,
    String companyId,
    String sessionId,
  ) {
    return _json(
      'POST',
      'companies/$companyId/imports/$sessionId/validate',
      token,
      body: '{}',
      write: true,
    );
  }

  Future<Map<String, dynamic>> progress(
    String token,
    String companyId,
    String sessionId,
  ) {
    return _json(
      'GET',
      'companies/$companyId/imports/$sessionId/progress',
      token,
    );
  }

  Future<Map<String, dynamic>> commit(
    String token,
    String companyId,
    String sessionId, {
    required bool importValidOnly,
    required bool reviewsAccepted,
  }) {
    return _json(
      'POST',
      'companies/$companyId/imports/$sessionId/commit',
      token,
      body: jsonEncode({
        'import_valid_only': importValidOnly,
        'reviews_accepted': reviewsAccepted,
      }),
      write: true,
      timeout: const Duration(minutes: 10),
    );
  }

  Future<Map<String, dynamic>> post(
    String token,
    String companyId,
    String sessionId,
  ) {
    return _json(
      'POST',
      'companies/$companyId/imports/$sessionId/post',
      token,
      body: '{}',
      write: true,
    );
  }

  Future<Map<String, dynamic>> cancel(
    String token,
    String companyId,
    String sessionId,
  ) {
    return _json(
      'POST',
      'companies/$companyId/imports/$sessionId/cancel',
      token,
      body: '{}',
      write: true,
    );
  }

  Future<Map<String, dynamic>> resetInvoices(String token, String companyId) {
    return _json(
      'POST',
      'companies/$companyId/imports/reset-invoices',
      token,
      body: '{}',
      write: true,
      timeout: const Duration(minutes: 5),
    );
  }

  Future<Map<String, dynamic>> undo(
    String token,
    String companyId,
    String sessionId,
  ) {
    return _json(
      'POST',
      'companies/$companyId/imports/$sessionId/undo',
      token,
      body: '{}',
      write: true,
    );
  }

  Future<List<int>> errorReport(
    String token,
    String companyId,
    String sessionId,
  ) async {
    final response = await _send(
      'GET',
      'companies/$companyId/imports/$sessionId/errors.csv',
      token,
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      _ok(response);
    }
    return response.bodyBytes;
  }

  Future<Map<String, dynamic>> _json(
    String method,
    String path,
    String token, {
    String? body,
    bool write = false,
    Duration? timeout,
  }) async {
    return _ok(
      await _send(method, path, token, body: body, write: write, timeout: timeout),
      write: write,
    );
  }

  Future<http.Response> _send(
    String method,
    String path,
    String token, {
    String? body,
    bool write = false,
    Duration? timeout,
  }) async {
    final request = http.Request(method, scopedUri(baseUri, method, path, scope));
    request.headers['content-type'] = 'application/json';
    request.headers['authorization'] = 'Bearer $token';
    if (body != null) {
      request.body = body;
    }
    try {
      final streamed = await client.send(request).timeout(timeout ?? this.timeout);
      return await http.Response.fromStream(streamed);
    } on TimeoutException {
      throw LedgerException(
        write
            ? 'The result is uncertain. Open the import again before repeating it.'
            : 'The accounting server did not respond in time.',
        uncertain: write,
      );
    } on http.ClientException {
      throw const LedgerException('The accounting server is not reachable.');
    }
  }

  String? _serverMessage(http.Response response) {
    try {
      final decoded = jsonDecode(response.body);
      final message = decoded is Map<String, dynamic> ? decoded['message'] : null;
      if (message is String && message.isNotEmpty) {
        return message;
      }
    } catch (_) {
      return null;
    }
    return null;
  }

  Map<String, dynamic> _ok(http.Response response, {bool write = false}) {
    if (response.statusCode == 401) {
      throw const LedgerException('Sign in again.', statusCode: 401);
    }
    if (response.statusCode == 503) {
      final message = _serverMessage(response);
      throw LedgerException(
        message ??
            (write
                ? 'The result is uncertain. Open the import again before repeating it.'
                : 'The information could not be loaded.'),
        statusCode: 503,
        uncertain: write && message == null,
      );
    }
    if (response.body.isEmpty && response.statusCode >= 200 && response.statusCode < 300) {
      return {};
    }
    final decoded = jsonDecode(response.body);
    if (decoded is! Map<String, dynamic>) {
      throw const LedgerException('The accounting server returned an unexpected response.');
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final message = decoded['message'];
      throw LedgerException(
        message is String && message.isNotEmpty
            ? message
            : 'The request was not accepted.',
        statusCode: response.statusCode,
        code: decoded['error'] is String ? decoded['error'] as String : null,
      );
    }
    return decoded;
  }
}
