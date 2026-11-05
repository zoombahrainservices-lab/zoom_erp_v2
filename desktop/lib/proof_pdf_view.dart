import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:pdfrx/pdfrx.dart';

Widget pdfProofView(List<int> bytes) {
  return PdfViewer.data(
    bytes is Uint8List ? bytes : Uint8List.fromList(bytes),
    sourceName: 'payment-proof.pdf',
  );
}
