import 'session_store_io.dart' if (dart.library.html) 'session_store_web.dart';

/// A completed sign-in for one server. The password and authenticator
/// challenge are never stored.
class BrowserSession {
  const BrowserSession({
    required this.server,
    required this.username,
    required this.token,
  });

  final String server;
  final String username;
  final String token;
}

abstract class SessionStore {
  BrowserSession? read();

  void write(BrowserSession session);

  void clear();
}

class MemorySessionStore implements SessionStore {
  BrowserSession? session;

  @override
  BrowserSession? read() => session;

  @override
  void write(BrowserSession session) => this.session = session;

  @override
  void clear() => session = null;
}

SessionStore localSessionStore() => createSessionStore();
