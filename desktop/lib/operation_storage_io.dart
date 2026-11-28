import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'operation_storage.dart';

OperationStorage createPlatformOperationStorage() => IoOperationStorage();

class IoOperationStorage implements OperationStorage {
  // The public name stays `directory` so tests can pass a temporary folder.
  // ignore: prefer_initializing_formals
  IoOperationStorage({Directory? directory}) : _directory = directory;

  final Directory? _directory;

  Future<Directory> _rootDir() async {
    final given = _directory;
    if (given != null) {
      return given;
    }
    if (Platform.isAndroid || Platform.isIOS) {
      final base = await getApplicationSupportDirectory();
      return Directory('${base.path}${Platform.pathSeparator}ZoomAccounting');
    }
    final separator = Platform.pathSeparator;
    return Directory(
      Platform.environment.containsKey('FLUTTER_TEST')
          ? '${Directory.systemTemp.path}${separator}zoom-accounting-operation-test'
          : '${Platform.environment['LOCALAPPDATA'] ?? Directory.systemTemp.path}${separator}ZoomAccounting',
    );
  }

  Future<File> _file(RecoveryScope scope) async {
    final root = await _rootDir();
    final server = operationFingerprint(scope.server);
    final username = operationFingerprint(scope.username);
    return File(
      '${root.path}${Platform.pathSeparator}recovery-$server-$username.json',
    );
  }

  @override
  Future<String?> readText(RecoveryScope scope) async {
    final file = await _file(scope);
    if (!file.existsSync()) {
      await _migrateLegacy(file);
    }
    if (!file.existsSync()) {
      return null;
    }
    return file.readAsString();
  }

  @override
  Future<void> writeText(RecoveryScope scope, String text) async {
    final file = await _file(scope);
    await file.parent.create(recursive: true);
    await file.writeAsString(text, flush: true);
  }

  /// The old file had no user. Give it to the first scope that asks, then
  /// rename it so the next person on this Windows account does not receive it.
  Future<void> _migrateLegacy(File destination) async {
    final root = await _rootDir();
    final legacy = File(
      '${root.path}${Platform.pathSeparator}operation-recovery.json',
    );
    if (!legacy.existsSync()) {
      return;
    }
    final text = await legacy.readAsString();
    await destination.parent.create(recursive: true);
    await destination.writeAsString(text, flush: true);
    final retired = File('${legacy.path}.read');
    if (retired.existsSync()) {
      await legacy.delete();
    } else {
      await legacy.rename(retired.path);
    }
    return;
  }
}
