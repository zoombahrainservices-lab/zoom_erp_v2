import 'dart:convert';

import 'package:web/web.dart';

import 'session_store.dart';

const _storageKey = 'zoom-accounting-session';

SessionStore createSessionStore() => WebSessionStore();

/// Kept for this browser tab. A reload reads it back. Closing the tab removes it.
class WebSessionStore implements SessionStore {
  @override
  BrowserSession? read() {
    final raw = window.sessionStorage.getItem(_storageKey);
    if (raw == null || raw.isEmpty) {
      return null;
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) {
        return null;
      }
      final server = decoded['server'];
      final username = decoded['username'];
      final token = decoded['token'];
      if (server is! String ||
          username is! String ||
          token is! String ||
          server.isEmpty ||
          username.isEmpty ||
          token.isEmpty) {
        return null;
      }
      return BrowserSession(server: server, username: username, token: token);
    } on FormatException {
      return null;
    }
  }

  @override
  void write(BrowserSession session) {
    window.sessionStorage.setItem(
      _storageKey,
      jsonEncode({
        'server': session.server,
        'username': session.username,
        'token': session.token,
      }),
    );
  }

  @override
  void clear() {
    window.sessionStorage.removeItem(_storageKey);
  }
}
