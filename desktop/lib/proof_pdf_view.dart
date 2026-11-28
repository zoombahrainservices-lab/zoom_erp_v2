import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:pdfrx/pdfrx.dart';

Widget pdfProofView(
  List<int> bytes, {
  String sourceName = 'payment-proof.pdf',
}) {
  return PdfViewer.data(
    bytes is Uint8List ? bytes : Uint8List.fromList(bytes),
    sourceName: sourceName,
  );
}
