import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'client_shell.dart';

Future<String?> readSavedServerAddressImpl() async {
  if (!(Platform.isAndroid || Platform.isIOS)) {
    return null;
  }
  final file = await _file();
  if (!file.existsSync()) {
    return null;
  }
  final text = (await file.readAsString()).trim();
  if (validateServerAddress(text, allowLoopback: false) != null) {
    return null;
  }
  return text;
}

Future<void> writeSavedServerAddressImpl(String address) async {
  if (!(Platform.isAndroid || Platform.isIOS)) {
    return;
  }
  final trimmed = address.trim();
  final error = validateServerAddress(trimmed, allowLoopback: false);
  if (error != null) {
    throw ServerAddressException(error);
  }
  final file = await _file();
  await file.parent.create(recursive: true);
  await file.writeAsString('$trimmed\n', flush: true);
}

Future<File> _file() async {
  final base = await getApplicationSupportDirectory();
  return File(
    '${base.path}${Platform.pathSeparator}ZoomAccounting'
    '${Platform.pathSeparator}server.txt',
  );
}
