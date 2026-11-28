import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:web/web.dart';

import 'operation_storage.dart';

/// Company, action, idempotency key, document id, and fingerprint only.
const _legacyKey = 'zoom-accounting-operation-recovery';

OperationStorage createPlatformOperationStorage() => WebOperationStorage();

class WebOperationStorage implements OperationStorage {
  @override
  Future<String?> readText(RecoveryScope scope) async {
    final gateway = await _gateway(scope, method: 'GET', text: null);
    if (gateway != null) {
      return gateway;
    }
    final key = _key(scope);
    final current = window.localStorage.getItem(key);
    if (current != null) {
      return current;
    }
    final legacy = window.localStorage.getItem(_legacyKey);
    if (legacy == null) {
      return null;
    }
    window.localStorage.setItem(key, legacy);
    window.localStorage.removeItem(_legacyKey);
    return legacy;
  }

  @override
  Future<void> writeText(RecoveryScope scope, String text) async {
    final gateway = await _gateway(scope, method: 'PUT', text: text);
    if (gateway != null) {
      return;
    }
    window.localStorage.setItem(_key(scope), text);
  }

  String _key(RecoveryScope scope) {
    return 'zoom-recovery:${operationFingerprint(scope.server)}:${operationFingerprint(scope.username)}';
  }

  /// Null when this page is not the desktop gateway. The returned text is the
  /// record list. An empty list is still a gateway answer.
  Future<String?> _gateway(
    RecoveryScope scope, {
    required String method,
    required String? text,
  }) async {
    final uri = Uri.base
        .resolve('/client/recovery')
        .replace(
          queryParameters: method == 'GET'
              ? {'server': scope.server, 'username': scope.username}
              : null,
        );
    try {
      final response = method == 'GET'
          ? await http.get(uri)
          : await http.put(
              uri,
              headers: const {'content-type': 'application/json'},
              body: jsonEncode({
                'server': scope.server,
                'username': scope.username,
                'records': jsonDecode(text ?? '[]'),
              }),
            );
      if (response.statusCode == 404) {
        return null;
      }
      if (response.statusCode != 200) {
        throw StateError(
          'The desktop client did not store the recovery record.',
        );
      }
      if (method == 'GET') {
        final decoded = jsonDecode(response.body);
        if (decoded is Map && decoded['records'] is List) {
          return jsonEncode(decoded['records']);
        }
        return '[]';
      }
      return text ?? '[]';
    } on StateError {
      rethrow;
    } catch (_) {
      return null;
    }
  }
}
