import 'package:flutter/services.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import 'invoice_word.dart';
import 'money.dart';
import 'pdf_images.dart';

/// One row of a payment receipt: the invoice it pays, or the part of the
/// payment not applied to an invoice. Amounts are the server's BHD text.
class PaymentReceiptLine {
  const PaymentReceiptLine({required this.item, required this.amount});

  final String item;
  final String amount;
}

/// What a customer payment receipt prints. Amounts are the server's BHD text.
class PaymentReceiptPrint {
  const PaymentReceiptPrint({
    required this.number,
    required this.date,
    required this.accountId,
    required this.companyName,
    required this.companyTrn,
    required this.customerName,
    required this.customerAddress,
    required this.customerVat,
    required this.lines,
    required this.reference,
    required this.description,
    required this.amount,
    this.reversed = false,
  });

  final String number;
  final String date;
  final String accountId;
  final String companyName;
  final String companyTrn;
  final String customerName;
  final String customerAddress;
  final String customerVat;

  /// The invoices this payment settles, in the order the server lists them.
  final List<PaymentReceiptLine> lines;
  final String reference;
  final String description;
  final String amount;
  final bool reversed;

  String get words => bhdInWords(amount);
}

Future<Uint8List>? _letterheadPng;
Future<Uint8List>? _footerPng;

Future<Uint8List> _cachedLetterheadPng() {
  return _letterheadPng ??= rootBundle
      .load('assets/templates/letterhead.png')
      .then((data) => data.buffer.asUint8List());
}

Future<Uint8List> _cachedFooterPng() {
  return _footerPng ??= rootBundle
      .load('assets/templates/footer.png')
      .then((data) => data.buffer.asUint8List());
}

/// A payment receipt laid out like the tax invoice (tax_invoice_pdf.dart):
/// the same letterhead, heading block, customer table, line table, total box,
/// marks and footer, so the two documents read as one set.
Future<Uint8List> buildPaymentReceiptPdf(
  PaymentReceiptPrint receipt, {
  Uint8List? logoPng,
  Uint8List? stampPng,
  Uint8List? signaturePng,
}) async {
  final letterhead = await _cachedLetterheadPng();
  final footer = await _cachedFooterPng();
  final navy = PdfColor.fromHex('#0E4F6B');
  final pale = PdfColor.fromHex('#F3F6F8');
  final line = PdfColor.fromHex('#D5DEE3');
  final rows = receipt.lines.isEmpty
      ? [PaymentReceiptLine(item: 'Payment received', amount: receipt.amount)]
      : receipt.lines;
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
          pw.Image(sharedPdfImage(footer), height: 36, fit: pw.BoxFit.fitWidth),
        ],
      ),
      build: (context) => [
        pw.Column(
          crossAxisAlignment: pw.CrossAxisAlignment.stretch,
          children: [
            pw.SizedBox(
              height: 62,
              child: pw.Row(
                crossAxisAlignment: pw.CrossAxisAlignment.center,
                children: [
                  pw.Expanded(
                    flex: 3,
                    child: pw.Align(
                      alignment: pw.Alignment.centerLeft,
                      child: pw.Image(
                        sharedPdfImage(letterhead),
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
                              sharedPdfImage(logoPng),
                              height: 32,
                              fit: pw.BoxFit.contain,
                            ),
                    ),
                  ),
                ],
              ),
            ),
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
                    'PAYMENT RECEIPT',
                    style: pw.TextStyle(
                      color: PdfColors.white,
                      fontSize: 18,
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
                      _meta('No:', receipt.number),
                      _meta('Date:', receipt.date),
                      _meta('Account ID:', receipt.accountId),
                    ],
                  ),
                ),
              ],
            ),
            if (receipt.reversed) ...[
              pw.SizedBox(height: 6),
              pw.Text(
                'REVERSED',
                style: pw.TextStyle(
                  color: PdfColors.red800,
                  fontSize: 11,
                  fontWeight: pw.FontWeight.bold,
                ),
              ),
            ],
            pw.SizedBox(height: 10),
            pw.Text(
              '${receipt.companyName} VAT No: ${receipt.companyTrn}',
              style: pw.TextStyle(fontSize: 9, color: navy),
            ),
            pw.SizedBox(height: 8),
            _labelTable(navy, line, [
              [
                'Received From',
                receipt.customerName.trim().isEmpty
                    ? '-'
                    : receipt.customerName,
              ],
              [
                'Address',
                receipt.customerAddress.trim().isEmpty
                    ? '-'
                    : receipt.customerAddress,
              ],
              [
                'Reference',
                receipt.reference.trim().isEmpty ? '-' : receipt.reference,
              ],
              [
                'Customer VAT No:',
                receipt.customerVat.trim().isEmpty ? '-' : receipt.customerVat,
              ],
            ]),
            pw.SizedBox(height: 10),
            pw.Table(
              border: pw.TableBorder.all(color: navy, width: 0.6),
              columnWidths: const {
                0: pw.FixedColumnWidth(28),
                1: pw.FlexColumnWidth(4),
                2: pw.FixedColumnWidth(100),
              },
              children: [
                pw.TableRow(
                  decoration: pw.BoxDecoration(color: navy),
                  children: [
                    for (final (column, title) in const [
                      'No.',
                      'Payment For',
                      'Amount (BHD)',
                    ].indexed)
                      _cell(
                        title,
                        right: column == 2,
                        style: pw.TextStyle(
                          color: PdfColors.white,
                          fontSize: 8,
                          fontWeight: pw.FontWeight.bold,
                        ),
                      ),
                  ],
                ),
                for (final (index, row) in rows.indexed)
                  pw.TableRow(
                    children: [
                      _cell('${index + 1}'),
                      _cell(row.item),
                      _cell(groupAmount(row.amount), right: true),
                    ],
                  ),
              ],
            ),
            pw.SizedBox(height: 8),
            pw.Align(
              alignment: pw.Alignment.centerRight,
              child: pw.SizedBox(
                width: 180,
                child: pw.Table(
                  border: pw.TableBorder.all(color: line, width: 0.4),
                  children: [
                    pw.TableRow(
                      decoration: pw.BoxDecoration(color: navy),
                      children: [
                        _cell('Amount Received:', style: _totalStyle),
                        _cell(
                          groupAmount(receipt.amount),
                          right: true,
                          style: _totalStyle,
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            pw.SizedBox(height: 8),
            pw.Align(
              alignment: pw.Alignment.centerRight,
              child: pw.Text(
                'In words: ${receipt.words}',
                style: const pw.TextStyle(fontSize: 8),
              ),
            ),
            if (signaturePng != null || stampPng != null) ...[
              pw.SizedBox(height: 4),
              _marks(signaturePng, stampPng),
            ],
            pw.SizedBox(height: 10),
            pw.Text(
              'Payment Details:',
              style: pw.TextStyle(
                color: navy,
                fontWeight: pw.FontWeight.bold,
                fontSize: 10,
              ),
            ),
            pw.Text(
              receipt.description.trim().isEmpty ? '-' : receipt.description,
              style: const pw.TextStyle(fontSize: 9),
            ),
            pw.SizedBox(height: 12),
            pw.Text(
              'Thank you for your payment.',
              style: pw.TextStyle(color: navy, fontSize: 9),
            ),
          ],
        ),
      ],
    ),
  );
  return document.save();
}

final _totalStyle = pw.TextStyle(
  fontSize: 8,
  color: PdfColors.white,
  fontWeight: pw.FontWeight.bold,
);

pw.Widget _cell(String text, {bool right = false, pw.TextStyle? style}) {
  return pw.Padding(
    padding: const pw.EdgeInsets.all(4),
    child: pw.Align(
      alignment: right ? pw.Alignment.centerRight : pw.Alignment.centerLeft,
      child: pw.Text(
        text,
        textAlign: right ? pw.TextAlign.right : pw.TextAlign.left,
        style: style ?? const pw.TextStyle(fontSize: 8),
      ),
    ),
  );
}

pw.Widget _marks(Uint8List? signature, Uint8List? stamp) {
  return pw.Align(
    alignment: pw.Alignment.centerRight,
    child: pw.Row(
      mainAxisSize: pw.MainAxisSize.min,
      crossAxisAlignment: pw.CrossAxisAlignment.end,
      children: [
        if (signature != null)
          pw.Image(
            sharedPdfImage(signature),
            height: 42,
            fit: pw.BoxFit.contain,
          ),
        if (signature != null && stamp != null) pw.SizedBox(width: 8),
        if (stamp != null)
          pw.Image(sharedPdfImage(stamp), height: 88, fit: pw.BoxFit.contain),
      ],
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
          width: 62,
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
