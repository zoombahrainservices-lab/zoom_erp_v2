import 'dart:io';

/// Serves the Flutter web build and forwards the existing API paths to the
/// company API. PostgreSQL and the attachment directory are not exposed.
/// Bind address is loopback only.
Future<void> main(List<String> args) async {
  final webRoot = Directory(args.isNotEmpty ? args[0] : 'desktop/build/web');
  final api = Uri.parse(args.length > 1 ? args[1] : 'http://127.0.0.1:8080');
  if (api.host != '127.0.0.1' && api.host != 'localhost') {
    stderr.writeln('The preview only forwards to a loopback API.');
    exit(1);
  }
  if (!webRoot.existsSync()) {
    stderr.writeln('Missing web build at ${webRoot.path}.');
    exit(1);
  }
  final root = webRoot.absolute.uri.toFilePath();
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 8090);
  stdout.writeln('Zoom Accounting at http://127.0.0.1:8090');
  await for (final incoming in server) {
    try {
      if (incoming.uri.path == desktopInstallerRoute) {
        await _installer(incoming);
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
}

/// `remote` when the request came through Cloudflare or from another computer.
/// The gateway sets this itself and does not trust a client-supplied value.
String zoomAccessHeader({
  required bool loopbackPeer,
  String? cloudflareRay,
  String? cloudflareIp,
}) {
  final throughCloudflare =
      (cloudflareRay != null && cloudflareRay.isNotEmpty) ||
      (cloudflareIp != null && cloudflareIp.isNotEmpty);
  if (throughCloudflare || !loopbackPeer) {
    return 'remote';
  }
  return 'local';
}

const desktopInstallerName = 'ZoomAccounting-Client-Setup-1.0.0.exe';

/// Same-origin download for the Windows desktop client. Only this file.
const desktopInstallerRoute = '/downloads/$desktopInstallerName';

File? desktopInstallerFile() {
  final file = File(
    'client${Platform.pathSeparator}dist${Platform.pathSeparator}$desktopInstallerName',
  );
  if (!file.existsSync()) {
    return null;
  }
  return file.absolute;
}

Future<void> _installer(HttpRequest request) async {
  if (request.method != 'GET' && request.method != 'HEAD') {
    request.response.statusCode = HttpStatus.methodNotAllowed;
    await request.response.close();
    return;
  }
  final file = desktopInstallerFile();
  if (file == null) {
    request.response.statusCode = HttpStatus.notFound;
    await request.response.close();
    return;
  }
  request.response.headers.contentType = ContentType('application', 'octet-stream');
  request.response.headers.set(
    'Content-Disposition',
    'attachment; filename="$desktopInstallerName"',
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
    outgoing.headers.set(
      'x-zoom-access',
      zoomAccessHeader(
        loopbackPeer: peer != null && peer.isLoopback,
        cloudflareRay: incoming.headers.value('cf-ray'),
        cloudflareIp: incoming.headers.value('cf-connecting-ip'),
      ),
    );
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
