import 'package:flutter/foundation.dart';

/// The API address for this client build.
///
/// Windows keeps `http://127.0.0.1:8080` when `BACKEND_BASE_URL` is unset.
/// A browser or desktop-client page served over http(s) uses that page's
/// origin. The Electron client serves the Flutter files from its own loopback
/// page and proxies that origin to the server address saved on that computer.
/// A packaged `file:` page has no server until one is configured. It does not
/// fall back to localhost.
/// The session token is not part of this configuration.
Uri resolveApiBase({String? configured, bool? web, Uri? page}) {
  final value = configured ?? const String.fromEnvironment('BACKEND_BASE_URL');
  if (value.isNotEmpty) {
    return Uri.parse(value);
  }
  if (web ?? kIsWeb) {
    final current = page ?? Uri.base;
    if ((current.scheme == 'http' || current.scheme == 'https') &&
        current.host.isNotEmpty) {
      return Uri(
        scheme: current.scheme,
        host: current.host,
        port: current.hasPort ? current.port : null,
      );
    }
    return Uri();
  }
  return Uri.parse('http://127.0.0.1:8080');
}
