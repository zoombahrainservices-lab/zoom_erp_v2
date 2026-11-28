import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import 'local_files_types.dart';

bool get _phone => Platform.isAndroid || Platform.isIOS;

Future<String> openForPrint(String filename, List<int> bytes) async {
  if (_phone) {
    return saveToDownloads(filename, bytes);
  }
  final saved = await saveToDownloads(filename, bytes);
  final path = saved.startsWith('Saved ')
      ? saved.substring('Saved '.length)
      : saved;
  await Process.run('cmd', ['/c', 'start', '', path]);
  return 'Opened $path';
}

Future<String> saveToDownloads(String filename, List<int> bytes) async {
  final safe = sanitizeDownloadName(filename);
  if (_phone) {
    final folder = await getApplicationDocumentsDirectory();
    final file = File('${folder.path}${Platform.pathSeparator}$safe');
    final data = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    await file.writeAsBytes(data, flush: true);
    await SharePlus.instance.share(
      ShareParams(files: [XFile(file.path)], subject: safe),
    );
    return 'Shared ${file.path}';
  }
  final home = Platform.environment['USERPROFILE'] ?? Directory.systemTemp.path;
  final downloads = Directory('$home\\Downloads');
  final folder = downloads.existsSync() ? downloads : Directory.systemTemp;
  final file = File('${folder.path}\\$safe');
  await file.writeAsBytes(bytes, flush: true);
  return 'Saved ${file.path}';
}

Future<PickedLocalFile?> pickCsv() => _pick(const ['csv', 'txt']);

Future<PickedLocalFile?> pickAttachment() => _pick(const []);

Future<List<PickedLocalFile>> pickVehicleDocuments() async {
  final files = await FilePicker.pickFiles(
    type: FileType.custom,
    allowedExtensions: const ['pdf', 'png', 'jpg', 'jpeg'],
  );
  return _readAll(files);
}

Future<PickedLocalFile?> pickImportFile() => _pick(const []);

Future<List<PickedLocalFile>> pickImportFiles() async {
  final files = await FilePicker.pickFiles(type: FileType.any);
  return _readAll(files);
}

/// Passes the PDF to the system share sheet when that sheet can take a file.
/// A WhatsApp link is not used, because it does not attach the local PDF.
Future<String> sharePreparedPdf({
  required String filename,
  required List<int> bytes,
  required String message,
  String? recipient,
}) async {
  final safe = sanitizeDownloadName(filename);
  final folder = await getTemporaryDirectory();
  final file = File('${folder.path}${Platform.pathSeparator}$safe');
  final data = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
  await file.writeAsBytes(data, flush: true);
  final who = recipient == null || recipient.trim().isEmpty
      ? ''
      : 'To: ${recipient.trim()}\n';
  final text = '$who$message';
  try {
    await SharePlus.instance.share(
      ShareParams(files: [XFile(file.path)], text: text, subject: safe),
    );
    return 'The share sheet is open with the PDF and this message. Review the recipient before sending. Nothing was sent automatically.';
  } catch (_) {
    final saved = await saveToDownloads(safe, bytes);
    return '$saved The PDF was not attached to WhatsApp from here. Open WhatsApp, choose the recipient, attach that file, and paste this message:\n$text';
  }
}

Future<PickedLocalFile?> pickStampImage() =>
    _pick(const ['png', 'jpg', 'jpeg']);

Future<PickedLocalFile?> _pick(List<String> extensions) async {
  final file = await FilePicker.pickFile(
    type: extensions.isEmpty ? FileType.any : FileType.custom,
    allowedExtensions: extensions.isEmpty ? null : extensions,
  );
  if (file == null) {
    return null;
  }
  return _read(file);
}

Future<List<PickedLocalFile>> _readAll(List<PlatformFile> files) async {
  final picked = <PickedLocalFile>[];
  for (final file in files) {
    picked.add(await _read(file));
  }
  return picked;
}

Future<PickedLocalFile> _read(PlatformFile file) async {
  final bytes = await file.readAsBytes();
  final path = file.path;
  final name = file.name.trim().isNotEmpty
      ? file.name.trim()
      : (path == null || path.isEmpty
            ? 'file'
            : path.split(RegExp(r'[\\/]')).last);
  return PickedLocalFile(name: name, bytes: bytes);
}

Future<Set<String>> readyDesktopDownloads() async => {};

void openDesktopDownload(String fileName) {}

/// Null when the person cancels the save dialog.
Future<String?> saveChosenCopy(String filename, List<int> bytes) async {
  final data = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
  final saved = await FilePicker.saveFile(
    fileName: sanitizeDownloadName(filename),
    bytes: data,
  );
  if (saved == null) {
    return null;
  }
  final path = saved.scheme == 'file' ? saved.toFilePath() : saved.toString();
  return 'Saved $path';
}
