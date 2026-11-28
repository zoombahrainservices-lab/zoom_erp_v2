import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http_parser/http_parser.dart';

class LedgerException implements Exception {
  const LedgerException(
    this.message, {
    this.statusCode = 0,
    this.uncertain = false,
    this.code,
    this.field,
    this.matches = const [],
  });

  final String message;
  final int statusCode;
  final bool uncertain;
  final String? code;
  final String? field;
  final List<Map<String, dynamic>> matches;
}

class AccountingSettings {
  const AccountingSettings({
    required this.configured,
    required this.currencyCode,
    required this.decimalPlaces,
  });

  final bool configured;
  final String currencyCode;
  final int decimalPlaces;
}

class FiscalPeriod {
  const FiscalPeriod({
    required this.id,
    required this.name,
    required this.startsOn,
    required this.endsOn,
    required this.state,
  });

  final String id;
  final String name;
  final String startsOn;
  final String endsOn;
  final String state;
}

class LedgerAccount {
  const LedgerAccount({
    required this.id,
    required this.code,
    required this.name,
    required this.accountType,
    required this.reportingCategory,
    required this.active,
    this.cashEquivalent = false,
    this.archived = false,
  });

  final String id;
  final String code;
  final String name;
  final String accountType;
  final String reportingCategory;
  final bool active;
  final bool cashEquivalent;
  final bool archived;
}

class JournalLine {
  const JournalLine({
    required this.accountId,
    required this.accountCode,
    required this.accountName,
    required this.description,
    required this.debit,
    required this.credit,
    required this.accountActive,
  });

  final String accountId;
  final String accountCode;
  final String accountName;
  final String description;
  final String debit;
  final String credit;
  final bool accountActive;
}

class JournalEntry {
  const JournalEntry({
    required this.id,
    required this.accountingDate,
    required this.description,
    required this.reference,
    required this.state,
    required this.version,
    required this.postedNumber,
    required this.reversalOfJournalId,
    required this.reversedByJournalId,
    required this.reversalReason,
    required this.debitTotal,
    required this.creditTotal,
    required this.lines,
    this.settlementDocumentKind,
    this.settlementDocumentId,
  });

  final String id;
  final String? accountingDate;
  final String description;
  final String? reference;
  final String state;
  final int version;
  final int? postedNumber;
  final String? reversalOfJournalId;
  final String? reversedByJournalId;
  final String? reversalReason;
  final String debitTotal;
  final String creditTotal;
  final List<JournalLine> lines;
  final String? settlementDocumentKind;
  final String? settlementDocumentId;
}

class JournalSummary {
  const JournalSummary({
    required this.id,
    required this.accountingDate,
    required this.description,
    required this.state,
    required this.postedNumber,
  });

  final String id;
  final String? accountingDate;
  final String description;
  final String state;
  final int? postedNumber;
}

class JournalPage {
  const JournalPage({required this.journals, required this.nextCursor});

  final List<JournalSummary> journals;
  final String? nextCursor;
}

/// The business vertical requests are limited to. Reads send [query];
/// new records are saved to [verticalId]. The service checks both against
/// the member's current grants on every request.
class ApiScope {
  const ApiScope({this.query, this.verticalId});

  final String? query;
  final String? verticalId;
}

Uri scopedUri(Uri baseUri, String method, String path, ApiScope scope) {
  final uri = baseUri.resolve(path);
  final query = scope.query;
  if (method != 'GET' || query == null || !path.startsWith('companies/')) {
    return uri;
  }
  return uri.replace(
    queryParameters: {...uri.queryParameters, 'vertical': query},
  );
}

class LedgerApi {
  LedgerApi({
    required this.client,
    required this.baseUri,
    this.timeout = const Duration(seconds: 10),
    this.scope = const ApiScope(),
  });

  final http.Client client;
  final Uri baseUri;
  final Duration timeout;
  final ApiScope scope;

  Future<AccountingSettings> settings(String token, String companyId) async {
    final response = await _send(
      'GET',
      'companies/$companyId/accounting-settings',
      token,
    );
    final json = _okMap(response);
    return AccountingSettings(
      configured: json['configured'] == true,
      currencyCode: json['currency_code'] as String? ?? '',
      decimalPlaces: json['decimal_places'] as int? ?? 3,
    );
  }

  Future<AccountingSettings> configureBhd(
    String token,
    String companyId,
  ) async {
    final response = await _send(
      'POST',
      'companies/$companyId/accounting-settings',
      token,
    );
    final json = _okMap(response);
    return AccountingSettings(
      configured: json['configured'] == true,
      currencyCode: json['currency_code'] as String? ?? 'BHD',
      decimalPlaces: json['decimal_places'] as int? ?? 3,
    );
  }

  Future<List<FiscalPeriod>> periods(String token, String companyId) async {
    final response = await _send(
      'GET',
      'companies/$companyId/fiscal-periods',
      token,
    );
    final rows = _okMap(response)['periods'];
    if (rows is! List<dynamic>) {
      throw const LedgerException('The period list was incomplete.');
    }
    return rows.map((row) {
      final json = row as Map<String, dynamic>;
      return FiscalPeriod(
        id: json['id'] as String,
        name: json['name'] as String,
        startsOn: json['starts_on'] as String,
        endsOn: json['ends_on'] as String,
        state: json['state'] as String,
      );
    }).toList();
  }

  Future<void> createPeriod(
    String token,
    String companyId, {
    required String name,
    required String startsOn,
    required String endsOn,
  }) async {
    final response = await _send(
      'POST',
      'companies/$companyId/fiscal-periods',
      token,
      body: jsonEncode({
        'name': name,
        'starts_on': startsOn,
        'ends_on': endsOn,
      }),
    );
    _okMap(response);
  }

  Future<void> closePeriod(
    String token,
    String companyId,
    String periodId,
  ) async {
    final response = await _send(
      'POST',
      'companies/$companyId/fiscal-periods/$periodId/close',
      token,
    );
    _okMap(response);
  }

  Future<List<LedgerAccount>> accounts(String token, String companyId) async {
    final response = await _send('GET', 'companies/$companyId/accounts', token);
    final rows = _okMap(response)['accounts'];
    if (rows is! List<dynamic>) {
      throw const LedgerException('The account list was incomplete.');
    }
    return rows.map((row) => _account(row as Map<String, dynamic>)).toList();
  }

  Future<LedgerAccount> createAccount(
    String token,
    String companyId, {
    required String code,
    required String name,
    required String accountType,
    required String reportingCategory,
  }) async {
    final response = await _send(
      'POST',
      'companies/$companyId/accounts',
      token,
      body: jsonEncode({
        'code': code,
        'name': name,
        'account_type': accountType,
        'reporting_category': reportingCategory,
      }),
    );
    return _account(_okMap(response));
  }

  Future<void> updateAccount(
    String token,
    String companyId,
    String accountId, {
    required String name,
    required bool active,
  }) async {
    final response = await _send(
      'PATCH',
      'companies/$companyId/accounts/$accountId',
      token,
      body: jsonEncode({'name': name, 'active': active}),
    );
    _okMap(response);
  }

  Future<void> starterChart(String token, String companyId) async {
    final response = await _send(
      'POST',
      'companies/$companyId/accounts/starter',
      token,
    );
    _okMap(response);
  }

  Future<JournalPage> journals(
    String token,
    String companyId, {
    String? state,
    String? from,
    String? to,
    String? cursor,
  }) async {
    final query = <String, String>{'limit': '25'};
    if (state != null && state.isNotEmpty) {
      query['state'] = state;
    }
    if (from != null && from.isNotEmpty) {
      query['from'] = from;
    }
    if (to != null && to.isNotEmpty) {
      query['to'] = to;
    }
    if (cursor != null && cursor.isNotEmpty) {
      query['cursor'] = cursor;
    }
    final response = await _send(
      'GET',
      'companies/$companyId/journals?${Uri(queryParameters: query).query}',
      token,
    );
    final json = _okMap(response);
    final rows = json['journals'];
    if (rows is! List<dynamic>) {
      throw const LedgerException('The journal list was incomplete.');
    }
    return JournalPage(
      journals: rows.map((row) {
        final item = row as Map<String, dynamic>;
        return JournalSummary(
          id: item['id'] as String,
          accountingDate: item['accounting_date'] as String?,
          description: item['description'] as String? ?? '',
          state: item['state'] as String? ?? '',
          postedNumber: item['posted_number'] as int?,
        );
      }).toList(),
      nextCursor: json['next_cursor'] as String?,
    );
  }

  Future<Map<String, dynamic>> report(
    String token,
    String companyId,
    String path,
  ) async {
    final response = await _send('GET', 'companies/$companyId/$path', token);
    return _okMap(response);
  }

  Future<void> saveProfile(
    String token,
    String companyId,
    Map<String, String> profile,
  ) async {
    final response = await _send(
      'PUT',
      'companies/$companyId/accounting-profile',
      token,
      body: jsonEncode(profile),
    );
    _okMap(response);
  }

  Future<void> saveControlAccount(
    String token,
    String companyId, {
    required String role,
    required String accountId,
  }) async {
    final response = await _send(
      'PUT',
      'companies/$companyId/control-accounts',
      token,
      body: jsonEncode({'role': role, 'account_id': accountId}),
    );
    _okMap(response);
  }

  Future<void> saveSequence(
    String token,
    String companyId, {
    required String documentKind,
    required String prefix,
    required int nextNumber,
  }) async {
    final response = await _send(
      'PUT',
      'companies/$companyId/document-sequences',
      token,
      body: jsonEncode({
        'document_kind': documentKind,
        'prefix': prefix,
        'next_number': nextNumber,
      }),
    );
    _okMap(response);
  }

  Future<Map<String, dynamic>> referenceRegistry(
    String token,
    String companyId,
  ) async {
    final response = await _send(
      'GET',
      'companies/$companyId/reference-registry',
      token,
    );
    return _okMap(response);
  }

  Future<List<Map<String, dynamic>>> referenceCodes(
    String token,
    String companyId,
  ) async {
    final rows = (await referenceRegistry(token, companyId))['codes'];
    if (rows is! List) {
      return const [];
    }
    return rows.whereType<Map<String, dynamic>>().toList();
  }

  Future<Map<String, dynamic>> referenceStatus(
    String token,
    String companyId,
  ) async {
    final response = await _send(
      'GET',
      'companies/$companyId/reference-status',
      token,
    );
    return _okMap(response);
  }

  Future<Map<String, dynamic>> initializeReferenceSeries(
    String token,
    String companyId, {
    required String documentType,
    required int nextNumber,
    required String reason,
    String? verticalId,
    bool groupContext = false,
  }) async {
    final response = await _send(
      'POST',
      'companies/$companyId/reference-series',
      token,
      body: jsonEncode({
        'document_type': documentType,
        'next_number': nextNumber,
        'reason': reason,
        'vertical_id': verticalId,
        'group_context': groupContext,
      }),
    );
    return _okMap(response);
  }

  Future<void> postOpeningBalance(
    String token,
    String companyId, {
    required String accountId,
    required String accountingDate,
    required String debit,
    required String credit,
    required String idempotencyKey,
  }) async {
    final response = await _send(
      'POST',
      'companies/$companyId/opening-balances',
      token,
      body: jsonEncode({
        'account_id': accountId,
        'accounting_date': accountingDate,
        'debit': debit,
        'credit': credit,
        'idempotency_key': idempotencyKey,
        'vertical_id': scope.verticalId,
      }),
      write: true,
    );
    _okMap(response, write: true);
  }

  Future<List<Map<String, dynamic>>> organizations(
    String token,
    String companyId,
  ) async {
    final page = await organizationPage(token, companyId);
    return page.organizations;
  }

  Future<
    ({List<Map<String, dynamic>> organizations, String? nextCursor, int total})
  >
  organizationPage(
    String token,
    String companyId, {
    String? query,
    String? role,
    String? cursor,
    int? limit,
    bool archived = false,
  }) async {
    final parameters = <String, String>{
      if (query != null && query.isNotEmpty) 'q': query,
      if (role != null && role.isNotEmpty) 'role': role,
      if (cursor != null && cursor.isNotEmpty) 'cursor': cursor,
      if (limit != null) 'limit': '$limit',
      if (archived) 'archived': 'true',
    };
    final suffix = parameters.isEmpty
        ? ''
        : '?${Uri(queryParameters: parameters).query}';
    final response = await _send(
      'GET',
      'companies/$companyId/organizations$suffix',
      token,
    );
    final body = _okMap(response);
    final rows = body['organizations'];
    if (rows is! List<dynamic>) {
      throw const LedgerException('The party list was incomplete.');
    }
    final next = body['next_cursor'];
    final total = body['total'];
    return (
      organizations: rows.cast<Map<String, dynamic>>(),
      nextCursor: next is String && next.isNotEmpty ? next : null,
      total: total is num ? total.toInt() : rows.length,
    );
  }

  Future<Map<String, dynamic>> organization(
    String token,
    String companyId,
    String organizationId,
  ) async {
    final response = await _send(
      'GET',
      'companies/$companyId/organizations/$organizationId',
      token,
    );
    return _okMap(response);
  }

  Future<List<Map<String, dynamic>>> documentMarks(
    String token,
    String companyId, {
    bool includeArchived = false,
  }) async {
    final suffix = includeArchived ? '?include_archived=true' : '';
    final response = await _send(
      'GET',
      'companies/$companyId/document-marks$suffix',
      token,
    );
    final rows = _okMap(response)['marks'];
    if (rows is! List) {
      return const [];
    }
    return [
      for (final row in rows)
        if (row is Map<String, dynamic>)
          row
        else if (row is Map)
          row.cast<String, dynamic>(),
    ];
  }

  Future<Map<String, dynamic>> documentAppearance(
    String token,
    String companyId,
  ) async {
    final response = await _send(
      'GET',
      'companies/$companyId/document-appearance',
      token,
    );
    return _okMap(response);
  }

  Future<Map<String, dynamic>> saveDocumentAppearance(
    String token,
    String companyId, {
    required String logoKey,
    String? defaultStampMarkId,
    String? defaultSignatureMarkId,
  }) async {
    final response = await _send(
      'PUT',
      'companies/$companyId/document-appearance',
      token,
      body: jsonEncode({
        'logo_key': logoKey,
        'default_stamp_mark_id': defaultStampMarkId,
        'default_signature_mark_id': defaultSignatureMarkId,
      }),
      write: true,
    );
    return _okMap(response, write: true);
  }

  Future<Map<String, dynamic>> createDocumentMark(
    String token,
    String companyId, {
    required String kind,
    required String name,
    required String fileName,
    required List<int> bytes,
    required String contentType,
  }) async {
    final body = await _markUpload(
      token,
      'companies/$companyId/document-marks',
      fileName: fileName,
      bytes: bytes,
      contentType: contentType,
      fields: {'kind': kind, 'name': name},
    );
    return _markBody(body);
  }

  Future<Map<String, dynamic>> replaceDocumentMark(
    String token,
    String companyId,
    String markId, {
    required String fileName,
    required List<int> bytes,
    required String contentType,
  }) async {
    final body = await _markUpload(
      token,
      'companies/$companyId/document-marks/$markId/replacement',
      fileName: fileName,
      bytes: bytes,
      contentType: contentType,
    );
    return _markBody(body);
  }

  Future<Map<String, dynamic>> renameDocumentMark(
    String token,
    String companyId,
    String markId,
    String name,
  ) async {
    final response = await _send(
      'POST',
      'companies/$companyId/document-marks/$markId/rename',
      token,
      body: jsonEncode({'name': name}),
      write: true,
    );
    return _okMap(response, write: true);
  }

  Future<Map<String, dynamic>> archiveDocumentMark(
    String token,
    String companyId,
    String markId,
  ) async {
    final response = await _send(
      'POST',
      'companies/$companyId/document-marks/$markId/archive',
      token,
      body: '{}',
      write: true,
    );
    return _okMap(response, write: true);
  }

  Future<List<int>> documentMarkBytes(
    String token,
    String companyId,
    String versionId,
  ) async {
    final request = http.Request(
      'GET',
      scopedUri(
        baseUri,
        'GET',
        'companies/$companyId/document-mark-versions/$versionId/content',
        scope,
      ),
    );
    request.headers['authorization'] = 'Bearer $token';
    final streamed = await client.send(request).timeout(timeout);
    final response = await http.Response.fromStream(streamed);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw const LedgerException(
        'The stamp or signature image could not be loaded.',
      );
    }
    return response.bodyBytes;
  }

  Future<Map<String, dynamic>> documentMarkUse(
    String token,
    String companyId,
    String sourceKind,
    String sourceId,
  ) async {
    final response = await _send(
      'GET',
      'companies/$companyId/document-mark-uses/$sourceKind/$sourceId',
      token,
    );
    return _okMap(response);
  }

  Future<Map<String, dynamic>> saveDocumentMarkUse(
    String token,
    String companyId, {
    required String sourceKind,
    required String sourceId,
    String? stampVersionId,
    String? signatureVersionId,
  }) async {
    final response = await _send(
      'PUT',
      'companies/$companyId/document-mark-uses/$sourceKind/$sourceId',
      token,
      body: jsonEncode({
        'stamp_version_id': stampVersionId,
        'signature_version_id': signatureVersionId,
      }),
      write: true,
    );
    return _okMap(response, write: true);
  }

  Map<String, dynamic> _markBody(Map<String, dynamic> body) {
    final mark = body['mark'];
    if (mark is Map<String, dynamic>) {
      return mark;
    }
    if (mark is Map) {
      return mark.cast<String, dynamic>();
    }
    throw const LedgerException('The stamp or signature was not saved.');
  }

  Future<Map<String, dynamic>> _markUpload(
    String token,
    String path, {
    required String fileName,
    required List<int> bytes,
    required String contentType,
    Map<String, String> fields = const {},
  }) async {
    final request = http.MultipartRequest(
      'POST',
      scopedUri(baseUri, 'POST', path, scope),
    );
    request.headers['authorization'] = 'Bearer $token';
    request.fields.addAll(fields);
    request.files.add(
      http.MultipartFile.fromBytes(
        'file',
        bytes,
        filename: fileName,
        contentType: MediaType.parse(contentType),
      ),
    );
    final streamed = await client.send(request).timeout(timeout);
    final response = await http.Response.fromStream(streamed);
    return _okMap(response, write: true);
  }

  Future<Map<String, dynamic>> organizationBalances(
    String token,
    String companyId, {
    required String asOf,
    required List<String> ids,
  }) async {
    final query = Uri(queryParameters: {'as_of': asOf, 'ids': ids.join(',')})
        .query;
    final response = await _send(
      'GET',
      'companies/$companyId/organization-balances?$query',
      token,
    );
    return _okMap(response);
  }

  Future<Map<String, dynamic>> contacts(
    String token,
    String companyId, {
    String? query,
    String? registrationId,
    String? verticalId,
    bool archived = false,
  }) async {
    final parameters = <String, String>{
      if (query != null && query.trim().isNotEmpty) 'q': query.trim(),
      if (registrationId != null && registrationId.isNotEmpty)
        'registration_id': registrationId,
      if (verticalId != null && verticalId.isNotEmpty) 'vertical_id': verticalId,
      if (archived) 'archived': 'true',
    };
    final suffix = parameters.isEmpty
        ? ''
        : '?${Uri(queryParameters: parameters).query}';
    final response = await _send(
      'GET',
      'companies/$companyId/contacts$suffix',
      token,
    );
    return _okMap(response);
  }

  Future<Map<String, dynamic>> contact(
    String token,
    String companyId,
    String organizationId,
  ) async {
    final response = await _send(
      'GET',
      'companies/$companyId/contacts/$organizationId',
      token,
    );
    return _okMap(response);
  }

  Future<Map<String, dynamic>> createEnquiry(
    String token,
    String companyId,
    String organizationId,
    Map<String, Object?> body,
  ) async {
    final response = await _send(
      'POST',
      'companies/$companyId/contacts/$organizationId/enquiries',
      token,
      body: jsonEncode(body),
      write: true,
    );
    return _okMap(response, write: true);
  }

  Future<Map<String, dynamic>> enquiry(
    String token,
    String companyId,
    String enquiryId,
  ) async {
    final response = await _send(
      'GET',
      'companies/$companyId/enquiries/$enquiryId',
      token,
    );
    return _okMap(response);
  }

  Future<Map<String, dynamic>> convertEnquiry(
    String token,
    String companyId,
    String enquiryId,
    Map<String, Object?> body,
  ) async {
    final response = await _send(
      'POST',
      'companies/$companyId/enquiries/$enquiryId/invoice',
      token,
      body: jsonEncode(body),
      write: true,
    );
    return _okMap(response, write: true);
  }

  Future<Map<String, dynamic>> createOrganization(
    String token,
    String companyId,
    Map<String, Object> party,
  ) async {
    final response = await _send(
      'POST',
      'companies/$companyId/organizations',
      token,
      body: jsonEncode(party),
      write: true,
    );
    return _okMap(response);
  }

  Future<Map<String, dynamic>> organizationDuplicates(
    String token,
    String companyId,
  ) async {
    final response = await _send(
      'GET',
      'companies/$companyId/organization-duplicates',
      token,
    );
    return _okMap(response);
  }

  Future<Map<String, dynamic>> deactivateOrganization(
    String token,
    String companyId,
    String organizationId,
  ) async {
    final response = await _send(
      'POST',
      'companies/$companyId/organizations/$organizationId/deactivate',
      token,
    );
    return _okMap(response);
  }

  Future<Map<String, dynamic>> updateOrganization(
    String token,
    String companyId,
    String organizationId,
    Map<String, Object> party,
  ) async {
    final response = await _send(
      'PATCH',
      'companies/$companyId/organizations/$organizationId',
      token,
      body: jsonEncode(party),
    );
    return _okMap(response);
  }

  Future<List<Map<String, dynamic>>> organizationContacts(
    String token,
    String companyId,
    String organizationId,
  ) async {
    final response = await _send(
      'GET',
      'companies/$companyId/organizations/$organizationId/contacts',
      token,
    );
    final rows = _okMap(response)['contacts'];
    if (rows is! List<dynamic>) {
      throw const LedgerException('The contact list was incomplete.');
    }
    return rows.cast<Map<String, dynamic>>();
  }

  Future<void> createContact(
    String token,
    String companyId,
    String organizationId, {
    required String name,
    required String email,
  }) async {
    final response = await _send(
      'POST',
      'companies/$companyId/organizations/$organizationId/contacts',
      token,
      body: jsonEncode({'name': name, 'email': email}),
    );
    _okMap(response);
  }

  Future<JournalEntry> journal(
    String token,
    String companyId,
    String journalId,
  ) async {
    final response = await _send(
      'GET',
      'companies/$companyId/journals/$journalId',
      token,
    );
    return _journal(_okMap(response));
  }

  Future<JournalEntry> saveDraft(
    String token,
    String companyId, {
    String? journalId,
    int? version,
    required String? accountingDate,
    required String description,
    required String? reference,
    required List<Map<String, String>> lines,
  }) async {
    final payload = {
      'accounting_date': accountingDate,
      'description': description,
      'reference': reference,
      'lines': lines,
      'version': ?version,
      if (journalId == null) 'vertical_id': scope.verticalId,
    };
    final response = await _send(
      journalId == null ? 'POST' : 'PUT',
      journalId == null
          ? 'companies/$companyId/journals'
          : 'companies/$companyId/journals/$journalId',
      token,
      body: jsonEncode(payload),
    );
    return _journal(_okMap(response));
  }

  Future<void> cancelDraft(
    String token,
    String companyId,
    String journalId,
    int version,
  ) async {
    final response = await _send(
      'POST',
      'companies/$companyId/journals/$journalId/cancel',
      token,
      body: jsonEncode({'version': version}),
    );
    _okMap(response);
  }

  Future<JournalEntry> postJournal(
    String token,
    String companyId,
    String journalId, {
    required int version,
    required String idempotencyKey,
  }) async {
    final response = await _send(
      'POST',
      'companies/$companyId/journals/$journalId/post',
      token,
      body: jsonEncode({'version': version, 'idempotency_key': idempotencyKey}),
      write: true,
    );
    return _journal(_okMap(response, write: true));
  }

  Future<Map<String, dynamic>> recordAction(
    String token,
    String companyId,
    String path,
    Map<String, Object?> body,
  ) async {
    final response = await _send(
      'POST',
      'companies/$companyId/$path',
      token,
      body: jsonEncode(body),
      write: true,
    );
    return _okMap(response, write: true);
  }

  Future<JournalEntry> reverseJournal(
    String token,
    String companyId,
    String journalId, {
    required String idempotencyKey,
    required String accountingDate,
    required String reason,
  }) async {
    final response = await _send(
      'POST',
      'companies/$companyId/journals/$journalId/reverse',
      token,
      body: jsonEncode({
        'idempotency_key': idempotencyKey,
        'accounting_date': accountingDate,
        'reason': reason,
      }),
      write: true,
    );
    return _journal(_okMap(response, write: true));
  }

  LedgerAccount _account(Map<String, dynamic> json) {
    return LedgerAccount(
      id: json['id'] as String,
      code: json['code'] as String,
      name: json['name'] as String,
      accountType: json['account_type'] as String,
      reportingCategory: json['reporting_category'] as String,
      active: json['active'] == true,
      cashEquivalent: json['is_cash_equivalent'] == true,
      archived: json['archived'] == true,
    );
  }

  JournalEntry _journal(Map<String, dynamic> json) {
    final rows = json['lines'];
    if (rows is! List<dynamic>) {
      throw const LedgerException('The journal was incomplete.');
    }
    return JournalEntry(
      id: json['id'] as String,
      accountingDate: json['accounting_date'] as String?,
      description: json['description'] as String? ?? '',
      reference: json['reference'] as String?,
      state: json['state'] as String? ?? '',
      version: json['version'] as int? ?? 0,
      postedNumber: json['posted_number'] as int?,
      reversalOfJournalId: json['reversal_of_journal_id'] as String?,
      reversedByJournalId: json['reversed_by_journal_id'] as String?,
      reversalReason: json['reversal_reason'] as String?,
      debitTotal: json['debit_total'] as String? ?? '0.000',
      creditTotal: json['credit_total'] as String? ?? '0.000',
      settlementDocumentKind: json['settlement_document_kind'] as String?,
      settlementDocumentId: json['settlement_document_id'] as String?,
      lines: rows.map((row) {
        final line = row as Map<String, dynamic>;
        return JournalLine(
          accountId: line['account_id'] as String,
          accountCode: line['account_code'] as String? ?? '',
          accountName: line['account_name'] as String? ?? '',
          description: line['description'] as String? ?? '',
          debit: line['debit'] as String? ?? '0.000',
          credit: line['credit'] as String? ?? '0.000',
          accountActive: line['account_active'] == true,
        );
      }).toList(),
    );
  }

  /// One page of the company's audit history, newest first.
  Future<Map<String, dynamic>> auditEvents(
    String token,
    String companyId,
    Map<String, String> filter, {
    String? cursor,
  }) async {
    final query = Uri(queryParameters: {...filter, 'cursor': ?cursor}).query;
    final response = await _send(
      'GET',
      'companies/$companyId/audit-events?$query',
      token,
    );
    return _okMap(response);
  }

  Future<List<int>> auditCsv(
    String token,
    String companyId,
    Map<String, String> filter,
  ) async {
    final query = Uri(queryParameters: filter).query;
    final response = await _send(
      'GET',
      'companies/$companyId/audit-events.csv?$query',
      token,
    );
    if (response.statusCode != 200) {
      _okMap(response);
    }
    return response.bodyBytes;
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
      final code = decoded['error'];
      final field = decoded['field'];
      final matches = decoded['matches'];
      throw LedgerException(
        message is String && message.isNotEmpty
            ? message
            : 'The request was not accepted.',
        statusCode: response.statusCode,
        code: code is String ? code : null,
        field: field is String ? field : null,
        matches: matches is List
            ? [
                for (final match in matches)
                  if (match is Map<String, dynamic>)
                    match
                  else if (match is Map)
                    match.cast<String, dynamic>(),
              ]
            : const [],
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
    request.headers['content-type'] = 'application/json';
    request.headers['authorization'] = 'Bearer $token';
    if (body != null) {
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
