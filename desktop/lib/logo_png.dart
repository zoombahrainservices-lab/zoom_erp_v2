import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';
import 'package:flutter_svg/flutter_svg.dart';

final _logoPng = <String, Future<Uint8List>>{};

Future<Uint8List> verticalLogoPng(String asset) {
  return _logoPng[asset] ??= _renderVerticalLogoPng(asset);
}

Future<Uint8List> _renderVerticalLogoPng(String asset) async {
  final info = await vg.loadPicture(SvgAssetLoader(asset), null);
  const width = 1400;
  final scale = width / info.size.width;
  final height = (info.size.height * scale).ceil().clamp(1, 4000);
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.scale(scale);
  canvas.drawPicture(info.picture);
  final image = await recorder.endRecording().toImage(width, height);
  final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
  info.picture.dispose();
  image.dispose();
  return bytes!.buffer.asUint8List();
}
