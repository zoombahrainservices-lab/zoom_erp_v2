import 'dart:typed_data';

class PickedLocalFile {
  const PickedLocalFile({required this.name, required this.bytes});

  final String name;
  final Uint8List bytes;
}

class LocalFileException implements Exception {
  const LocalFileException(this.message);

  final String message;

  @override
  String toString() => message;
}

class DesktopDownload {
  const DesktopDownload({required this.label, required this.fileNames});

  final String label;
  final List<String> fileNames;

  String? readyFile(Set<String> available) {
    for (final name in fileNames) {
      if (available.contains(name)) {
        return name;
      }
    }
    return null;
  }
}

/// Installers the login page can offer. The gateway serves only these names.
const desktopDownloads = <DesktopDownload>[
  DesktopDownload(
    label: 'Windows',
    fileNames: [
      'ZoomAccounting-Client-Setup-1.0.2.exe',
      'ZoomAccounting-Client-Setup-1.0.1.exe',
      'ZoomAccounting-Client-Setup-1.0.0.exe',
    ],
  ),
  DesktopDownload(label: 'Android', fileNames: ['ZoomAccounting-1.0.2.apk']),
  DesktopDownload(
    label: 'macOS (Apple silicon)',
    fileNames: ['ZoomAccounting-Client-1.0.1-arm64.dmg'],
  ),
  DesktopDownload(
    label: 'macOS (Intel)',
    fileNames: ['ZoomAccounting-Client-1.0.1-x64.dmg'],
  ),
  DesktopDownload(
    label: 'Linux',
    fileNames: [
      'ZoomAccounting-Client-1.0.2.tar.gz',
      'ZoomAccounting-Client-1.0.1.tar.gz',
    ],
  ),
];

Set<String> get desktopDownloadNames => {
  for (final download in desktopDownloads) ...download.fileNames,
};

String? desktopDownloadPath(String fileName) {
  if (!desktopDownloadNames.contains(fileName)) {
    return null;
  }
  return '/downloads/$fileName';
}

String uploadContentType(String name) {
  final lower = name.toLowerCase();
  if (lower.endsWith('.pdf')) {
    return 'application/pdf';
  }
  if (lower.endsWith('.png')) {
    return 'image/png';
  }
  if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) {
    return 'image/jpeg';
  }
  if (lower.endsWith('.csv')) {
    return 'text/csv';
  }
  if (lower.endsWith('.txt')) {
    return 'text/plain';
  }
  if (lower.endsWith('.xlsx')) {
    return 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet';
  }
  if (lower.endsWith('.docx')) {
    return 'application/vnd.openxmlformats-officedocument.wordprocessingml.document';
  }
  return 'application/octet-stream';
}

String sanitizeDownloadName(String filename) {
  final safe = filename.replaceAll(RegExp(r'[<>:"/\\|?*]'), '-').trim();
  if (safe.isEmpty || safe == '.' || safe == '..') {
    return 'download';
  }
  return safe;
}
