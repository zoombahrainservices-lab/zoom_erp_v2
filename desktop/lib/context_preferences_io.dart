import 'dart:convert';
import 'dart:io';

import 'work_context.dart';

ContextPreferences createContextPreferences() {
  final base = Platform.environment['APPDATA'] ?? Directory.systemTemp.path;
  return FileContextPreferences(
    File(
      '$base${Platform.pathSeparator}ZoomAccounting'
      '${Platform.pathSeparator}last-context.json',
    ),
  );
}

class FileContextPreferences implements ContextPreferences {
  FileContextPreferences(this.file);

  final File file;

  @override
  Future<ContextChoice?> read(String username) async {
    final entry = (await _all())[username];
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
      final all = await _all();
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

  Future<Map<String, dynamic>> _all() async {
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
