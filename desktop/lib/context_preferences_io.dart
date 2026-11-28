import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'work_context.dart';

ContextPreferences createContextPreferences() {
  if (Platform.isAndroid || Platform.isIOS) {
    return FileContextPreferences();
  }
  final base = Platform.environment['APPDATA'] ?? Directory.systemTemp.path;
  return FileContextPreferences(
    file: File(
      '$base${Platform.pathSeparator}ZoomAccounting'
      '${Platform.pathSeparator}last-context.json',
    ),
  );
}

class FileContextPreferences implements ContextPreferences {
  // ignore: prefer_initializing_formals
  FileContextPreferences({File? file}) : _file = file;

  final File? _file;

  Future<File> _resolve() async {
    final given = _file;
    if (given != null) {
      return given;
    }
    final base = await getApplicationSupportDirectory();
    return File(
      '${base.path}${Platform.pathSeparator}ZoomAccounting'
      '${Platform.pathSeparator}last-context.json',
    );
  }

  @override
  Future<ContextChoice?> read(String username) async {
    final entry = (await _all(await _resolve()))[username];
    if (entry is Map<String, dynamic> &&
        entry['company_id'] is String &&
        entry['scope'] is String) {
      return ContextChoice(
        companyId: entry['company_id'] as String,
        scopeKey: entry['scope'] as String,
      );
    }
    return null;
  }

  @override
  Future<void> write(String username, ContextChoice choice) async {
    try {
      final file = await _resolve();
      final all = await _all(file);
      all[username] = {
        'company_id': choice.companyId,
        'scope': choice.scopeKey,
      };
      await file.parent.create(recursive: true);
      await file.writeAsString(jsonEncode(all));
    } on FileSystemException {
      // The preference is optional; the next sign-in simply asks again.
    }
  }

  Future<Map<String, dynamic>> _all(File file) async {
    try {
      final decoded = jsonDecode(await file.readAsString());
      return decoded is Map<String, dynamic> ? decoded : {};
    } on FileSystemException {
      return {};
    } on FormatException {
      return {};
    }
  }
}
