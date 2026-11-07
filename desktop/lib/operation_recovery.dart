import 'dart:convert';
import 'dart:math';

import 'operation_storage.dart';
import 'operation_storage_factory.dart';

export 'operation_storage.dart' show RecoveryScope, operationFingerprint;

/// One logical save or post. The key stays until the outcome is known.
class OperationAttempt {
  OperationAttempt({
    required this.companyId,
    required this.action,
    this.verticalId,
    this.server,
    this.username,
    this.key,
    this.documentId,
    this.version,
    this.fingerprint,
    this.uncertain = false,
  });

  final String companyId;
  final String action;
  final String? verticalId;
  String? server;
  String? username;
  String? key;
  String? documentId;
  int? version;
  String? fingerprint;
  bool uncertain;

  /// Same fingerprint reuses the key.
  /// An uncertain attempt with edited input is blocked.
  /// A definitive rejection keeps the key so a corrected payload can be checked
  /// against the original attempt.
  bool prepare(String nextFingerprint) {
    if (key != null &&
        uncertain &&
        fingerprint != null &&
        fingerprint != nextFingerprint) {
      return false;
    }
    key ??= newOperationKey();
    fingerprint = nextFingerprint;
    return true;
  }

  void rememberDocument(String id, int? nextVersion) {
    documentId = id;
    version = nextVersion;
  }

  void succeed() {
    uncertain = false;
    key = null;
    documentId = null;
    version = null;
    fingerprint = null;
  }

  Map<String, Object?> toJson() {
    return {
      'server': server,
      'username': username,
      'company_id': companyId,
      'action': action,
      'vertical_id': verticalId,
      'key': key,
      'document_id': documentId,
      'version': version,
      'fingerprint': fingerprint,
      'uncertain': uncertain,
    };
  }

  static OperationAttempt? fromJson(Map<String, dynamic> json) {
    final companyId = json['company_id'];
    final action = json['action'];
    final key = json['key'];
    if (companyId is! String || action is! String || key is! String) {
      return null;
    }
    final version = json['version'];
    return OperationAttempt(
      companyId: companyId,
      action: action,
      verticalId: json['vertical_id'] as String?,
      server: json['server'] as String?,
      username: json['username'] as String?,
      key: key,
      documentId: json['document_id'] as String?,
      version: version is int ? version : null,
      fingerprint: json['fingerprint'] as String?,
      uncertain: json['uncertain'] == true,
    );
  }
}

String newOperationKey() {
  final random = Random.secure();
  return List.generate(
    16,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
}

/// Local identifiers only. Tokens and request bodies are not stored.
class OperationStore {
  OperationStore({OperationStorage? storage, RecoveryScope? scope})
    : _storage = storage ?? createOperationStorage(),
      _scope = scope;

  final OperationStorage _storage;
  RecoveryScope? _scope;
  List<OperationAttempt> _records = [];
  var _loaded = false;

  void use(RecoveryScope scope) {
    if (_scope == scope) {
      return;
    }
    _scope = scope;
    _records = [];
    _loaded = false;
  }

  RecoveryScope get _required {
    final scope = _scope;
    if (scope == null || scope.server.isEmpty) {
      throw StateError('Recovery is not scoped to a server and user.');
    }
    return scope;
  }

  Future<void> load() async {
    final text = await _storage.readText(_required);
    if (text == null) {
      _records = [];
      _loaded = true;
      return;
    }
    try {
      final decoded = jsonDecode(text);
      if (decoded is List) {
        _records = [
          for (final item in decoded)
            if (item is Map)
              ?OperationAttempt.fromJson(Map<String, dynamic>.from(item)),
        ];
      }
    } on FormatException {
      _records = [];
    }
    _loaded = true;
  }

  List<OperationAttempt> pending(String companyId, {String? verticalId}) {
    final scope = _scope;
    return [
      for (final record in _records)
        if (record.companyId == companyId &&
            record.uncertain &&
            record.key != null &&
            (verticalId == null ||
                record.verticalId == null ||
                record.verticalId == verticalId) &&
            (record.server == null || record.server == scope?.server) &&
            (record.username == null || record.username == scope?.username))
          record,
    ];
  }

  Future<void> save(OperationAttempt attempt) async {
    if (!_loaded) {
      await load();
    }
    _records.removeWhere(
      (record) =>
          record.companyId == attempt.companyId &&
          record.action == attempt.action &&
          record.verticalId == attempt.verticalId,
    );
    if (attempt.key != null) {
      attempt.server = _required.server;
      attempt.username = _required.username;
      _records.add(attempt);
    }
    await _write();
  }

  Future<void> clear(String companyId, String action) async {
    if (!_loaded) {
      await load();
    }
    _records.removeWhere(
      (record) => record.companyId == companyId && record.action == action,
    );
    await _write();
  }

  Future<void> _write() async {
    final payload = jsonEncode([
      for (final record in _records) record.toJson(),
    ]);
    await _storage.writeText(_required, payload);
  }
}
