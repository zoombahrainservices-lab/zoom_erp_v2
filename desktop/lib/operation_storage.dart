import 'dart:convert';

/// One accounting server and one signed-in person.
class RecoveryScope {
  const RecoveryScope({required this.server, required this.username});

  final String server;
  final String username;

  @override
  bool operator ==(Object other) {
    return other is RecoveryScope &&
        other.server == server &&
        other.username == username;
  }

  @override
  int get hashCode => Object.hash(server, username);
}

/// Stable edit check. This is not a secret and it is not the request body.
String operationFingerprint(String value) {
  final bytes = utf8.encode(value);
  var hash = BigInt.parse('cbf29ce484222325', radix: 16);
  final prime = BigInt.parse('100000001b3', radix: 16);
  final mask = BigInt.parse('ffffffffffffffff', radix: 16);
  for (final byte in bytes) {
    hash = (hash ^ BigInt.from(byte)) * prime & mask;
  }
  return hash.toRadixString(16).padLeft(16, '0');
}

/// Local recovery text for one server and one user.
/// Implementations must not store the session token or the financial request body.
abstract class OperationStorage {
  Future<String?> readText(RecoveryScope scope);

  Future<void> writeText(RecoveryScope scope, String text);
}
