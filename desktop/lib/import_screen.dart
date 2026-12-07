import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import 'amount_input.dart';
import 'money.dart';
import 'file_drop.dart';
import 'import_api.dart';
import 'jobs_api.dart';
import 'ledger_api.dart';
import 'ledger_page.dart';
import 'local_files.dart';
import 'project_allocation_import.dart';
import 'sales_api.dart';
import 'sales_math.dart';
import 'zoom_design.dart';

/// Guided import. Validation and file reading never create a customer,
/// invoice, bill, receipt, payment, or opening.
class ImportScreen extends StatefulWidget {
  const ImportScreen({
    required this.api,
    required this.token,
    required this.companyId,
    required this.canWrite,
    this.initialType,
    this.verticalId,
    this.pickFiles,
    this.jobs,
    this.companyName,
    super.key,
  });

  final ImportApi api;
  final String token;
  final String companyId;
  final bool canWrite;
  final String? initialType;
  final String? verticalId;
  final Future<List<PickedLocalFile>> Function()? pickFiles;
  final JobsApi? jobs;
  final String? companyName;

  @override
  State<ImportScreen> createState() => _ImportScreenState();
}

class _ImportScreenState extends State<ImportScreen> {
  final _source = TextEditingController();
  final _accountCode = TextEditingController();
  final _cutoff = TextEditingController();
  final _profile = TextEditingController();
  final _target = TextEditingController();
  final _pastedSheet = TextEditingController();
  final Map<String, String> _categoryChoice = {};
  final Map<String, TextEditingController> _categoryNames = {};
  final Map<String, TextEditingController> _leftOutFields = {};
  Map<String, dynamic>? _catalogue;
  Map<String, dynamic>? _body;
  Map<String, String> _fieldColumns = {};
  List<String> _headers = const [];
  int _headerRow = 1;
  bool _createParties = false;
  bool _onAccount = false;
  String? _type;
  String _dateOrder = '';
  final Map<String, String> _taxAnswers = {};
  String _decimal = '.';
  String _thousands = ',';
  final bool _excelDates = true;
  bool _historical = false;
  bool _validOnly = false;
  bool _reviews = false;
  bool _busy = false;
  int? _uploadSent;
  int? _uploadTotal;
  var _waitId = 0;
  int _done = 0;
  int _total = 0;
  bool _more = false;
  bool _advanced = false;
  bool _autoDraft = false;
  String? _error;
  String? _notice;
  List<Map<String, dynamic>> _sessions = const [];
  List<Map<String, dynamic>> _batch = const [];

  @override
  void initState() {
    super.initState();
    _type = widget.initialType;
    _loadCatalogue();
    _loadSessions();
  }

  @override
  void dispose() {
    _source.dispose();
    _accountCode.dispose();
    _cutoff.dispose();
    _profile.dispose();
    _target.dispose();
    _pastedSheet.dispose();
    for (final controller in _categoryNames.values) {
      controller.dispose();
    }
    for (final controller in _leftOutFields.values) {
      controller.dispose();
    }
    super.dispose();
  }

  Map<String, dynamic> get _session =>
      (_body?['session'] as Map?)?.cast<String, dynamic>() ?? {};

  List<Map<String, dynamic>> get _sheets => _maps(_body?['sheets']);

  List<Map<String, dynamic>> get _documents => _maps(_body?['documents']);

  List<Map<String, dynamic>> get _issues => _maps(_body?['issues']);

  List<Map<String, dynamic>> get _outcomes => _maps(_body?['outcomes']);

  List<Map<String, dynamic>> get _types {
    final types = _maps(_body?['types'] ?? _catalogue?['types']);
    if (types.any((type) => type['id'] == projectAllocationImportType)) {
      return types;
    }
    return [
      ...types,
      {'id': projectAllocationImportType, 'label': 'Project allocations'},
    ];
  }

  JobsApi? _allocationJobs;

  JobsApi get _jobs =>
      widget.jobs ??
      (_allocationJobs ??= JobsApi(
        SalesApi(
          client: widget.api.client,
          baseUri: widget.api.baseUri,
          scope: widget.api.scope,
          timeout: widget.api.timeout,
        ),
      ));

  Future<void> _loadCatalogue() async {
    try {
      final catalogue = await widget.api.capabilities(
        widget.token,
        widget.companyId,
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _catalogue = catalogue;
        _type ??= _firstType(catalogue);
      });
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
    }
  }

  bool get _typeLocked =>
      widget.initialType != null && widget.initialType!.isNotEmpty;

  Future<void> _loadSessions() async {
    try {
      final body = await widget.api.sessions(
        widget.token,
        widget.companyId,
        type: _typeLocked ? widget.initialType : null,
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _sessions = _maps(body['sessions']);
      });
    } on LedgerException {
      return;
    }
  }

  String? _firstType(Map<String, dynamic> catalogue) {
    final types = _maps(catalogue['types']);
    if (types.isEmpty) {
      return null;
    }
    return types.first['id'] as String?;
  }

  Future<void> _run(Future<Map<String, dynamic>> Function() action) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final body = await action();
      if (!mounted) {
        return;
      }
      setState(() {
        _body = body;
        _busy = false;
        _uploadSent = null;
        _uploadTotal = null;
      });
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() {
          _busy = false;
          _uploadSent = null;
          _uploadTotal = null;
          _error = error.message;
        });
      }
    }
  }

  Future<void> _start() async {
    final type = _type;
    if (type == null) {
      setState(() => _error = 'Choose an import type.');
      return;
    }
    if (type == projectAllocationImportType) {
      return;
    }
    _batch = const [];
    _taxAnswers.clear();
    await _run(
      () => widget.api.start(
        widget.token,
        widget.companyId,
        importType: type,
        sourceSystem: _source.text.trim(),
        verticalId: widget.verticalId,
        historical: _historical,
        cutoffDate: _cutoff.text.trim().isEmpty ? null : _cutoff.text.trim(),
      ),
    );
  }

  String _csvCell(String value) {
    if (value.contains(',') ||
        value.contains('"') ||
        value.contains('\n') ||
        value.contains('\r')) {
      return '"${value.replaceAll('"', '""')}"';
    }
    return value;
  }

  Future<void> _usePastedSheet() async {
    final sessionId = _session['id'] as String?;
    if (sessionId == null) {
      return;
    }
    final text = _pastedSheet.text.replaceAll('\r\n', '\n').trim();
    if (text.isEmpty) {
      setState(
        () => _error = 'Paste the rows from Excel or Google Sheets first.',
      );
      return;
    }
    final csv = [
      for (final line in text.split('\n'))
        line.contains('\t') ? line.split('\t').map(_csvCell).join(',') : line,
    ].join('\n');
    await _acceptFiles([
      PickedLocalFile(
        name: 'google-sheet.csv',
        bytes: Uint8List.fromList(utf8.encode('$csv\n')),
      ),
    ]);
  }

  Future<void> _upload() async {
    final sessionId = _session['id'] as String?;
    if (sessionId == null) {
      return;
    }
    final picked = await (widget.pickFiles ?? pickImportFiles)();
    if (picked.isEmpty || !mounted) {
      return;
    }
    await _acceptFiles(picked);
  }

  Future<String?> _askFileIntent(int count) {
    final files = count == 1 ? 'this file' : '$count files';
    return showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('What should happen to the file?'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'Nothing is posted. Choose one action for $files.',
              style: ZoomType.body,
            ),
            const SizedBox(height: ZoomSpace.field),
            ZoomOutlineButton(
              label: 'Just upload the file',
              onPressed: () => Navigator.pop(context, 'store'),
            ),
            const SizedBox(height: ZoomSpace.chip),
            ZoomOutlineButton(
              label: 'Extract the file',
              onPressed: () => Navigator.pop(context, 'extract'),
            ),
            const SizedBox(height: ZoomSpace.chip),
            ZoomPrimaryButton(
              label: 'Upload and extract',
              onPressed: () => Navigator.pop(context, 'both'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _acceptFiles(List<PickedLocalFile> picked) async {
    final sessionId = _session['id'] as String?;
    if (sessionId == null || picked.isEmpty) {
      return;
    }
    final intent = await _askFileIntent(picked.length);
    if (intent == null || !mounted) {
      return;
    }
    final waitId = _waitId;
    setState(() {
      _busy = true;
      _error = null;
      _uploadSent = 0;
      _uploadTotal = picked.first.bytes.length;
    });
    final results = <String>[];
    final extraBodies = <Map<String, dynamic>>[];
    final type = _session['import_type'] as String? ?? _type;
    Map<String, dynamic>? firstBody;
    try {
      firstBody = await widget.api.upload(
        widget.token,
        widget.companyId,
        sessionId,
        fileName: picked.first.name,
        bytes: picked.first.bytes,
        intent: intent,
        onProgress: (sent, total) {
          if (!mounted || waitId != _waitId) {
            return;
          }
          setState(() {
            _uploadSent = sent;
            _uploadTotal = total;
          });
        },
      );
      results.add(
        '${picked.first.name}: staged for review. Nothing was posted.',
      );
    } on LedgerException catch (error) {
      results.add('${picked.first.name}: ${error.message}');
    }
    if (picked.length > 1 && mounted && waitId == _waitId) {
      for (final file in picked.skip(1)) {
        if (type == null) {
          results.add(
            '${file.name}: Choose an import type. This file was not dropped.',
          );
          continue;
        }
        try {
          final started = await widget.api.start(
            widget.token,
            widget.companyId,
            importType: type,
            sourceSystem: _source.text.trim(),
            verticalId: widget.verticalId,
          );
          final extra = (started['session'] as Map?)?['id'] as String?;
          if (extra == null) {
            results.add('${file.name}: The import could not be started.');
            continue;
          }
          final uploaded = await widget.api.upload(
            widget.token,
            widget.companyId,
            extra,
            fileName: file.name,
            bytes: file.bytes,
            intent: intent,
            onProgress: (sent, total) {
              if (mounted && waitId == _waitId) {
                setState(() {
                  _uploadSent = sent;
                  _uploadTotal = total;
                });
              }
            },
          );
          if (type == 'detected_documents') {
            extraBodies.add(uploaded);
          }
          results.add('${file.name}: staged for review. Nothing was posted.');
        } on LedgerException catch (error) {
          results.add('${file.name}: ${error.message}');
        }
      }
    }
    if (!mounted || waitId != _waitId) {
      return;
    }
    await _loadSessions();
    if (!mounted || waitId != _waitId) {
      return;
    }
    final failed = results
        .where((line) => !line.contains('staged for review'))
        .length;
    setState(() {
      if (firstBody != null) {
        _body = firstBody;
      }
      if (type == 'detected_documents') {
        _batch = extraBodies;
      }
      _busy = false;
      _uploadSent = null;
      _uploadTotal = null;
      _notice = picked.length == 1
          ? results.join('\n')
          : 'Each file stays in the import type already chosen. A bad file does not remove the others.\n${results.join('\n')}';
      _error = failed == 0
          ? null
          : '$failed ${failed == 1 ? 'file' : 'files'} could not be read. The other files were kept.';
    });
    if (_autoDraft && _error == null) {
      await _importIfReady();
    }
  }

  void _stopWaiting() {
    setState(() {
      _waitId++;
      _busy = false;
      _uploadSent = null;
      _uploadTotal = null;
      _notice = 'The page is free again. The file can still finish on the server. Nothing is posted until you confirm the review.';
    });
  }

  String _uploadCaption() {
    final total = _uploadTotal;
    final sent = _uploadSent ?? 0;
    if (total == null || total == 0) {
      return 'Working on the file.';
    }
    if (sent >= total) {
      return 'Reading the file.';
    }
    return 'Uploading ${_fileSize(sent)} of ${_fileSize(total)}.';
  }

  String _fileSize(int bytes) {
    if (bytes < 1024) {
      return '$bytes B';
    }
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(0)} KB';
    }
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  Future<void> _readColumns() async {
    final sessionId = _session['id'] as String?;
    if (sessionId == null || _sheets.isEmpty) {
      return;
    }
    await _run(() => _saveRange(sessionId));
    if (!mounted || _error != null) {
      return;
    }
    try {
      final suggested = await widget.api.suggestions(
        widget.token,
        widget.companyId,
        sessionId,
      );
      if (!mounted) {
        return;
      }
      final headers = <String>[];
      final next = <String, String>{};
      for (final row in _maps(suggested['suggestions'])) {
        final header = '${row['header']}';
        headers.add(header);
        final target = row['target'];
        if (target is String &&
            target.isNotEmpty &&
            row['ambiguous'] != true &&
            !next.containsKey(target)) {
          next[target] = header;
        }
      }
      for (final entry in _fieldColumns.entries) {
        if (headers.contains(entry.value)) {
          next[entry.key] = entry.value;
        }
      }
      setState(() {
        _headers = headers;
        _fieldColumns = next;
      });
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() => _error = error.message);
      }
    }
  }

  Future<Map<String, dynamic>> _saveRange(String sessionId) {
    return widget.api.selection(widget.token, widget.companyId, sessionId, [
      for (final sheet in _sheets)
        {
          'id': sheet['id'],
          'included': sheet['included'] != false,
          'header_row': _headerRow,
          'data_start': _headerRow + 1,
          'data_end': sheet['row_count'] ?? _headerRow + 1,
          'include_hidden': sheet['include_hidden'] == true,
        },
    ]);
  }

  Future<void> _previewImport() async {
    final sessionId = _session['id'] as String?;
    if (sessionId == null) {
      return;
    }
    final missing = [
      for (final field in _requiredFields(
        _session['import_type'] as String? ?? _type,
      ))
        if ((_fieldColumns[field] ?? '').isEmpty) _fieldLabel(field),
    ];
    if (missing.isNotEmpty) {
      setState(() {
        _error =
            'Choose the ${missing.join(', ')} column${missing.length == 1 ? '' : 's'}. Nothing was saved.';
      });
      return;
    }
    final columns = <Map<String, Object>>[];
    for (final entry in _fieldColumns.entries) {
      final index = _headers.indexOf(entry.value);
      if (entry.value.isEmpty || index < 0) {
        continue;
      }
      columns.add({'column': index, 'target': entry.key});
    }
    await _run(() async {
      await _saveRange(sessionId);
      await widget.api.mapping(widget.token, widget.companyId, sessionId, {
        'columns': columns,
        'replacements': <Map<String, String>>[],
        'defaults': <Map<String, Object>>[],
        'date_order': _dateOrder.isEmpty ? null : _dateOrder,
        'decimal_separator': _decimal,
        'thousands_separator': _thousands,
        'excel_dates': _excelDates,
        'include_totals': false,
        'profile_name': _profile.text.trim().isEmpty
            ? null
            : _profile.text.trim(),
        'create_missing_parties': _createParties,
        'on_account': _onAccount,
      });
      return widget.api.validate(widget.token, widget.companyId, sessionId);
    });
  }

  /// Staff name the tax code for a percent the file shows when more than one
  /// code has that rate. The file is read again with that answer.
  Future<void> _answerTax(String percent, String? code) async {
    final sessionId = _session['id'] as String?;
    if (sessionId == null || code == null || code.isEmpty) {
      return;
    }
    _taxAnswers[percent] = code;
    await _run(
      () => widget.api.analyze(
        widget.token,
        widget.companyId,
        sessionId,
        dateOrder: _dateOrder,
        taxCodes: [
          for (final entry in _taxAnswers.entries)
            {'percent': entry.key, 'code': entry.value},
        ],
      ),
    );
  }

  Future<void> _setAction(Map<String, dynamic> document, String action) async {
    final sessionId = _session['id'] as String?;
    final documentId = document['id'] as String?;
    if (sessionId == null || documentId == null) {
      return;
    }
    final target = _target.text.trim();
    await _run(
      () => widget.api.updateDocument(
        widget.token,
        widget.companyId,
        sessionId,
        documentId,
        action: action,
        targetId: action == 'update' && target.isNotEmpty ? target : null,
        replaceTarget: action == 'update' && target.isNotEmpty,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final summary = (_session['summary'] as Map?)?.cast<String, dynamic>();
    final file = (_body?['file'] as Map?)?.cast<String, dynamic>();
    return LedgerPage(
      key: const Key('import-centre'),
      title: _actionTitle(_session['import_type'] as String? ?? _type),
      embedded: true,
      children: [
        ZoomNotice(_intro(_session['import_type'] as String? ?? _type)),
        const SizedBox(height: ZoomSpace.field),
        if (_notice != null)
          Padding(
            padding: const EdgeInsets.only(bottom: ZoomSpace.field),
            child: ZoomNotice(_notice!),
          ),
        if (_error != null) LedgerErrorText(_error),
        if (_session.isEmpty) _startCard() else _sessionCard(file, summary),
      ],
    );
  }

  Widget _startCard() {
    final openings = _type == 'party_openings';
    return ZoomSection(
      title: _actionTitle(_type),
      note: _startNote(_type),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          DropdownButtonFormField<String>(
            key: ValueKey('import-type-${_types.length}-$_type'),
            initialValue: _types.any((type) => type['id'] == _type)
                ? _type
                : null,
            decoration: const InputDecoration(
              labelText: 'What are you adding?',
            ),
            items: [
              for (final type in _types)
                DropdownMenuItem(
                  value: type['id'] as String,
                  child: Text(_actionTitle(type['id'] as String?)),
                ),
            ],
            onChanged: widget.canWrite && !_typeLocked
                ? (value) => setState(() => _type = value)
                : null,
          ),
          if (openings) ...[
            const SizedBox(height: ZoomSpace.field),
            TextField(
              controller: _cutoff,
              decoration: const InputDecoration(
                labelText: 'Cutoff date',
                helperText: 'YYYY-MM-DD. Opening balances use this date.',
              ),
            ),
          ],
          if (_sessions.isNotEmpty) ...[
            const SizedBox(height: ZoomSpace.field),
            Text(
              _typeLocked
                  ? 'Sessions for this import'
                  : 'All import sessions for this company',
              style: ZoomType.sectionTitle,
            ),
            for (final session in _sessions.take(12))
              ListTile(
                dense: true,
                title: Text(
                  '${_actionTitle(session['import_type'] as String?)} · ${session['status'] ?? ''}',
                ),
                subtitle: Text(
                  '${session['company_name'] ?? ''} · ${session['source_system'] ?? 'file'} · ${session['documents'] ?? 0} documents · ${session['exceptions'] ?? 0} exceptions · ${session['results'] ?? 0} saved',
                ),
                onTap: () {
                  _batch = const [];
                  _run(
                    () => widget.api.open(
                      widget.token,
                      widget.companyId,
                      '${session['id']}',
                    ),
                  );
                },
              ),
          ],
          if (_catalogue?['google_sheets'] is Map) ...[
            const SizedBox(height: ZoomSpace.field),
            ZoomNotice(
              '${(_catalogue?['google_sheets'] as Map)['detail'] ?? ''}',
            ),
          ],
          const SizedBox(height: ZoomSpace.field),
          if (_type == projectAllocationImportType)
            ProjectAllocationImport(
              key: const Key('project-allocation-import'),
              jobs: _jobs,
              token: widget.token,
              companyId: widget.companyId,
              companyName: widget.companyName,
              canWrite: widget.canWrite,
              pickFiles: widget.pickFiles,
            )
          else
            ZoomPrimaryButton(
              key: const Key('import-start'),
              label: _chooseLabel(_type),
              onPressed: !widget.canWrite || _busy ? null : _start,
            ),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              onPressed: () => setState(() => _more = !_more),
              child: Text(_more ? 'Hide extra settings' : 'Extra settings'),
            ),
          ),
          if (_more) ...[
            TextField(
              controller: _source,
              decoration: const InputDecoration(
                labelText: 'Source system',
                helperText: 'Only if the file has its own customer or invoice IDs. Leave it blank for a normal spreadsheet.',
              ),
            ),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Historical migration'),
              subtitle: const Text(
                'Use this when the file is old history and must not be counted again as an opening balance.',
              ),
              value: _historical,
              onChanged: (value) =>
                  setState(() => _historical = value ?? false),
            ),
            if (!openings)
              TextField(
                controller: _cutoff,
                decoration: const InputDecoration(
                  labelText: 'Cutoff date',
                  helperText: 'Optional. YYYY-MM-DD.',
                ),
              ),
            const SizedBox(height: ZoomSpace.field),
            _capabilityList(),
          ],
        ],
      ),
    );
  }

  Widget _sessionCard(
    Map<String, dynamic>? file,
    Map<String, dynamic>? summary,
  ) {
    final status = '${_session['status'] ?? ''}';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ZoomSection(
          title: file == null
              ? _chooseLabel(_session['import_type'] as String?)
              : '${file['original_name']}',
          note: file == null
              ? 'After the file opens, choose whether to store it, extract the text, or do both. Nothing is saved yet.'
              : status,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (file != null)
                Text('${file['format']} · ${file['byte_size']} bytes'),
              if ('${file?['note'] ?? ''}'.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: ZoomSpace.chip),
                  child: ZoomNotice('${file?['note']}'),
                ),
              const SizedBox(height: ZoomSpace.field),
              ZoomFileDrop(
                enabled: !_busy,
                multiple: true,
                detail: 'Excel, CSV, PDF, a scan, a photo, or Word. A program is not accepted.',
                onRejected: (message) => setState(() => _error = message),
                onFiles: _acceptFiles,
                child: ZoomPrimaryButton(
                  key: const Key('import-upload'),
                  label: file == null
                      ? _chooseLabel(_session['import_type'] as String?)
                      : 'Choose a different file',
                  onPressed: _busy ? null : _upload,
                ),
              ),
              const SizedBox(height: ZoomSpace.field),
              TextField(
                key: const Key('import-paste'),
                controller: _pastedSheet,
                minLines: 3,
                maxLines: 8,
                enabled: !_busy,
                decoration: const InputDecoration(
                  labelText: 'Paste from Excel or Google Sheets',
                  helperText: 'Copy the rows, including the headings, and paste them here. The sheet stays private. Nothing is sent to Google.',
                ),
              ),
              Align(
                alignment: Alignment.centerLeft,
                child: ZoomOutlineButton(
                  label: 'Use pasted rows',
                  onPressed: _busy ? null : _usePastedSheet,
                ),
              ),
              if (_uploadTotal != null) ...[
                const SizedBox(height: ZoomSpace.field),
                LinearProgressIndicator(
                  key: const Key('import-progress'),
                  value:
                      _uploadTotal == 0 || (_uploadSent ?? 0) >= _uploadTotal!
                      ? null
                      : (_uploadSent ?? 0) / _uploadTotal!,
                  minHeight: 8,
                  color: ZoomColors.action,
                  backgroundColor: ZoomColors.lineSoft,
                  borderRadius: BorderRadius.circular(8),
                ),
                const SizedBox(height: ZoomSpace.chip),
                Text(_uploadCaption(), style: ZoomType.muted),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton(
                    onPressed: _stopWaiting,
                    child: const Text('Stop waiting'),
                  ),
                ),
              ],
              const SizedBox(height: ZoomSpace.field),
              Align(
                alignment: Alignment.centerLeft,
                child: ZoomQuietButton(
                  label: 'Cancel between records',
                  onPressed: _busy ? null : () => _command(widget.api.cancel),
                ),
              ),
            ],
          ),
        ),
        if (summary?['analysis'] is Map) ...[
          const SizedBox(height: ZoomSpace.section),
          _analysisCard(summary!),
        ],
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton(
            onPressed: () => setState(() => _advanced = !_advanced),
            child: Text(
              _advanced ? 'Hide advanced mapping' : 'Advanced mapping',
            ),
          ),
        ),
        if (_advanced && _sheets.isNotEmpty) ...[
          const SizedBox(height: ZoomSpace.section),
          _sheetCard(),
        ],
        if (_documents.isNotEmpty) ...[
          const SizedBox(height: ZoomSpace.section),
          _documentCard(summary),
        ],
        if ((_session['import_type'] as String? ?? _type) == 'expenses' &&
            _leftOutDocuments().isNotEmpty) ...[
          const SizedBox(height: ZoomSpace.section),
          _leftOutCard(),
        ],
        if (_issues.isNotEmpty) ...[
          const SizedBox(height: ZoomSpace.section),
          _issueCard(),
        ],
      ],
    );
  }

  Future<void> _importNow() async {
    final sessionId = _session['id'] as String?;
    if (sessionId == null) {
      return;
    }
    final total = _knownTotal();
    setState(() {
      _busy = true;
      _done = 0;
      _total = total;
      _error = null;
      _notice = null;
    });
    final poll = Timer.periodic(const Duration(milliseconds: 400), (_) {
      _readProgress(sessionId);
    });
    try {
      final body = await widget.api.commit(
        widget.token,
        widget.companyId,
        sessionId,
        importValidOnly: true,
        reviewsAccepted: _acceptsOpenReviews,
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _body = body;
        _busy = false;
        _done = 0;
        _total = 0;
      });
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() {
          _busy = false;
          _done = 0;
          _total = 0;
          _error = error.message;
        });
      }
      return;
    } finally {
      poll.cancel();
    }
    if (!mounted || _error != null) {
      return;
    }
    if (_showExpenseCommitNotice()) {
      return;
    }
    final stopMessage = '${_body?['message'] ?? ''}'.trim();
    if (_session['status'] == 'interrupted' && stopMessage.isNotEmpty) {
      // A stopped save is not reported as a finished import.
      setState(() {
        _notice = null;
        _error = stopMessage;
      });
      return;
    }
    final saved = _outcomes
        .where((outcome) => outcome['undone'] != true)
        .length;
    final leftOut = _documents
        .where(
          (document) =>
              document['status'] == 'skipped' ||
              document['status'] == 'invalid' ||
              document['status'] == 'conflict',
        )
        .length;
    final errors = _issues
        .where((issue) => issue['severity'] == 'error')
        .toList();
    setState(() {
      if (saved == 0) {
        _notice = null;
        _error = errors.isEmpty
            ? 'The file was not imported. Nothing was saved.'
            : 'The file was not imported. ${errors.first['message']}';
      } else {
        final type = _session['import_type'] as String? ?? _type;
        final plural = _recordPlural(type);
        _notice =
            'Imported $saved draft $plural. They are saved. They are not posted.';
        _error = leftOut == 0
            ? null
            : '$leftOut ${leftOut == 1 ? _recordSingular(type) : plural} ${leftOut == 1 ? 'was' : 'were'} not imported. ${type == 'expenses'
                  ? 'They are listed below. Correct a row, then import it.'
                  : errors.isEmpty
                  ? ''
                  : errors.first['message']}';
      }
    });
  }

  bool _showExpenseCommitNotice() {
    final type = _session['import_type'] as String? ?? _type;
    final message = '${_body?['message'] ?? ''}'.trim();
    if (type != 'expenses' || message.isEmpty) {
      return false;
    }
    setState(() {
      _notice = message;
      _error = null;
    });
    return true;
  }

  int _knownTotal() {
    if (_documents.isNotEmpty) {
      return _documents.length;
    }
    final summary = (_session['summary'] as Map?)?.cast<String, dynamic>();
    final analysis = (summary?['analysis'] as Map?)?.cast<String, dynamic>();
    final count = _asCount(analysis?['invoice_count']);
    if (count > 0) {
      return count;
    }
    return _asCount(summary?['documents']);
  }

  int _asCount(Object? value) {
    if (value is int) {
      return value;
    }
    if (value is num) {
      return value.round();
    }
    return int.tryParse('$value') ?? 0;
  }

  Future<void> _readProgress(String sessionId) async {
    if (!_busy) {
      return;
    }
    try {
      final progress = await widget.api.progress(
        widget.token,
        widget.companyId,
        sessionId,
      );
      if (!mounted || !_busy) {
        return;
      }
      final done = _asCount(progress['done']);
      final total = _asCount(progress['total']);
      if (total <= 0) {
        return;
      }
      setState(() {
        if (done >= _done) {
          _done = done;
        }
        _total = total;
      });
    } catch (_) {
      // The save request is still running. A missed progress check does not stop it.
    }
  }

  Future<void> _resetTest() async {
    setState(() {
      _busy = true;
      _error = null;
      _notice = 'Removing the imported invoices.';
    });
    try {
      await widget.api.resetInvoices(widget.token, widget.companyId);
    } on LedgerException catch (error) {
      if (error.code != 'nothing_to_reset') {
        if (mounted) {
          setState(() {
            _busy = false;
            _notice = null;
            _error = error.message;
          });
        }
        return;
      }
    }
    final current = _session['id'] as String?;
    if (current != null) {
      try {
        await widget.api.cancel(widget.token, widget.companyId, current);
      } on LedgerException catch (error) {
        if (mounted) {
          setState(() {
            _busy = false;
            _notice = null;
            _error = error.message;
          });
        }
        return;
      }
    }
    if (!mounted) {
      return;
    }
    setState(() {
      _body = null;
      _busy = false;
      _notice =
          'The imported ${_recordPlural(_session['import_type'] as String? ?? _type)} were removed.';
      _error = null;
    });
  }

  Future<void> _importIfReady() async {
    if (_session['validated'] != true) {
      return;
    }
    final reviews = _issues.any((issue) => issue['severity'] == 'review');
    if (reviews && !_reviews) {
      return;
    }
    final sessionId = _session['id'] as String?;
    if (sessionId == null || _session['posts_immediately'] == true) {
      return;
    }
    await _command(
      (token, companyId, id) => widget.api.commit(
        token,
        companyId,
        id,
        importValidOnly: _validOnly,
        reviewsAccepted: _acceptsOpenReviews && (_reviews || !reviews),
      ),
    );
  }

  Widget _analysisCard(Map<String, dynamic> summary) {
    final analysis =
        (summary['analysis'] as Map?)?.cast<String, dynamic>() ?? {};
    final sheets = analysis['sheets'];
    final questions = analysis['questions'];
    final notes = analysis['notes'];
    final taxChoices = _maps(analysis['tax_choices']);
    return ZoomSection(
      title: 'What was recognized',
      note: 'This is the spreadsheet, not the database. Uploading this file again starts a new test. Nothing is saved until you import.',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(_recognizedSummary(summary, analysis)),
          if ((_session['import_type'] as String? ?? _type) == 'expenses')
            ..._categoryAmounts(summary, analysis),
          if (_isMoneyDocument(_session['import_type'] as String? ?? _type) &&
              analysis['unmatched_lines'] != null)
            Text(
              'Unmatched lines ${analysis['unmatched_lines']}. Matched parties stay on the document. A similar name is not linked.',
            ),
          const SizedBox(height: ZoomSpace.field),
          if (sheets is List)
            for (final sheet in sheets.whereType<Map>())
              Text('${sheet['name']}: ${sheet['role']} · ${sheet['reason']}'),
          if (notes is List)
            for (final note in notes.whereType<String>())
              if (!_categoryAmountNote(note, analysis))
                Padding(
                  padding: const EdgeInsets.only(top: ZoomSpace.chip),
                  child: Text(note, style: ZoomType.muted),
                ),
          if ('${analysis['reading'] ?? ''}'.isNotEmpty)
            Text(
              'Read with ${analysis['reading']}. OCR pages: ${analysis['ocr_pages'] ?? 0}. Model calls: ${analysis['model_calls'] ?? 0}.',
              key: const Key('import-reading'),
            ),
          if ('${analysis['local_ai'] ?? ''}'.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: ZoomSpace.chip),
              child: Text('${analysis['local_ai']}', style: ZoomType.muted),
            ),
          if (questions is List && questions.isNotEmpty) ...[
            const SizedBox(height: ZoomSpace.field),
            for (final question in questions.whereType<String>())
              Text(question, style: ZoomType.muted),
            if (analysis['date_question'] == true)
              DropdownButtonFormField<String>(
                key: ValueKey('import-date-answer-$_dateOrder'),
                initialValue: _dateOrder,
                decoration: const InputDecoration(
                  labelText: 'Date order for this file',
                ),
                items: const [
                  DropdownMenuItem(value: '', child: Text('Not chosen')),
                  DropdownMenuItem(
                    value: 'dmy',
                    child: Text('Day / month / year'),
                  ),
                  DropdownMenuItem(
                    value: 'mdy',
                    child: Text('Month / day / year'),
                  ),
                ],
                onChanged: (value) => setState(() => _dateOrder = value ?? ''),
              ),
            for (final choice in taxChoices)
              DropdownButtonFormField<String>(
                key: Key('import-tax-answer-${choice['percent']}'),
                initialValue: _taxAnswers['${choice['percent']}'],
                decoration: InputDecoration(
                  labelText: 'Tax code for ${choice['percent']}% lines',
                  helperText: 'Choosing a code reads the file again. Row changes are cleared.',
                ),
                items: [
                  for (final code in _maps(choice['codes']))
                    DropdownMenuItem(
                      value: '${code['code']}',
                      child: Text('${code['name']}'),
                    ),
                ],
                onChanged: _busy
                    ? null
                    : (value) => _answerTax('${choice['percent']}', value),
              ),
          ],
          if (_issues.any((issue) => issue['severity'] == 'error') &&
              _outcomes.isEmpty)
            Padding(
              padding: const EdgeInsets.only(top: ZoomSpace.field),
              child: Text(
                'This ${_recordSingular(_session['import_type'] as String? ?? _type)} will be left out. ${_issues.firstWhere((issue) => issue['severity'] == 'error')['message']}',
              ),
            ),
          const SizedBox(height: ZoomSpace.field),
          Row(
            children: [
              Expanded(
                child: _ImportProgressButton(
                  key: const Key('import-save'),
                  done: _done,
                  total: _total,
                  busy: _busy,
                  label:
                      'Import ${_recordPlural(_session['import_type'] as String? ?? _type)}',
                  onPressed: _importNow,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: ZoomOutlineButton(
                  key: const Key('import-reset'),
                  label: 'Reset',
                  onPressed: _busy ? null : _resetTest,
                ),
              ),
            ],
          ),
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text(
              'Save drafts automatically when every check passes',
            ),
            subtitle: const Text(
              'This does not post a journal. Turn it on only for this file.',
            ),
            value: _autoDraft,
            onChanged: (value) async {
              setState(() => _autoDraft = value ?? false);
              if (_autoDraft) {
                await _importIfReady();
              }
            },
          ),
        ],
      ),
    );
  }

  Widget _sheetCard() {
    final type = _session['import_type'] as String? ?? _type ?? '';
    final rowCount = _sheets.fold<int>(
      1,
      (largest, sheet) => ((sheet['row_count'] as int?) ?? 1) > largest
          ? sheet['row_count'] as int
          : largest,
    );
    final headerChoices = rowCount < 1 ? 1 : (rowCount > 15 ? 15 : rowCount);
    return ZoomSection(
      title: 'Map the columns',
      note: 'Choose the columns, then preview. Without a source ID, rows group by customer and original number, and that grouping stays a review until you accept it. The same number for another party stays a separate document. Preview does not create a party, invoice, bill, receipt, payment, or opening.',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final sheet in _sheets)
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              title: Text('${sheet['name']} · ${sheet['row_count']} rows'),
              subtitle: const Text(
                'Blank rows, totals, and repeated headers are skipped. Hidden rows stay out.',
              ),
              value: sheet['included'] == true,
              onChanged: (value) {
                setState(() => sheet['included'] = value ?? false);
              },
            ),
          DropdownButtonFormField<int>(
            key: ValueKey('import-header-$_headerRow'),
            initialValue: _headerRow <= headerChoices ? _headerRow : 1,
            decoration: const InputDecoration(labelText: 'Header row'),
            items: [
              for (var row = 1; row <= headerChoices; row += 1)
                DropdownMenuItem(value: row, child: Text('Row $row')),
            ],
            onChanged: (value) => setState(() => _headerRow = value ?? 1),
          ),
          Align(
            alignment: Alignment.centerLeft,
            child: ZoomQuietButton(
              label: 'Read columns',
              onPressed: _busy ? null : _readColumns,
            ),
          ),
          DropdownButtonFormField<String>(
            key: const Key('import-date-order'),
            initialValue: _dateOrder,
            decoration: const InputDecoration(labelText: 'Date format'),
            items: const [
              DropdownMenuItem(
                value: '',
                child: Text('Ask when day and month are ambiguous'),
              ),
              DropdownMenuItem(value: 'dmy', child: Text('Day / month / year')),
              DropdownMenuItem(value: 'mdy', child: Text('Month / day / year')),
              DropdownMenuItem(value: 'ymd', child: Text('Year-month-day')),
            ],
            onChanged: (value) => setState(() => _dateOrder = value ?? ''),
          ),
          DropdownButtonFormField<String>(
            key: ValueKey('import-decimal-$_decimal'),
            initialValue: _decimal,
            decoration: const InputDecoration(labelText: 'Decimal separator'),
            items: const [
              DropdownMenuItem(value: '.', child: Text('1,234.500')),
              DropdownMenuItem(value: ',', child: Text('1.234,500')),
            ],
            onChanged: (value) {
              setState(() {
                _decimal = value ?? '.';
                _thousands = _decimal == '.' ? ',' : '.';
              });
            },
          ),
          if (_headers.isEmpty)
            const Text('Choose a file to map its columns.')
          else
            for (final field in _fieldsFor(type)) _columnMenu(field),
          if (type == 'customer_invoices' ||
              type == 'supplier_bills' ||
              type == 'expenses')
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Create a missing customer or supplier'),
              subtitle: const Text(
                'Only when the row has a billing address. A similar name is not created.',
              ),
              value: _createParties,
              onChanged: (value) =>
                  setState(() => _createParties = value ?? false),
            ),
          if (type == 'customer_receipts' || type == 'supplier_payments')
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Leave the amount on account'),
              subtitle: const Text(
                'A Paid label is not a settlement. Leave this off to allocate to an existing invoice or bill.',
              ),
              value: _onAccount,
              onChanged: (value) => setState(() => _onAccount = value ?? false),
            ),
          const SizedBox(height: ZoomSpace.field),
          ZoomPrimaryButton(
            key: const Key('import-map'),
            label: 'Preview',
            onPressed: _busy ? null : _previewImport,
          ),
        ],
      ),
    );
  }

  Widget _columnMenu(String field) {
    final needed = _requiredFields(_session['import_type'] as String? ?? _type)
        .contains(field);
    final current = _fieldColumns[field];
    return Padding(
      padding: const EdgeInsets.only(bottom: ZoomSpace.field),
      child: DropdownButtonFormField<String>(
        key: ValueKey('import-field-$field-$current-${_headers.join('|')}'),
        initialValue: _headers.contains(current) ? current : null,
        isExpanded: true,
        decoration: InputDecoration(
          labelText: '${_fieldLabel(field)}${needed ? '' : ' (optional)'}',
        ),
        items: [
          for (final header in _headers)
            DropdownMenuItem(value: header, child: Text(header)),
        ],
        onChanged: (value) {
          setState(() {
            if (value == null || value.isEmpty) {
              _fieldColumns.remove(field);
            } else {
              _fieldColumns[field] = value;
            }
          });
        },
      ),
    );
  }

  Widget _documentCard(Map<String, dynamic>? summary) {
    final posts = _session['posts_immediately'] == true;
    final type = _session['import_type'] as String? ?? _type ?? '';
    final file = (_body?['file'] as Map?)?.cast<String, dynamic>();
    return ZoomSection(
      title: 'Review',
      note: posts
          ? 'Confirming this review does not post. Post imported records is a separate step and uses the normal posting function.'
          : 'Confirming saves through the same functions as the screen. Invoices, bills, and expenses stay drafts.',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (summary != null)
            Text(
              'File total ${summary['file_total'] ?? ''} · calculated ${summary['calculated_total'] ?? ''} · difference ${summary['difference'] ?? ''}',
              key: const Key('import-reconciliation'),
            ),
          const SizedBox(height: ZoomSpace.field),
          const Text(
            'Preview only. Import when every row you want says ready. A problem on a row is not saved.',
          ),
          const SizedBox(height: ZoomSpace.field),
          ZoomTable(
            headers: _reviewHeaders(type),
            amountFrom: type == 'detected_documents'
                ? 6
                : type == 'expenses'
                ? 7
                : 3,
            amountUntil: type == 'expenses' ? 11 : null,
            empty: 'Preview a file to see ready and problem rows.',
            rows: _tableRows(type, file),
          ),
          if (type == 'expenses') ...[
            ..._totalReviewSection(),
            ..._duplicateReviewSection(),
            ..._partyReviewSection(),
            _expenseCategories(summary),
          ],
          const SizedBox(height: ZoomSpace.field),
          TextField(
            controller: _target,
            decoration: const InputDecoration(
              labelText: 'Existing record for Update',
              helperText: 'Paste the record id from the review. An empty value does not clear a field.',
            ),
          ),
          for (final source in _reviewSources.take(8))
            Wrap(
              spacing: ZoomSpace.button,
              children: [
                Text(
                  type == 'detected_documents'
                      ? '${source.file?['original_name'] ?? source.document['source_key']}'
                      : '${source.document['source_key']}',
                ),
                if (_offersCompany(source.issues, source.document))
                  ZoomQuietButton(
                    label: 'File in that company',
                    onPressed: _busy
                        ? null
                        : () => _offerCompany(
                            source.sessionId,
                            '${source.document['id']}',
                          ),
                  ),
                if (source.sessionId == _session['id'])
                  for (final action in const ['create', 'update', 'skip'])
                    ZoomQuietButton(
                      label: action,
                      onPressed: _busy
                          ? null
                          : () => _setAction(source.document, action),
                    ),
              ],
            ),
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('I accept the review notes'),
            value: _reviews,
            onChanged: (value) => setState(() => _reviews = value ?? false),
          ),
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text(
              'Import only complete valid records and skip every invalid document',
            ),
            subtitle: const Text(
              'Leave this off to stop the whole import until the blocking rows are corrected.',
            ),
            value: _validOnly,
            onChanged: (value) => setState(() => _validOnly = value ?? false),
          ),
          ZoomPrimaryButton(
            key: const Key('import-validate'),
            label: 'Preview again',
            onPressed: _busy ? null : _previewImport,
          ),
          const SizedBox(height: ZoomSpace.chip),
          ZoomPrimaryButton(
            key: const Key('import-commit'),
            label: posts ? 'Approve for posting' : 'Import records',
            onPressed: _busy || _session['validated'] != true
                ? null
                : _commitShown,
          ),
          if (summary != null)
            Padding(
              padding: const EdgeInsets.only(bottom: ZoomSpace.field),
              child: Text(
                '${summary['documents'] ?? 0} documents. File total ${summary['file_total'] ?? ''}. Calculated total ${summary['calculated_total'] ?? ''}. Difference ${summary['difference'] ?? ''}.',
                style: ZoomType.muted,
              ),
            ),
          if (posts) ...[
            const SizedBox(height: ZoomSpace.chip),
            const Text(
              'Post imported records posts only the reviewed records in this batch. Draft invoices, bills, and expenses are not posted here.',
              style: ZoomType.muted,
            ),
            const SizedBox(height: ZoomSpace.chip),
            ZoomPrimaryButton(
              key: const Key('import-post'),
              label: 'Post imported records',
              onPressed: _busy || _session['status'] != 'approved'
                  ? null
                  : () => _command(widget.api.post),
            ),
          ],
          const SizedBox(height: ZoomSpace.chip),
          ZoomQuietButton(
            label: 'Undo eligible records',
            onPressed: _busy ? null : () => _command(widget.api.undo),
          ),
        ],
      ),
    );
  }

  List<Map<String, dynamic>> _leftOutDocuments() {
    return _documents
        .where(
          (document) =>
              document['status'] == 'skipped' || document['action'] == 'skip',
        )
        .toList();
  }

  /// The server matched this row's import identity to an expense already in
  /// the books. It is never imported again from the file, edited or not.
  bool _alreadyImported(Map<String, dynamic> document) {
    return _issues.any(
      (issue) =>
          issue['document_id'] == document['id'] &&
          issue['code'] == 'duplicate_expense',
    );
  }

  ({String problem, String fix}) _leftOutExplanation(
    Map<String, dynamic> document,
  ) {
    final amount = _documentField(document, 'file_total').replaceAll(',', '');
    final parsed = double.tryParse(amount);
    if (parsed == 0) {
      return (
        problem: 'The total is zero.',
        fix: 'Zero is accepted for an expense. Import this row.',
      );
    }
    final id = document['id'];
    for (final issue in _issues) {
      if (issue['document_id'] == id &&
          '${issue['message']}'.trim().isNotEmpty) {
        final suggestion = '${issue['suggestion'] ?? ''}'.trim();
        return (
          problem: '${issue['message']}',
          fix: suggestion.isEmpty
              ? 'Correct this row, then import it.'
              : suggestion,
        );
      }
    }
    if (parsed == null || parsed < 0) {
      return (
        problem: 'The total is negative or could not be read, so this row was left out.',
        fix: 'Enter zero or a positive amount, then import this row.',
      );
    }
    return (
      problem: 'This expense was already saved from this file, so this row was left out.',
      fix: 'Open the existing expense to correct it. A separate expense that is not in this file is entered on the Expenses screen.',
    );
  }

  TextEditingController _leftOutField(
    Map<String, dynamic> document,
    String field,
  ) {
    final id = '${document['id']}';
    return _leftOutFields.putIfAbsent(
      '$id:$field',
      () => TextEditingController(text: _documentField(document, field)),
    );
  }

  Future<void> _importLeftOut(Map<String, dynamic> document) async {
    final sessionId = _session['id'] as String?;
    final documentId = document['id'] as String?;
    if (sessionId == null || documentId == null) {
      return;
    }
    if (_alreadyImported(document)) {
      setState(() {
        _error = 'This source row is already in the books. It is not imported again, even if it is edited.';
      });
      return;
    }
    final Map<String, String> fields;
    try {
      fields = {
        'document_key': _leftOutField(document, 'document_key').text.trim(),
        'document_date': _leftOutField(document, 'document_date').text.trim(),
        'expense_category': _leftOutField(
          document,
          'expense_category',
        ).text.trim(),
        'file_total': plainAmount(_leftOutField(document, 'file_total').text),
        'party_name': _leftOutField(document, 'party_name').text.trim(),
      };
    } on MoneyException catch (error) {
      setState(() => _error = error.message);
      return;
    }
    final changed = fields.entries.any(
      (entry) => entry.value != _documentField(document, entry.key).trim(),
    );
    final amount = double.tryParse(fields['file_total']!.replaceAll(',', ''));
    if (amount == null || amount < 0) {
      setState(() {
        _error = 'Enter zero or a positive amount before importing this row.';
      });
      return;
    }
    if (!changed && amount > 0) {
      setState(() {
        _error = 'This expense is already saved. Change the invoice, date, category, payee, or amount before importing it again.';
      });
      return;
    }
    await _run(() async {
      await widget.api.updateDocument(
        widget.token,
        widget.companyId,
        sessionId,
        documentId,
        action: 'create',
        fields: fields,
        flags: const {'create_despite_match': true},
      );
      return widget.api.validate(widget.token, widget.companyId, sessionId);
    });
    if (!mounted || _error != null) {
      return;
    }
    await _importNow();
  }

  Future<void> _importCorrectedRows() async {
    final sessionId = _session['id'] as String?;
    if (sessionId == null) {
      return;
    }
    final ready = <Map<String, dynamic>>[];
    final stillOut = <String>[];
    for (final document in _leftOutDocuments()) {
      if (_alreadyImported(document)) {
        // The server refuses it whatever is changed; it is not offered.
        continue;
      }
      final Map<String, String> fields;
      try {
        fields = _leftOutValues(document);
      } on MoneyException catch (error) {
        stillOut.add(error.message);
        continue;
      }
      final amount = double.tryParse(fields['file_total']!.replaceAll(',', ''));
      final label = fields['document_key']!.isEmpty
          ? '${document['source_key']}'
          : fields['document_key']!;
      if (amount == null || amount < 0) {
        stillOut.add('$label still needs zero or a positive amount.');
        continue;
      }
      final changed = fields.entries.any(
        (entry) => entry.value != _documentField(document, entry.key).trim(),
      );
      if (!changed && amount > 0) {
        stillOut.add(
          '$label is already saved. Change it before importing it again.',
        );
        continue;
      }
      ready.add(document);
    }
    if (ready.isEmpty) {
      setState(() {
        _error = stillOut.join(' ');
      });
      return;
    }
    await _run(() async {
      Map<String, dynamic>? body;
      for (final document in ready) {
        body = await widget.api.updateDocument(
          widget.token,
          widget.companyId,
          sessionId,
          document['id'] as String,
          action: 'create',
          fields: _leftOutValues(document),
          flags: const {'create_despite_match': true},
        );
      }
      body = await widget.api.validate(
        widget.token,
        widget.companyId,
        sessionId,
      );
      return body;
    });
    if (!mounted || _error != null) {
      return;
    }
    await _importNow();
    if (!mounted) {
      return;
    }
    if (stillOut.isNotEmpty) {
      setState(() {
        _error = stillOut.join(' ');
      });
    }
  }

  Map<String, String> _leftOutValues(Map<String, dynamic> document) {
    return {
      'document_key': _leftOutField(document, 'document_key').text.trim(),
      'document_date': _leftOutField(document, 'document_date').text.trim(),
      'expense_category': _leftOutField(
        document,
        'expense_category',
      ).text.trim(),
      'file_total': plainAmount(_leftOutField(document, 'file_total').text),
      'party_name': _leftOutField(document, 'party_name').text.trim(),
    };
  }

  Widget _leftOutCard() {
    final rows = _leftOutDocuments();
    return ZoomSection(
      title: 'Not imported',
      note:
          '${rows.length} ${rows.length == 1 ? 'row was' : 'rows were'} left out. Each one is listed with what to change. Correct it, then import that row or import every corrected row.',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Align(
            alignment: Alignment.centerLeft,
            child: ZoomQuietButton(
              key: const Key('import-corrected-rows'),
              label: 'Import every corrected row',
              onPressed: _busy ? null : _importCorrectedRows,
            ),
          ),
          const SizedBox(height: ZoomSpace.field),
          ZoomTable(
            key: const Key('import-left-out'),
            headers: const [
              'Invoice',
              'Date',
              'Category',
              'Amount',
              'Problem',
              'How to fix it',
            ],
            amountFrom: 3,
            amountUntil: 4,
            fitWidth: true,
            columnFlex: const [1.1, 0.9, 1.2, 0.9, 2.2, 2.2],
            rows: [
              for (final document in rows)
                [
                  _documentField(document, 'document_key').isEmpty
                      ? '${document['source_key']}'
                      : _documentField(document, 'document_key'),
                  _documentField(document, 'document_date'),
                  _documentField(document, 'expense_category'),
                  _groupedMoney(_amount(document)),
                  _leftOutExplanation(document).problem,
                  _leftOutExplanation(document).fix,
                ],
            ],
          ),
          for (final document in rows) ...[
            const SizedBox(height: ZoomSpace.field),
            Text(
              _documentField(document, 'document_key').isEmpty
                  ? '${document['source_key']}'
                  : _documentField(document, 'document_key'),
              style: ZoomType.sectionTitle,
            ),
            Text(_leftOutExplanation(document).problem, style: ZoomType.muted),
            Text(_leftOutExplanation(document).fix),
            if (!_alreadyImported(document)) ...[
              TextField(
                controller: _leftOutField(document, 'document_key'),
                decoration: const InputDecoration(labelText: 'Invoice number'),
              ),
              TextField(
                controller: _leftOutField(document, 'document_date'),
                decoration: const InputDecoration(labelText: 'Date'),
              ),
              TextField(
                controller: _leftOutField(document, 'expense_category'),
                decoration: const InputDecoration(labelText: 'Category'),
              ),
              TextField(
                controller: _leftOutField(document, 'party_name'),
                decoration: const InputDecoration(labelText: 'Payee'),
              ),
              TextField(
                controller: _leftOutField(document, 'file_total'),
                inputFormatters: amountInputFormatters,
                decoration: const InputDecoration(labelText: 'Amount'),
              ),
              Align(
                alignment: Alignment.centerLeft,
                child: ZoomQuietButton(
                  label: 'Import this row',
                  onPressed: _busy ? null : () => _importLeftOut(document),
                ),
              ),
            ],
          ],
        ],
      ),
    );
  }

  String _issueFix(Map<String, dynamic> issue) {
    final suggestion = '${issue['suggestion'] ?? ''}'.trim();
    if (suggestion.isNotEmpty) {
      return suggestion;
    }
    final field = '${issue['field']}'.trim();
    if (field.isEmpty) {
      return 'Correct this row, then import it again.';
    }
    return 'Correct $field, then import this row again.';
  }

  Widget _issueCard() {
    return ZoomSection(
      title: 'Corrections',
      note:
          '${_issues.length} ${_issues.length == 1 ? 'problem' : 'problems'}. Each one is listed with what to change. A formula that looks like a command is shown as text.',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ZoomTable(
            key: const Key('import-issues'),
            headers: const [
              'Row',
              'Field',
              'Original',
              'Problem',
              'How to fix it',
            ],
            fitWidth: true,
            columnFlex: const [1, 1, 1.2, 2.2, 2.2],
            rows: [
              for (final issue in _issues)
                [
                  '${issue['sheet_name'] ?? ''} ${issue['source_row'] ?? ''}'
                      .trim(),
                  '${issue['field']}',
                  '${issue['original_value']}',
                  '${issue['message']}',
                  _issueFix(issue),
                ],
            ],
          ),
          const SizedBox(height: ZoomSpace.field),
          ZoomQuietButton(
            key: const Key('import-errors'),
            label: 'Download error report',
            onPressed: _busy ? null : _downloadErrors,
          ),
        ],
      ),
    );
  }

  Widget _capabilityList() {
    final rows = _maps(_catalogue?['capabilities']);
    if (rows.isEmpty) {
      return const SizedBox.shrink();
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text('Local readers', style: ZoomType.sectionTitle),
        for (final row in rows)
          Padding(
            padding: const EdgeInsets.only(top: ZoomSpace.chip),
            child: Text(
              '${row['label']}: ${row['available'] == true ? 'available' : 'unavailable'}. ${row['detail']}',
            ),
          ),
      ],
    );
  }

  String _actionTitle(String? type) {
    return switch (type) {
      'detected_documents' => 'Auto-detect files',
      'customer_invoices' => 'Add invoices',
      'supplier_bills' => 'Add bills',
      'expenses' => 'Add expenses',
      'customer_receipts' => 'Add receipts',
      'supplier_payments' => 'Add supplier payments',
      'party_openings' => 'Add opening balances',
      'customers' => 'Add customers',
      'suppliers' => 'Add suppliers',
      'assets' => 'Add assets',
      'staff_records' => 'Add staff',
      'company_documents' => 'Add documents',
      projectAllocationImportType => 'Project allocations',
      _ => 'Add from a file',
    };
  }

  String _chooseLabel(String? type) {
    return switch (type) {
      'detected_documents' => 'Choose invoices and bills',
      'customer_invoices' => 'Choose invoice file',
      'supplier_bills' => 'Choose bill file',
      'expenses' => 'Choose expense file',
      'customer_receipts' => 'Choose receipt file',
      'supplier_payments' => 'Choose payment file',
      'party_openings' => 'Choose opening file',
      'customers' => 'Choose customer file',
      'suppliers' => 'Choose supplier file',
      'assets' => 'Choose asset file',
      'staff_records' => 'Choose staff file',
      'company_documents' => 'Choose document file',
      projectAllocationImportType => 'Choose allocation file',
      _ => 'Choose file',
    };
  }

  String _recordSingular(String? type) {
    return switch (type) {
      'detected_documents' => 'document',
      'customer_invoices' => 'invoice',
      'supplier_bills' => 'bill',
      'expenses' => 'expense',
      'customer_receipts' => 'receipt',
      'supplier_payments' => 'supplier payment',
      'party_openings' => 'opening balance',
      'customers' => 'customer',
      'suppliers' => 'supplier',
      'assets' => 'asset',
      'staff_records' => 'staff record',
      'company_documents' => 'document',
      _ => 'record',
    };
  }

  String _recordPlural(String? type) {
    return switch (type) {
      'detected_documents' => 'documents',
      'customer_invoices' => 'invoices',
      'supplier_bills' => 'bills',
      'expenses' => 'expenses',
      'customer_receipts' => 'receipts',
      'supplier_payments' => 'supplier payments',
      'party_openings' => 'opening balances',
      'customers' => 'customers',
      'suppliers' => 'suppliers',
      'assets' => 'assets',
      'staff_records' => 'staff',
      'company_documents' => 'documents',
      _ => 'records',
    };
  }

  bool _isMoneyDocument(String? type) {
    return switch (type) {
      'detected_documents' ||
      'customer_invoices' ||
      'supplier_bills' ||
      'expenses' ||
      'customer_receipts' ||
      'supplier_payments' ||
      'party_openings' => true,
      _ => false,
    };
  }

  String _recognizedSummary(
    Map<String, dynamic>? summary,
    Map<String, dynamic> analysis,
  ) {
    final type = _session['import_type'] as String? ?? _type;
    final count = analysis['invoice_count'] ?? summary?['documents'] ?? 0;
    final plural = _recordPlural(type);
    if (!_isMoneyDocument(type)) {
      return '$count $plural in this file. They are not saved.';
    }
    return '$count $plural in this file. They are not saved. File total ${summary?['file_total'] ?? ''}. Calculated ${summary?['calculated_total'] ?? ''}. Difference ${summary?['difference'] ?? ''}.';
  }

  bool _categoryAmountNote(String note, Map<String, dynamic> analysis) {
    if (note == 'Amount in the file by category') {
      return true;
    }
    final rows = analysis['category_totals'];
    if (rows is! List) {
      return false;
    }
    return rows.whereType<Map>().any(
      (row) => note.startsWith('${row['category']} · ${row['amount']}'),
    );
  }

  List<Widget> _categoryAmounts(
    Map<String, dynamic> summary,
    Map<String, dynamic> analysis,
  ) {
    final rows = analysis['category_totals'];
    if (rows is! List || rows.isEmpty) {
      return const [];
    }
    final shown = rows
        .whereType<Map>()
        .where((row) => '${row['category']}'.trim().isNotEmpty)
        .where((row) => '${row['category']}' != 'No category')
        .toList();
    if (shown.isEmpty) {
      return const [];
    }
    final review =
        (summary['expense_categories'] as Map?)?.cast<String, dynamic>() ??
        const {};
    final pending = <String, Map<String, dynamic>>{
      for (final label in _maps(review['labels'])) '${label['label']}': label,
    };
    final choices = _maps(review['choices']);
    final canCreate = review['can_create'] == true && widget.canWrite;
    final pendingRows = shown
        .where((row) => pending.containsKey('${row['category']}'))
        .toList();
    var totalCount = 0;
    var totalAmount = 0.0;
    for (final row in shown) {
      totalCount += int.tryParse('${row['count']}') ?? 0;
      totalAmount +=
          double.tryParse('${row['amount']}'.replaceAll(',', '')) ?? 0;
    }
    return [
      const SizedBox(height: ZoomSpace.field),
      const Text('Amount in the file by category'),
      const SizedBox(height: ZoomSpace.chip),
      ZoomTable(
        key: const Key('import-category-amounts'),
        headers: const ['Category', 'Expenses', 'Amount'],
        amountFrom: 2,
        fitWidth: true,
        columnFlex: const [2.4, 1, 1.3],
        rows: [
          for (final row in shown)
            [
              '${row['category']}',
              '${row['count'] ?? 0}',
              _groupedMoney('${row['amount']}'),
            ],
          [
            'Total',
            '$totalCount',
            _groupedMoney(totalAmount.toStringAsFixed(3)),
          ],
        ],
      ),
      if (pendingRows.isNotEmpty) ...[
        const SizedBox(height: ZoomSpace.field),
        const Text('These names are not categories yet'),
        for (final row in pendingRows) ...[
          const SizedBox(height: ZoomSpace.field),
          Text('${row['category']} · ${_groupedMoney('${row['amount']}')}'),
          ..._categoryPrompt('${row['category']}', choices, canCreate),
        ],
      ],
    ];
  }

  String _groupedMoney(String raw) {
    final cleaned = raw.replaceAll(',', '').trim();
    if (cleaned.isEmpty) {
      return raw;
    }
    final negative = cleaned.startsWith('-');
    final body = negative ? cleaned.substring(1) : cleaned;
    final parts = body.split('.');
    final digits = parts.first.replaceAll(RegExp(r'\D'), '');
    if (digits.isEmpty) {
      return raw;
    }
    final grouped = StringBuffer();
    for (var index = 0; index < digits.length; index += 1) {
      final remaining = digits.length - index;
      if (index > 0 && remaining % 3 == 0) {
        grouped.write(',');
      }
      grouped.write(digits[index]);
    }
    final fraction = parts.length > 1 ? '.${parts[1]}' : '';
    return '${negative ? '-' : ''}$grouped$fraction';
  }

  Set<String> _listedCategories(Map<String, dynamic>? summary) {
    final analysis =
        (summary?['analysis'] as Map?)?.cast<String, dynamic>() ?? const {};
    final rows = analysis['category_totals'];
    if (rows is! List) {
      return const {};
    }
    return rows
        .whereType<Map>()
        .map((row) => '${row['category']}')
        .where((name) => name.trim().isNotEmpty && name != 'No category')
        .toSet();
  }

  List<Widget> _categoryPrompt(
    String label,
    List<Map<String, dynamic>> choices,
    bool canCreate,
  ) {
    return [
      const Text(
        'This name is not a category yet. Add it as a new category, or merge it with one that exists.',
        style: ZoomType.muted,
      ),
      DropdownButtonFormField<String>(
        key: ValueKey('import-category-$label-${_categoryChoice[label]}'),
        initialValue:
            choices.any((choice) => '${choice['id']}' == _categoryChoice[label])
            ? _categoryChoice[label]
            : null,
        isExpanded: true,
        decoration: const InputDecoration(labelText: 'Merge with'),
        items: [
          for (final choice in choices)
            DropdownMenuItem(
              value: '${choice['id']}',
              child: Text('${choice['name']}'),
            ),
        ],
        onChanged: (value) {
          setState(() {
            if (value == null || value.isEmpty) {
              _categoryChoice.remove(label);
            } else {
              _categoryChoice[label] = value;
            }
          });
        },
      ),
      Wrap(
        spacing: ZoomSpace.button,
        children: [
          ZoomQuietButton(
            label: 'Merge with this category',
            onPressed: _busy || (_categoryChoice[label] ?? '').isEmpty
                ? null
                : () => _decideCategory(label, 'existing'),
          ),
          if (canCreate)
            ZoomQuietButton(
              label: 'Add new category',
              onPressed: _busy ? null : () => _decideCategory(label, 'create'),
            ),
        ],
      ),
    ];
  }

  String _intro(String? type) {
    return switch (type) {
      'customer_invoices' => 'Add invoices from Excel, CSV, a digital PDF, a scan, a photo, or Word. Text is read on this computer. They are saved as drafts after you check them. This does not post a journal by itself.',
      'supplier_bills' => 'Upload one or more supplier bills. Digital PDF, scanned PDF, JPG, PNG, XLSX, and CSV are read on this computer. A scan or image uses local OCR, then the approved local AI fallback when it is available. Word is read only when it contains text. Other formats are not claimed. A statement, quotation, or proforma is not saved as a bill. Uploading does not post a journal. A different file name does not make an existing bill new.',
      'staff_records' => 'Add staff from Excel, CSV, or a file whose text can be read. A row needs a name. This does not create a login and it does not post a journal.',
      'assets' => 'Add assets from Excel or CSV. A row needs a name or an asset reference. This does not post a journal.',
      'company_documents' => 'Add documents from Excel, CSV, or a file whose text can be read. A row needs a reference. Uploading does not confirm the document.',
      'customers' => 'Add customers from Excel or CSV. A row needs a name and a billing address. This does not post a journal.',
      'suppliers' => 'Add suppliers from Excel or CSV. A row needs a name and a billing address. This does not post a journal.',
      'expenses' => 'Add expenses from Excel, CSV, or a file whose text can be read. Check the rows before they are saved. This does not post a journal by itself.',
      'customer_receipts' => 'Add receipts from Excel or CSV. A receipt is not a draft. Importing the checked rows posts them through the normal receipt function.',
      'supplier_payments' => 'Add supplier payments from Excel or CSV. A payment is not a draft. Importing the checked rows posts them through the normal payment function.',
      'party_openings' => 'Add party opening balances from Excel or CSV. Importing the checked rows posts them. This is not an account-level opening.',
      'detected_documents' => 'Drop invoices and bills together. Each document is proposed as Sales or Purchases from the issuer and recipient. A file that does not name them stays for review. Nothing is posted until you accept the rows.',
      projectAllocationImportType => 'Match a spreadsheet or PDF to invoices, bills, and expenses that already exist, then confirm which amounts belong to the project. This does not create an invoice, bill, expense, party, or journal.',
      _ => 'Add records from an Excel or CSV file. Nothing is saved until you check the rows and confirm.',
    };
  }

  String _startNote(String? type) {
    return switch (type) {
      'customer_invoices' => 'Use the sales spreadsheet. The next step asks which column is the invoice number, the customer, the date, and the amount.',
      'supplier_bills' => 'One file may contain several bills, and one bill may cover several pages. Match the supplier, the original bill number, the dates, and the amounts. Accounts and tax codes come only from approved mappings.',
      'detected_documents' => 'Sales and purchase files can be dropped together. The review shows one row per document.',
      projectAllocationImportType => 'Choose the project. Its customer is shown. Then choose the file of existing document references.',
      _ => 'Choose the file type, then choose the spreadsheet.',
    };
  }

  List<String> _fieldsFor(String? type) {
    const shared = [
      'document_key',
      'party_name',
      'party_external_id',
      'document_date',
      'due_date',
      'line_description',
      'quantity',
      'unit_price',
      'discount',
      'tax_code',
      'account_code',
      'file_total',
      'reference',
      'billing_address',
    ];
    return switch (type) {
      'customers' || 'suppliers' => const [
        'party_name',
        'external_id',
        'tax_identifier',
        'phone',
        'email',
        'billing_address',
        'city',
      ],
      'staff_records' => const [
        'name',
        'staff_number',
        'external_id',
        'status',
        'department',
        'job_title',
        'work_location',
        'phone',
        'email',
        'hired_on',
        'contract_reference',
      ],
      'assets' => const [
        'name',
        'asset_reference',
        'external_id',
        'description',
        'category_code',
        'serial_number',
        'location',
        'acquisition_date',
      ],
      'company_documents' => const [
        'reference',
        'party_name',
        'external_id',
        'document_date',
        'description',
      ],
      'detected_documents' => [
        ...shared,
        'issuer',
        'recipient',
        'vertical',
        'activity',
        'project',
        'customer_attribution',
        'pages',
      ],
      'expenses' => [
        ...shared,
        'customer_attribution',
        'settlement',
        'cash_account',
        'expense_category',
        'activity',
        'project',
        'classification',
      ],
      'customer_receipts' || 'supplier_payments' => const [
        'party_name',
        'party_external_id',
        'document_date',
        'amount',
        'cash_account',
        'reference',
        'allocate_to',
      ],
      'party_openings' => const [
        'party_name',
        'party_external_id',
        'document_date',
        'amount',
        'opening_kind',
        'reference',
      ],
      _ => shared,
    };
  }

  List<String> _requiredFields(String? type) {
    return switch (type) {
      'customers' || 'suppliers' => const ['party_name', 'billing_address'],
      'expenses' => const [
        'document_key',
        'document_date',
        'line_description',
        'quantity',
        'unit_price',
        'tax_code',
        'account_code',
        'settlement',
      ],
      'customer_receipts' || 'supplier_payments' => const [
        'party_name',
        'document_date',
        'amount',
        'cash_account',
      ],
      'party_openings' => const [
        'party_name',
        'document_date',
        'amount',
        'opening_kind',
      ],
      'detected_documents' => const [
        'document_key',
        'document_date',
        'line_description',
        'quantity',
        'unit_price',
      ],
      'staff_records' => const ['name'],
      'assets' => const ['name'],
      'company_documents' => const ['reference'],
      _ => const [
        'document_key',
        'party_name',
        'document_date',
        'line_description',
        'quantity',
        'unit_price',
        'tax_code',
        'account_code',
      ],
    };
  }

  String _fieldLabel(String field) {
    final type = _session['import_type'] as String? ?? _type;
    if (type == 'expenses' && field == 'party_name') {
      return 'Payee';
    }
    if (type == 'expenses' && field == 'customer_attribution') {
      return 'Customer';
    }
    if (type == 'expenses' && field == 'account_code') {
      return 'Expense Account';
    }
    return switch (field) {
      'issuer' => 'Issuer',
      'recipient' => 'Recipient',
      'vertical' => 'Vertical',
      'pages' => 'Pages',
      'document_key' => 'Invoice or bill number',
      'party_name' => 'Customer or supplier',
      'party_external_id' => 'Party ID',
      'external_id' => 'External ID',
      'document_date' => 'Date',
      'due_date' => 'Due date',
      'line_description' => 'Line description',
      'quantity' => 'Quantity',
      'unit_price' => 'Unit price',
      'discount' => 'Discount',
      'tax_code' => 'Tax code',
      'account_code' => 'Account',
      'file_total' => 'File total',
      'reference' => 'Reference',
      'billing_address' => 'Billing address',
      'tax_identifier' => 'VAT number',
      'phone' => 'Phone',
      'email' => 'Email',
      'city' => 'City',
      'settlement' => 'Settlement',
      'cash_account' => 'Cash or bank account',
      'classification' => 'Classification',
      'expense_category' => 'Expense Category',
      'activity' => 'Activity',
      'project' => 'Project',
      'amount' => 'Amount',
      'allocate_to' => 'Allocate to invoice or bill',
      'opening_kind' => 'Receivable or payable',
      'name' => 'Name',
      'staff_number' => 'Staff number',
      'department' => 'Department',
      'job_title' => 'Job title',
      'work_location' => 'Work location',
      'hired_on' => 'Hire date',
      'contract_reference' => 'Contract',
      'asset_reference' => 'Asset reference',
      'category_code' => 'Category',
      'serial_number' => 'Serial number',
      'location' => 'Location',
      'acquisition_date' => 'Acquisition date',
      'description' => 'Description',
      _ => field,
    };
  }

  String _documentField(Map<String, dynamic> document, String field) {
    final payload = document['payload'];
    if (payload is Map && payload['fields'] is Map) {
      return '${(payload['fields'] as Map)[field] ?? ''}';
    }
    return '';
  }

  String _amount(Map<String, dynamic> document) {
    final calculated = document['calculated'];
    if (calculated is Map && '${calculated['total'] ?? ''}'.isNotEmpty) {
      return '${calculated['total']}';
    }
    final fileTotal = _documentField(document, 'file_total');
    if (fileTotal.isNotEmpty) {
      return fileTotal;
    }
    return _documentField(document, 'amount');
  }

  List<_ReviewSource> get _reviewSources {
    final bodies = <Map<String, dynamic>>[
      ?_body,
      if ((_session['import_type'] ?? _type) == 'detected_documents') ..._batch,
    ];
    final sources = <_ReviewSource>[];
    for (final body in bodies) {
      final sessionId = '${(body['session'] as Map?)?['id'] ?? ''}';
      final file = (body['file'] as Map?)?.cast<String, dynamic>();
      final issues = _maps(body['issues']);
      for (final document in _maps(body['documents'])) {
        sources.add(
          _ReviewSource(
            sessionId: sessionId,
            document: document,
            file: file,
            issues: issues,
          ),
        );
      }
    }
    return sources;
  }

  List<List<String>> _tableRows(String type, Map<String, dynamic>? file) {
    if (type == 'expenses') {
      return [
        for (final document in _documents)
          ..._expenseReviewRows(document, _issues),
      ];
    }
    if (type != 'detected_documents') {
      return [
        for (final document in _documents)
          _reviewRow(document, type, file, _issues),
      ];
    }
    return [
      for (final source in _reviewSources)
        _reviewRow(source.document, type, source.file, source.issues),
    ];
  }

  bool _offersCompany(
    List<Map<String, dynamic>> issues,
    Map<String, dynamic> document,
  ) {
    return issues.any(
      (issue) =>
          issue['document_id'] == document['id'] &&
          issue['code'] == 'other_company' &&
          '${issue['message']}'.contains('you can access'),
    );
  }

  Future<void> _offerCompany(String sessionId, String documentId) async {
    if (sessionId.isEmpty || documentId.isEmpty) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.api.updateDocument(
        widget.token,
        widget.companyId,
        sessionId,
        documentId,
        action: 'create',
        flags: const {'accept_offered_company': true},
      );
      final body = await widget.api.validate(
        widget.token,
        widget.companyId,
        sessionId,
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        if (_session['id'] == sessionId) {
          _body = body;
        } else {
          _batch = [
            for (final item in _batch)
              if ('${(item['session'] as Map?)?['id']}' == sessionId)
                body
              else
                item,
          ];
        }
      });
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = error.message;
        });
      }
    }
  }

  Future<void> _commitShown() async {
    final ids = <String>[];
    final current = _session['id'] as String?;
    if (current != null) {
      ids.add(current);
    }
    if ((_session['import_type'] ?? _type) == 'detected_documents') {
      for (final body in _batch) {
        final id = (body['session'] as Map?)?['id'] as String?;
        if (id != null && !ids.contains(id)) {
          ids.add(id);
        }
      }
    }
    if (ids.length <= 1) {
      await _command(
        (token, companyId, sessionId) => widget.api.commit(
          token,
          companyId,
          sessionId,
          importValidOnly: _validOnly,
          reviewsAccepted: _reviews && _acceptsOpenReviews,
        ),
      );
      if (!mounted || _error != null) {
        return;
      }
      _showExpenseCommitNotice();
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    Map<String, dynamic>? last;
    var saved = 0;
    try {
      for (final id in ids) {
        final body = await widget.api.commit(
          widget.token,
          widget.companyId,
          id,
          importValidOnly: _validOnly,
          reviewsAccepted: _reviews && _acceptsOpenReviews,
        );
        last = body;
        saved += _maps(body['outcomes'])
            .where((outcome) => outcome['undone'] != true)
            .length;
      }
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() {
          _busy = false;
          _body = last ?? _body;
          _error = error.message;
        });
      }
      return;
    }
    if (!mounted) {
      return;
    }
    final expenseMessage = '${(last ?? _body)?['message'] ?? ''}'.trim();
    final expense =
        (_session['import_type'] ?? _type) == 'expenses' &&
        expenseMessage.isNotEmpty;
    setState(() {
      _busy = false;
      _body = last ?? _body;
      _batch = const [];
      _notice = expense
          ? expenseMessage
          : 'Imported $saved drafts. They are saved. They are not posted.';
      _error = null;
    });
  }

  List<String> _reviewHeaders(String type) {
    if (type == 'detected_documents') {
      return const [
        'File',
        'Pages',
        'Destination',
        'Company',
        'Party',
        'Vertical',
        'Total',
        'Issue',
      ];
    }
    if (type == 'expenses') {
      return const [
        'Source',
        'Payee',
        'Customer',
        'Date',
        'Expense description',
        '#',
        'Item',
        'Qty',
        'Unit price',
        'Tax',
        'Amount',
        'Excel Category → Zoom Category',
        'Result',
      ];
    }
    return const ['Source', 'Party', 'Date', 'Amount', 'Result'];
  }

  List<String> _reviewRow(
    Map<String, dynamic> document,
    String type,
    Map<String, dynamic>? file,
    List<Map<String, dynamic>> issues,
  ) {
    if (type == 'expenses') {
      return [
        '${document['source_key']}',
        _party(document),
        _documentField(document, 'document_date'),
        _amount(document),
        _categoryMapping(document),
        _result(document, issues),
      ];
    }
    if (type != 'detected_documents') {
      return [
        '${document['source_key']}',
        _party(document),
        _documentField(document, 'document_date'),
        _amount(document),
        _result(document, issues),
      ];
    }
    final calculated =
        (document['calculated'] as Map?)?.cast<String, dynamic>() ?? {};
    final payload =
        (document['payload'] as Map?)?.cast<String, dynamic>() ?? {};
    final destination = switch (calculated['destination'] ??
        payload['destination']) {
      'customer_invoices' => 'Sales',
      'supplier_bills' => 'Purchases',
      _ => 'Review',
    };
    final issue = issues
        .where((item) => item['document_id'] == document['id'])
        .map((item) => '${item['message']}')
        .where((message) => message.isNotEmpty)
        .join(' ');
    return [
      '${file?['original_name'] ?? document['source_key']}',
      _documentField(document, 'pages'),
      destination,
      '${calculated['destination_company_name'] ?? payload['destination_company_name'] ?? ''}',
      _party(document).isEmpty
          ? '${calculated['party'] ?? ''}'
          : _party(document),
      '${calculated['vertical_evidence'] ?? payload['vertical_evidence'] ?? _documentField(document, 'vertical')}',
      _amount(document),
      issue.isEmpty ? _result(document, issues) : issue,
    ];
  }

  List<List<String>> _expenseReviewRows(
    Map<String, dynamic> document,
    List<Map<String, dynamic>> issues,
  ) {
    final lines = _payloadLines(document);
    final description = _documentField(document, 'description');
    final summary = [
      '${document['source_key']}',
      _party(document),
      _customer(document),
      _documentField(document, 'document_date'),
      description,
      '',
      '',
      '',
      '',
      '',
      _amount(document),
      _categoryMapping(document),
      _result(document, issues),
    ];
    if (lines.isEmpty) {
      return [summary];
    }
    return [
      summary,
      for (var index = 0; index < lines.length; index++)
        [
          '',
          '',
          '',
          '',
          '',
          _shownLineNumber(lines[index], index),
          _lineField(lines[index], 'line_description'),
          _lineField(lines[index], 'quantity'),
          _lineField(lines[index], 'unit_price'),
          _lineTax(lines[index]),
          _lineAmount(lines[index]),
          '',
          '',
        ],
    ];
  }

  List<Map<String, dynamic>> _payloadLines(Map<String, dynamic> document) {
    final payload = document['payload'];
    if (payload is! Map) {
      return const [];
    }
    final lines = payload['lines'];
    if (lines is! List) {
      return const [];
    }
    return [
      for (final line in lines)
        if (line is Map) Map<String, dynamic>.from(line),
    ];
  }

  String _lineField(Map<String, dynamic> line, String field) {
    return '${line[field] ?? ''}'.trim();
  }

  String _shownLineNumber(Map<String, dynamic> line, int index) {
    final value = line['line_number'];
    if (value is int) {
      return '$value';
    }
    if (value is num) {
      return '${value.toInt()}';
    }
    final parsed = int.tryParse('${value ?? ''}'.trim());
    if (parsed != null) {
      return '$parsed';
    }
    return '${index + 1}';
  }

  String _lineTax(Map<String, dynamic> line) {
    final percent = _lineField(line, 'tax_percent');
    if (percent.isNotEmpty) {
      return percent;
    }
    return _lineField(line, 'tax_amount');
  }

  String _lineAmount(Map<String, dynamic> line) {
    final supplied = _lineField(line, 'line_amount');
    if (supplied.isNotEmpty) {
      return supplied;
    }
    final stated = _lineField(line, 'amount');
    if (stated.isNotEmpty) {
      return stated;
    }
    // Exact fils with the server's line rule: tax rounded on the line. A
    // floating-point preview showed amounts such as 0.30000000000000004.
    try {
      final (negative, price) = _signedFils(_lineField(line, 'unit_price'));
      final quantityText = _lineField(line, 'quantity');
      final quantity = parseQuantity(quantityText.isEmpty ? '1' : quantityText);
      final taxText = _lineField(line, 'tax_amount');
      final percentText = _lineField(
        line,
        'tax_percent',
      ).replaceAll('%', '').trim();
      final priced = priceSalesLine(
        quantity: quantity,
        unitPrice: price,
        discountKind: 'amount',
        discountValue: BigInt.zero,
        taxRate: taxText.isNotEmpty || percentText.isEmpty
            ? BigInt.zero
            : parseTaxRate(percentText),
      );
      var total = negative ? -priced.total : priced.total;
      if (taxText.isNotEmpty) {
        final (taxNegative, tax) = _signedFils(taxText);
        total += taxNegative ? -tax : tax;
      }
      return formatBhd(total);
    } on MoneyException {
      return '';
    } on FormatException {
      return '';
    }
  }

  /// A file amount may be negative, for example a refund row.
  (bool, BigInt) _signedFils(String text) {
    final trimmed = text.trim();
    final negative = trimmed.startsWith('-');
    return (negative, parseBhd(negative ? trimmed.substring(1) : trimmed));
  }

  String _result(
    Map<String, dynamic> document,
    List<Map<String, dynamic>> issues,
  ) {
    final id = document['id'];
    final mine = issues.where((issue) => issue['document_id'] == id);
    for (final issue in mine) {
      if (issue['severity'] == 'error') {
        return '${issue['message']}';
      }
    }
    for (final issue in mine) {
      if (issue['severity'] == 'review') {
        return 'Review: ${issue['message']}';
      }
    }
    return document['status'] == 'valid' ? 'ready' : '${document['status']}';
  }

  String _categoryMapping(Map<String, dynamic> document) {
    final calculated = document['calculated'];
    if (calculated is! Map || calculated['category_source'] == null) {
      return '';
    }
    final excel = '${calculated['excel_category'] ?? ''}';
    final zoom = '${calculated['zoom_category'] ?? ''}';
    return '$excel → $zoom';
  }

  Widget _expenseCategories(Map<String, dynamic>? summary) {
    final review =
        (summary?['expense_categories'] as Map?)?.cast<String, dynamic>() ??
        const {};
    final listed = _listedCategories(summary);
    final labels = _maps(review['labels'])
        .where((label) => !listed.contains('${label['label']}'))
        .toList();
    if (labels.isEmpty) {
      return const SizedBox.shrink();
    }
    final choices = _maps(review['choices']);
    final canCreate = review['can_create'] == true && widget.canWrite;
    return Padding(
      padding: const EdgeInsets.only(top: ZoomSpace.field),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text('Expense categories', style: ZoomType.sectionTitle),
          const SizedBox(height: ZoomSpace.chip),
          const Text(
            'Each unmatched label is resolved once. The count is the number of rows that use it. A confirmed choice is saved for the next expense import.',
          ),
          for (final label in labels) ...[
            const SizedBox(height: ZoomSpace.field),
            Text(
              '${label['label']} · ${label['rows'] ?? 1} ${'${label['rows']}' == '1' ? 'row' : 'rows'}',
            ),
            Text(_categoryStatus(label), style: ZoomType.muted),
            if (_maps(label['matches']).isNotEmpty)
              Text(
                'Matches ${_maps(label['matches']).map((match) => '${match['name']}').join(', ')}.',
                style: ZoomType.muted,
              ),
            DropdownButtonFormField<String>(
              key: ValueKey(
                'import-category-${label['label']}-${_categoryChoice['${label['label']}']}',
              ),
              initialValue:
                  choices.any(
                    (choice) =>
                        '${choice['id']}' ==
                        _categoryChoice['${label['label']}'],
                  )
                  ? _categoryChoice['${label['label']}']
                  : null,
              isExpanded: true,
              decoration: const InputDecoration(labelText: 'Existing category'),
              items: [
                for (final choice in choices)
                  DropdownMenuItem(
                    value: '${choice['id']}',
                    child: Text('${choice['name']}'),
                  ),
              ],
              onChanged: (value) {
                setState(() {
                  if (value == null || value.isEmpty) {
                    _categoryChoice.remove('${label['label']}');
                  } else {
                    _categoryChoice['${label['label']}'] = value;
                  }
                });
              },
            ),
            Wrap(
              spacing: ZoomSpace.button,
              children: [
                ZoomQuietButton(
                  label: 'Merge with this category',
                  onPressed:
                      _busy ||
                          (_categoryChoice['${label['label']}'] ?? '').isEmpty
                      ? null
                      : () => _decideCategory('${label['label']}', 'existing'),
                ),
                if (canCreate)
                  ZoomQuietButton(
                    label: 'Add new category',
                    onPressed: _busy
                        ? null
                        : () => _decideCategory('${label['label']}', 'create'),
                  ),
                ZoomQuietButton(
                  label: 'Leave blank',
                  onPressed: _busy
                      ? null
                      : () => _decideCategory('${label['label']}', 'blank'),
                ),
              ],
            ),
            if (canCreate)
              TextField(
                controller: _newCategoryName('${label['label']}'),
                decoration: const InputDecoration(
                  labelText: 'New category name',
                  helperText: 'Approving creates the category once. A later import uses it.',
                ),
              ),
          ],
        ],
      ),
    );
  }

  String _categoryStatus(Map<String, dynamic> label) {
    return switch ('${label['status']}') {
      'ambiguous' => 'More than one category matches.',
      'archived' => 'The saved category is archived.',
      _ => 'This label is not an expense category yet.',
    };
  }

  TextEditingController _newCategoryName(String label) {
    return _categoryNames.putIfAbsent(
      label,
      () => TextEditingController(text: label),
    );
  }

  Future<void> _decideCategory(String label, String choice) async {
    final sessionId = _session['id'] as String?;
    if (sessionId == null || label.isEmpty) {
      return;
    }
    await _run(
      () => widget.api.expenseCategories(
        widget.token,
        widget.companyId,
        sessionId,
        [
          {
            'label': label,
            'choice': choice,
            if (choice == 'existing') 'category_id': _categoryChoice[label],
            if (choice == 'create') 'name': _newCategoryName(label).text.trim(),
          },
        ],
      ),
    );
  }

  String _party(Map<String, dynamic> document) {
    final payload = document['payload'];
    if (payload is Map) {
      final fields = payload['fields'];
      if (fields is Map && fields['party_name'] != null) {
        return '${fields['party_name']}';
      }
    }
    return '';
  }

  String _customer(Map<String, dynamic> document) {
    final name = _documentField(document, 'customer_attribution').trim();
    return name.isEmpty ? 'No customer' : name;
  }

  /// A one-fil (or any other) total review stays open. Import still sends the
  /// other complete expenses.
  bool get _acceptsOpenReviews {
    return !_issues.any(
      (issue) =>
          issue['code'] == 'total_difference' && issue['severity'] == 'review',
    );
  }

  List<Widget> _totalReviewSection() {
    final issues = [
      for (final issue in _issues)
        if (issue['code'] == 'total_difference') issue,
    ];
    if (issues.isEmpty) {
      return const [];
    }
    return [
      const Text('Total does not match'),
      for (final issue in issues) ..._totalReview(issue),
      const SizedBox(height: ZoomSpace.field),
    ];
  }

  /// Rows that may already be in the books. They are held, not skipped. Each
  /// one is decided here: the same expense is left out, a different expense
  /// is imported.
  List<Widget> _duplicateReviewSection() {
    final held = <(Map<String, dynamic>, Map<String, dynamic>)>[];
    for (final issue in _issues) {
      if (issue['code'] != 'possible_duplicate_expense' ||
          issue['severity'] != 'review') {
        continue;
      }
      for (final document in _documents) {
        if (document['id'] == issue['document_id'] &&
            document['action'] != 'skip' &&
            document['status'] != 'committed') {
          held.add((document, issue));
        }
      }
    }
    if (held.isEmpty) {
      return const [];
    }
    const shown = 50;
    return [
      Text('Possible duplicates · ${held.length} held'),
      const Text(
        'The date and amount match an expense already in the books, but that does not prove it is the same expense. These rows were not imported.',
        style: ZoomType.muted,
      ),
      for (final (document, issue) in held.take(shown))
        ..._duplicateReview(document, issue),
      if (held.length > shown)
        Text(
          '${held.length - shown} more rows are held the same way. Decide these first, then preview again.',
          style: ZoomType.muted,
        ),
      const SizedBox(height: ZoomSpace.field),
    ];
  }

  List<Widget> _duplicateReview(
    Map<String, dynamic> document,
    Map<String, dynamic> issue,
  ) {
    // The same five facts on both sides, so staff can tell two similar
    // expenses apart: supplier, date, supplier reference, amount, and which
    // record it is.
    String facts(List<(String, String)> parts) => parts
        .map(
          (part) =>
              '${part.$1} ${part.$2.trim().isEmpty ? 'none' : part.$2.trim()}',
        )
        .join(' · ');
    final reference = _documentField(document, 'document_key');
    final total = _documentField(document, 'file_total');
    final row = facts([
      ('Supplier', _documentField(document, 'party_name')),
      ('Date', _documentField(document, 'document_date')),
      (
        'Reference',
        reference.isEmpty ? '${document['source_key']}' : reference,
      ),
      ('Category', _documentField(document, 'expense_category')),
      ('Amount', total.isEmpty ? '' : '${_groupedMoney(total)} BHD'),
    ]);
    String kept(Map<String, dynamic> existing) {
      final number = '${existing['number'] ?? ''}';
      final details = facts([
        ('Supplier', '${existing['party'] ?? ''}'),
        ('Date', '${existing['date'] ?? ''}'),
        ('Reference', '${existing['reference'] ?? ''}'),
        ('Category', '${existing['category'] ?? ''}'),
        ('Amount', '${_groupedMoney('${existing['total'] ?? ''}')} BHD'),
      ]);
      return 'In the books: ${number.isEmpty ? 'unnumbered' : number} '
          '(${existing['state']}) · $details · record ${existing['id']}';
    }

    return [
      const SizedBox(height: ZoomSpace.chip),
      Text('This row: $row'),
      for (final existing in _maps(issue['duplicates']))
        Text(kept(existing), style: ZoomType.muted),
      Wrap(
        spacing: ZoomSpace.button,
        children: [
          ZoomQuietButton(
            key: Key('import-duplicate-same-${document['id']}'),
            label: 'Same expense, leave out',
            onPressed: _busy ? null : () => _setAction(document, 'skip'),
          ),
          ZoomQuietButton(
            key: Key('import-duplicate-different-${document['id']}'),
            label: 'Different expense, import',
            onPressed: _busy ? null : () => _importDifferentExpense(document),
          ),
        ],
      ),
    ];
  }

  Future<void> _importDifferentExpense(Map<String, dynamic> document) async {
    final sessionId = _session['id'] as String?;
    final documentId = document['id'] as String?;
    if (sessionId == null || documentId == null) {
      return;
    }
    await _run(() async {
      await widget.api.updateDocument(
        widget.token,
        widget.companyId,
        sessionId,
        documentId,
        action: 'create',
        flags: const {'create_despite_match': true},
      );
      return widget.api.validate(widget.token, widget.companyId, sessionId);
    });
  }

  List<Widget> _totalReview(Map<String, dynamic> issue) {
    final figures = _totalFigures(issue);
    final lines = _affectedLines(issue);
    return [
      const SizedBox(height: ZoomSpace.chip),
      Text('Source total'),
      Text(figures.source),
      Text('Calculated total'),
      Text(figures.calculated),
      const Text('Difference'),
      Text(figures.difference),
      const Text('Affected lines'),
      for (final line in lines) Text(line),
    ];
  }

  ({String source, String calculated, String difference}) _totalFigures(
    Map<String, dynamic> issue,
  ) {
    var source = '${issue['source_total'] ?? ''}'.trim();
    var calculated = '${issue['calculated_total'] ?? ''}'.trim();
    final match = RegExp(
      r'file total is ([0-9][0-9,]*(?:\.[0-9]+)?) and the calculated total is ([0-9][0-9,]*(?:\.[0-9]+)?)',
    ).firstMatch('${issue['message']}');
    if (source.isEmpty && match != null) {
      source = match.group(1)!;
    }
    if (calculated.isEmpty && match != null) {
      calculated = match.group(2)!;
    }
    var difference = '${issue['difference'] ?? ''}'.trim();
    if (difference.isEmpty) {
      difference = _moneyDifference(source, calculated);
    }
    return (source: source, calculated: calculated, difference: difference);
  }

  List<String> _affectedLines(Map<String, dynamic> issue) {
    final named = issue['affected_lines'];
    if (named is List) {
      final lines = [for (final line in named) '$line'.trim()]
          .where((line) => line.isNotEmpty)
          .toList();
      if (lines.isNotEmpty) {
        return lines;
      }
    }
    final id = issue['document_id'];
    for (final document in _documents) {
      if (document['id'] != id) {
        continue;
      }
      return [
        for (final line in _payloadLines(document))
          if (_lineField(line, 'line_description').isNotEmpty)
            _lineField(line, 'line_description'),
      ];
    }
    return const [];
  }

  String _moneyDifference(String left, String right) {
    final first = _moneyMillis(left);
    final second = _moneyMillis(right);
    if (first == null || second == null) {
      return '';
    }
    final diff = (first - second).abs();
    final whole = diff ~/ 1000;
    final fraction = (diff % 1000).toString().padLeft(3, '0');
    return '$whole.$fraction';
  }

  int? _moneyMillis(String raw) {
    final text = raw.replaceAll(',', '').trim();
    final decimal = RegExp(r'^(\d+)\.(\d+)$').firstMatch(text);
    if (decimal != null) {
      final fraction = decimal.group(2)!.padRight(3, '0');
      return int.parse(decimal.group(1)!) * 1000 +
          int.parse(fraction.substring(0, 3));
    }
    final whole = RegExp(r'^(\d+)$').firstMatch(text);
    if (whole == null) {
      return null;
    }
    return int.parse(whole.group(1)!) * 1000;
  }

  List<Widget> _partyReviewSection() {
    final groups = _partyGroups();
    if (groups.isEmpty) {
      return const [];
    }
    return [
      const Text('Parties to confirm'),
      for (final group in groups) ..._partyGroup(group),
      const SizedBox(height: ZoomSpace.field),
    ];
  }

  List<_PartyGroup> _partyGroups() {
    final groups = <String, _PartyGroup>{};
    for (final issue in _issues) {
      final field = '${issue['field']}';
      if (field != 'party_name' && field != 'customer_attribution') {
        continue;
      }
      final code = '${issue['code']}';
      final partyIssue =
          code == 'party_link' ||
          code == 'party_ambiguous' ||
          code == 'party' ||
          code == 'party_fragment' ||
          code == 'customer_attribution' ||
          code == 'owning_cr_conflict' ||
          code == 'payee_missing' ||
          code == 'wrapped_party' ||
          code == 'owning_cr_required' ||
          issue['fragment'] == true ||
          issue['candidates'] is List;
      if (!partyIssue) {
        continue;
      }
      final source = '${issue['original_value']}'.trim();
      final key = '$field|${source.toLowerCase()}';
      final group = groups.putIfAbsent(
        key,
        () => _PartyGroup(field: field, source: source),
      );
      final documentId = '${issue['document_id'] ?? ''}';
      if (documentId.isNotEmpty && !group.documentIds.contains(documentId)) {
        group.documentIds.add(documentId);
      }
      if (_partyFragment(issue)) {
        group.fragment = true;
      }
      if (code == 'owning_cr_conflict') {
        group.inaccessible = true;
      }
      if (code == 'payee_missing') {
        group.absent = true;
      }
      if (code == 'owning_cr_required') {
        group.ownerMissing = true;
      }
      final sourceLine = '${issue['source_line'] ?? ''}'.trim();
      final wrapNote = '${issue['wrap_note'] ?? ''}'.trim();
      if (sourceLine.isNotEmpty &&
          sourceLine != group.source &&
          !group.evidence.contains(sourceLine)) {
        group.evidence.add(sourceLine);
      }
      if (wrapNote.isNotEmpty && !group.evidence.contains(wrapNote)) {
        group.evidence.add(wrapNote);
      }
      final detail = issue['detail'];
      if (detail is Map && group.detail.isEmpty) {
        group.detail = Map<String, dynamic>.from(detail);
      }
      for (final candidate in _partyCandidates(issue)) {
        if (candidate['inaccessible'] == true) {
          group.inaccessible = true;
          continue;
        }
        final id = '${candidate['id'] ?? candidate['name'] ?? ''}';
        if (group.candidates.any(
          (item) => '${item['id'] ?? item['name']}' == id,
        )) {
          continue;
        }
        group.candidates.add(candidate);
      }
    }
    return groups.values.toList();
  }

  bool _partyFragment(Map<String, dynamic> issue) {
    if (issue['fragment'] == true || issue['code'] == 'party_fragment') {
      return true;
    }
    final source = '${issue['original_value']}'.trim().toLowerCase();
    return source == 'and marketing' ||
        source.startsWith('and ') ||
        source.startsWith('& ');
  }

  List<Map<String, dynamic>> _partyCandidates(Map<String, dynamic> issue) {
    final raw = issue['candidates'];
    if (raw is! List) {
      return const [];
    }
    return [
      for (final item in raw)
        if (item is Map) Map<String, dynamic>.from(item),
    ];
  }

  List<Widget> _partyGroup(_PartyGroup group) {
    final role = group.field == 'customer_attribution'
        ? 'customer'
        : 'supplier';
    final visible = group.candidates
        .where((candidate) => candidate['inaccessible'] != true)
        .toList();
    return [
      const SizedBox(height: ZoomSpace.field),
      Text(group.source),
      for (final line in group.evidence) Text(line, style: ZoomType.muted),
      if (group.fragment)
        const Text(
          'This name stays in review. A new party is not offered.',
          style: ZoomType.muted,
        )
      else if (group.ownerMissing)
        const Text(
          'This party is a customer with no owning Zoom CR. Set the owning CR in Contacts, then preview again. A second party is not offered.',
          style: ZoomType.muted,
        )
      else if (visible.length == 1) ...[
        ..._candidateLines(visible.first),
        ZoomQuietButton(
          label: 'Use for all matching rows',
          onPressed: _busy
              ? null
              : () => _applyParty(
                  group: group,
                  decision: 'use',
                  partyId: '${visible.first['id'] ?? ''}',
                  role: '${visible.first['role'] ?? role}',
                  name: '${visible.first['name'] ?? group.source}',
                ),
        ),
      ] else if (visible.length > 1)
        for (final candidate in visible)
          ZoomQuietButton(
            label: '${candidate['name'] ?? ''}',
            onPressed: _busy
                ? null
                : () => _applyParty(
                    group: group,
                    decision: 'use',
                    partyId: '${candidate['id'] ?? ''}',
                    role: '${candidate['role'] ?? role}',
                    name: '${candidate['name'] ?? ''}',
                  ),
          )
      else if (group.absent)
        ZoomQuietButton(
          key: Key('import-no-supplier-${group.documentIds.join('-')}'),
          label: 'No supplier applies',
          onPressed: _busy
              ? null
              : () => _applyParty(
                  group: group,
                  decision: 'none',
                  role: 'supplier',
                  name: '',
                ),
        )
      else if (!group.inaccessible)
        ZoomQuietButton(
          label: role == 'customer' ? 'Create customer' : 'Create supplier',
          onPressed: _busy ? null : () => _confirmCreate(group, role),
        )
      else
        const Text(
          'That party cannot be opened. Its record stays hidden.',
          style: ZoomType.muted,
        ),
    ];
  }

  List<Widget> _candidateLines(Map<String, dynamic> candidate) {
    final role = '${candidate['role'] ?? ''}'.trim();
    final cr = '${candidate['cr'] ?? ''}'.trim();
    final address = '${candidate['address'] ?? ''}'.trim();
    final current = '${candidate['current_role'] ?? ''}'.trim();
    return [
      Text('${candidate['name'] ?? ''}'),
      if (current.isNotEmpty)
        Text(
          'Now a $current. Choosing it adds the $role role and keeps the $current role.',
        )
      else if (role.isNotEmpty)
        Text(role),
      if (cr.isNotEmpty) Text(cr),
      if (address.isNotEmpty) Text(address),
    ];
  }

  Future<void> _confirmCreate(_PartyGroup group, String role) async {
    final name = '${group.detail['name'] ?? group.source}'.trim();
    final cr = '${group.detail['cr'] ?? ''}'.trim();
    final address = '${group.detail['address'] ?? ''}'.trim();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(role == 'customer' ? 'Create customer' : 'Create supplier'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(group.source),
            const Text('Name'),
            Text(name),
            const Text('Role'),
            Text(role),
            const Text('Owning CR'),
            Text(cr.isEmpty ? 'Not supplied' : cr),
            const Text('Address'),
            Text(address.isEmpty ? 'Not supplied' : address),
            const SizedBox(height: ZoomSpace.field),
            const Text(
              'This party has no login. Nothing is created until you confirm.',
              style: ZoomType.muted,
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Back'),
          ),
          ZoomQuietButton(
            key: const Key('import-party-confirm'),
            label: 'Confirm',
            onPressed: () => Navigator.pop(context, true),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) {
      return;
    }
    await _applyParty(
      group: group,
      decision: 'create',
      role: role,
      name: name,
      create: true,
      address: address,
      cr: cr,
    );
  }

  Future<void> _applyParty({
    required _PartyGroup group,
    required String decision,
    required String role,
    required String name,
    String? partyId,
    bool create = false,
    String address = '',
    String cr = '',
  }) async {
    final sessionId = _session['id'] as String?;
    if (sessionId == null || group.documentIds.isEmpty) {
      return;
    }
    if (decision != 'none' && name.isEmpty) {
      return;
    }
    await _run(
      () => widget.api.decideParty(
        widget.token,
        widget.companyId,
        sessionId,
        documentIds: group.documentIds,
        field: group.field,
        decision: decision,
        partyId: partyId,
        role: role,
        create: create,
        fields: {
          if (decision != 'none' && name.isNotEmpty) group.field: name,
          if (address.isNotEmpty) 'billing_address': address,
          if (cr.isNotEmpty) 'owning_cr': cr,
        },
      ),
    );
  }

  Future<void> _command(
    Future<Map<String, dynamic>> Function(
      String token,
      String companyId,
      String sessionId,
    )
    action,
  ) async {
    final sessionId = _session['id'] as String?;
    if (sessionId == null) {
      return;
    }
    await _run(() => action(widget.token, widget.companyId, sessionId));
  }

  Future<void> _downloadErrors() async {
    final sessionId = _session['id'] as String?;
    if (sessionId == null) {
      return;
    }
    setState(() => _busy = true);
    try {
      final bytes = await widget.api.errorReport(
        widget.token,
        widget.companyId,
        sessionId,
      );
      final saved = await saveToDownloads('import-errors.csv', bytes);
      if (mounted) {
        setState(() {
          _busy = false;
          _error = null;
        });
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(saved)));
      }
    } on LedgerException catch (error) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = error.message;
        });
      }
    }
  }
}

class _ImportProgressButton extends StatelessWidget {
  const _ImportProgressButton({
    required this.done,
    required this.total,
    required this.busy,
    required this.label,
    required this.onPressed,
    super.key,
  });

  final int done;
  final int total;
  final bool busy;
  final String label;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final fraction = !busy || total <= 0 ? 0.0 : (done / total).clamp(0.0, 1.0);
    return SizedBox(
      height: 40,
      child: Material(
        color: busy ? const Color(0xFFD7E3EA) : ZoomColors.action,
        borderRadius: BorderRadius.circular(8),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: busy ? null : onPressed,
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (busy)
                FractionallySizedBox(
                  alignment: Alignment.centerLeft,
                  widthFactor: fraction,
                  child: const ColoredBox(color: ZoomColors.action),
                ),
              Center(
                child: Text(
                  busy ? '$done/$total' : label,
                  style: TextStyle(
                    color: busy ? ZoomColors.ink : Colors.white,
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ReviewSource {
  const _ReviewSource({
    required this.sessionId,
    required this.document,
    required this.file,
    required this.issues,
  });

  final String sessionId;
  final Map<String, dynamic> document;
  final Map<String, dynamic>? file;
  final List<Map<String, dynamic>> issues;
}

class _PartyGroup {
  _PartyGroup({required this.field, required this.source});

  final String field;
  final String source;
  final documentIds = <String>[];
  final candidates = <Map<String, dynamic>>[];
  final evidence = <String>[];
  var detail = <String, dynamic>{};
  var fragment = false;
  var inaccessible = false;
  var absent = false;
  var ownerMissing = false;
}

List<Map<String, dynamic>> _maps(Object? value) {
  if (value is! List) {
    return const [];
  }
  return [
    for (final row in value)
      if (row is Map<String, dynamic>)
        row
      else if (row is Map)
        row.cast<String, dynamic>(),
  ];
}
