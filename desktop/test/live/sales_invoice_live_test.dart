// Measures the real Sales screen against a running server.
//
// Skipped unless ZOOM_LIVE_BASE is set. It signs in, then for each run mounts
// the Sales invoice screen and records every request it makes, how many bytes
// came back, and how long staff wait for rows, detail, the editor, a draft
// save, and Back. Saving writes to the server, so point it at a disposable
// copy of the books, never at the business database.
//
// ZOOM_LIVE_BASE      server address, for example http://127.0.0.1:8083
// ZOOM_LIVE_USER      username
// ZOOM_LIVE_PASSWORD  password
// ZOOM_LIVE_COMPANY   company id
// ZOOM_LIVE_RUNS      runs per condition (default 50)
// ZOOM_LIVE_RTT_MS    emulated round trip added to every request (default 0)
// ZOOM_LIVE_KBPS      emulated download speed in kilobits per second (0 = off)
// ZOOM_LIVE_PILOT     on or off. This is the mode the isolated server must be
//                     in. The screen follows the flag that server returns in
//                     features.invoice_list_pilot, and this test fails if that
//                     flag or the list route disagrees with ZOOM_LIVE_PILOT.
//                     It does not turn the pilot on by itself.
// ZOOM_LIVE_ROLE      accountant (default) or viewer
// ZOOM_LIVE_SAVE      on (default) or off: include Edit, Save, and Back
// ZOOM_LIVE_OUT       file the JSON results are written to
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:zoom_accounting/ledger_api.dart';
import 'package:zoom_accounting/sales_api.dart';
import 'package:zoom_accounting/sales_screen.dart';

final _env = Platform.environment;

class _Call {
  _Call(this.method, this.path, this.start);

  final String method;
  final String path;
  final int start;
  int end = -1;
  int status = 0;
  int bytes = 0;
  String phase = '';
  String? body;

  Map<String, Object?> toJson() => {
    'method': method,
    'path': path,
    'start_us': start,
    'end_us': end,
    'status': status,
    'bytes': bytes,
    'phase': phase,
  };
}

/// Runs every request in the root zone so real sockets and timers work inside
/// a widget test, and optionally adds an emulated network delay.
class _Recorder extends http.BaseClient {
  _Recorder(this._inner, this.watch, {required this.rtt, required this.kbps});

  final http.Client _inner;
  final Stopwatch watch;
  final Duration rtt;
  final int kbps;
  final calls = <_Call>[];
  var inFlight = 0;
  var lastActivity = 0;
  var phase = '';

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final call = _Call(
      request.method,
      request.url.hasQuery
          ? '${request.url.path}?${request.url.query}'
          : request.url.path,
      watch.elapsedMicroseconds,
    )..phase = phase;
    calls.add(call);
    inFlight += 1;
    lastActivity = watch.elapsedMicroseconds;
    try {
      final result = await Zone.root.run(() => _perform(request));
      call
        ..status = result.$1
        ..bytes = result.$3.length;
      if (request.method == 'GET' &&
          (request.url.path.endsWith('/invoices') ||
              request.url.path.endsWith('/invoice-rows'))) {
        call.body = utf8.decode(result.$3);
      }
      return http.StreamedResponse(
        Stream.value(result.$3),
        result.$1,
        headers: result.$2,
        request: request,
      );
    } finally {
      call.end = watch.elapsedMicroseconds;
      inFlight -= 1;
      lastActivity = watch.elapsedMicroseconds;
    }
  }

  Future<(int, Map<String, String>, List<int>)> _perform(
    http.BaseRequest request,
  ) async {
    final response = await _inner.send(request);
    final bytes = await response.stream.toBytes();
    final transfer = kbps <= 0
        ? Duration.zero
        : Duration(microseconds: (bytes.length * 8 * 1000000) ~/ (kbps * 1000));
    final delay = rtt + transfer;
    if (delay > Duration.zero) {
      await Future<void>.delayed(delay);
    }
    return (response.statusCode, response.headers, bytes);
  }
}

double _ms(int micros) => micros / 1000.0;

void main() {
  final base = _env['ZOOM_LIVE_BASE'];
  final runs = int.tryParse(_env['ZOOM_LIVE_RUNS'] ?? '') ?? 50;
  final rtt = Duration(
    milliseconds: int.tryParse(_env['ZOOM_LIVE_RTT_MS'] ?? '') ?? 0,
  );
  final kbps = int.tryParse(_env['ZOOM_LIVE_KBPS'] ?? '') ?? 0;
  final pilot = _env['ZOOM_LIVE_PILOT'] == 'on';
  final role = _env['ZOOM_LIVE_ROLE'] ?? 'accountant';
  final save = _env['ZOOM_LIVE_SAVE'] != 'off';

  testWidgets(
    'Sales invoices: rows, detail, edit, save, and back',
    (tester) async {
      HttpOverrides.global = null;
      tester.view.physicalSize = const Size(1600, 2400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final watch = Stopwatch()..start();
      final inner = IOClient(HttpClient());
      final recorder = _Recorder(inner, watch, rtt: rtt, kbps: kbps);
      final baseUri = Uri.parse(base!);
      final companyId = _env['ZOOM_LIVE_COMPANY']!;

      Future<Map<String, dynamic>> raw(
        String method,
        String path, {
        String? token,
        Object? body,
      }) async {
        final request = http.Request(method, baseUri.resolve(path));
        if (token != null) {
          request.headers['authorization'] = 'Bearer $token';
        }
        if (body != null) {
          request.headers['content-type'] = 'application/json';
          request.body = jsonEncode(body);
        }
        final response = await http.Response.fromStream(
          await recorder.send(request),
        );
        if (response.body.isEmpty) {
          return {};
        }
        return jsonDecode(response.body) as Map<String, dynamic>;
      }

      // Sign-in and Home, replayed in the order the client makes them.
      final signIn = <double>[];
      final home = <double>[];
      final homeBytes = <int>[];
      final homeCalls = <int>[];
      late String token;
      var serverPilot = false;
      await tester.runAsync(() async {
        for (var run = 0; run < 3; run++) {
          recorder.phase = 'signin';
          final started = watch.elapsedMicroseconds;
          final login = await raw(
            'POST',
            'login',
            body: {
              'username': _env['ZOOM_LIVE_USER'],
              'password': _env['ZOOM_LIVE_PASSWORD'],
            },
          );
          token = login['token'] as String;
          await raw('GET', 'companies', token: token);
          final company = await raw(
            'GET',
            'companies/$companyId',
            token: token,
          );
          final features = company['features'];
          serverPilot =
              features is Map && features['invoice_list_pilot'] == true;
          await raw('GET', 'companies/$companyId/verticals', token: token);
          signIn.add(_ms(watch.elapsedMicroseconds - started));

          recorder.phase = 'home';
          final first = recorder.calls.length;
          final homeStarted = watch.elapsedMicroseconds;
          final today = DateTime.now().toIso8601String().substring(0, 10);
          final year = '${DateTime.now().year}-01-01';
          final reminders = raw(
            'GET',
            'companies/$companyId/obligations',
            token: token,
          );
          for (final path in [
            'invoices',
            'invoices?state=issued&limit=1&from=$year&to=$today',
            'reports/receivables-control?as_of=$today',
            'reports/payables-control?as_of=$today',
            'control-accounts',
            'reports/trial-balance?to=$today',
            'bills',
            'bank-accounts',
          ]) {
            await raw('GET', 'companies/$companyId/$path', token: token);
          }
          home.add(_ms(watch.elapsedMicroseconds - homeStarted));
          await raw('GET', 'companies/$companyId/asset-dashboard', token: token);
          await reminders;
          final made = recorder.calls.sublist(first);
          homeCalls.add(made.length);
          homeBytes.add(made.fold(0, (sum, call) => sum + call.bytes));
        }
      });

      expect(
        serverPilot,
        pilot,
        reason:
            'ZOOM_LIVE_PILOT is ${pilot ? 'on' : 'off'}, but this server reports '
            'features.invoice_list_pilot=$serverPilot. Stop. This run would '
            'measure the wrong list. Use an isolated backend: set '
            'ZOOM_INVOICE_LIST_PILOT=${pilot ? 'on' : 'off'} and restart it. '
            'Do not change the server staff are using.',
      );

      final ledger = LedgerApi(client: recorder, baseUri: baseUri);
      final sales = SalesApi(client: recorder, baseUri: baseUri);

      Future<bool> waitFor(bool Function() ready, {int limitMs = 30000}) async {
        final until = watch.elapsedMilliseconds + limitMs;
        while (watch.elapsedMilliseconds < until) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 2)),
          );
          await tester.pump();
          if (ready()) {
            return true;
          }
        }
        return false;
      }

      Future<void> quiet() async {
        await waitFor(
          () =>
              recorder.inFlight == 0 &&
              watch.elapsedMicroseconds - recorder.lastActivity > 400000,
        );
      }

      bool rowsReady() =>
          find
              .byWidgetPredicate(
                (widget) =>
                    widget.key is ValueKey<String> &&
                    (widget.key! as ValueKey<String>).value.startsWith(
                      'row-actions-',
                    ),
              )
              .evaluate()
              .isNotEmpty ||
          find.byKey(const Key('sales-empty')).evaluate().isNotEmpty;

      final phases = <String, List<Map<String, Object?>>>{};
      void record(String phase, int started, int usable, int first) {
        final made = recorder.calls.sublist(first);
        final before = made.where((call) => call.start <= usable).toList();
        (phases[phase] ??= []).add({
          'usable_ms': _ms(usable - started),
          'settled_ms': _ms(watch.elapsedMicroseconds - started),
          'requests': made.length,
          'requests_before_usable': before.length,
          'bytes': made.fold<int>(0, (sum, call) => sum + call.bytes),
          'bytes_before_usable': before.fold<int>(
            0,
            (sum, call) => sum + call.bytes,
          ),
          'errors': made.where((call) => call.status >= 400).length,
          'writes': made.where((call) => call.method != 'GET').length,
          'paths': [for (final call in made) '${call.method} ${call.path}'],
        });
      }

      Future<void> step(
        String phase,
        Future<void> Function() action,
        bool Function() ready,
      ) async {
        recorder.phase = phase;
        final first = recorder.calls.length;
        final started = watch.elapsedMicroseconds;
        await action();
        final ok = await waitFor(ready);
        expect(ok, isTrue, reason: '$phase did not become usable');
        final usable = watch.elapsedMicroseconds;
        await quiet();
        record(phase, started, usable, first);
      }

      for (var run = 0; run < runs; run++) {
        await step(
          'sales_open',
          () => tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: SingleChildScrollView(
                  child: SalesScreen(
                    key: ValueKey('run-$run'),
                    ledger: ledger,
                    sales: sales,
                    token: token,
                    companyId: companyId,
                    companyName: 'Live company',
                    role: role,
                    invoiceListPilot: serverPilot,
                  ),
                ),
              ),
            ),
          ),
          rowsReady,
        );
        final opened = (phases['sales_open']!.last['paths'] as List)
            .cast<String>();
        final lists = opened
            .where(
              (path) =>
                  path.contains('/invoice-rows?') || path.contains('/invoices?'),
            )
            .toList();
        expect(
          lists,
          hasLength(1),
          reason: 'Sales open did not make exactly one list request: $opened',
        );
        final wanted = serverPilot ? '/invoice-rows?' : '/invoices?';
        expect(
          lists.single.contains(wanted),
          isTrue,
          reason:
              'ZOOM_LIVE_PILOT is ${pilot ? 'on' : 'off'} but Sales requested '
              '${lists.single}. Expected a path containing $wanted.',
        );

        final list = recorder.calls.lastWhere((call) => call.body != null);
        final page = jsonDecode(list.body!) as Map<String, dynamic>;
        final rows = (page['invoices'] as List).cast<Map<String, dynamic>>();
        if (rows.isEmpty) {
          await tester.pumpWidget(const SizedBox());
          continue;
        }
        final number = '${rows.first['document_number'] ?? ''}'.trim();
        final firstLabel = number.isEmpty ? 'Draft' : number;

        await step('detail', () async {
          final target = find.text(firstLabel).first;
          await tester.ensureVisible(target);
          await tester.tap(target);
        }, () => find.byKey(const Key('sales-lines')).evaluate().isNotEmpty);

        await step(
          'back_from_detail',
          () async => tester.tap(find.text('Back to the list').first),
          rowsReady,
        );

        if (save && rows.first['state'] == 'draft') {
          await step('detail_draft', () async {
            final target = find.text(firstLabel).first;
            await tester.ensureVisible(target);
            await tester.tap(target);
          }, () => find.text('Edit draft').evaluate().isNotEmpty);

          await step('edit', () async {
            final target = find.text('Edit draft').first;
            await tester.ensureVisible(target);
            await tester.tap(target);
          }, () => find.text('Save draft').evaluate().isNotEmpty);

          await step('save', () async {
            final target = find.text('Save draft').first;
            await tester.ensureVisible(target);
            await tester.tap(target);
          }, () => find.text('Draft saved.').evaluate().isNotEmpty);

          await step('back_from_editor', () async {
            final target = find.text('Back to invoices').first;
            await tester.ensureVisible(target);
            await tester.tap(target);
          }, rowsReady);
        }

        await tester.pumpWidget(const SizedBox());
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }

      final out = _env['ZOOM_LIVE_OUT'];
      final result = {
        'base': base,
        'pilot': pilot,
        'server_invoice_list_pilot': serverPilot,
        'role': role,
        'runs': runs,
        'rtt_ms': rtt.inMilliseconds,
        'kbps': kbps,
        'sign_in_ms': signIn,
        'home_ms': home,
        'home_requests': homeCalls,
        'home_bytes': homeBytes,
        'phases': phases,
      };
      if (out != null && out.isNotEmpty) {
        File(out).writeAsStringSync(
          const JsonEncoder.withIndent(' ').convert(result),
        );
      }
      await tester.runAsync(() async => inner.close());
    },
    skip: base == null || base.isEmpty,
    timeout: const Timeout(Duration(minutes: 30)),
  );
}
