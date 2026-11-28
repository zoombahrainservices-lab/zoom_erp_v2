import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:web/web.dart';

import 'local_files_types.dart';

Future<String> openForPrint(String filename, List<int> bytes) async {
  final safe = sanitizeDownloadName(filename);
  final data = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
  final blob = Blob([data.toJS].toJS, BlobPropertyBag(type: 'application/pdf'));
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
  final file = await FilePicker.pickFile(
    type: FileType.custom,
    allowedExtensions: const ['csv', 'txt'],
  );
  if (file == null) {
    return null;
  }
  final bytes = await _bytes(file);
  final name = file.name.trim().isEmpty ? 'statement.csv' : file.name.trim();
  return PickedLocalFile(name: name, bytes: bytes);
}

Future<PickedLocalFile?> pickAttachment() async {
  return _pickImage(const [], 'attachment');
}

Future<List<PickedLocalFile>> pickVehicleDocuments() async {
  final files = await FilePicker.pickFiles(
    type: FileType.custom,
    allowedExtensions: const ['pdf', 'png', 'jpg', 'jpeg'],
  );
  final picked = <PickedLocalFile>[];
  for (final file in files) {
    final bytes = await _bytes(file);
    final name = file.name.trim().isEmpty ? 'vehicle-document' : file.name.trim();
    picked.add(PickedLocalFile(name: name, bytes: bytes));
  }
  return picked;
}

Future<PickedLocalFile?> pickImportFile() {
  return _pickImage(const [], 'import');
}

Future<List<PickedLocalFile>> pickImportFiles() async {
  final files = await FilePicker.pickFiles(type: FileType.any);
  final picked = <PickedLocalFile>[];
  for (final file in files) {
    final bytes = await _bytes(file);
    final name = file.name.trim().isEmpty ? 'import' : file.name.trim();
    picked.add(PickedLocalFile(name: name, bytes: bytes));
  }
  return picked;
}

/// Opens the browser share sheet with the PDF when this browser can attach a
/// file. WhatsApp's own link cannot carry a file, so that link is only the
/// fallback when the sheet is unavailable.
Future<String> sharePreparedPdf({
  required String filename,
  required List<int> bytes,
  required String message,
  String? recipient,
}) async {
  final safe = sanitizeDownloadName(filename);
  final who = recipient == null || recipient.trim().isEmpty
      ? ''
      : 'To: ${recipient.trim()}\n';
  final text = '$who$message';
  final data = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
  final sheet = await _shareSheet(safe, data, text);
  if (sheet == _ShareSheet.opened) {
    return 'The share sheet is open with the PDF. Choose WhatsApp and review the recipient before sending. Nothing was sent automatically.';
  }
  if (sheet == _ShareSheet.cancelled) {
    return 'Share was cancelled. Nothing was downloaded or sent.';
  }
  final saved = await saveToDownloads(safe, data);
  final opened = window.open(
    'https://wa.me/?text=${Uri.encodeComponent(text)}',
    '_blank',
  );
  if (opened == null) {
    return '$saved WhatsApp was blocked by the browser. Open WhatsApp and attach the downloaded PDF. Message to copy:\n$text';
  }
  return '$saved WhatsApp is open with the message. Attach the downloaded PDF before sending.';
}

enum _ShareSheet { opened, cancelled, unavailable }

Future<_ShareSheet> _shareSheet(
  String filename,
  Uint8List bytes,
  String text,
) async {
  try {
    final file = File(
      [bytes.toJS].toJS,
      filename,
      FilePropertyBag(type: 'application/pdf'),
    );
    final files = [file].toJS;
    final withMessage = ShareData(files: files, title: filename, text: text);
    final fileOnly = ShareData(files: files, title: filename);
    final ShareData payload;
    if (window.navigator.canShare(withMessage)) {
      payload = withMessage;
    } else if (window.navigator.canShare(fileOnly)) {
      payload = fileOnly;
    } else {
      return _ShareSheet.unavailable;
    }
    await window.navigator.share(payload).toDart;
    return _ShareSheet.opened;
  } catch (error) {
    if (_errorName(error) == 'AbortError') {
      return _ShareSheet.cancelled;
    }
    return _ShareSheet.unavailable;
  }
}

extension type _DomError(JSObject _) implements JSObject {
  external String get name;
}

String? _errorName(Object error) {
  try {
    return _DomError(error as JSObject).name;
  } catch (_) {
    return '$error'.contains('AbortError') ? 'AbortError' : null;
  }
}

Future<PickedLocalFile?> pickStampImage() {
  return _pickImage(const ['png', 'jpg', 'jpeg'], 'image');
}

Future<PickedLocalFile?> _pickImage(
  List<String> extensions,
  String fallback,
) async {
  final file = await FilePicker.pickFile(
    type: extensions.isEmpty ? FileType.any : FileType.custom,
    allowedExtensions: extensions.isEmpty ? null : extensions,
  );
  if (file == null) {
    return null;
  }
  final bytes = await _bytes(file);
  final name = file.name.trim().isEmpty ? fallback : file.name.trim();
  return PickedLocalFile(name: name, bytes: bytes);
}

Future<Uint8List> _bytes(PlatformFile file) async {
  try {
    return await file.readAsBytes();
  } catch (_) {
    throw const LocalFileException(
      'The browser did not provide the file contents. Choose the file again.',
    );
  }
}

Future<String?> saveChosenCopy(String filename, List<int> bytes) {
  return saveToDownloads(filename, bytes);
}

Future<Set<String>> readyDesktopDownloads() async {
  try {
    final response = await window.fetch('/downloads.json'.toJS).toDart;
    if (!response.ok) {
      return {};
    }
    final text = (await response.text().toDart).toDart;
    final decoded = jsonDecode(text);
    final files = decoded is Map ? decoded['files'] : null;
    if (files is! List) {
      return {};
    }
    return files.whereType<String>().toSet();
  } catch (_) {
    return {};
  }
}

void openDesktopDownload(String fileName) {
  final path = desktopDownloadPath(fileName);
  if (path == null) {
    return;
  }
  final anchor = HTMLAnchorElement()
    ..href = path
    ..download = fileName;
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
  if (lower.endsWith('.zip')) {
    return 'application/zip';
  }
  return 'application/octet-stream';
}
