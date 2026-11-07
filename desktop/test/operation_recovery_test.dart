import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:zoom_accounting/operation_recovery.dart';
import 'package:zoom_accounting/operation_storage.dart';
import 'package:zoom_accounting/operation_storage_io.dart';

void main() {
  test(
    'a retry keeps the original key and blocks an edited uncertain payload',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'zoom-operation-recovery',
      );
      addTearDown(() => directory.delete(recursive: true));
      const scope = RecoveryScope(server: 'http://127.0.0.1:8080', username: 'ada');
      final store = OperationStore(
        storage: IoOperationStorage(directory: directory),
        scope: scope,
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
        scope: scope,
      );
      await restored.load();
      final pending = restored.pending('company-1');
      expect(pending, hasLength(1));
      expect(pending.single.key, key);
      expect(pending.single.action, 'create_bill');
      expect(restored.pending('company-2'), isEmpty);
      expect(restored.pending('company-1', verticalId: 'vertical-9'), isEmpty);
      expect(
        restored.pending('company-1', verticalId: 'vertical-1').single.key,
        key,
      );

      final otherServer = OperationStore(
        storage: IoOperationStorage(directory: directory),
        scope: const RecoveryScope(
          server: 'https://books.example',
          username: 'ada',
        ),
      );
      await otherServer.load();
      expect(otherServer.pending('company-1'), isEmpty);

      final otherUser = OperationStore(
        storage: IoOperationStorage(directory: directory),
        scope: const RecoveryScope(
          server: 'http://127.0.0.1:8080',
          username: 'other',
        ),
      );
      await otherUser.load();
      expect(otherUser.pending('company-1'), isEmpty);
      expect(operationFingerprint('100.000'), isNot(contains('100.000')));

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
