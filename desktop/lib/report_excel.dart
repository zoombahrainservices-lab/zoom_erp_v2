import 'dart:convert';
import 'dart:typed_data';

import 'local_files.dart';
import 'money.dart';

class ExcelSheet {
  const ExcelSheet({
    required this.name,
    required this.title,
    required this.headers,
    required this.rows,
    this.details = const [],
    this.boldRows = const {},
    this.amountFrom = 0,
    this.widths = const [],
  });

  final String name;
  final String title;
  final List<String> details;
  final List<String> headers;
  final List<List<String>> rows;
  final Set<int> boldRows;
  final int amountFrom;
  final List<double> widths;
}

Uint8List buildReportXlsx({
  required String sheetName,
  required List<String> headers,
  required List<List<String>> rows,
  Set<int> boldRows = const {},
  int amountFrom = 0,
  String? title,
  List<String> details = const [],
  List<double> widths = const [],
}) {
  return buildWorkbook([
    ExcelSheet(
      name: sheetName,
      title: title ?? sheetName,
      details: details,
      headers: headers,
      rows: rows,
      boldRows: boldRows,
      amountFrom: amountFrom,
      widths: widths,
    ),
  ]);
}

Uint8List buildPartyStatementXlsx({
  required String title,
  required String companyName,
  required String partyLabel,
  required String partyName,
  String partyId = '',
  required String from,
  required String to,
  required String opening,
  required String closing,
  required List<dynamic> lines,
  required String balanceKey,
  Map<String, dynamic>? aging,
  String unallocatedLabel = 'Unallocated',
}) {
  final movement = <List<String>>[
    [from, 'Opening', '', 'Balance brought forward', '', '', opening],
    for (final line in lines)
      if (line is Map)
        [
          '${line['line_date'] ?? ''}',
          _kindLabel('${line['kind'] ?? ''}'),
          '${line['document_number'] ?? ''}',
          '${line['description'] ?? ''}',
          '${line['debit'] ?? ''}',
          '${line['credit'] ?? ''}',
          '${line[balanceKey] ?? ''}',
        ],
    [to, 'Closing', '', 'Balance carried forward', '', '', closing],
  ];
  final sheets = <ExcelSheet>[
    ExcelSheet(
      name: 'Statement',
      title: title,
      details: [
        companyName,
        if (partyId.trim().isNotEmpty) 'Party ID  ${partyId.trim()}',
        '$partyLabel  $partyName',
        '$from  to  $to',
        'Amounts in BHD',
      ],
      headers: const [
        'Date',
        'Type',
        'Number',
        'Description',
        'Debit',
        'Credit',
        'Balance',
      ],
      rows: movement,
      boldRows: {0, movement.length - 1},
      amountFrom: 4,
      widths: const [14, 14, 28, 42, 16, 16, 16],
    ),
  ];
  if (aging != null) {
    final documents = aging['rows'];
    sheets.add(
      ExcelSheet(
        name: 'Aging',
        title: '$title aging',
        details: [
          companyName,
          if (partyId.trim().isNotEmpty) 'Party ID  ${partyId.trim()}',
          '$partyLabel  $partyName',
          'As of ${aging['as_of'] ?? ''}',
          'Amounts in BHD',
        ],
        headers: const [
          'Number',
          'Name',
          'Date',
          'Due',
          'Total',
          'Open',
          'Bucket',
        ],
        rows: [
          ['', 'Current', '', '', '', '${aging['current'] ?? ''}', ''],
          ['', '1–30 days', '', '', '', '${aging['days_1_30'] ?? ''}', ''],
          ['', '31–60 days', '', '', '', '${aging['days_31_60'] ?? ''}', ''],
          ['', '61–90 days', '', '', '', '${aging['days_61_90'] ?? ''}', ''],
          [
            '',
            'Over 90 days',
            '',
            '',
            '',
            '${aging['days_over_90'] ?? ''}',
            '',
          ],
          [
            '',
            'Outstanding',
            '',
            '',
            '',
            '${aging['outstanding_total'] ?? ''}',
            '',
          ],
          [
            '',
            unallocatedLabel,
            '',
            '',
            '',
            '${aging['unallocated_payments'] ?? aging['unallocated_receipts'] ?? ''}',
            '',
          ],
          const ['', '', '', '', '', '', ''],
          if (documents is List)
            for (final row in documents)
              if (row is Map)
                [
                  '${row['document_number'] ?? ''}',
                  '${row['customer_name'] ?? row['supplier_name'] ?? partyName}',
                  '${row['document_date'] ?? row['invoice_date'] ?? ''}',
                  '${row['due_date'] ?? ''}',
                  '${row['total'] ?? ''}',
                  '${row['outstanding'] ?? ''}',
                  _bucketLabel('${row['bucket'] ?? ''}'),
                ],
        ],
        boldRows: const {0, 1, 2, 3, 4, 5, 6},
        amountFrom: 4,
        widths: const [28, 32, 14, 14, 16, 16, 16],
      ),
    );
  }
  return buildWorkbook(sheets);
}

Uint8List buildWorkbook(List<ExcelSheet> sheets) {
  final files = <String, String>{
    '[Content_Types].xml': _contentTypes(sheets.length),
    '_rels/.rels':
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
        '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>'
        '</Relationships>',
    'xl/workbook.xml': _workbook(sheets),
    'xl/_rels/workbook.xml.rels': _workbookRels(sheets.length),
    'xl/styles.xml': _styles,
  };
  for (var index = 0; index < sheets.length; index += 1) {
    files['xl/worksheets/sheet${index + 1}.xml'] = _worksheet(sheets[index]);
  }
  return _xlsx(files);
}

Future<String> saveWorkbookDownload(String filename, List<int> bytes) {
  return saveToDownloads(filename, bytes);
}

String workbookFilePart(String value) {
  final cleaned = value
      .toLowerCase()
      .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
      .replaceAll(RegExp(r'^-+|-+$'), '');
  if (cleaned.isEmpty) {
    return 'statement';
  }
  return cleaned.length > 40 ? cleaned.substring(0, 40) : cleaned;
}

const _styles =
    '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
    '<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">'
    '<numFmts count="2"><numFmt numFmtId="164" formatCode="#,##0.000;[Red]-#,##0.000"/><numFmt numFmtId="165" formatCode="#,##0.00;[Red]-#,##0.00"/></numFmts>'
    '<fonts count="5">'
    '<font><sz val="11"/><color rgb="FF1F2933"/><name val="Calibri"/></font>'
    '<font><b/><sz val="11"/><color rgb="FF1F2933"/><name val="Calibri"/></font>'
    '<font><b/><sz val="18"/><color rgb="FF065274"/><name val="Calibri"/></font>'
    '<font><sz val="11"/><color rgb="FF5B6B73"/><name val="Calibri"/></font>'
    '<font><b/><sz val="11"/><color rgb="FFFFFFFF"/><name val="Calibri"/></font>'
    '</fonts>'
    '<fills count="5">'
    '<fill><patternFill patternType="none"/></fill>'
    '<fill><patternFill patternType="gray125"/></fill>'
    '<fill><patternFill patternType="solid"><fgColor rgb="FF065274"/><bgColor indexed="64"/></patternFill></fill>'
    '<fill><patternFill patternType="solid"><fgColor rgb="FFE7F4FA"/><bgColor indexed="64"/></patternFill></fill>'
    '<fill><patternFill patternType="solid"><fgColor rgb="FFF7F9FA"/><bgColor indexed="64"/></patternFill></fill>'
    '</fills>'
    '<borders count="2">'
    '<border><left/><right/><top/><bottom/><diagonal/></border>'
    '<border>'
    '<left style="thin"><color rgb="FFD0D7DC"/></left>'
    '<right style="thin"><color rgb="FFD0D7DC"/></right>'
    '<top style="thin"><color rgb="FFD0D7DC"/></top>'
    '<bottom style="thin"><color rgb="FFD0D7DC"/></bottom>'
    '<diagonal/>'
    '</border>'
    '</borders>'
    '<cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>'
    '<cellXfs count="15">'
    '<xf numFmtId="0" fontId="0" fillId="0" borderId="1" xfId="0" applyFont="1" applyBorder="1" applyAlignment="1"><alignment vertical="center"/></xf>'
    '<xf numFmtId="0" fontId="1" fillId="0" borderId="1" xfId="0" applyFont="1" applyBorder="1" applyAlignment="1"><alignment vertical="center"/></xf>'
    '<xf numFmtId="164" fontId="0" fillId="0" borderId="1" xfId="0" applyNumberFormat="1" applyFont="1" applyBorder="1" applyAlignment="1"><alignment horizontal="right" vertical="center"/></xf>'
    '<xf numFmtId="164" fontId="1" fillId="0" borderId="1" xfId="0" applyNumberFormat="1" applyFont="1" applyBorder="1" applyAlignment="1"><alignment horizontal="right" vertical="center"/></xf>'
    '<xf numFmtId="0" fontId="2" fillId="0" borderId="0" xfId="0" applyFont="1" applyAlignment="1"><alignment vertical="center"/></xf>'
    '<xf numFmtId="0" fontId="3" fillId="0" borderId="0" xfId="0" applyFont="1" applyAlignment="1"><alignment vertical="center"/></xf>'
    '<xf numFmtId="0" fontId="4" fillId="2" borderId="1" xfId="0" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1"><alignment horizontal="center" vertical="center"/></xf>'
    '<xf numFmtId="0" fontId="1" fillId="3" borderId="1" xfId="0" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1"><alignment vertical="center"/></xf>'
    '<xf numFmtId="164" fontId="1" fillId="3" borderId="1" xfId="0" applyNumberFormat="1" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1"><alignment horizontal="right" vertical="center"/></xf>'
    '<xf numFmtId="0" fontId="0" fillId="4" borderId="1" xfId="0" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1"><alignment vertical="center"/></xf>'
    '<xf numFmtId="164" fontId="0" fillId="4" borderId="1" xfId="0" applyNumberFormat="1" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1"><alignment horizontal="right" vertical="center"/></xf>'
    '<xf numFmtId="165" fontId="0" fillId="0" borderId="1" xfId="0" applyNumberFormat="1" applyFont="1" applyBorder="1" applyAlignment="1"><alignment horizontal="right" vertical="center"/></xf>'
    '<xf numFmtId="165" fontId="1" fillId="0" borderId="1" xfId="0" applyNumberFormat="1" applyFont="1" applyBorder="1" applyAlignment="1"><alignment horizontal="right" vertical="center"/></xf>'
    '<xf numFmtId="165" fontId="1" fillId="3" borderId="1" xfId="0" applyNumberFormat="1" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1"><alignment horizontal="right" vertical="center"/></xf>'
    '<xf numFmtId="165" fontId="0" fillId="4" borderId="1" xfId="0" applyNumberFormat="1" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1"><alignment horizontal="right" vertical="center"/></xf>'
    '</cellXfs></styleSheet>';

String _contentTypes(int count) {
  final sheets = StringBuffer();
  for (var index = 1; index <= count; index += 1) {
    sheets.write(
      '<Override PartName="/xl/worksheets/sheet$index.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>',
    );
  }
  return '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
      '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
      '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
      '<Default Extension="xml" ContentType="application/xml"/>'
      '<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>'
      '${sheets.toString()}'
      '<Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>'
      '</Types>';
}

String _workbook(List<ExcelSheet> sheets) {
  final items = StringBuffer();
  for (var index = 0; index < sheets.length; index += 1) {
    final name = _sheetName(sheets[index].name);
    items.write(
      '<sheet name="${_attr(name)}" sheetId="${index + 1}" r:id="rId${index + 1}"/>',
    );
  }
  return '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
      '<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">'
      '<sheets>${items.toString()}</sheets>'
      '</workbook>';
}

String _workbookRels(int count) {
  final items = StringBuffer();
  for (var index = 1; index <= count; index += 1) {
    items.write(
      '<Relationship Id="rId$index" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet$index.xml"/>',
    );
  }
  items.write(
    '<Relationship Id="rId${count + 1}" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>',
  );
  return '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
      '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
      '${items.toString()}'
      '</Relationships>';
}

String _worksheet(ExcelSheet sheet) {
  final columns = sheet.headers.length;
  final lastColumn = _column(columns - 1);
  final headerRow = 3 + sheet.details.length;
  final lastRow = headerRow + sheet.rows.length;
  final widths = _widths(sheet);
  final out = StringBuffer()
    ..write(
      '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
      '<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">'
      '<sheetPr><tabColor rgb="FF065274"/><pageSetUpPr fitToPage="1"/></sheetPr>'
      '<dimension ref="A1:$lastColumn$lastRow"/>'
      '<sheetViews><sheetView workbookViewId="0">'
      '<pane ySplit="$headerRow" topLeftCell="A${headerRow + 1}" activePane="bottomLeft" state="frozen"/>'
      '<selection pane="bottomLeft" activeCell="A${headerRow + 1}" sqref="A${headerRow + 1}"/>'
      '</sheetView></sheetViews>'
      '<sheetFormatPr defaultRowHeight="18"/>'
      '<cols>',
    );
  for (var index = 0; index < widths.length; index += 1) {
    final width = widths[index].toStringAsFixed(2);
    out.write(
      '<col min="${index + 1}" max="${index + 1}" width="$width" customWidth="1"/>',
    );
  }
  out.write('</cols><sheetData>');
  out.write(
    _styledRow(
      1,
      [sheet.title],
      columns,
      height: 28,
      styleAt: (index, _) => index == 0 ? 4 : 4,
    ),
  );
  for (var index = 0; index < sheet.details.length; index += 1) {
    out.write(
      _styledRow(
        index + 2,
        [sheet.details[index]],
        columns,
        styleAt: (_, _) => 5,
      ),
    );
  }
  out.write(
    _styledRow(headerRow - 1, const [''], columns, styleAt: (_, _) => 5),
  );
  out.write(
    _styledRow(
      headerRow,
      sheet.headers,
      columns,
      height: 22,
      styleAt: (_, _) => 6,
    ),
  );
  for (var index = 0; index < sheet.rows.length; index += 1) {
    final bold = sheet.boldRows.contains(index);
    final zebra = !bold && index.isOdd;
    out.write(
      _styledRow(
        headerRow + 1 + index,
        sheet.rows[index],
        columns,
        styleAt: (column, value) {
          final amount =
              column >= sheet.amountFrom && excelAmount(value) != null;
          if (bold) {
            return amount ? 8 : 7;
          }
          if (zebra) {
            return amount ? 10 : 9;
          }
          return amount ? 2 : 0;
        },
        numericFrom: sheet.amountFrom,
      ),
    );
  }
  out.write('</sheetData>');
  if (sheet.rows.isNotEmpty) {
    out.write('<autoFilter ref="A$headerRow:$lastColumn$lastRow"/>');
  }
  final merges = StringBuffer();
  var mergeCount = 0;
  if (columns > 1) {
    merges.write('<mergeCell ref="A1:$lastColumn${1}"/>');
    mergeCount += 1;
    for (var index = 0; index < sheet.details.length; index += 1) {
      final row = index + 2;
      merges.write('<mergeCell ref="A$row:$lastColumn$row"/>');
      mergeCount += 1;
    }
  }
  if (mergeCount > 0) {
    out.write(
      '<mergeCells count="$mergeCount">${merges.toString()}</mergeCells>',
    );
  }
  out.write(
    '<printOptions horizontalCentered="1"/>'
    '<pageMargins left="0.5" right="0.5" top="0.7" bottom="0.6" header="0.3" footer="0.3"/>'
    '<pageSetup paperSize="9" orientation="landscape" fitToWidth="1" fitToHeight="0"/>'
    '<headerFooter>'
    '<oddHeader>&amp;L${_xml(sheet.title)}&amp;R${_xml(sheet.details.isEmpty ? '' : sheet.details.first)}</oddHeader>'
    '<oddFooter>&amp;LAmounts in BHD&amp;RPage &amp;P of &amp;N</oddFooter>'
    '</headerFooter>'
    '</worksheet>',
  );
  return out.toString();
}

String _styledRow(
  int number,
  List<String> cells,
  int columns, {
  double? height,
  required int Function(int column, String value) styleAt,
  int numericFrom = 1 << 30,
}) {
  final heightXml = height == null ? '' : ' ht="$height" customHeight="1"';
  final out = StringBuffer('<row r="$number"$heightXml>');
  for (var index = 0; index < columns; index += 1) {
    final value = index < cells.length ? cells[index] : '';
    final ref = '${_column(index)}$number';
    final canonical = index >= numericFrom ? excelAmount(value) : null;
    final style = _scaleStyle(styleAt(index, value), canonical);
    if (canonical != null) {
      out.write('<c r="$ref" s="$style"><v>$canonical</v></c>');
    } else if (value.isEmpty) {
      out.write('<c r="$ref" s="$style"/>');
    } else {
      out.write(
        '<c r="$ref" t="inlineStr" s="$style"><is><t>${_xml(value)}</t></is></c>',
      );
    }
  }
  out.write('</row>');
  return out.toString();
}

List<double> _widths(ExcelSheet sheet) {
  if (sheet.widths.length == sheet.headers.length) {
    return sheet.widths;
  }
  return [
    for (var column = 0; column < sheet.headers.length; column += 1)
      _width(sheet, column),
  ];
}

double _width(ExcelSheet sheet, int column) {
  var longest = sheet.headers[column].length;
  for (final row in sheet.rows.take(80)) {
    if (column < row.length && row[column].length > longest) {
      longest = row[column].length;
    }
  }
  final width = longest * 1.15 + 3;
  if (column >= sheet.amountFrom) {
    return width.clamp(14, 18);
  }
  return width.clamp(12, 46);
}

/// Ungrouped decimal for a numeric Excel cell, or null when [value] is text.
String? excelAmount(String value) {
  final text = value.trim();
  if (text.isEmpty) {
    return null;
  }
  try {
    final plain = ungroupAmount(text);
    if (!RegExp(r'^-?(?:0|[1-9]\d*)(?:\.\d+)?$').hasMatch(plain)) {
      return null;
    }
    return plain;
  } on MoneyException {
    return null;
  }
}

int _scaleStyle(int style, String? canonical) {
  if (canonical == null) {
    return style;
  }
  final dot = canonical.indexOf('.');
  final places = dot < 0 ? 0 : canonical.length - dot - 1;
  if (places != 2) {
    return style;
  }
  return switch (style) {
    2 => 11,
    3 => 12,
    8 => 13,
    10 => 14,
    _ => style,
  };
}

String _kindLabel(String kind) {
  return switch (kind) {
    'bill' => 'Bill',
    'payment' => 'Payment',
    'invoice' => 'Invoice',
    'receipt' => 'Receipt',
    'opening' => 'Opening',
    'expense' => 'Expense',
    'credit_note' => 'Credit note',
    _ =>
      kind.isEmpty
          ? ''
          : '${kind[0].toUpperCase()}${kind.substring(1).replaceAll('_', ' ')}',
  };
}

String _bucketLabel(String bucket) {
  return switch (bucket) {
    'current' => 'Current',
    'days_1_30' => '1–30',
    'days_31_60' => '31–60',
    'days_61_90' => '61–90',
    'days_over_90' => 'Over 90',
    _ => bucket,
  };
}

String _sheetName(String value) {
  final cleaned = value.replaceAll(RegExp(r'[:\\/?*\[\]]'), ' ').trim();
  if (cleaned.isEmpty) {
    return 'Sheet';
  }
  return cleaned.length > 31 ? cleaned.substring(0, 31) : cleaned;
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

String _attr(String value) {
  return _xml(value).replaceAll('"', '&quot;');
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
