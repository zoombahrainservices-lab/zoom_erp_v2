import 'session_store.dart';

SessionStore createSessionStore() => const AbsentSessionStore();

/// The desktop window keeps its sign-in until the window closes.
class AbsentSessionStore implements SessionStore {
  const AbsentSessionStore();

  @override
  BrowserSession? read() => null;

  @override
  void write(BrowserSession session) {}

  @override
  void clear() {}
}
