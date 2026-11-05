import 'dart:convert';
import 'dart:math';

import 'operation_storage.dart';
import 'operation_storage_factory.dart';

/// One logical save or post. The key stays until the outcome is known.
class OperationAttempt {
  OperationAttempt({
    required this.companyId,
    required this.action,
    this.verticalId,
    this.key,
    this.documentId,
    this.version,
    this.fingerprint,
    this.uncertain = false,
  });

  final String companyId;
  final String action;
  final String? verticalId;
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
  OperationStore({OperationStorage? storage})
    : _storage = storage ?? createOperationStorage();

  final OperationStorage _storage;
  List<OperationAttempt> _records = [];
  var _loaded = false;

  Future<void> load() async {
    final text = await _storage.readText();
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

  List<OperationAttempt> pending(String companyId) {
    return [
      for (final record in _records)
        if (record.companyId == companyId &&
            record.uncertain &&
            record.key != null)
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
          record.action == attempt.action,
    );
    if (attempt.key != null) {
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
    await _storage.writeText(payload);
  }
}
