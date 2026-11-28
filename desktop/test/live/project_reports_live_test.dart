// Downloads the project reports from a running server, the way the Reports
// tab does, and saves them to this computer's Downloads folder.
//
// Skipped unless ZOOM_LIVE_BASE is set. The reports are read-only, but point
// it at a disposable copy of the books with a development account.
//
// ZOOM_LIVE_BASE      server address, for example http://127.0.0.1:8181
// ZOOM_LIVE_USER      username
// ZOOM_LIVE_PASSWORD  password
// ZOOM_LIVE_COMPANY   company id
// ZOOM_LIVE_PROJECT   project code with two clients (default MIT)
// ZOOM_LIVE_FROM      first day of the internal report (default 2026-01-01)
// ZOOM_LIVE_TO        last day (default 2026-03-31)
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:zoom_accounting/document_images.dart';
import 'package:zoom_accounting/jobs_api.dart';
import 'package:zoom_accounting/ledger_api.dart';
import 'package:zoom_accounting/local_files.dart';
import 'package:zoom_accounting/project_reports_export.dart';
import 'package:zoom_accounting/sales_api.dart';

final _env = Platform.environment;

void main() {
  final base = _env['ZOOM_LIVE_BASE'];

  testWidgets('project reports download from the server', (tester) async {
    HttpOverrides.global = null;
    await tester.runAsync(() async {
      final client = IOClient(HttpClient());
      final baseUri = Uri.parse(base!);
      final company = _env['ZOOM_LIVE_COMPANY']!;
      final code = _env['ZOOM_LIVE_PROJECT'] ?? 'MIT';
      final from = _env['ZOOM_LIVE_FROM'] ?? '2026-01-01';
      final to = _env['ZOOM_LIVE_TO'] ?? '2026-03-31';
      final login = await client.post(
        baseUri.resolve('login'),
        headers: {'content-type': 'application/json'},
        body: jsonEncode({
          'username': _env['ZOOM_LIVE_USER'],
          'password': _env['ZOOM_LIVE_PASSWORD'],
        }),
      );
      expect(login.statusCode, 200, reason: login.body);
      final token = (jsonDecode(login.body) as Map)['token'] as String;
      final jobs = JobsApi(SalesApi(client: client, baseUri: baseUri));
      final ledger = LedgerApi(client: client, baseUri: baseUri);
      final list = JobsApi.rows((await jobs.jobs(token, company))['jobs']);
      final job = list.firstWhere((row) => row['code'] == code);
      final jobId = job['id'] as String;
      final logo = await companyLogoPng(ledger, token, company);
      final saved = <String>[];

      final internal = await jobs.projectInternalReport(
        token,
        company,
        jobId,
        from: from,
        to: to,
        export: true,
      );
      saved.add(
        await saveToDownloads(
          internalReportFilename(internal, 'pdf'),
          await buildInternalReportPdf(internal, logoPng: logo),
        ),
      );
      saved.add(
        await saveToDownloads(
          internalReportFilename(internal, 'xlsx'),
          buildInternalReportXlsx(internal),
        ),
      );

      final clients = JobsApi.rows(
        (await jobs.projectClients(token, company, jobId))['clients'],
      );
      for (final row in clients) {
        final statement = await jobs.clientProjectStatement(
          token,
          company,
          jobId,
          organizationId: row['organization_id'] as String,
          from: '2026-03-01',
          to: to,
        );
        saved.add(
          await saveToDownloads(
            clientStatementFilename(statement),
            await buildClientStatementPdf(statement, logoPng: logo),
          ),
        );
      }
      final hidden = await http.get(
        baseUri.resolve('companies/$company/jobs/$jobId/reports/internal'),
      );
      expect(hidden.statusCode, 401);
      for (final line in saved) {
        // ignore: avoid_print
        print(line);
      }
      // ignore: avoid_print
      print('summary ${jsonEncode(internal['summary'])}');
    });
  }, skip: base == null || base.isEmpty);
}
