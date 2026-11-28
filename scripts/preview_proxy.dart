import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Serves the Flutter web build and forwards the existing API paths to the
/// company API. PostgreSQL and the attachment directory are not exposed.
/// Bind address is loopback only.
Future<void> main(List<String> args) async {
  final webRoot = Directory(args.isNotEmpty ? args[0] : 'desktop/build/web');
  final api = Uri.parse(args.length > 1 ? args[1] : 'http://127.0.0.1:8080');
  final port = args.length > 2 ? int.tryParse(args[2]) ?? 0 : 8090;
  if (api.host != '127.0.0.1' && api.host != 'localhost') {
    stderr.writeln('The preview only forwards to a loopback API.');
    exit(1);
  }
  if (port < 1 || port > 65535) {
    stderr.writeln('The preview port is not valid.');
    exit(1);
  }
  if (!webRoot.existsSync()) {
    stderr.writeln('Missing web build at ${webRoot.path}.');
    exit(1);
  }
  final root = webRoot.absolute.uri.toFilePath();
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
  stdout.writeln('Zoom Accounting at http://127.0.0.1:$port');
  await for (final incoming in server) {
    unawaited(_serve(incoming, api, root));
  }
}

Future<void> _serve(HttpRequest incoming, Uri api, String root) async {
  try {
    if (incoming.uri.path == '/downloads.json') {
      await _downloadIndex(incoming, root);
    } else if (desktopDownloadName(incoming.uri.path) != null) {
      await _installer(incoming, desktopDownloadName(incoming.uri.path)!, root);
    } else if (incoming.uri.path.startsWith('/client/')) {
      incoming.response.statusCode = HttpStatus.notFound;
      await incoming.response.close();
    } else if (_isApi(incoming.uri.path)) {
      await _proxy(incoming, api);
    } else {
      await _file(incoming, root);
    }
  } catch (_) {
    incoming.response.statusCode = HttpStatus.badGateway;
    if (_isApi(incoming.uri.path)) {
      _doNotCache(incoming.response);
    }
    incoming.response.writeln('The accounting API could not be reached.');
    await incoming.response.close();
  }
}

/// `remote` when the request came through Cloudflare, a forwarding proxy such
/// as Tailscale, or from another computer. The gateway sets this itself and
/// does not trust a client-supplied value. A loopback browser with none of
/// those signals stays local, so a phone cannot look like this computer.
String zoomAccessHeader({
  required bool loopbackPeer,
  String? cloudflareRay,
  String? cloudflareIp,
  String? forwardedFor,
  String? forwarded,
}) {
  final throughCloudflare =
      (cloudflareRay != null && cloudflareRay.isNotEmpty) ||
      (cloudflareIp != null && cloudflareIp.isNotEmpty);
  final forwardedByProxy =
      (forwardedFor != null && forwardedFor.trim().isNotEmpty) ||
      (forwarded != null && forwarded.trim().isNotEmpty);
  if (throughCloudflare || forwardedByProxy || !loopbackPeer) {
    return 'remote';
  }
  return 'local';
}

/// Installer file names the login page may offer. An older name stays here so a
/// file from a previous client build can be detected and refused.
const desktopDownloadFiles = {
  'ZoomAccounting-Client-Setup-1.0.3.exe',
  'ZoomAccounting-Client-Setup-1.0.2.exe',
  'ZoomAccounting-Client-Setup-1.0.1.exe',
  'ZoomAccounting-Client-Setup-1.0.0.exe',
  'ZoomAccounting-1.0.2.apk',
  'ZoomAccounting-Client-1.0.3-arm64.dmg',
  'ZoomAccounting-Client-1.0.3-x64.dmg',
  'ZoomAccounting-Client-1.0.1-arm64.dmg',
  'ZoomAccounting-Client-1.0.1-x64.dmg',
  'ZoomAccounting-Client-1.0.3.AppImage',
  'ZoomAccounting-Client-1.0.3.deb',
  'ZoomAccounting-Client-1.0.2.tar.gz',
  'ZoomAccounting-Client-1.0.1.tar.gz',
};

/// True when the installer was not packed from the client build the page serves.
bool installerIsStale({
  required String? webClientBuild,
  required String? installerClientBuild,
}) {
  final web = webClientBuild?.trim() ?? '';
  final packed = installerClientBuild?.trim() ?? '';
  if (web.isEmpty || packed.isEmpty) {
    return true;
  }
  return web != packed;
}

String? clientBuildFromWebManifest(String text) {
  final decoded = jsonDecode(text);
  if (decoded is! Map) {
    return null;
  }
  final value = decoded['client_build'];
  if (value is! String || value.trim().isEmpty) {
    return null;
  }
  return value.trim();
}

Map<String, String> installerBuildsFromReleaseManifest(String text) {
  final decoded = jsonDecode(text);
  if (decoded is! Map) {
    return {};
  }
  final inherited = decoded['client_build'];
  final inheritedBuild = inherited is String ? inherited.trim() : '';
  final files = decoded['files'];
  if (files is! List) {
    return {};
  }
  final builds = <String, String>{};
  for (final item in files) {
    if (item is! Map) {
      continue;
    }
    final name = item['file'];
    if (name is! String || !desktopDownloadFiles.contains(name)) {
      continue;
    }
    final own = item['client_build'];
    final build = own is String && own.trim().isNotEmpty
        ? own.trim()
        : inheritedBuild;
    if (build.isEmpty) {
      continue;
    }
    builds[name] = build;
  }
  return builds;
}

String? readWebClientBuild(String root) {
  final file = File(
    '$root${Platform.pathSeparator}build-manifest.json',
  );
  if (!file.existsSync()) {
    return null;
  }
  try {
    return clientBuildFromWebManifest(file.readAsStringSync());
  } catch (_) {
    return null;
  }
}

Map<String, String> readInstallerBuilds() {
  final file = File(
    'client${Platform.pathSeparator}dist${Platform.pathSeparator}release-manifest.json',
  );
  if (!file.existsSync()) {
    return {};
  }
  try {
    return installerBuildsFromReleaseManifest(file.readAsStringSync());
  } catch (_) {
    return {};
  }
}

/// A download name when [path] is one allowed installer. Anything else is refused.
String? desktopDownloadName(String path) {
  const prefix = '/downloads/';
  if (!path.startsWith(prefix)) {
    return null;
  }
  final name = path.substring(prefix.length);
  if (!desktopDownloadFiles.contains(name)) {
    return null;
  }
  return name;
}

String downloadsIndexBody({
  required Iterable<String> present,
  required String? webClientBuild,
  required Map<String, String> installerClientBuilds,
}) {
  final files = <String>[];
  final stale = <String>[];
  for (final name in desktopDownloadFiles) {
    if (!present.contains(name)) {
      continue;
    }
    if (installerIsStale(
      webClientBuild: webClientBuild,
      installerClientBuild: installerClientBuilds[name],
    )) {
      stale.add(name);
    } else {
      files.add(name);
    }
  }
  return jsonEncode({'files': files, 'stale': stale});
}

File? desktopDownloadFile(String name) {
  if (!desktopDownloadFiles.contains(name)) {
    return null;
  }
  final file = File(
    'client${Platform.pathSeparator}dist${Platform.pathSeparator}$name',
  );
  if (!file.existsSync()) {
    return null;
  }
  return file.absolute;
}

Future<void> _downloadIndex(HttpRequest request, String root) async {
  if (request.method != 'GET' && request.method != 'HEAD') {
    request.response.statusCode = HttpStatus.methodNotAllowed;
    await request.response.close();
    return;
  }
  final present = [
    for (final name in desktopDownloadFiles)
      if (desktopDownloadFile(name) != null) name,
  ];
  final body = downloadsIndexBody(
    present: present,
    webClientBuild: readWebClientBuild(root),
    installerClientBuilds: readInstallerBuilds(),
  );
  request.response.headers.contentType = ContentType('application', 'json', charset: 'utf-8');
  request.response.headers.set('Cache-Control', 'private, no-store');
  request.response.contentLength = utf8.encode(body).length;
  if (request.method != 'HEAD') {
    request.response.write(body);
  }
  await request.response.close();
}

Future<void> _installer(HttpRequest request, String name, String root) async {
  if (request.method != 'GET' && request.method != 'HEAD') {
    request.response.statusCode = HttpStatus.methodNotAllowed;
    await request.response.close();
    return;
  }
  if (installerIsStale(
    webClientBuild: readWebClientBuild(root),
    installerClientBuild: readInstallerBuilds()[name],
  )) {
    request.response.statusCode = HttpStatus.conflict;
    request.response.headers.contentType = ContentType(
      'text',
      'plain',
      charset: 'utf-8',
    );
    request.response.headers.set('Cache-Control', 'private, no-store');
    request.response.writeln(
      'This installer is not the client build being served.',
    );
    await request.response.close();
    return;
  }
  final file = desktopDownloadFile(name);
  if (file == null) {
    request.response.statusCode = HttpStatus.notFound;
    await request.response.close();
    return;
  }
  request.response.headers.contentType = ContentType('application', 'octet-stream');
  request.response.headers.set(
    'Content-Disposition',
    'attachment; filename="$name"',
  );
  request.response.headers.set('Cache-Control', 'private, max-age=3600');
  request.response.contentLength = file.lengthSync();
  if (request.method == 'HEAD') {
    await request.response.close();
    return;
  }
  await request.response.addStream(file.openRead());
  await request.response.close();
}

bool _isApi(String path) {
  const exact = {
    '/health',
    '/db-health',
    '/setup',
    '/login',
    '/logout',
    '/session',
    '/companies',
    '/group-overview',
    '/admin',
    '/diagnostics',
  };
  return exact.contains(path) ||
      path.startsWith('/companies/') ||
      path.startsWith('/admin/') ||
      path.startsWith('/login/') ||
      path.startsWith('/session/');
}

void _doNotCache(HttpResponse response) {
  response.headers.set('Cache-Control', 'private, no-store');
  response.headers.set('CDN-Cache-Control', 'no-store');
}

const _hop = {
  'connection',
  'keep-alive',
  'proxy-authenticate',
  'proxy-authorization',
  'te',
  'trailer',
  'transfer-encoding',
  'upgrade',
  'host',
  'content-length',
  'x-zoom-access',
};

Future<void> _proxy(HttpRequest incoming, Uri api) async {
  final client = HttpClient();
  try {
    final target = api.replace(
      path: incoming.uri.path,
      query: incoming.uri.hasQuery ? incoming.uri.query : null,
    );
    final outgoing = await client.openUrl(incoming.method, target);
    incoming.headers.forEach((name, values) {
      if (_hop.contains(name.toLowerCase())) {
        return;
      }
      for (final value in values) {
        outgoing.headers.add(name, value);
      }
    });
    final peer = incoming.connectionInfo?.remoteAddress;
    final access = zoomAccessHeader(
      loopbackPeer: peer != null && peer.isLoopback,
      cloudflareRay: incoming.headers.value('cf-ray'),
      cloudflareIp: incoming.headers.value('cf-connecting-ip'),
      forwardedFor: incoming.headers.value('x-forwarded-for'),
      forwarded: incoming.headers.value('forwarded'),
    );
    stderr.writeln('gateway-access $access');
    outgoing.headers.set('x-zoom-access', access);
    await outgoing.addStream(incoming);
    final response = await outgoing.close();
    incoming.response.statusCode = response.statusCode;
    response.headers.forEach((name, values) {
      if (_hop.contains(name.toLowerCase()) || name.toLowerCase() == 'cache-control') {
        return;
      }
      for (final value in values) {
        incoming.response.headers.add(name, value);
      }
    });
    _doNotCache(incoming.response);
    await incoming.response.addStream(response);
    await incoming.response.close();
  } finally {
    client.close(force: true);
  }
}

Future<void> _file(HttpRequest request, String root) async {
  if (request.method != 'GET' && request.method != 'HEAD') {
    request.response.statusCode = HttpStatus.methodNotAllowed;
    await request.response.close();
    return;
  }
  final relative = _safeRelative(request.uri.path);
  if (relative == null) {
    request.response.statusCode = HttpStatus.forbidden;
    await request.response.close();
    return;
  }
  var file = File('$root${Platform.pathSeparator}${relative.replaceAll('/', Platform.pathSeparator)}');
  if (!file.existsSync()) {
    if (relative.contains('.')) {
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      return;
    }
    file = File('$root${Platform.pathSeparator}index.html');
  }
  final resolved = file.absolute.path;
  if (!resolved.startsWith(root)) {
    request.response.statusCode = HttpStatus.forbidden;
    await request.response.close();
    return;
  }
  request.response.headers.contentType = ContentType.parse(_type(file.path));
  _doNotCache(request.response);
  if (request.method == 'HEAD') {
    request.response.contentLength = file.lengthSync();
    await request.response.close();
    return;
  }
  await request.response.addStream(file.openRead());
  await request.response.close();
}

String? _safeRelative(String path) {
  if (path == '/') {
    return 'index.html';
  }
  final segments = <String>[];
  for (final part in path.split('/')) {
    if (part.isEmpty || part == '.') {
      continue;
    }
    if (part == '..' || part.contains('\\') || part.contains(':')) {
      return null;
    }
    segments.add(part);
  }
  if (segments.isEmpty) {
    return 'index.html';
  }
  return segments.join('/');
}

String _type(String path) {
  final lower = path.toLowerCase();
  if (lower.endsWith('.html')) return 'text/html; charset=utf-8';
  if (lower.endsWith('.js')) return 'text/javascript; charset=utf-8';
  if (lower.endsWith('.json')) return 'application/json; charset=utf-8';
  if (lower.endsWith('.wasm')) return 'application/wasm';
  if (lower.endsWith('.css')) return 'text/css; charset=utf-8';
  if (lower.endsWith('.png')) return 'image/png';
  if (lower.endsWith('.svg')) return 'image/svg+xml';
  if (lower.endsWith('.ico')) return 'image/x-icon';
  if (lower.endsWith('.woff2')) return 'font/woff2';
  return 'application/octet-stream';
}
