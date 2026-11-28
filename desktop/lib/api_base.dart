import 'package:flutter/foundation.dart';

/// Android and iOS. A phone must not treat its own loopback as the company server.
bool clientIsPhone({bool? mobile, bool? web}) {
  if (web ?? kIsWeb) {
    return false;
  }
  if (mobile != null) {
    return mobile;
  }
  return defaultTargetPlatform == TargetPlatform.android ||
      defaultTargetPlatform == TargetPlatform.iOS;
}

/// The API address for this client build.
///
/// Windows keeps `http://127.0.0.1:8080` when `BACKEND_BASE_URL` is unset.
/// Android and iOS do not. An unset phone address stays empty until the person
/// enters the company server. A phone's localhost is not that server.
/// A browser or desktop-client page served over http(s) uses that page's
/// origin. The Electron client serves the Flutter files from its own loopback
/// page and proxies that origin to the server address saved on that computer.
/// A packaged `file:` page has no server until one is configured. It does not
/// fall back to localhost.
/// The session token is not part of this configuration.
Uri resolveApiBase({String? configured, bool? web, bool? mobile, Uri? page}) {
  final value = (configured ?? const String.fromEnvironment('BACKEND_BASE_URL'))
      .trim();
  if (value.isNotEmpty) {
    return Uri.parse(value);
  }
  final browser = web ?? kIsWeb;
  if (browser) {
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
  if (clientIsPhone(mobile: mobile, web: browser)) {
    return Uri();
  }
  return Uri.parse('http://127.0.0.1:8080');
}
