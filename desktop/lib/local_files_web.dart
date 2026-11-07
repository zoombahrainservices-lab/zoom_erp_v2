import 'dart:js_interop';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:web/web.dart';

import 'local_files_types.dart';

Future<String> openForPrint(String filename, List<int> bytes) async {
  final safe = sanitizeDownloadName(filename);
  final data = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
  final blob = Blob(
    [data.toJS].toJS,
    BlobPropertyBag(type: 'application/pdf'),
  );
  final url = URL.createObjectURL(blob);
  final opened = window.open(url, '_blank');
  if (opened == null) {
    final saved = await saveToDownloads(safe, bytes);
    return 'Nothing was printed. The preview window was blocked. $saved';
  }
  return 'Opened $safe for preview. Nothing has been printed until you use the print command in that tab.';
}

Future<String> saveToDownloads(String filename, List<int> bytes) async {
  final safe = sanitizeDownloadName(filename);
  final data = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
  final blob = Blob([data.toJS].toJS, BlobPropertyBag(type: _mime(safe)));
  final url = URL.createObjectURL(blob);
  final anchor = HTMLAnchorElement()
    ..href = url
    ..download = safe;
  document.body?.append(anchor);
  anchor.click();
  anchor.remove();
  URL.revokeObjectURL(url);
  return 'Downloaded $safe';
}

Future<PickedLocalFile?> pickCsv() async {
  final result = await FilePicker.platform.pickFiles(
    type: FileType.custom,
    allowedExtensions: const ['csv', 'txt'],
    withData: true,
  );
  final file = result?.files.single;
  if (file == null) {
    return null;
  }
  final bytes = file.bytes;
  if (bytes == null) {
    throw const LocalFileException(
      'The browser did not provide the file contents. Choose the file again.',
    );
  }
  final name = file.name.trim().isEmpty ? 'statement.csv' : file.name.trim();
  return PickedLocalFile(name: name, bytes: bytes);
}

Future<PickedLocalFile?> pickAttachment() async {
  final result = await FilePicker.platform.pickFiles(
    type: FileType.custom,
    allowedExtensions: const ['pdf', 'jpg', 'jpeg', 'png'],
    withData: true,
  );
  final file = result?.files.single;
  if (file == null) {
    return null;
  }
  final bytes = file.bytes;
  if (bytes == null) {
    throw const LocalFileException(
      'The browser did not provide the file contents. Choose the file again.',
    );
  }
  final name = file.name.trim().isEmpty ? 'attachment' : file.name.trim();
  return PickedLocalFile(name: name, bytes: bytes);
}

Future<String?> saveChosenCopy(String filename, List<int> bytes) {
  return saveToDownloads(filename, bytes);
}

void openDesktopInstaller() {
  final anchor = HTMLAnchorElement()
    ..href = desktopInstallerDownload
    ..download = 'ZoomAccounting-Client-Setup-1.0.0.exe';
  document.body?.append(anchor);
  anchor.click();
  anchor.remove();
}

String _mime(String filename) {
  final lower = filename.toLowerCase();
  if (lower.endsWith('.pdf')) {
    return 'application/pdf';
  }
  if (lower.endsWith('.png')) {
    return 'image/png';
  }
  if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) {
    return 'image/jpeg';
  }
  if (lower.endsWith('.xlsx')) {
    return 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet';
  }
  if (lower.endsWith('.docx')) {
    return 'application/vnd.openxmlformats-officedocument.wordprocessingml.document';
  }
  if (lower.endsWith('.csv')) {
    return 'text/csv;charset=utf-8';
  }
  return 'application/octet-stream';
}
