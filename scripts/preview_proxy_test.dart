import 'preview_proxy.dart';

void main() {
  check(
    zoomAccessHeader(loopbackPeer: true) == 'local',
    'a loopback browser stays local',
  );
  check(
    zoomAccessHeader(loopbackPeer: true, cloudflareRay: 'abc') == 'remote',
    'Cloudflare is remote even from the local connector',
  );
  check(
    zoomAccessHeader(loopbackPeer: true, cloudflareIp: '203.0.113.8') == 'remote',
    'a Cloudflare client address is remote',
  );
  check(
    zoomAccessHeader(loopbackPeer: false) == 'remote',
    'a peer on another computer is remote',
  );
  check(
    zoomAccessHeader(loopbackPeer: true, cloudflareRay: '') == 'local',
    'an empty Cloudflare header is not a tunnel',
  );
  check(
    desktopInstallerRoute ==
        '/downloads/ZoomAccounting-Client-Setup-1.0.0.exe',
    'the desktop installer has one download path',
  );
}

void check(bool condition, String message) {
  if (!condition) {
    throw StateError(message);
  }
}
