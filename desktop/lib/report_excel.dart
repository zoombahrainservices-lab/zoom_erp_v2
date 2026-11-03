import 'dart:convert';
import 'dart:typed_data';

Uint8List buildReportXlsx({
  required String sheetName,
  required List<String> headers,
  required List<List<String>> rows,
  Set<int> boldRows = const {},
  int amountFrom = 0,
}) {
  final safeName = sheetName.replaceAll(RegExp(r'[:\\/?*\[\]]'), ' ');
  final sheet = StringBuffer()
    ..write(
      '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
      '<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">'
      '<sheetData>',
    );
  sheet.write(_row(1, headers, bold: true, amountFrom: amountFrom));
  for (var index = 0; index < rows.length; index += 1) {
    sheet.write(
      _row(
        index + 2,
        rows[index],
        bold: boldRows.contains(index),
        amountFrom: amountFrom,
      ),
    );
  }
  sheet.write('</sheetData></worksheet>');
  return _xlsx({
    '[Content_Types].xml':
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
        '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
        '<Default Extension="xml" ContentType="application/xml"/>'
        '<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>'
        '<Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>'
        '<Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>'
        '</Types>',
    '_rels/.rels':
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
        '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>'
        '</Relationships>',
    'xl/workbook.xml':
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">'
        '<sheets><sheet name="${_xml(safeName)}" sheetId="1" r:id="rId1"/></sheets>'
        '</workbook>',
    'xl/_rels/workbook.xml.rels':
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
        '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>'
        '<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>'
        '</Relationships>',
    'xl/styles.xml': _styles,
    'xl/worksheets/sheet1.xml': sheet.toString(),
  });
}

const _styles =
    '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
    '<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">'
    '<numFmts count="1"><numFmt numFmtId="164" formatCode="0.000"/></numFmts>'
    '<fonts count="2"><font><sz val="11"/><name val="Calibri"/></font><font><b/><sz val="11"/><name val="Calibri"/></font></fonts>'
    '<fills count="1"><fill><patternFill patternType="none"/></fill></fills>'
    '<borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders>'
    '<cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>'
    '<cellXfs count="4">'
    '<xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>'
    '<xf numFmtId="0" fontId="1" fillId="0" borderId="0" xfId="0" applyFont="1"/>'
    '<xf numFmtId="164" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>'
    '<xf numFmtId="164" fontId="1" fillId="0" borderId="0" xfId="0" applyNumberFormat="1" applyFont="1"/>'
    '</cellXfs></styleSheet>';

String _row(
  int number,
  List<String> cells, {
  required bool bold,
  required int amountFrom,
}) {
  final out = StringBuffer('<row r="$number">');
  for (var index = 0; index < cells.length; index += 1) {
    final value = cells[index];
    if (value.isEmpty) {
      continue;
    }
    final ref = '${_column(index)}$number';
    final amount = index >= amountFrom ? double.tryParse(value) : null;
    if (amount != null) {
      out.write('<c r="$ref" s="${bold ? 3 : 2}"><v>$value</v></c>');
    } else {
      out.write(
        '<c r="$ref" t="inlineStr" s="${bold ? 1 : 0}"><is><t>${_xml(value)}</t></is></c>',
      );
    }
  }
  out.write('</row>');
  return out.toString();
}

String _column(int index) {
  var n = index;
  final codes = <int>[];
  while (n >= 0) {
    codes.add(65 + (n % 26));
    n = (n ~/ 26) - 1;
  }
  return String.fromCharCodes(codes.reversed);
}

String _xml(String value) {
  return value
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;');
}

Uint8List _xlsx(Map<String, String> files) {
  final locals = <Uint8List>[];
  final central = <Uint8List>[];
  var offset = 0;
  for (final entry in files.entries) {
    final name = utf8.encode(entry.key);
    final data = utf8.encode(entry.value);
    final crc = _crc32(data);
    final local = ByteData(30);
    local.setUint32(0, 0x04034b50, Endian.little);
    local.setUint16(4, 20, Endian.little);
    local.setUint32(14, crc, Endian.little);
    local.setUint32(18, data.length, Endian.little);
    local.setUint32(22, data.length, Endian.little);
    local.setUint16(26, name.length, Endian.little);
    final bytes =
        (BytesBuilder(copy: false)
              ..add(local.buffer.asUint8List())
              ..add(name)
              ..add(data))
            .toBytes();
    locals.add(bytes);
    final record = ByteData(46);
    record.setUint32(0, 0x02014b50, Endian.little);
    record.setUint16(4, 20, Endian.little);
    record.setUint16(6, 20, Endian.little);
    record.setUint32(16, crc, Endian.little);
    record.setUint32(20, data.length, Endian.little);
    record.setUint32(24, data.length, Endian.little);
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

int _crc32(List<int> data) {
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
