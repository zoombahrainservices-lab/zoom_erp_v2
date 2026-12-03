import 'package:flutter/services.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import 'invoice_word.dart';
import 'money.dart';

/// Customer statement on the same page as a tax invoice: letterhead, full-width
/// movement table, totals, and the group footer.
Future<Uint8List> buildCustomerStatementPdf(
  Map<String, dynamic> statement, {
  required String companyName,
  Uint8List? logoPng,
}) async {
  final letterhead = (await rootBundle.load('assets/templates/letterhead.png'))
      .buffer
      .asUint8List();
  final footer = (await rootBundle.load('assets/templates/footer.png')).buffer
      .asUint8List();
  final navy = PdfColor.fromHex('#0E4F6B');
  final pale = PdfColor.fromHex('#F3F6F8');
  final line = PdfColor.fromHex('#D5DEE3');
  final lines = _maps(statement['lines']);
  final outstanding = _maps(statement['outstanding']);
  final seller = companyName.trim().isEmpty ? 'Zoom' : companyName.trim();
  final from = writtenDate('${statement['from'] ?? ''}');
  final to = writtenDate('${statement['to'] ?? ''}');
  final customer = '${statement['customer_name'] ?? ''}'.trim();
  final document = pw.Document();
  document.addPage(
    pw.MultiPage(
      pageFormat: PdfPageFormat.a4,
      margin: const pw.EdgeInsets.fromLTRB(32, 18, 32, 14),
      footer: (context) => pw.Column(
        children: [
          pw.Text(
            'Page ${context.pageNumber} of ${context.pagesCount}',
            style: const pw.TextStyle(fontSize: 8),
            textAlign: pw.TextAlign.right,
          ),
          pw.SizedBox(height: 4),
          pw.Image(pw.MemoryImage(footer), height: 36, fit: pw.BoxFit.fitWidth),
        ],
      ),
      build: (context) => [
        _letterhead(letterhead, logoPng),
        pw.SizedBox(height: 12),
        pw.Row(
          crossAxisAlignment: pw.CrossAxisAlignment.start,
          children: [
            pw.Container(
              color: navy,
              padding: const pw.EdgeInsets.symmetric(
                horizontal: 18,
                vertical: 10,
              ),
              child: pw.Text(
                'CUSTOMER STATEMENT',
                style: pw.TextStyle(
                  color: PdfColors.white,
                  fontSize: 16,
                  fontWeight: pw.FontWeight.bold,
                ),
              ),
            ),
            pw.Spacer(),
            pw.Container(
              width: 220,
              color: pale,
              padding: const pw.EdgeInsets.all(8),
              child: pw.Column(
                crossAxisAlignment: pw.CrossAxisAlignment.start,
                children: [
                  _meta('From:', from),
                  _meta('To:', to),
                  _meta('Closing:', _money(statement['closing_balance'])),
                ],
              ),
            ),
          ],
        ),
        pw.SizedBox(height: 10),
        pw.Text(
          '$seller VAT No: $zoomSellerVat',
          style: pw.TextStyle(fontSize: 9, color: navy),
        ),
        pw.SizedBox(height: 8),
        _labelTable(navy, line, [
          ['Customer', customer.isEmpty ? '-' : customer],
          ['Period', '$from to $to'],
          ['Currency', 'BHD'],
          ['Opening balance', _money(statement['opening_balance'])],
        ]),
        pw.SizedBox(height: 10),
        _movementTable(navy, lines),
        pw.SizedBox(height: 8),
        pw.Align(
          alignment: pw.Alignment.centerRight,
          child: pw.SizedBox(
            width: 210,
            child: pw.Table(
              border: pw.TableBorder.all(color: line, width: 0.4),
              children: [
                _totalRow(
                  'Opening balance:',
                  _money(statement['opening_balance']),
                  navy,
                  false,
                ),
                _totalRow(
                  'Debits:',
                  _money(statement['debit_total']),
                  navy,
                  false,
                ),
                _totalRow(
                  'Credits:',
                  _money(statement['credit_total']),
                  navy,
                  false,
                ),
                _totalRow(
                  'Closing balance:',
                  _money(statement['closing_balance']),
                  navy,
                  true,
                ),
              ],
            ),
          ),
        ),
        if (outstanding.isNotEmpty) ...[
          pw.SizedBox(height: 14),
          pw.Text(
            'Outstanding invoices',
            style: pw.TextStyle(
              color: navy,
              fontWeight: pw.FontWeight.bold,
              fontSize: 10,
            ),
          ),
          pw.SizedBox(height: 4),
          pw.Text(
            'Invoices still open. This list is separate from the running balance above.',
            style: const pw.TextStyle(fontSize: 8),
          ),
          pw.SizedBox(height: 6),
          _outstandingTable(navy, outstanding),
          pw.SizedBox(height: 8),
          pw.Align(
            alignment: pw.Alignment.centerRight,
            child: pw.SizedBox(
              width: 210,
              child: pw.Table(
                border: pw.TableBorder.all(color: line, width: 0.4),
                children: [
                  _totalRow(
                    'Outstanding:',
                    _money(statement['outstanding_total']),
                    navy,
                    true,
                  ),
                ],
              ),
            ),
          ),
        ],
        pw.SizedBox(height: 12),
        pw.Text(
          'Amounts are in Bahraini dinars. A receipt is included once, on its receipt date.',
          style: pw.TextStyle(color: navy, fontSize: 8),
        ),
      ],
    ),
  );
  return document.save();
}

pw.Widget _letterhead(Uint8List letterhead, Uint8List? logoPng) {
  return pw.SizedBox(
    height: 62,
    child: pw.Row(
      crossAxisAlignment: pw.CrossAxisAlignment.center,
      children: [
        pw.Expanded(
          flex: 3,
          child: pw.Align(
            alignment: pw.Alignment.centerLeft,
            child: pw.Image(
              pw.MemoryImage(letterhead),
              height: 58,
              fit: pw.BoxFit.contain,
            ),
          ),
        ),
        pw.Expanded(
          flex: 2,
          child: pw.Align(
            alignment: pw.Alignment.centerRight,
            child: logoPng == null
                ? pw.SizedBox(height: 32)
                : pw.Image(
                    pw.MemoryImage(logoPng),
                    height: 32,
                    fit: pw.BoxFit.contain,
                  ),
          ),
        ),
      ],
    ),
  );
}

pw.Widget _movementTable(PdfColor navy, List<Map<String, dynamic>> lines) {
  const headers = [
    'No.',
    'Date',
    'Kind',
    'Number',
    'Description',
    'Debit',
    'Credit',
    'Balance',
  ];
  return pw.Table(
    border: pw.TableBorder.all(color: navy, width: 0.6),
    columnWidths: const {
      0: pw.FixedColumnWidth(24),
      1: pw.FixedColumnWidth(58),
      2: pw.FixedColumnWidth(68),
      3: pw.FlexColumnWidth(2.2),
      4: pw.FlexColumnWidth(2.4),
      5: pw.FixedColumnWidth(52),
      6: pw.FixedColumnWidth(52),
      7: pw.FixedColumnWidth(56),
    },
    children: [
      pw.TableRow(
        repeat: true,
        decoration: pw.BoxDecoration(color: navy),
        children: [
          for (var column = 0; column < headers.length; column += 1)
            _cell(headers[column], header: true, amount: column >= 5),
        ],
      ),
      if (lines.isEmpty)
        pw.TableRow(
          children: [
            for (var column = 0; column < headers.length; column += 1)
              _cell(column == 4 ? 'No posted movements in this period.' : ''),
          ],
        )
      else
        for (var index = 0; index < lines.length; index += 1)
          pw.TableRow(
            children: [
              for (var column = 0; column < headers.length; column += 1)
                _cell(
                  [
                    '${index + 1}',
                    '${lines[index]['line_date'] ?? ''}',
                    _kindLabel('${lines[index]['kind'] ?? ''}'),
                    _text(lines[index]['document_number']),
                    _text(lines[index]['description'], empty: '-'),
                    _money(lines[index]['debit']),
                    _money(lines[index]['credit']),
                    _money(lines[index]['running_balance']),
                  ][column],
                  amount: column >= 5,
                ),
            ],
          ),
    ],
  );
}

pw.Widget _outstandingTable(PdfColor navy, List<Map<String, dynamic>> rows) {
  const headers = ['Date', 'Due', 'Number', 'Total', 'Outstanding'];
  return pw.Table(
    border: pw.TableBorder.all(color: navy, width: 0.6),
    columnWidths: const {
      0: pw.FixedColumnWidth(70),
      1: pw.FixedColumnWidth(70),
      2: pw.FlexColumnWidth(),
      3: pw.FixedColumnWidth(72),
      4: pw.FixedColumnWidth(78),
    },
    children: [
      pw.TableRow(
        repeat: true,
        decoration: pw.BoxDecoration(color: navy),
        children: [
          for (var column = 0; column < headers.length; column += 1)
            _cell(headers[column], header: true, amount: column >= 3),
        ],
      ),
      for (final row in rows)
        pw.TableRow(
          children: [
            for (var column = 0; column < headers.length; column += 1)
              _cell(
                [
                  '${row['invoice_date'] ?? ''}',
                  '${row['due_date'] ?? ''}',
                  _text(row['document_number']),
                  _money(row['total']),
                  _money(row['outstanding']),
                ][column],
                amount: column >= 3,
              ),
          ],
        ),
    ],
  );
}

pw.Widget _cell(String text, {bool header = false, bool amount = false}) {
  return pw.Padding(
    padding: const pw.EdgeInsets.symmetric(horizontal: 3, vertical: 4),
    child: pw.Align(
      alignment: amount ? pw.Alignment.centerRight : pw.Alignment.centerLeft,
      child: pw.Text(
        text,
        textAlign: amount ? pw.TextAlign.right : pw.TextAlign.left,
        style: pw.TextStyle(
          color: header ? PdfColors.white : PdfColors.black,
          fontSize: 8,
          fontWeight: header ? pw.FontWeight.bold : pw.FontWeight.normal,
        ),
      ),
    ),
  );
}

pw.Widget _meta(String label, String value) {
  return pw.Padding(
    padding: const pw.EdgeInsets.only(bottom: 2),
    child: pw.Row(
      crossAxisAlignment: pw.CrossAxisAlignment.start,
      children: [
        pw.SizedBox(
          width: 52,
          child: pw.Text(
            label,
            style: pw.TextStyle(fontSize: 8, fontWeight: pw.FontWeight.bold),
          ),
        ),
        pw.Expanded(
          child: pw.Text(value, style: const pw.TextStyle(fontSize: 8)),
        ),
      ],
    ),
  );
}

pw.TableRow _totalRow(String label, String value, PdfColor navy, bool filled) {
  final style = pw.TextStyle(
    fontSize: 8,
    color: filled ? PdfColors.white : PdfColors.black,
    fontWeight: pw.FontWeight.bold,
  );
  return pw.TableRow(
    decoration: filled ? pw.BoxDecoration(color: navy) : null,
    children: [
      pw.Padding(
        padding: const pw.EdgeInsets.all(4),
        child: pw.Text(label, style: style),
      ),
      pw.Padding(
        padding: const pw.EdgeInsets.all(4),
        child: pw.Align(
          alignment: pw.Alignment.centerRight,
          child: pw.Text(value, style: style),
        ),
      ),
    ],
  );
}

pw.Widget _labelTable(PdfColor navy, PdfColor line, List<List<String>> rows) {
  return pw.Table(
    border: pw.TableBorder.all(color: line, width: 0.4),
    columnWidths: const {0: pw.FixedColumnWidth(110), 1: pw.FlexColumnWidth()},
    children: [
      for (final row in rows)
        pw.TableRow(
          children: [
            pw.Container(
              color: navy,
              padding: const pw.EdgeInsets.all(4),
              child: pw.Text(
                row[0],
                style: pw.TextStyle(
                  color: PdfColors.white,
                  fontSize: 8,
                  fontWeight: pw.FontWeight.bold,
                ),
              ),
            ),
            pw.Padding(
              padding: const pw.EdgeInsets.all(4),
              child: pw.Text(row[1], style: const pw.TextStyle(fontSize: 8)),
            ),
          ],
        ),
    ],
  );
}

List<Map<String, dynamic>> _maps(Object? value) {
  if (value is! List) {
    return const [];
  }
  return [
    for (final row in value)
      if (row is Map<String, dynamic>)
        row
      else if (row is Map)
        Map<String, dynamic>.from(row),
  ];
}

String _text(Object? value, {String empty = ''}) {
  final text = '${value ?? ''}'.trim();
  return text.isEmpty ? empty : text;
}

String _money(Object? value) {
  final text = '${value ?? ''}'.trim();
  return text.isEmpty ? '0.000' : groupAmount(text);
}

String _kindLabel(String kind) {
  return switch (kind) {
    'invoice' || 'sales_invoice' => 'Invoice',
    'receipt' || 'customer_receipt' => 'Receipt',
    'credit_note' => 'Credit note',
    'credit_note_reversal' => 'Credit reversal',
    'additional_charge' => 'Extra charge',
    'additional_charge_reversal' => 'Charge reversal',
    'refund' => 'Refund',
    'opening' => 'Opening balance',
    'opening_reversal' => 'Opening reversal',
    'receipt_reversal' => 'Receipt reversal',
    _ => kind,
  };
}
