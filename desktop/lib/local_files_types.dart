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

const desktopInstallerDownload =
    '/downloads/ZoomAccounting-Client-Setup-1.0.0.exe';

String sanitizeDownloadName(String filename) {
  final safe = filename.replaceAll(RegExp(r'[<>:"/\\|?*]'), '-').trim();
  if (safe.isEmpty || safe == '.' || safe == '..') {
    return 'download';
  }
  return safe;
}
