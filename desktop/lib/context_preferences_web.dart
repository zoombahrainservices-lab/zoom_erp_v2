import 'dart:convert';

import 'package:web/web.dart';

import 'work_context.dart';

/// Last company and scope only. The session token is not stored here.
const _storageKey = 'zoom-accounting-last-context';

ContextPreferences createContextPreferences() => WebContextPreferences();

class WebContextPreferences implements ContextPreferences {
  @override
  Future<ContextChoice?> read(String username) async {
    final entry = _all()[username];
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
    final all = _all();
    all[username] = {'company_id': choice.companyId, 'scope': choice.scopeKey};
    window.localStorage.setItem(_storageKey, jsonEncode(all));
  }

  Map<String, dynamic> _all() {
    final raw = window.localStorage.getItem(_storageKey);
    if (raw == null || raw.isEmpty) {
      return {};
    }
    try {
      final decoded = jsonDecode(raw);
      return decoded is Map<String, dynamic> ? decoded : {};
    } on FormatException {
      return {};
    }
  }
}
