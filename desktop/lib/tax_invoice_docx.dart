import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter/services.dart';

import 'invoice_word.dart';

class TaxInvoicePrint {
  const TaxInvoicePrint({
    required this.number,
    required this.date,
    required this.accountId,
    required this.sellerName,
    required this.clientName,
    required this.address,
    required this.contact,
    required this.reference,
    required this.customerVat,
    required this.description,
    required this.lines,
    required this.subtotal,
    required this.vat,
    required this.total,
    this.bank = InvoiceBank.fallback,
  });

  final String number;
  final String date;
  final String accountId;
  final String sellerName;
  final String clientName;
  final String address;
  final String contact;
  final String reference;
  final String customerVat;
  final String description;
  final List<InvoiceWordLine> lines;
  final String subtotal;
  final String vat;
  final String total;
  final InvoiceBank bank;

  String get words {
    final sentence = bhdInWords(total);
    return sentence.endsWith('.')
        ? sentence.substring(0, sentence.length - 1)
        : sentence;
  }
}

class _ZipEntry {
  _ZipEntry(this.name, this.data);

  final String name;
  Uint8List data;
}

Future<Uint8List> buildTaxInvoiceDocx(
  TaxInvoicePrint invoice, {
  Uint8List? logoPng,
  Uint8List? stampPng,
}) async {
  final template = await rootBundle.load('assets/templates/tax-invoice.docx');
  final entries = _readZip(template.buffer.asUint8List());
  final document = entries.cast<_ZipEntry?>().firstWhere(
    (entry) => entry?.name == 'word/document.xml',
    orElse: () => null,
  );
  if (document == null) {
    throw const FormatException('The tax invoice template is incomplete.');
  }
  document.data = Uint8List.fromList(
    utf8.encode(_fillInvoice(utf8.decode(document.data), invoice)),
  );
  if (stampPng != null) {
    final stamp = _entry(entries, 'word/media/image6.png');
    if (stamp != null) {
      stamp.data = stampPng;
    }
  }
  if (logoPng != null) {
    _applyHeaderLogo(entries, logoPng);
  }
  _nudgeHeaderLogo(entries);
  _placeInvoiceStamp(entries);
  return _writeZip(entries);
}

String _fillInvoice(String xml, TaxInvoicePrint invoice) {
  final figures = [
    for (var index = 0; index < invoice.lines.length; index += 1)
      [
        '${index + 1}',
        invoice.lines[index].item,
        invoice.lines[index].quantity,
        invoice.lines[index].price,
        invoice.lines[index].vat,
        invoice.lines[index].amount,
      ],
  ];
  final itemTable = _tables(xml).cast<String?>().firstWhere(
    (table) => table!.contains('Item Name / Description'),
    orElse: () => null,
  );
  final totalTable = _tables(xml)
      .cast<String?>()
      .firstWhere((table) => table!.contains('Subtotal:'), orElse: () => null);
  if (itemTable == null || totalTable == null) {
    throw const FormatException('The tax invoice tables are missing.');
  }
  final itemRows = _rows(itemTable);
  final filledItems = [
    itemRows.first,
    for (final values in figures) _fillRow(itemRows[1], values),
  ];
  final totalRows = _rows(totalTable);
  final filledTotals = [
    _fillRow(totalRows[0], ['Subtotal:', invoice.subtotal]),
    _fillRow(totalRows[1], ['VAT:', invoice.vat]),
    _fillRow(totalRows[2], ['Total:', invoice.total]),
  ];
  var next = _replaceTable(
    xml,
    itemTable,
    _replaceRows(itemTable, filledItems),
  );
  next = _replaceTable(
    next,
    totalTable,
    _replaceRows(totalTable, filledTotals),
  );
  next = _replaceToken(next, 'ZGC-WH-INV-260826000001', invoice.number);
  next = _replaceToken(next, '14 September 2026', invoice.date);
  next = _replaceToken(next, 'ZGC-ORG-000002', invoice.accountId);
  next = _replaceToken(
    next,
    'Impact Advertising & Publicity L.L.C)',
    invoice.clientName,
  );
  next = _replaceToken(
    next,
    'Sharjah, United Arab Emirates',
    invoice.address.trim().isEmpty ? '-' : invoice.address,
  );
  next = _replaceToken(
    next,
    'Mr. Harsha Harindran',
    invoice.contact.trim().isEmpty ? '-' : invoice.contact,
  );
  next = _replaceToken(
    next,
    'Short-Term Storage and Handling Services',
    invoice.reference.trim().isEmpty ? '-' : invoice.reference,
  );
  next = _replaceToken(
    next,
    'Three hundred thirteen Bahraini dinars and five hundred fils only.',
    invoice.words,
  );
  next = _replaceToken(
    next,
    'Short term storage - 2026',
    invoice.description.trim().isEmpty
        ? invoice.reference
        : invoice.description,
  );
  next = _replaceToken(
    next,
    'Zoom Group of Companies VAT No: 220012125900002',
    '${invoice.sellerName} VAT No: $zoomSellerVat',
  );
  next = _fillLabeledValue(
    next,
    'Customer VAT No',
    invoice.customerVat.trim().isEmpty ? '-' : invoice.customerVat,
  );
  final bank = invoice.bank;
  next = _replaceToken(next, 'Al Salam Bank Details', bank.heading);
  next = _replaceToken(next, '0100507417001', bank.accountNumber);
  next = _replaceToken(next, 'KHALEEJI BANK B.S.C.', bank.bankName);
  next = _replaceToken(
    next,
    'BH37KHCB00100507417001',
    bank.iban.trim().isEmpty ? '-' : bank.iban,
  );
  return _replaceToken(
    next,
    'KHCBBHBM',
    bank.swift.trim().isEmpty
        ? (bank.holder.trim().isEmpty ? '-' : bank.holder)
        : bank.swift,
  );
}

void _applyHeaderLogo(List<_ZipEntry> entries, Uint8List logoPng) {
  final header = _entry(entries, 'word/header1.xml');
  final rels = _entry(entries, 'word/_rels/header1.xml.rels');
  if (header == null || rels == null) {
    return;
  }
  final headerXml = utf8.decode(header.data);
  final logo = _headerWordmark(headerXml);
  if (logo == null) {
    return;
  }
  final relXml = utf8.decode(rels.data);
  final target = RegExp('Id="${logo.embed}"[^>]*Target="([^"]+)"')
      .firstMatch(relXml);
  if (target == null) {
    return;
  }
  final media = _entry(entries, 'word/${target.group(1)}');
  if (media == null) {
    return;
  }
  media.data = logoPng;
  final size = _pngSize(logoPng);
  final aspect = size.$1 / size.$2;
  final boxAspect = logo.cx / logo.cy;
  final nextCx = aspect > boxAspect ? logo.cx : (logo.cy * aspect).round();
  final nextCy = aspect > boxAspect ? (logo.cx / aspect).round() : logo.cy;
  final nextX = logo.x + logo.cx - nextCx;
  final resized = logo.drawing
      .replaceFirst(
        RegExp(r'<wp:extent cx="\d+" cy="\d+"/>'),
        '<wp:extent cx="$nextCx" cy="$nextCy"/>',
      )
      .replaceFirst(
        RegExp(r'<a:ext cx="\d+" cy="\d+"/>'),
        '<a:ext cx="$nextCx" cy="$nextCy"/>',
      )
      .replaceFirstMapped(
        RegExp(
          r'(<wp:positionH relativeFrom="[^"]*">\s*<wp:posOffset>)-?\d+(</wp:posOffset>)',
        ),
        (match) => '${match.group(1)}$nextX${match.group(2)}',
      );
  header.data = Uint8List.fromList(
    utf8.encode(
      headerXml.replaceRange(
        logo.index,
        logo.index + logo.drawing.length,
        resized,
      ),
    ),
  );
}

void _nudgeHeaderLogo(List<_ZipEntry> entries) {
  final header = _entry(entries, 'word/header1.xml');
  if (header == null) {
    return;
  }
  final headerXml = utf8.decode(header.data);
  final logo = _headerWordmark(headerXml);
  if (logo == null) {
    return;
  }
  final nudged = logo.drawing.replaceFirstMapped(
    RegExp(
      r'(<wp:positionV relativeFrom="[^"]*">\s*<wp:posOffset>)(-?\d+)(</wp:posOffset>)',
    ),
    (match) =>
        '${match.group(1)}${int.parse(match.group(2)!) + 10 * 9525}${match.group(3)}',
  );
  header.data = Uint8List.fromList(
    utf8.encode(
      headerXml.replaceRange(
        logo.index,
        logo.index + logo.drawing.length,
        nudged,
      ),
    ),
  );
}

void _placeInvoiceStamp(List<_ZipEntry> entries) {
  final header = _entry(entries, 'word/header1.xml');
  final document = _entry(entries, 'word/document.xml');
  final rels = _entry(entries, 'word/_rels/document.xml.rels');
  if (header == null || document == null || rels == null) {
    return;
  }
  var headerXml = utf8.decode(header.data);
  final stamp = _drawingBlock(headerXml, 'image6.png');
  final sign = _drawingBlock(headerXml, 'image5.png');
  if (stamp == null || sign == null) {
    return;
  }
  final stampXml = _retargetDrawing(
    headerXml.substring(stamp.$1, stamp.$2),
    'rId4',
    'rId20',
    '5000000',
    '20000',
    cx: '1179000',
    cy: '1117600',
  );
  final signXml = _retargetDrawing(
    headerXml.substring(sign.$1, sign.$2),
    'rId5',
    'rId21',
    '4200000',
    '280000',
    cx: '620000',
    cy: '533400',
  );
  final blocks = [stamp, sign]
    ..sort((left, right) => right.$1.compareTo(left.$1));
  for (final block in blocks) {
    headerXml = headerXml.replaceRange(block.$1, block.$2, '');
  }
  header.data = Uint8List.fromList(utf8.encode(headerXml));
  var doc = utf8.decode(document.data);
  final words = doc.indexOf('dinars');
  final anchor = words >= 0 ? words : doc.indexOf('Total:');
  final paragraphEnd = anchor < 0
      ? doc.lastIndexOf('</w:p>')
      : doc.indexOf('</w:p>', anchor);
  if (paragraphEnd < 0) {
    return;
  }
  doc =
      '${doc.substring(0, paragraphEnd)}<w:r><w:rPr><w:rtl w:val="0"/></w:rPr>$stampXml$signXml</w:r>${doc.substring(paragraphEnd)}';
  document.data = Uint8List.fromList(utf8.encode(doc));
  final relXml = utf8
      .decode(rels.data)
      .replaceFirst(
        '</Relationships>',
        '<Relationship Id="rId20" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/image" Target="media/image6.png"/>'
            '<Relationship Id="rId21" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/image" Target="media/image5.png"/>'
            '</Relationships>',
      );
  rels.data = Uint8List.fromList(utf8.encode(relXml));
}

(int, int)? _drawingBlock(String xml, String imageName) {
  final at = xml.indexOf('name="$imageName"');
  if (at < 0) {
    return null;
  }
  final start = xml.lastIndexOf('<w:drawing>', at);
  final end = xml.indexOf('</w:drawing>', at);
  if (start < 0 || end < 0) {
    return null;
  }
  return (start, end + '</w:drawing>'.length);
}

String _retargetDrawing(
  String drawing,
  String fromId,
  String toId,
  String x,
  String y, {
  String? cx,
  String? cy,
}) {
  var placed = drawing
      .replaceFirst('r:embed="$fromId"', 'r:embed="$toId"')
      .replaceFirst(
        RegExp(
          r'<wp:positionH relativeFrom="[^"]*">\s*<wp:posOffset>-?\d+</wp:posOffset>\s*</wp:positionH>',
        ),
        '<wp:positionH relativeFrom="column"><wp:posOffset>$x</wp:posOffset></wp:positionH>',
      )
      .replaceFirst(
        RegExp(
          r'<wp:positionV relativeFrom="[^"]*">\s*<wp:posOffset>-?\d+</wp:posOffset>\s*</wp:positionV>',
        ),
        '<wp:positionV relativeFrom="paragraph"><wp:posOffset>$y</wp:posOffset></wp:positionV>',
      )
      .replaceFirst(RegExp(r'<wp:wrapSquare[^/]*/>'), '<wp:wrapNone/>')
      .replaceFirst('layoutInCell="1"', 'layoutInCell="0"')
      .replaceFirst('relativeHeight="0"', 'relativeHeight="251658240"');
  if (cx != null && cy != null) {
    placed = placed
        .replaceAll(RegExp(r'cx="\d+" cy="\d+"'), 'cx="$cx" cy="$cy"');
  }
  return placed;
}

class _Wordmark {
  const _Wordmark({
    required this.index,
    required this.drawing,
    required this.cx,
    required this.cy,
    required this.x,
    required this.embed,
  });

  final int index;
  final String drawing;
  final int cx;
  final int cy;
  final int x;
  final String embed;
}

_Wordmark? _headerWordmark(String xml) {
  _Wordmark? best;
  for (final match in RegExp(
    r'<wp:anchor[\s\S]*?</wp:anchor>',
  ).allMatches(xml)) {
    final drawing = match.group(0)!;
    final extent = RegExp(r'<wp:extent cx="(\d+)" cy="(\d+)"/>')
        .firstMatch(drawing);
    final horizontal = RegExp(
      r'<wp:positionH relativeFrom="[^"]*">\s*<wp:posOffset>(-?\d+)</wp:posOffset>',
    ).firstMatch(drawing);
    final embed = RegExp(r'r:embed="(rId\d+)"').firstMatch(drawing);
    if (extent == null || horizontal == null || embed == null) {
      continue;
    }
    final cx = int.parse(extent.group(1)!);
    final cy = int.parse(extent.group(2)!);
    final x = int.parse(horizontal.group(1)!);
    if (cx > 6000000 || cy > 600000 || x < 0) {
      continue;
    }
    if (best == null || x > best.x) {
      best = _Wordmark(
        index: match.start,
        drawing: drawing,
        cx: cx,
        cy: cy,
        x: x,
        embed: embed.group(1)!,
      );
    }
  }
  return best;
}

(int, int) _pngSize(Uint8List bytes) {
  final data = ByteData.sublistView(bytes);
  return (data.getUint32(16), data.getUint32(20));
}

_ZipEntry? _entry(List<_ZipEntry> entries, String name) {
  for (final entry in entries) {
    if (entry.name == name) {
      return entry;
    }
  }
  return null;
}

Uint8List? templateImage(List<int> template, String name) {
  for (final entry in _readZip(Uint8List.fromList(template))) {
    if (entry.name == name) {
      return entry.data;
    }
  }
  return null;
}

Future<Uint8List> taxInvoiceTemplate() {
  return rootBundle
      .load('assets/templates/tax-invoice.docx')
      .then((data) => data.buffer.asUint8List());
}

String _replaceToken(String xml, String sample, String value) {
  final encoded = sample.replaceAll('&', '&amp;');
  if (!xml.contains(encoded)) {
    throw FormatException('The tax invoice template is missing "$sample".');
  }
  return xml.replaceAll(encoded, _xml(value));
}

String _fillLabeledValue(String xml, String label, String value) {
  final table = _tables(xml)
      .cast<String?>()
      .firstWhere((item) => item!.contains(label), orElse: () => null);
  if (table == null || value.isEmpty) {
    return xml;
  }
  final nextRows = _rows(table).map((row) {
    if (!row.contains(label)) {
      return row;
    }
    var index = 0;
    return row.replaceAllMapped(RegExp(r'<w:tc[\s>][\s\S]*?</w:tc>'), (match) {
      final current = index;
      index += 1;
      return current == 1
          ? _setCellText(match.group(0)!, value)
          : match.group(0)!;
    });
  }).toList();
  return _replaceTable(xml, table, _replaceRows(table, nextRows));
}

List<String> _tables(String xml) {
  return RegExp(r'<w:tbl[\s>][\s\S]*?</w:tbl>')
      .allMatches(xml)
      .map((match) => match.group(0)!)
      .toList();
}

List<String> _rows(String table) {
  return RegExp(r'<w:tr[\s>][\s\S]*?</w:tr>')
      .allMatches(table)
      .map((match) => match.group(0)!)
      .toList();
}

String _setCellText(String cell, String text) {
  final open = RegExp(r'^<w:tc\b[^>]*>').firstMatch(cell)?.group(0) ?? '<w:tc>';
  final properties =
      RegExp(r'<w:tcPr>[\s\S]*?</w:tcPr>').firstMatch(cell)?.group(0) ?? '';
  final paragraphProperties =
      RegExp(r'<w:pPr>[\s\S]*?</w:pPr>').firstMatch(cell)?.group(0) ?? '';
  final runProperties =
      RegExp(r'<w:rPr>[\s\S]*?</w:rPr>').firstMatch(cell)?.group(0) ?? '';
  return '$open$properties<w:p>$paragraphProperties<w:r>$runProperties<w:t xml:space="preserve">${_xml(text)}</w:t></w:r></w:p></w:tc>';
}

String _fillRow(String row, List<String> values) {
  var index = 0;
  return row.replaceAllMapped(RegExp(r'<w:tc[\s>][\s\S]*?</w:tc>'), (match) {
    final value = index < values.length ? values[index] : null;
    index += 1;
    return value == null
        ? match.group(0)!
        : _setCellText(match.group(0)!, value);
  });
}

String _replaceRows(String table, List<String> nextRows) {
  var index = 0;
  final replaced = table.replaceAllMapped(
    RegExp(r'<w:tr[\s>][\s\S]*?</w:tr>'),
    (match) {
      if (index >= nextRows.length) {
        return '';
      }
      return nextRows[index++];
    },
  );
  final extra = nextRows.skip(index).join();
  return extra.isEmpty
      ? replaced
      : replaced.replaceFirst('</w:tbl>', '$extra</w:tbl>');
}

String _replaceTable(String xml, String current, String next) {
  final start = xml.indexOf(current);
  if (start < 0) {
    throw const FormatException('A tax invoice table could not be updated.');
  }
  return xml.replaceRange(start, start + current.length, next);
}

String _xml(String value) {
  return value
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;');
}

List<_ZipEntry> _readZip(Uint8List bytes) {
  var end = bytes.length - 22;
  final view = ByteData.sublistView(bytes);
  while (end >= 0 && view.getUint32(end, Endian.little) != 0x06054b50) {
    end -= 1;
  }
  if (end < 0) {
    throw const FormatException('The tax invoice template is not a Word file.');
  }
  final count = view.getUint16(end + 10, Endian.little);
  var cursor = view.getUint32(end + 16, Endian.little);
  final entries = <_ZipEntry>[];
  for (var index = 0; index < count; index += 1) {
    if (view.getUint32(cursor, Endian.little) != 0x02014b50) {
      throw const FormatException('The tax invoice template is damaged.');
    }
    final method = view.getUint16(cursor + 10, Endian.little);
    final compressedSize = view.getUint32(cursor + 20, Endian.little);
    final nameLength = view.getUint16(cursor + 28, Endian.little);
    final extraLength = view.getUint16(cursor + 30, Endian.little);
    final commentLength = view.getUint16(cursor + 32, Endian.little);
    final localOffset = view.getUint32(cursor + 42, Endian.little);
    final name = utf8.decode(
      bytes.sublist(cursor + 46, cursor + 46 + nameLength),
    );
    final localNameLength = view.getUint16(localOffset + 26, Endian.little);
    final localExtraLength = view.getUint16(localOffset + 28, Endian.little);
    final dataStart = localOffset + 30 + localNameLength + localExtraLength;
    final compressed = bytes.sublist(dataStart, dataStart + compressedSize);
    final data = method == 0
        ? Uint8List.fromList(compressed)
        : ZLibDecoder().decodeBytes(compressed, raw: true);
    entries.add(_ZipEntry(name, data));
    cursor += 46 + nameLength + extraLength + commentLength;
  }
  return entries;
}

Uint8List _writeZip(List<_ZipEntry> entries) {
  final locals = <Uint8List>[];
  final central = <Uint8List>[];
  var offset = 0;
  for (final entry in entries) {
    final name = utf8.encode(entry.name);
    final local = ByteData(30);
    final crc = _crc32(entry.data);
    local.setUint32(0, 0x04034b50, Endian.little);
    local.setUint16(4, 20, Endian.little);
    local.setUint32(14, crc, Endian.little);
    local.setUint32(18, entry.data.length, Endian.little);
    local.setUint32(22, entry.data.length, Endian.little);
    local.setUint16(26, name.length, Endian.little);
    final bytes =
        (BytesBuilder(copy: false)
              ..add(local.buffer.asUint8List())
              ..add(name)
              ..add(entry.data))
            .toBytes();
    locals.add(bytes);
    final record = ByteData(46);
    record.setUint32(0, 0x02014b50, Endian.little);
    record.setUint16(4, 20, Endian.little);
    record.setUint16(6, 20, Endian.little);
    record.setUint32(16, crc, Endian.little);
    record.setUint32(20, entry.data.length, Endian.little);
    record.setUint32(24, entry.data.length, Endian.little);
    record.setUint16(28, name.length, Endian.little);
    record.setUint32(42, offset, Endian.little);
    central.add(
      (BytesBuilder(copy: false)
            ..add(record.buffer.asUint8List())
            ..add(name))
          .toBytes(),
    );
    offset += bytes.length;
  }
  return _finishZip(locals, central);
}

Uint8List _finishZip(List<Uint8List> locals, List<Uint8List> central) {
  final builder = BytesBuilder(copy: false);
  for (final local in locals) {
    builder.add(local);
  }
  final directoryStart = builder.length;
  var directoryLength = 0;
  for (final record in central) {
    builder.add(record);
    directoryLength += record.length;
  }
  final end = ByteData(22);
  end.setUint32(0, 0x06054b50, Endian.little);
  end.setUint16(8, central.length, Endian.little);
  end.setUint16(10, central.length, Endian.little);
  end.setUint32(12, directoryLength, Endian.little);
  end.setUint32(16, directoryStart, Endian.little);
  builder.add(end.buffer.asUint8List());
  return builder.toBytes();
}

int _crc32(Uint8List data) {
  var crc = 0xffffffff;
  for (final byte in data) {
    crc ^= byte;
    for (var bit = 0; bit < 8; bit += 1) {
      final mask = (crc & 1) == 1 ? 0xedb88320 : 0;
      crc = (crc >> 1) ^ mask;
    }
  }
  return (crc ^ 0xffffffff) & 0xffffffff;
}
