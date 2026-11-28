import 'package:flutter/material.dart';

import 'ledger_api.dart';
import 'zoom_design.dart';

typedef RecordRemovalPost = Future<Map<String, dynamic>> Function(
  String path,
  Map<String, Object?> body,
);

String removalKey() {
  final stamp = DateTime.now().microsecondsSinceEpoch.toRadixString(16);
  return 'rm$stamp';
}

/// Confirms a removal against the frozen ids. Newly arriving rows are not
/// included because the request sends these ids, not a live filter.
Future<void> confirmRecordRemoval({
  required BuildContext context,
  required RecordRemovalPost post,
  required String kind,
  required List<String> ids,
  String? preferredAction,
  required Future<void> Function() onFinished,
}) async {
  if (ids.isEmpty) {
    return;
  }
  final frozen = [...ids];
  await showDialog<void>(
    context: context,
    builder: (context) => _RemovalDialog(
      post: post,
      kind: kind,
      ids: frozen,
      preferredAction: preferredAction,
      onFinished: onFinished,
    ),
  );
}

class _RemovalDialog extends StatefulWidget {
  const _RemovalDialog({
    required this.post,
    required this.kind,
    required this.ids,
    required this.preferredAction,
    required this.onFinished,
  });

  final RecordRemovalPost post;
  final String kind;
  final List<String> ids;
  final String? preferredAction;
  final Future<void> Function() onFinished;

  @override
  State<_RemovalDialog> createState() => _RemovalDialogState();
}

class _RemovalDialogState extends State<_RemovalDialog> {
  final _reason = TextEditingController();
  final _date = TextEditingController();
  Map<String, dynamic>? _preview;
  List<Map<String, dynamic>> _results = const [];
  String? _error;
  var _loading = true;
  var _applying = false;

  @override
  void initState() {
    super.initState();
    _date.text = _today();
    _load();
  }

  @override
  void dispose() {
    _reason.dispose();
    _date.dispose();
    super.dispose();
  }

  String _today() {
    final now = DateTime.now();
    final month = now.month.toString().padLeft(2, '0');
    final day = now.day.toString().padLeft(2, '0');
    return '${now.year}-$month-$day';
  }

  Future<void> _load() async {
    try {
      final body = await widget.post('record-actions/preview', {
        'kind': widget.kind,
        'ids': widget.ids,
      });
      if (!mounted) {
        return;
      }
      setState(() {
        _preview = body;
        _loading = false;
      });
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _error = error.message;
        _loading = false;
      });
    }
  }

  List<Map<String, dynamic>> get _items {
    final raw = _preview?['items'];
    if (raw is! List) {
      return const [];
    }
    return [
      for (final item in raw)
        if (item is Map) item.cast<String, dynamic>(),
    ];
  }

  bool get _needsReason => _items.any((item) => item['requires_reason'] == true && item['allowed'] == true);
  bool get _needsDate => _items.any((item) => item['requires_date'] == true && item['allowed'] == true);

  String get _action {
    final preferred = widget.preferredAction;
    if (preferred != null && preferred.isNotEmpty) {
      return preferred;
    }
    for (final item in _items) {
      final action = item['action'];
      if (item['allowed'] == true && action is String && action.isNotEmpty) {
        return action;
      }
    }
    return '';
  }

  Future<void> _apply() async {
    final action = _action;
    if (action.isEmpty) {
      return;
    }
    setState(() {
      _applying = true;
      _error = null;
    });
    try {
      final body = await widget.post('record-actions', {
        'kind': widget.kind,
        'ids': widget.ids,
        'action': action,
        'reason': _reason.text.trim(),
        'accounting_date': _date.text.trim(),
        'idempotency_key': removalKey(),
      });
      if (!mounted) {
        return;
      }
      final raw = body['results'];
      setState(() {
        _results = [
          for (final item in raw is List ? raw : const [])
            if (item is Map) item.cast<String, dynamic>(),
        ];
        _applying = false;
      });
      await widget.onFinished();
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _error = error.message;
        _applying = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final items = _items;
    final eligible = _preview?['eligible'] ?? 0;
    final blocked = _preview?['blocked'] ?? 0;
    final finished = _results.isNotEmpty;
    return AlertDialog(
      key: const Key('record-removal-dialog'),
      title: Text(finished ? 'Removal result' : 'Confirm removal'),
      content: SizedBox(
        width: 480,
        child: _loading
            ? const LinearProgressIndicator(key: Key('record-removal-loading'))
            : SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('$eligible eligible, $blocked blocked. These ${widget.ids.length} records stay selected.'),
                    const SizedBox(height: 8),
                    for (final item in items) ...[
                      Text(
                        '${item['reference'] ?? item['id']}',
                        style: ZoomType.body.copyWith(fontWeight: FontWeight.w600),
                      ),
                      Text('${item['label'] ?? ''} ${item['allowed'] == true ? '' : '(blocked)'}'.trim()),
                      Text('${item['explanation'] ?? ''}'),
                      if ('${item['dependencies'] ?? ''}'.isNotEmpty)
                        Text('${item['dependencies']}', style: ZoomType.muted),
                      const SizedBox(height: 8),
                    ],
                    if (_needsReason && !finished)
                      TextField(
                        key: const Key('record-removal-reason'),
                        controller: _reason,
                        decoration: const InputDecoration(labelText: 'Reason'),
                      ),
                    if (_needsDate && !finished)
                      TextField(
                        key: const Key('record-removal-date'),
                        controller: _date,
                        decoration: const InputDecoration(labelText: 'Accounting date'),
                      ),
                    if (finished)
                      for (final result in _results)
                        Text('${result['reference'] ?? result['id']}: ${result['status']} ${result['message'] ?? ''}'),
                    if (_error != null)
                      Text(_error!, key: const Key('record-removal-error'), style: ZoomType.muted),
                  ],
                ),
              ),
      ),
      actions: [
        TextButton(
          key: const Key('record-removal-cancel'),
          onPressed: _applying ? null : () => Navigator.pop(context),
          child: Text(finished ? 'Close' : 'Cancel'),
        ),
        if (!finished)
          TextButton(
            key: const Key('record-removal-confirm'),
            onPressed: _loading || _applying || _action.isEmpty || eligible == 0 ? null : _apply,
            child: Text(_applying ? 'Working' : 'Confirm'),
          ),
      ],
    );
  }
}
