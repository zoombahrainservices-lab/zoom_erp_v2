/// Local recovery text. Implementations must not store the session token
/// or the financial request body.
abstract class OperationStorage {
  Future<String?> readText();

  Future<void> writeText(String text);
}
