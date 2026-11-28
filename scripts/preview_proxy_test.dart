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
    zoomAccessHeader(loopbackPeer: true, forwardedFor: '203.0.113.8') ==
        'remote',
    'a forwarded phone address stays remote when the proxy is local',
  );
  check(
    zoomAccessHeader(loopbackPeer: true, forwardedFor: '  ') == 'local',
    'a blank forwarding header is not a phone',
  );
  check(
    zoomAccessHeader(loopbackPeer: true, cloudflareRay: '') == 'local',
    'an empty Cloudflare header is not a tunnel',
  );
  check(
    desktopDownloadName('/downloads/ZoomAccounting-Client-Setup-1.0.3.exe') ==
        'ZoomAccounting-Client-Setup-1.0.3.exe',
    'the current Windows installer has one download path',
  );
  check(
    desktopDownloadName('/downloads/ZoomAccounting-Client-Setup-1.0.2.exe') ==
        'ZoomAccounting-Client-Setup-1.0.2.exe',
    'an older Windows installer is recognized so it can be refused',
  );
  check(
    desktopDownloadName('/downloads/ZoomAccounting-1.0.0.apk') == null,
    'the debug Android package is not a public download',
  );
  check(
    desktopDownloadName('/downloads/ZoomAccounting-1.0.2.apk') ==
        'ZoomAccounting-1.0.2.apk',
    'a release Android package has one download path',
  );
  check(
    desktopDownloadName('/downloads/ZoomAccounting-Client-1.0.1-arm64.dmg') ==
        'ZoomAccounting-Client-1.0.1-arm64.dmg',
    'the Apple silicon installer has one download path',
  );
  check(
    desktopDownloadName('/downloads/ZoomAccounting-Client-1.0.2.tar.gz') ==
        'ZoomAccounting-Client-1.0.2.tar.gz',
    'the current Linux archive has one download path',
  );
  check(
    desktopDownloadName('/downloads/ZoomAccounting-Client-1.0.1.tar.gz') ==
        'ZoomAccounting-Client-1.0.1.tar.gz',
    'the earlier Linux archive has one download path',
  );
  check(
    desktopDownloadName('/downloads/../.env') == null,
    'a download path cannot leave the installer folder',
  );
  check(
    desktopDownloadName('/downloads/notes.txt') == null,
    'only named installers can be downloaded',
  );
  check(
    downloadsIndexBody(
          present: {
            'ZoomAccounting-Client-Setup-1.0.1.exe',
            'notes.txt',
          },
          webClientBuild: '1.0.1+same',
          installerClientBuilds: {
            'ZoomAccounting-Client-Setup-1.0.1.exe': '1.0.1+same',
          },
        ) ==
        '{"files":["ZoomAccounting-Client-Setup-1.0.1.exe"],"stale":[]}',
    'the download list includes only an installer that is present',
  );
  check(
    downloadsIndexBody(
          present: {
            'ZoomAccounting-Client-Setup-1.0.3.exe',
            'ZoomAccounting-Client-Setup-1.0.2.exe',
          },
          webClientBuild: '1.0.3+3-served',
          installerClientBuilds: {
            'ZoomAccounting-Client-Setup-1.0.3.exe': '1.0.3+3-served',
            'ZoomAccounting-Client-Setup-1.0.2.exe': '1.0.2+old',
          },
        ) ==
        '{"files":["ZoomAccounting-Client-Setup-1.0.3.exe"],"stale":["ZoomAccounting-Client-Setup-1.0.2.exe"]}',
    'the login page keeps the installer from the same client build',
  );
  check(
    installerIsStale(
      webClientBuild: '1.0.3+3-served',
      installerClientBuild: '1.0.3+3-packed',
    ),
    'the same version from another client build is stale',
  );
  check(
    installerIsStale(
      webClientBuild: '1.0.3+3-served',
      installerClientBuild: null,
    ),
    'an installer with no recorded client build is stale',
  );
  check(
    clientBuildFromWebManifest('{"client_build":"1.0.3+3-served"}') ==
        '1.0.3+3-served',
    'the served web manifest names its client build',
  );
  check(
    installerBuildsFromReleaseManifest(
          '{"client_build":"1.0.3+3-served","files":[{"file":"ZoomAccounting-Client-Setup-1.0.3.exe"},{"file":"notes.txt"}]}',
        )['ZoomAccounting-Client-Setup-1.0.3.exe'] ==
        '1.0.3+3-served',
    'the release manifest records the packed client build',
  );
  check(
    !installerBuildsFromReleaseManifest(
      '{"client_build":"1.0.3+3-served","files":[{"file":"notes.txt"}]}',
    ).containsKey('notes.txt'),
    'the release manifest ignores a file that is not an installer',
  );
}

void check(bool condition, String message) {
  if (!condition) {
    throw StateError(message);
  }
}
