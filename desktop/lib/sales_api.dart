import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http_parser/http_parser.dart';

import 'ledger_api.dart';

class SalesApi {
  SalesApi({
    required this.client,
    required this.baseUri,
    this.timeout = const Duration(seconds: 10),
    this.scope = const ApiScope(),
    this.logisticsShipment = false,
    this.recurringProject = false,
  });

  final http.Client client;
  final Uri baseUri;
  final Duration timeout;
  final ApiScope scope;

  /// True only when the signed-in company response advertises the feature.
  final bool logisticsShipment;
  final bool recurringProject;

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

  /// Adds the missing input VAT account to a standard code. The server keeps
  /// the name and active flag sent with it and never replaces a set account.
  Future<Map<String, dynamic>> addInputVatAccount(
    String token,
    String companyId,
    Map<String, dynamic> taxCode,
    String inputAccountId,
  ) {
    return _json(
      'PATCH',
      'companies/$companyId/tax-codes/${taxCode['id']}',
      token,
      body: {
        'name': taxCode['name'],
        'active': taxCode['active'] != false,
        'input_account_id': inputAccountId,
      },
      write: true,
    );
  }

  /// Completing [abortTrigger] cancels the read, for a list that a newer
  /// search or page has replaced.
  Future<Map<String, dynamic>> get(
    String token,
    String path, {
    Future<void>? abortTrigger,
  }) {
    return _json('GET', path, token, abortTrigger: abortTrigger);
  }

  Future<Map<String, dynamic>> saveRegistration(
    String token,
    String companyId,
    Map<String, Object?> body, {
    String? id,
  }) {
    if (id == null || id.isEmpty) {
      return _json(
        'POST',
        'companies/$companyId/registrations',
        token,
        body: body,
        write: true,
      );
    }
    return _json(
      'PUT',
      'companies/$companyId/registrations/$id',
      token,
      body: body,
      write: true,
    );
  }

  Future<Map<String, dynamic>> listDocuments(
    String token,
    String companyId,
    String collection, {
    String? organizationId,
    String? state,
    String? cursor,
    int? limit,
  }) {
    final parameters = <String, String>{
      if (organizationId != null && organizationId.isNotEmpty)
        'organization_id': organizationId,
      if (state != null && state.isNotEmpty) 'state': state,
      if (cursor != null && cursor.isNotEmpty) 'cursor': cursor,
      if (limit != null) 'limit': '$limit',
    };
    final suffix = parameters.isEmpty
        ? ''
        : '?${Uri(queryParameters: parameters).query}';
    return _json('GET', 'companies/$companyId/$collection$suffix', token);
  }

  Future<List<Map<String, dynamic>>> payableInvoices(
    String token,
    String companyId,
    String search,
  ) async {
    final parameters = <String, String>{
      if (search.trim().isNotEmpty) 'search': search.trim(),
      'limit': '25',
    };
    final suffix = '?${Uri(queryParameters: parameters).query}';
    final json = await _json(
      'GET',
      'companies/$companyId/payable-invoices$suffix',
      token,
    );
    return _rows(json['invoices'], 'The invoice list was incomplete.');
  }

  Future<Map<String, dynamic>> document(
    String token,
    String companyId,
    String collection,
    String id, {
    Duration? timeout,
  }) {
    return _json(
      'GET',
      'companies/$companyId/$collection/$id',
      token,
      timeout: timeout,
    );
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
      if (payload['vertical_code'] == null &&
          payload['group_numbering'] != true &&
          scope.verticalId != null) {
        payload['vertical_id'] = scope.verticalId;
      }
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

  Future<List<Map<String, dynamic>>> attachments(
    String token,
    String companyId,
    String sourceKind,
    String sourceId,
  ) async {
    final json = await _json(
      'GET',
      'companies/$companyId/documents/$sourceKind/$sourceId/attachments',
      token,
    );
    return _rows(json['attachments'], 'The attachment list was incomplete.');
  }

  Future<Map<String, dynamic>> uploadAttachment(
    String token,
    String companyId, {
    required String sourceKind,
    required String sourceId,
    required String fileName,
    required List<int> bytes,
    required String contentType,
    required String category,
    String? description,
    String? replacementId,
    void Function(int sent, int total)? onProgress,
    bool Function()? cancelled,
  }) async {
    final path = replacementId == null
        ? 'companies/$companyId/documents/$sourceKind/$sourceId/attachments'
        : 'companies/$companyId/attachments/$replacementId/replacement';
    final request = http.MultipartRequest(
      'POST',
      scopedUri(baseUri, 'POST', path, scope),
    );
    request.headers['authorization'] = 'Bearer $token';
    request.fields['category'] = category;
    if (description != null && description.trim().isNotEmpty) {
      request.fields['description'] = description.trim();
    }
    request.files.add(
      http.MultipartFile(
        'file',
        _progressBytes(bytes, onProgress, cancelled),
        bytes.length,
        filename: fileName,
        contentType: MediaType.parse(contentType),
      ),
    );
    final response = await client
        .send(request)
        .timeout(const Duration(minutes: 2))
        .then(http.Response.fromStream)
        .onError((error, _) {
          if (error is LedgerException) {
            throw error;
          }
          throw LedgerException(
            writeMessage(true),
            statusCode: 503,
            uncertain: true,
          );
        });
    return _okMap(response, write: true);
  }

  Future<List<int>> attachmentBytes(
    String token,
    String companyId,
    String attachmentId, {
    required bool inline,
  }) async {
    final request = http.Request(
      'GET',
      scopedUri(
        baseUri,
        'GET',
        'companies/$companyId/attachments/$attachmentId/content',
        scope,
      ),
    );
    request.headers['authorization'] = 'Bearer $token';
    request.headers['x-zoom-disposition'] = inline ? 'inline' : 'attachment';
    final response = await client
        .send(request)
        .timeout(const Duration(minutes: 2))
        .then(http.Response.fromStream)
        .onError((_, _) {
          throw const LedgerException(
            'The attachment could not be opened.',
            statusCode: 503,
          );
        });
    if (response.statusCode == 200) {
      return response.bodyBytes;
    }
    _reject(response, write: false);
  }

  Stream<List<int>> _progressBytes(
    List<int> bytes,
    void Function(int sent, int total)? onProgress,
    bool Function()? cancelled,
  ) async* {
    const size = 16 * 1024;
    var sent = 0;
    if (bytes.isEmpty) {
      onProgress?.call(0, 0);
      return;
    }
    for (var offset = 0; offset < bytes.length; offset += size) {
      if (cancelled?.call() == true) {
        throw const LedgerException('Upload cancelled.');
      }
      final end = offset + size < bytes.length ? offset + size : bytes.length;
      final chunk = bytes.sublist(offset, end);
      sent += chunk.length;
      onProgress?.call(sent, bytes.length);
      yield chunk;
    }
  }

  Future<Map<String, dynamic>> statement(
    String token,
    String companyId,
    String organizationId,
    String from,
    String to, {
    String? cursor,
    int limit = 100,
  }) {
    final query = <String, String>{
      'from': from,
      'to': to,
      'limit': '$limit',
      if (cursor != null && cursor.isNotEmpty) 'cursor': cursor,
    };
    final suffix = query.entries
        .map(
          (entry) =>
              '${Uri.encodeQueryComponent(entry.key)}=${Uri.encodeQueryComponent(entry.value)}',
        )
        .join('&');
    return _json(
      'GET',
      'companies/$companyId/customers/$organizationId/statement?$suffix',
      token,
    );
  }

  Future<Map<String, dynamic>> activity(
    String token,
    String companyId,
    Map<String, String> query,
  ) {
    final text = query.entries
        .where((entry) => entry.value.isNotEmpty)
        .map(
          (entry) =>
              '${Uri.encodeQueryComponent(entry.key)}=${Uri.encodeQueryComponent(entry.value)}',
        )
        .join('&');
    final path = text.isEmpty
        ? 'companies/$companyId/reports/receivables-activity'
        : 'companies/$companyId/reports/receivables-activity?$text';
    return _json('GET', path, token);
  }

  Future<List<int>> download(
    String token,
    String path, {
    Duration? timeout,
  }) async {
    final response = await _send('GET', path, token, timeout: timeout);
    if (response.statusCode == 200) {
      return response.bodyBytes;
    }
    _reject(response, write: false);
  }

  Future<List<int>> postBytes(
    String token,
    String path,
    Map<String, Object?> body,
  ) async {
    final response = await _send('POST', path, token, body: body);
    if (response.statusCode == 200) {
      return response.bodyBytes;
    }
    _reject(response, write: true);
  }

  Future<Map<String, dynamic>> suggestFile(
    String token,
    String companyId, {
    required String fileName,
    required List<int> bytes,
    required String contentType,
    String expectedKind = '',
  }) async {
    final request = http.MultipartRequest(
      'POST',
      scopedUri(
        baseUri,
        'POST',
        'companies/$companyId/asset-documents/suggest-file',
        scope,
      ),
    );
    request.headers['authorization'] = 'Bearer $token';
    if (expectedKind.trim().isNotEmpty) {
      request.fields['expected_kind'] = expectedKind.trim();
    }
    request.files.add(
      http.MultipartFile.fromBytes(
        'file',
        bytes,
        filename: fileName,
        contentType: MediaType.parse(contentType),
      ),
    );
    final response = await client
        .send(request)
        .timeout(const Duration(minutes: 2))
        .then(http.Response.fromStream);
    return _okMap(response, write: false);
  }

  Future<Map<String, dynamic>> suggestVehicleFiles(
    String token,
    String companyId,
    List<({String name, List<int> bytes, String contentType})> files,
  ) async {
    final request = http.MultipartRequest(
      'POST',
      scopedUri(
        baseUri,
        'POST',
        'companies/$companyId/asset-documents/suggest-vehicle-files',
        scope,
      ),
    );
    request.headers['authorization'] = 'Bearer $token';
    for (final file in files) {
      request.files.add(
        http.MultipartFile.fromBytes(
          'file',
          file.bytes,
          filename: file.name,
          contentType: MediaType.parse(file.contentType),
        ),
      );
    }
    final response = await client
        .send(request)
        .timeout(const Duration(minutes: 3))
        .then(http.Response.fromStream);
    return _okMap(response, write: false);
  }

  Future<Map<String, dynamic>> localModel(String token, String companyId) {
    return _json(
      'GET',
      'companies/$companyId/asset-documents/local-model',
      token,
      timeout: const Duration(seconds: 90),
    );
  }

  Future<Map<String, dynamic>> aging(
    String token,
    String companyId,
    String asOf, {
    String? organizationId,
  }) {
    final party = organizationId == null || organizationId.isEmpty
        ? ''
        : '&organization_id=$organizationId';
    return _json(
      'GET',
      'companies/$companyId/reports/receivables-aging?as_of=$asOf$party',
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
    Duration? timeout,
    Future<void>? abortTrigger,
  }) async {
    final response = await _send(
      method,
      path,
      token,
      body: body,
      timeout: timeout,
      abortTrigger: abortTrigger,
    );
    return _okMap(response, write: write);
  }

  Future<http.Response> _send(
    String method,
    String path,
    String token, {
    Map<String, Object?>? body,
    Duration? timeout,
    Future<void>? abortTrigger,
  }) async {
    final uri = scopedUri(baseUri, method, path, scope);
    final request = abortTrigger == null
        ? http.Request(method, uri)
        : http.AbortableRequest(method, uri, abortTrigger: abortTrigger);
    request.headers['authorization'] = 'Bearer $token';
    if (body != null) {
      request.headers['content-type'] = 'application/json';
      request.body = jsonEncode(body);
    }
    final write = body != null;
    try {
      final streamed = await client
          .send(request)
          .timeout(timeout ?? this.timeout);
      return await http.Response.fromStream(streamed);
    } on TimeoutException {
      throw LedgerException(
        write
            ? 'The result is uncertain. Retry this action.'
            : 'The accounting server did not respond in time.',
        statusCode: 503,
        uncertain: write,
      );
    } on http.ClientException {
      throw LedgerException(
        write
            ? 'The result is uncertain. Retry this action.'
            : 'The information could not be loaded.',
        statusCode: write ? 503 : 0,
        uncertain: write,
      );
    }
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
        'The accounting server returned an unexpected response.',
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
    final code = decoded?['error'];
    final field = decoded?['field'];
    throw LedgerException(
      message is String && message.isNotEmpty
          ? message
          : response.statusCode == 503
          ? writeMessage(write)
          : write
          ? 'The request was not accepted.'
          : 'The information could not be loaded.',
      statusCode: response.statusCode,
      uncertain: write && response.statusCode == 503,
      code: code is String ? code : null,
      field: field is String ? field : null,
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
