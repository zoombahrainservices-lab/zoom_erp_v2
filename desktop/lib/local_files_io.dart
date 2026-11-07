import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';

import 'local_files_types.dart';

Future<String> openForPrint(String filename, List<int> bytes) async {
  final saved = await saveToDownloads(filename, bytes);
  final path = saved.startsWith('Saved ') ? saved.substring('Saved '.length) : saved;
  await Process.run('cmd', ['/c', 'start', '', path]);
  return 'Opened $path';
}

Future<String> saveToDownloads(String filename, List<int> bytes) async {
  final home = Platform.environment['USERPROFILE'] ?? Directory.systemTemp.path;
  final downloads = Directory('$home\\Downloads');
  final folder = downloads.existsSync() ? downloads : Directory.systemTemp;
  final file = File('${folder.path}\\${sanitizeDownloadName(filename)}');
  await file.writeAsBytes(bytes, flush: true);
  return 'Saved ${file.path}';
}

Future<PickedLocalFile?> pickCsv() async {
  final result = await FilePicker.platform.pickFiles(
    type: FileType.custom,
    allowedExtensions: const ['csv', 'txt'],
    withData: false,
  );
  final file = result?.files.single;
  final path = file?.path;
  if (file == null || path == null) {
    return null;
  }
  final bytes = await File(path).readAsBytes();
  final name = path.split(RegExp(r'[\\/]')).last;
  return PickedLocalFile(name: name, bytes: bytes);
}

Future<PickedLocalFile?> pickAttachment() async {
  final result = await FilePicker.platform.pickFiles(
    type: FileType.custom,
    allowedExtensions: const ['pdf', 'jpg', 'jpeg', 'png'],
    withData: false,
  );
  final file = result?.files.single;
  final path = file?.path;
  if (file == null || path == null) {
    return null;
  }
  final bytes = await File(path).readAsBytes();
  final name = path.split(RegExp(r'[\\/]')).last;
  return PickedLocalFile(name: name, bytes: bytes);
}

void openDesktopInstaller() {}

/// Null when the person cancels the save dialog.
Future<String?> saveChosenCopy(String filename, List<int> bytes) async {
  final path = await FilePicker.platform.saveFile(
    fileName: sanitizeDownloadName(filename),
  );
  if (path == null) {
    return null;
  }
  final data = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
  await File(path).writeAsBytes(data, flush: true);
  return 'Saved $path';
}
