import 'package:web/web.dart';

import 'operation_storage.dart';

/// Company, action, idempotency key, document id, and fingerprint only.
const _storageKey = 'zoom-accounting-operation-recovery';

OperationStorage createPlatformOperationStorage() => WebOperationStorage();

class WebOperationStorage implements OperationStorage {
  @override
  Future<String?> readText() async {
    return window.localStorage.getItem(_storageKey);
  }

  @override
  Future<void> writeText(String text) async {
    window.localStorage.setItem(_storageKey, text);
  }
}
