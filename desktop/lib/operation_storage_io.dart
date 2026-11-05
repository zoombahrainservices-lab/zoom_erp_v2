import 'dart:io';

import 'operation_storage.dart';

OperationStorage createPlatformOperationStorage() => IoOperationStorage();

class IoOperationStorage implements OperationStorage {
  // The public name stays `directory` so tests can pass a temporary folder.
  // ignore: prefer_initializing_formals
  IoOperationStorage({Directory? directory}) : _directory = directory;

  final Directory? _directory;

  File get _file {
    final directory =
        _directory ??
        Directory(
          Platform.environment.containsKey('FLUTTER_TEST')
              ? '${Directory.systemTemp.path}\\zoom-accounting-operation-test'
              : '${Platform.environment['LOCALAPPDATA'] ?? Directory.systemTemp.path}\\ZoomAccounting',
        );
    return File('${directory.path}\\operation-recovery.json');
  }

  @override
  Future<String?> readText() async {
    final file = _file;
    if (!file.existsSync()) {
      return null;
    }
    return file.readAsString();
  }

  @override
  Future<void> writeText(String text) async {
    final file = _file;
    await file.parent.create(recursive: true);
    await file.writeAsString(text, flush: true);
  }
}
