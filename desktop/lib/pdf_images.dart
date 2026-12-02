import 'dart:typed_data';

import 'package:pdf/widgets.dart' as pw;

final _images = <Uint8List, pw.MemoryImage>{};

/// One PDF image object for these bytes. A pack of invoices shares the
/// letterhead, footer, logo, stamp, and signature instead of embedding a
/// fresh copy on every page.
pw.MemoryImage sharedPdfImage(Uint8List bytes) {
  return _images[bytes] ??= pw.MemoryImage(bytes);
}
