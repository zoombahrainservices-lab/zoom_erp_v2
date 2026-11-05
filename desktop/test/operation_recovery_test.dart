import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:zoom_accounting/operation_recovery.dart';
import 'package:zoom_accounting/operation_storage_io.dart';

void main() {
  test(
    'a retry keeps the original key and blocks an edited uncertain payload',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'zoom-operation-recovery',
      );
      addTearDown(() => directory.delete(recursive: true));
      final store = OperationStore(
        storage: IoOperationStorage(directory: directory),
      );
      final attempt = OperationAttempt(
        companyId: 'company-1',
        action: 'create_bill',
        verticalId: 'vertical-1',
      );

      expect(attempt.prepare('payload-a'), isTrue);
      final key = attempt.key;
      expect(key, isNotNull);
      expect(attempt.prepare('payload-a'), isTrue);
      expect(attempt.key, key);

      attempt.uncertain = true;
      await store.save(attempt);
      expect(attempt.prepare('payload-b'), isFalse);
      expect(attempt.key, key);
      expect(attempt.fingerprint, 'payload-a');

      final restored = OperationStore(
        storage: IoOperationStorage(directory: directory),
      );
      await restored.load();
      final pending = restored.pending('company-1');
      expect(pending, hasLength(1));
      expect(pending.single.key, key);
      expect(pending.single.action, 'create_bill');
      expect(restored.pending('company-2'), isEmpty);

      pending.single.uncertain = false;
      expect(pending.single.prepare('payload-b'), isTrue);
      expect(pending.single.key, key);

      final fresh = OperationAttempt(
        companyId: 'company-1',
        action: 'create_bill',
      );
      expect(fresh.prepare('payload-c'), isTrue);
      expect(fresh.key, isNot(key));
    },
  );
}
