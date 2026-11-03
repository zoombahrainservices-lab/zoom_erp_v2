import 'package:flutter/services.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import 'invoice_word.dart';

class QuotationPrintLine {
  const QuotationPrintLine({
    required this.description,
    required this.quantity,
    required this.rate,
    required this.amount,
  });

  final String description;
  final String quantity;
  final String rate;
  final String amount;
}

class QuotationPrint {
  const QuotationPrint({
    required this.number,
    required this.date,
    required this.validUntil,
    required this.accountId,
    required this.clientName,
    required this.address,
    required this.contact,
    required this.reference,
    required this.scope,
    required this.lines,
    required this.total,
  });

  final String number;
  final String date;
  final String validUntil;
  final String accountId;
  final String clientName;
  final String address;
  final String contact;
  final String reference;
  final String scope;
  final List<QuotationPrintLine> lines;
  final String total;

  String get words {
    final sentence = bhdInWords(total);
    final plain = sentence.endsWith('.')
        ? sentence.substring(0, sentence.length - 1)
        : sentence;
    return plain.toUpperCase();
  }
}

const _quotationTerms = [
  'Upon approval of this quotation, Zoom Group of Companies will issue the corresponding Tax Invoice for payment processing.',
  'Applicable VAT will be added upon issuance of the Tax Invoice.',
  'Full payment of the Tax Invoice and approval of the final artwork / mock-up are required to confirm the order and commence production.',
  'Delivery will be made to the client\'s confirmed address in Bahrain within 10 to 15 working days following payment and artwork approval.',
  'Changes requested after artwork approval or commencement of production may result in additional charges and revised delivery timelines.',
  'Custom-branded goods cannot be cancelled, returned or refunded once production has commenced.',
  'Minor variations in colour, print positioning and material finish may occur within normal manufacturing and printing tolerances.',
  'Approval of this quotation confirms acceptance of the quoted scope, pricing and above terms and conditions.',
];

Future<Uint8List> buildQuotationPdf(
  QuotationPrint quotation, {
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
  final document = pw.Document();
  document.addPage(
    pw.MultiPage(
      pageFormat: PdfPageFormat.a4,
      margin: const pw.EdgeInsets.fromLTRB(32, 18, 32, 14),
      header: (context) => _letterhead(letterhead, logoPng),
      footer: (context) => pw.Padding(
        padding: const pw.EdgeInsets.only(top: 8),
        child: pw.Image(
          pw.MemoryImage(footer),
          height: 46,
          fit: pw.BoxFit.fitWidth,
        ),
      ),
      build: (context) => [
        pw.Row(
          crossAxisAlignment: pw.CrossAxisAlignment.start,
          children: [
            pw.Container(
              color: navy,
              padding: const pw.EdgeInsets.symmetric(
                horizontal: 18,
                vertical: 12,
              ),
              child: pw.Text(
                'QUOTATION',
                style: pw.TextStyle(
                  color: PdfColors.white,
                  fontSize: 20,
                  fontWeight: pw.FontWeight.bold,
                ),
              ),
            ),
            pw.Spacer(),
            pw.Container(
              color: pale,
              padding: const pw.EdgeInsets.all(8),
              child: pw.Column(
                crossAxisAlignment: pw.CrossAxisAlignment.start,
                children: [
                  _meta('No:', quotation.number),
                  _meta('Date:', quotation.date),
                  _meta('Valid Until:', quotation.validUntil),
                  _meta('Account ID:', quotation.accountId),
                ],
              ),
            ),
          ],
        ),
        pw.SizedBox(height: 10),
        _labelTable(navy, line, [
          ['Client / Company', _dash(quotation.clientName)],
          ['Address', _dash(quotation.address)],
          ['Contact', _dash(quotation.contact)],
          ['Reference', _dash(quotation.reference)],
        ]),
        pw.SizedBox(height: 12),
        _heading(navy, '1. Quotation Scope'),
        pw.SizedBox(height: 4),
        pw.Text(
          _dash(quotation.scope),
          style: const pw.TextStyle(fontSize: 9),
        ),
        pw.SizedBox(height: 4),
        pw.Text(
          '*Following payment confirmation, orders will be ready and delivered within 10 to 15 working days.',
          style: pw.TextStyle(fontSize: 8, fontStyle: pw.FontStyle.italic),
        ),
        pw.SizedBox(height: 12),
        _heading(navy, '2. Commercial Items:'),
        pw.SizedBox(height: 6),
        pw.Table(
          border: pw.TableBorder.all(color: navy, width: 0.6),
          columnWidths: const {
            0: pw.FixedColumnWidth(28),
            1: pw.FlexColumnWidth(4),
            2: pw.FixedColumnWidth(42),
            3: pw.FixedColumnWidth(72),
            4: pw.FixedColumnWidth(78),
          },
          children: [
            pw.TableRow(
              decoration: const pw.BoxDecoration(color: PdfColors.white),
              children: [
                for (final label in const [
                  'No.',
                  'Description',
                  'Qty',
                  'Rate (BHD)',
                  'Amount (BHD)',
                ])
                  pw.Container(
                    color: navy,
                    padding: const pw.EdgeInsets.all(4),
                    child: pw.Text(
                      label,
                      style: pw.TextStyle(
                        color: PdfColors.white,
                        fontSize: 8,
                        fontWeight: pw.FontWeight.bold,
                      ),
                    ),
                  ),
              ],
            ),
            for (var index = 0; index < quotation.lines.length; index += 1)
              pw.TableRow(
                children: [
                  for (final value in [
                    '${index + 1}',
                    quotation.lines[index].description,
                    _quantity(quotation.lines[index].quantity),
                    quotation.lines[index].rate,
                    quotation.lines[index].amount,
                  ])
                    pw.Padding(
                      padding: const pw.EdgeInsets.all(4),
                      child: pw.Text(
                        value,
                        style: const pw.TextStyle(fontSize: 8),
                      ),
                    ),
                ],
              ),
          ],
        ),
        pw.Container(
          color: navy,
          padding: const pw.EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          child: pw.Row(
            children: [
              pw.Text(
                'Total Amount Quoted:',
                style: pw.TextStyle(
                  color: PdfColors.white,
                  fontSize: 10,
                  fontWeight: pw.FontWeight.bold,
                ),
              ),
              pw.Spacer(),
              pw.Text(
                quotation.total,
                style: pw.TextStyle(
                  color: PdfColors.white,
                  fontSize: 12,
                  fontWeight: pw.FontWeight.bold,
                ),
              ),
            ],
          ),
        ),
        pw.SizedBox(height: 8),
        pw.Center(
          child: pw.Text(
            'In words: ${quotation.words}',
            style: pw.TextStyle(fontSize: 8, fontWeight: pw.FontWeight.bold),
          ),
        ),
        pw.SizedBox(height: 12),
        _heading(navy, '3. Terms & Conditions:'),
        pw.SizedBox(height: 4),
        for (final term in _quotationTerms)
          pw.Padding(
            padding: const pw.EdgeInsets.only(bottom: 3),
            child: pw.Row(
              crossAxisAlignment: pw.CrossAxisAlignment.start,
              children: [
                pw.Container(
                  width: 3.5,
                  height: 3.5,
                  margin: const pw.EdgeInsets.only(top: 3, right: 6),
                  decoration: pw.BoxDecoration(
                    color: navy,
                    shape: pw.BoxShape.circle,
                  ),
                ),
                pw.Expanded(
                  child: pw.Text(term, style: const pw.TextStyle(fontSize: 8)),
                ),
              ],
            ),
          ),
        pw.NewPage(),
        _heading(navy, '4. Quotation Acceptance & Approval:'),
        pw.SizedBox(height: 6),
        pw.Text(
          'By signing below, the client accepts this quotation and agrees to the terms and conditions outlined above.',
          style: const pw.TextStyle(fontSize: 9),
        ),
        pw.SizedBox(height: 10),
        pw.Table(
          border: pw.TableBorder.all(color: navy, width: 0.6),
          children: [
            pw.TableRow(
              children: [
                for (final label in const [
                  'Approved By (Client Signature)',
                  'Company stamp / seal',
                ])
                  pw.Container(
                    color: navy,
                    padding: const pw.EdgeInsets.all(6),
                    child: pw.Text(
                      label,
                      style: pw.TextStyle(
                        color: PdfColors.white,
                        fontSize: 9,
                        fontWeight: pw.FontWeight.bold,
                      ),
                    ),
                  ),
              ],
            ),
            pw.TableRow(
              children: [
                for (var cell = 0; cell < 2; cell += 1)
                  pw.SizedBox(height: 78),
              ],
            ),
            pw.TableRow(
              children: [
                for (final label in const ['Name:', 'Date:'])
                  _signLabel(label),
              ],
            ),
            pw.TableRow(
              children: [
                for (final label in const ['Title / Designation:', 'Signature:'])
                  _signLabel(label),
              ],
            ),
          ],
        ),
      ],
    ),
  );
  return document.save();
}

pw.Widget _letterhead(Uint8List letterhead, Uint8List? logoPng) {
  return pw.Padding(
    padding: const pw.EdgeInsets.only(bottom: 12),
    child: pw.SizedBox(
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
    ),
  );
}

pw.Widget _heading(PdfColor navy, String text) {
  return pw.Text(
    text,
    style: pw.TextStyle(
      color: navy,
      fontWeight: pw.FontWeight.bold,
      fontSize: 11,
    ),
  );
}

pw.Widget _signLabel(String label) {
  return pw.Padding(
    padding: const pw.EdgeInsets.all(6),
    child: pw.Text(
      label,
      style: pw.TextStyle(fontSize: 8, fontWeight: pw.FontWeight.bold),
    ),
  );
}

String _dash(String value) {
  final trimmed = value.trim();
  return trimmed.isEmpty ? '-' : trimmed;
}

String _quantity(String value) {
  final trimmed = value.trim();
  final parsed = num.tryParse(trimmed);
  if (parsed == null) {
    return trimmed.isEmpty ? '-' : trimmed;
  }
  if (parsed == parsed.roundToDouble()) {
    return parsed.toInt().toString();
  }
  return trimmed;
}

pw.Widget _meta(String label, String value) {
  return pw.Padding(
    padding: const pw.EdgeInsets.only(bottom: 2),
    child: pw.Row(
      children: [
        pw.SizedBox(
          width: 70,
          child: pw.Text(
            label,
            style: pw.TextStyle(fontSize: 8, fontWeight: pw.FontWeight.bold),
          ),
        ),
        pw.Text(_dash(value), style: const pw.TextStyle(fontSize: 8)),
      ],
    ),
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
