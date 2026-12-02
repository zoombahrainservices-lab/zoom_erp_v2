import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http_parser/http_parser.dart';

import 'ledger_api.dart';
import 'local_files_types.dart';
import 'sales_api.dart';

/// Lifecycle statuses shared by the project list, All Projects Summary,
/// and project create/edit. Codes are what the API stores.
const projectStatuses = <(String, String)>[
  ('pending', 'Pending'),
  ('planned', 'Planned'),
  ('in_progress', 'In progress'),
  ('done', 'Completed'),
  ('cancelled', 'Cancelled'),
];

String projectStatusLabel(String stage) {
  for (final status in projectStatuses) {
    if (status.$1 == stage) {
      return status.$2;
    }
  }
  return stage;
}

String _storedText(Object? value) {
  if (value == null) return '';
  return '$value'.trim();
}

/// Projects whose stored vertical matches the selection.
///
/// [verticalId] is the vertical chosen in the company list. `unassigned`
/// keeps records that have no vertical. A project number is never read.
List<Map<String, dynamic>> projectsMatchingVertical(
  List<Map<String, dynamic>> rows, {
  String? verticalId,
  String? code,
  bool unassigned = false,
}) {
  if (unassigned) {
    return [
      for (final row in rows)
        if (_storedText(row['vertical_id']).isEmpty &&
            _storedText(row['vertical_code']).isEmpty)
          row,
    ];
  }
  final id = _storedText(verticalId);
  if (id.isNotEmpty) {
    return [
      for (final row in rows)
        if (_storedText(row['vertical_id']) == id) row,
    ];
  }
  final wanted = _storedText(code).toUpperCase();
  if (wanted.isEmpty || wanted == 'ALL') {
    return rows;
  }
  return [
    for (final row in rows)
      if (_storedText(row['vertical_code']).toUpperCase() == wanted) row,
  ];
}

/// A confirmed amount is shown as the server sent it, including 0.000.
/// A missing figure is not turned into zero.
String postedFigure(Object? value) {
  if (value == null) {
    return '—';
  }
  final text = '$value'.trim();
  return text.isEmpty ? '—' : text;
}

/// The dates project figures cover. Lifetime counts every posted line with
/// cash as of today; As of counts lines up to one date with cash on that date;
/// Period counts lines from a start to an end date with cash at the end.
class ProjectWindow {
  const ProjectWindow.lifetime() : basis = 'lifetime', from = null, to = null;
  const ProjectWindow.asOf(String date)
    : basis = 'as_of',
      from = null,
      to = date;
  const ProjectWindow.period(String this.from, String this.to)
    : basis = 'period';

  final String basis;
  final String? from;
  final String? to;

  Map<String, String?> get query => switch (basis) {
    'lifetime' => {'basis': basis},
    'as_of' => {'basis': basis, 'as_of': to},
    _ => {'basis': basis, 'from': from, 'to': to},
  };

  String get label => switch (basis) {
    'lifetime' => 'Lifetime',
    'as_of' => 'As of $to',
    _ => 'Period $from to $to',
  };

  @override
  bool operator ==(Object other) =>
      other is ProjectWindow &&
      other.basis == basis &&
      other.from == from &&
      other.to == to;

  @override
  int get hashCode => Object.hash(basis, from, to);
}

/// Jobs, job attribution, receivables, and the transaction register. Every
/// figure is calculated by the server; the client only shows it.
class JobsApi {
  JobsApi(this.sales);

  final SalesApi sales;

  String _query(Map<String, String?> parameters) {
    final kept = {
      for (final entry in parameters.entries)
        if (entry.value != null && entry.value!.trim().isNotEmpty)
          entry.key: entry.value!.trim(),
    };
    return kept.isEmpty ? '' : '?${Uri(queryParameters: kept).query}';
  }

  Future<Map<String, dynamic>> jobs(
    String token,
    String companyId, {
    String? search,
    String? stage,
    String? responsible,
    String? organizationId,
    String? verticalCode,
    String? verticalId,
    ProjectWindow? window,
  }) {
    return sales.get(
      token,
      'companies/$companyId/jobs${_query({'search': search, 'stage': stage, 'responsible': responsible, 'organization_id': organizationId, 'vertical': verticalId, 'vertical_code': verticalCode, ...?window?.query})}',
    );
  }

  Future<Map<String, dynamic>> job(
    String token,
    String companyId,
    String jobId, {
    ProjectWindow window = const ProjectWindow.lifetime(),
  }) {
    return sales.get(
      token,
      'companies/$companyId/jobs/$jobId${_query(window.query)}',
    );
  }

  Future<Map<String, dynamic>> previewRecurring(
    String token,
    String companyId,
    Map<String, Object?> body,
  ) {
    return sales.command(token, companyId, 'recurring-project-preview', body);
  }

  Future<Map<String, dynamic>> endAgreement(
    String token,
    String companyId,
    String jobId,
  ) {
    return sales.command(token, companyId, 'jobs/$jobId/end-agreement', const {});
  }

  /// Copies the customer and route into a new shipment with a new OPS number.
  Future<Map<String, dynamic>> repeatShipment(
    String token,
    String companyId,
    String jobId,
    String idempotencyKey,
  ) {
    return sales.command(
      token,
      companyId,
      'jobs/$jobId/repeat-shipment',
      {'idempotency_key': idempotencyKey},
    );
  }

  Future<Map<String, dynamic>> saveJob(
    String token,
    String companyId,
    Map<String, Object?> body, {
    String? id,
    int? version,
  }) {
    if (id == null) {
      return sales.command(token, companyId, 'jobs', body);
    }
    return sales.saveDocument(
      token,
      companyId,
      'jobs',
      body,
      id: id,
      version: version,
    );
  }

  Future<List<Map<String, dynamic>>> lines(
    String token,
    String companyId,
    String jobId, {
    ProjectWindow window = const ProjectWindow.lifetime(),
  }) async {
    final json = await sales.get(
      token,
      'companies/$companyId/jobs/$jobId/lines${_query(window.query)}',
    );
    return rows(json['lines']);
  }

  Future<Map<String, dynamic>> documents(
    String token,
    String companyId,
    String jobId, {
    ProjectWindow window = const ProjectWindow.lifetime(),
  }) {
    return sales.get(
      token,
      'companies/$companyId/jobs/$jobId/documents${_query(window.query)}',
    );
  }

  Future<Map<String, dynamic>> suggestions(
    String token,
    String companyId,
    String jobId,
  ) {
    return sales.get(token, 'companies/$companyId/jobs/$jobId/suggestions');
  }

  Future<Map<String, dynamic>> answerSuggestion(
    String token,
    String companyId,
    String jobId, {
    required String kind,
    required String documentId,
    required bool confirm,
  }) {
    return sales.command(
      token,
      companyId,
      'jobs/$jobId/suggestions/${confirm ? 'confirm' : 'dismiss'}',
      {'document_kind': kind, 'document_id': documentId},
    );
  }

  Future<Map<String, dynamic>> allocate(
    String token,
    String companyId,
    String jobId, {
    required String sourceKind,
    required String sourceLineId,
    required String percent,
    String note = '',
  }) {
    return sales.command(token, companyId, 'jobs/$jobId/allocations', {
      'source_kind': sourceKind,
      'source_line_id': sourceLineId,
      'percent': percent,
      'note': note,
    });
  }

  Future<Map<String, dynamic>> releaseAllocation(
    String token,
    String companyId,
    String allocationId,
  ) {
    return sales.command(
      token,
      companyId,
      'job-allocations/$allocationId/release',
      const {},
    );
  }

  Future<Map<String, dynamic>> replaceAllocation(
    String token,
    String companyId,
    String allocationId, {
    required String percent,
    String note = '',
  }) {
    return sales.command(
      token,
      companyId,
      'job-allocations/$allocationId/replace',
      {'percent': percent, 'note': note},
    );
  }

  /// The posted lines of one document with their current job shares.
  Future<Map<String, dynamic>> source(
    String token,
    String companyId,
    String kind,
    String documentId, {
    String? asOf,
  }) {
    return sales.get(
      token,
      'companies/$companyId/job-sources/$kind/$documentId${_query({'as_of': asOf})}',
    );
  }

  /// The header job, and for invoices the salesperson and service date.
  static final _linkLoads = <String, Future<Map<String, dynamic>>>{};

  Future<Map<String, dynamic>> link(
    String token,
    String companyId,
    String kind,
    String documentId,
  ) {
    final path = 'companies/$companyId/job-links/$kind/$documentId';
    // The invoice editor and its project section ask for the same link together.
    return _linkLoads[path] ??= sales.get(token, path).whenComplete(() {
      _linkLoads.remove(path);
    });
  }

  Future<Map<String, dynamic>> saveLink(
    String token,
    String companyId,
    String kind,
    String documentId,
    Map<String, Object?> body,
  ) {
    return sales.saveDocument(
      token,
      companyId,
      'job-links/$kind',
      body,
      id: documentId,
    );
  }

  /// The projects an invoice counts toward, with each project's whole
  /// figures when the member's role includes project costs.
  Future<Map<String, dynamic>> invoiceProjectSummary(
    String token,
    String companyId,
    String invoiceId, {
    ProjectWindow window = const ProjectWindow.lifetime(),
  }) {
    return sales.get(
      token,
      'companies/$companyId/invoices/$invoiceId/project-summary${_query(window.query)}',
    );
  }

  /// Links a whole invoice, bill, or expense to a project. A draft takes the
  /// project on its header; a posted document is shared at 100 percent.
  Future<Map<String, dynamic>> linkDocument(
    String token,
    String companyId,
    String jobId, {
    required String kind,
    required String documentId,
  }) {
    return sales.command(token, companyId, 'jobs/$jobId/documents/link', {
      'document_kind': kind,
      'document_id': documentId,
    });
  }

  /// Stores the activity on a draft without changing its job or salesperson.
  Future<void> saveActivity(
    String token,
    String companyId,
    String kind,
    String documentId,
    String activityId,
  ) async {
    final current = await link(token, companyId, kind, documentId);
    final row = (current['link'] as Map?)?.cast<String, dynamic>() ?? const {};
    await saveLink(token, companyId, kind, documentId, {
      'job_id': row['job_id'],
      if (kind == 'sales_invoice')
        'responsible_user_id': row['responsible_user_id'],
      if (kind == 'sales_invoice') 'service_date': row['service_date'],
      'classification': {'activity_id': activityId},
    });
  }

  Future<Map<String, dynamic>> receivables(
    String token,
    String companyId,
    Map<String, String?> parameters,
  ) {
    return sales.get(
      token,
      'companies/$companyId/receivables/register${_query(parameters)}',
    );
  }

  Future<Map<String, dynamic>> receivableCustomers(
    String token,
    String companyId,
    Map<String, String?> parameters,
  ) {
    return sales.get(
      token,
      'companies/$companyId/receivables/customers${_query(parameters)}',
    );
  }

  Future<Map<String, dynamic>> transactions(
    String token,
    String companyId,
    Map<String, String?> parameters,
  ) {
    return sales.get(
      token,
      'companies/$companyId/reports/transactions${_query(parameters)}',
    );
  }

  /// Match extracted rows to existing documents. `writes` in the response is
  /// false. This does not save a link and does not create a document.
  Future<Map<String, dynamic>> previewAllocationImport(
    String token,
    String companyId,
    String jobId, {
    List<Map<String, Object?>> rows = const [],
    bool excludeDrafts = true,
    String? fileName,
    List<int>? fileBytes,
  }) {
    final path = 'companies/$companyId/jobs/$jobId/allocation-import/preview';
    if (fileBytes != null) {
      return _allocationSend(
        token,
        path,
        fileName: fileName ?? 'allocations.csv',
        fileBytes: fileBytes,
        fields: {'exclude_drafts': excludeDrafts ? 'true' : 'false'},
      );
    }
    return _allocationSend(
      token,
      path,
      jsonBody: {'exclude_drafts': excludeDrafts, 'rows': rows},
    );
  }

  /// Link only the rows the review accepted. The body is the confirm contract:
  /// `exclude_drafts` and `links`.
  Future<Map<String, dynamic>> confirmAllocationImport(
    String token,
    String companyId,
    String jobId,
    Map<String, Object?> body,
  ) {
    return _allocationSend(
      token,
      'companies/$companyId/jobs/$jobId/allocation-import/confirm',
      jsonBody: body,
      write: true,
    );
  }

  /// Search posted documents for Find existing cost. Selecting a hit does not
  /// write and does not change the document's payee or customer.
  Future<Map<String, dynamic>> existingAllocationCosts(
    String token,
    String companyId,
    String jobId, {
    String? kind,
    String? query,
  }) {
    return sales.get(
      token,
      'companies/$companyId/jobs/$jobId/allocation-import/existing${_query({'kind': kind, 'q': query})}',
    );
  }

  Future<Map<String, dynamic>> _allocationSend(
    String token,
    String path, {
    Map<String, Object?>? jsonBody,
    String? fileName,
    List<int>? fileBytes,
    Map<String, String> fields = const {},
    bool write = false,
  }) async {
    final uri = scopedUri(sales.baseUri, 'POST', path, sales.scope);
    final http.BaseRequest request;
    if (fileBytes != null) {
      final multipart = http.MultipartRequest('POST', uri);
      multipart.fields.addAll(fields);
      multipart.files.add(
        http.MultipartFile.fromBytes(
          'file',
          fileBytes,
          filename: fileName,
          contentType: MediaType.parse(uploadContentType(fileName ?? 'file')),
        ),
      );
      request = multipart;
    } else {
      final jsonRequest = http.Request('POST', uri);
      jsonRequest.headers['content-type'] = 'application/json';
      jsonRequest.body = jsonEncode(jsonBody ?? const {});
      request = jsonRequest;
    }
    request.headers['authorization'] = 'Bearer $token';
    try {
      final streamed = await sales.client
          .send(request)
          .timeout(
            fileBytes != null ? const Duration(minutes: 2) : sales.timeout,
          );
      final response = await http.Response.fromStream(streamed);
      return _allocationOk(response, write: write);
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
    } on LedgerException {
      rethrow;
    }
  }

  Map<String, dynamic> _allocationOk(
    http.Response response, {
    required bool write,
  }) {
    if (response.statusCode == 401) {
      throw const LedgerException('Sign in again.', statusCode: 401);
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      String message = write
          ? 'The request was not accepted.'
          : 'The information could not be loaded.';
      String? code;
      try {
        final decoded = jsonDecode(response.body);
        if (decoded is Map) {
          if (decoded['message'] is String &&
              (decoded['message'] as String).isNotEmpty) {
            message = decoded['message'] as String;
          }
          if (decoded['error'] is String) {
            code = decoded['error'] as String;
          }
        }
      } on FormatException {
        code = null;
      }
      throw LedgerException(
        message,
        statusCode: response.statusCode,
        code: code,
      );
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

  /// The internal project financial report. A blank [from] covers the whole
  /// project up to [to]. [export] returns every detail row for a download.
  Future<Map<String, dynamic>> projectInternalReport(
    String token,
    String companyId,
    String jobId, {
    String? from,
    String? to,
    bool export = false,
  }) {
    return sales.get(
      token,
      'companies/$companyId/jobs/$jobId/reports/internal${_query({'from': from, 'to': to, if (export) 'export': 'true'})}',
    );
  }

  /// One more page of a detail section of the internal report.
  Future<Map<String, dynamic>> projectReportSection(
    String token,
    String companyId,
    String jobId,
    String section, {
    String? from,
    String? to,
    required int offset,
    int limit = 25,
  }) {
    return sales.get(
      token,
      'companies/$companyId/jobs/$jobId/reports/internal${_query({'from': from, 'to': to, 'section': section, 'offset': '$offset', 'limit': '$limit'})}',
    );
  }

  /// Clients that can receive a statement for this project.
  Future<Map<String, dynamic>> projectClients(
    String token,
    String companyId,
    String jobId,
  ) {
    return sales.get(token, 'companies/$companyId/jobs/$jobId/reports/clients');
  }

  /// Every authorized project in one grouped query. Nothing is requested until
  /// staff open the summary. [export] returns every matching row.
  Future<Map<String, dynamic>> projectPortfolio(
    String token,
    String companyId, {
    String? from,
    String? to,
    String? search,
    String? stage,
    int? offset,
    int? limit,
    bool export = false,
  }) {
    return sales.get(
      token,
      'companies/$companyId/jobs/reports/summary${_query({'from': from, 'to': to, 'search': search, 'stage': stage, if (offset != null) 'offset': '$offset', if (limit != null) 'limit': '$limit', if (export) 'export': 'true'})}',
    );
  }

  /// The complete internal project report. [export] returns every detail row
  /// and every permitted document for the download.
  Future<Map<String, dynamic>> completeProjectReport(
    String token,
    String companyId,
    String jobId, {
    String? from,
    String? to,
    bool export = false,
    String? section,
    int? offset,
    int? limit,
  }) {
    return sales.get(
      token,
      'companies/$companyId/jobs/$jobId/reports/complete${_query({'from': from, 'to': to, if (export) 'export': 'true', 'section': section, if (offset != null) 'offset': '$offset', if (limit != null) 'limit': '$limit'})}',
    );
  }

  /// The client project statement. It holds only what the client may see.
  Future<Map<String, dynamic>> clientProjectStatement(
    String token,
    String companyId,
    String jobId, {
    String? organizationId,
    String? from,
    String? to,
  }) {
    return sales.get(
      token,
      'companies/$companyId/jobs/$jobId/reports/client-statement${_query({'organization_id': organizationId, 'from': from, 'to': to})}',
    );
  }

  static List<Map<String, dynamic>> rows(Object? value) => [
    if (value is List)
      for (final row in value)
        if (row is Map<String, dynamic>) row,
  ];
}
