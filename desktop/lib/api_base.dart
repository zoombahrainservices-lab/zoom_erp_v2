import 'package:flutter/foundation.dart';

/// The API address for this client build.
///
/// Windows keeps `http://127.0.0.1:8080` when `BACKEND_BASE_URL` is unset.
/// A browser build with that value unset uses the page's own origin, so a
/// shared build can call the API through the same HTTPS host. Browser
/// development against a different port sets `BACKEND_BASE_URL` explicitly.
/// The session token is not part of this configuration.
Uri resolveApiBase({String? configured, bool? web, Uri? page}) {
  final value = configured ?? const String.fromEnvironment('BACKEND_BASE_URL');
  if (value.isNotEmpty) {
    return Uri.parse(value);
  }
  if (web ?? kIsWeb) {
    final current = page ?? Uri.base;
    final scheme = current.scheme.isEmpty ? 'http' : current.scheme;
    final host = current.host.isEmpty ? '127.0.0.1' : current.host;
    return Uri(
      scheme: scheme,
      host: host,
      port: current.hasPort ? current.port : null,
    );
  }
  return Uri.parse('http://127.0.0.1:8080');
}
