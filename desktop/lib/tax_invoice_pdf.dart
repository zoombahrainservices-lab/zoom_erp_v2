import 'package:flutter/services.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import 'invoice_word.dart';
import 'tax_invoice_docx.dart';

Future<Uint8List> buildTaxInvoicePdf(
  TaxInvoicePrint invoice, {
  Uint8List? logoPng,
  Uint8List? stampPng,
  Uint8List? signaturePng,
}) async {
  final template = await taxInvoiceTemplate();
  final letterhead = (await rootBundle.load('assets/templates/letterhead.png'))
      .buffer
      .asUint8List();
  final footer = (await rootBundle.load('assets/templates/footer.png')).buffer
      .asUint8List();
  final stamp = stampPng ?? templateImage(template, 'word/media/image6.png');
  final signature =
      signaturePng ?? templateImage(template, 'word/media/image5.png');
  final navy = PdfColor.fromHex('#0E4F6B');
  final pale = PdfColor.fromHex('#F3F6F8');
  final line = PdfColor.fromHex('#D5DEE3');
  final document = pw.Document();
  document.addPage(
    pw.Page(
      pageFormat: PdfPageFormat.a4,
      margin: const pw.EdgeInsets.fromLTRB(32, 18, 32, 14),
      build: (context) {
        return pw.Column(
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
                    'TAX INVOICE',
                    style: pw.TextStyle(
                      color: PdfColors.white,
                      fontSize: 18,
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
                      _meta('No:', invoice.number),
                      _meta('Date:', invoice.date),
                      _meta('Account ID:', invoice.accountId),
                    ],
                  ),
                ),
              ],
            ),
            pw.SizedBox(height: 10),
            pw.Text(
              '${invoice.sellerName} VAT No: $zoomSellerVat',
              style: pw.TextStyle(fontSize: 9, color: navy),
            ),
            pw.SizedBox(height: 8),
            _labelTable(navy, line, [
              ['Client / Company', invoice.clientName],
              [
                'Address',
                invoice.address.trim().isEmpty ? '-' : invoice.address,
              ],
              [
                'Contact',
                invoice.contact.trim().isEmpty ? '-' : invoice.contact,
              ],
              [
                'Reference',
                invoice.reference.trim().isEmpty ? '-' : invoice.reference,
              ],
              [
                'Customer VAT No:',
                invoice.customerVat.trim().isEmpty ? '-' : invoice.customerVat,
              ],
            ]),
            pw.SizedBox(height: 10),
            pw.Table(
              border: pw.TableBorder.all(color: navy, width: 0.6),
              columnWidths: const {
                0: pw.FixedColumnWidth(28),
                1: pw.FlexColumnWidth(4),
                2: pw.FixedColumnWidth(40),
                3: pw.FixedColumnWidth(70),
                4: pw.FixedColumnWidth(55),
                5: pw.FixedColumnWidth(70),
              },
              children: [
                pw.TableRow(
                  decoration: pw.BoxDecoration(color: navy),
                  children: [
                    for (final label in const [
                      'No.',
                      'Item Name / Description',
                      'Qty',
                      'Price / Unit (BHD)',
                      'VAT',
                      'Amount (BHD)',
                    ])
                      pw.Padding(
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
                for (var index = 0; index < invoice.lines.length; index += 1)
                  pw.TableRow(
                    children: [
                      for (final value in [
                        '${index + 1}',
                        invoice.lines[index].item,
                        invoice.lines[index].quantity,
                        invoice.lines[index].price,
                        invoice.lines[index].vat,
                        invoice.lines[index].amount,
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
            pw.SizedBox(height: 8),
            pw.Align(
              alignment: pw.Alignment.centerRight,
              child: pw.SizedBox(
                width: 180,
                child: pw.Table(
                  border: pw.TableBorder.all(color: line, width: 0.4),
                  children: [
                    _totalRow('Subtotal:', invoice.subtotal, navy, false),
                    _totalRow('VAT:', invoice.vat, navy, false),
                    _totalRow('Total:', invoice.total, navy, true),
                  ],
                ),
              ),
            ),
            pw.SizedBox(height: 8),
            pw.Align(
              alignment: pw.Alignment.centerRight,
              child: pw.Text(
                'In words: ${invoice.words}',
                style: const pw.TextStyle(fontSize: 8),
              ),
            ),
            pw.SizedBox(height: 10),
            pw.Text(
              'Invoice Description:',
              style: pw.TextStyle(
                color: navy,
                fontWeight: pw.FontWeight.bold,
                fontSize: 10,
              ),
            ),
            pw.Text(
              invoice.description.trim().isEmpty ? '-' : invoice.description,
              style: const pw.TextStyle(fontSize: 9),
            ),
            pw.SizedBox(height: 10),
            pw.Row(
              crossAxisAlignment: pw.CrossAxisAlignment.start,
              children: [
                pw.SizedBox(
                  width: 260,
                  child: pw.Column(
                    crossAxisAlignment: pw.CrossAxisAlignment.start,
                    children: [
                      pw.Text(
                        'Bank Details:',
                        style: pw.TextStyle(
                          color: navy,
                          fontWeight: pw.FontWeight.bold,
                          fontSize: 10,
                        ),
                      ),
                      pw.SizedBox(height: 4),
                      _labelTable(navy, line, const [
                        ['Al Salam Bank Details', ''],
                        ['Account Number:', '0100507417001'],
                        ['Bank Name:', 'KHALEEJI BANK B.S.C.'],
                        ['IBAN:', 'BH37KHCB00100507417001'],
                        ['SWIFT Code:', 'KHCBBHBM'],
                      ]),
                    ],
                  ),
                ),
                pw.Spacer(),
                pw.Row(
                  crossAxisAlignment: pw.CrossAxisAlignment.end,
                  children: [
                    if (signature != null)
                      pw.Image(pw.MemoryImage(signature), height: 42),
                    if (signature != null && stamp != null)
                      pw.SizedBox(width: 8),
                    if (stamp != null)
                      pw.Image(pw.MemoryImage(stamp), height: 88),
                  ],
                ),
              ],
            ),
            pw.SizedBox(height: 12),
            pw.Text(
              'Thank you for using our services.',
              style: pw.TextStyle(color: navy, fontSize: 9),
            ),
            pw.Spacer(),
            pw.Image(
              pw.MemoryImage(footer),
              height: 46,
              fit: pw.BoxFit.fitWidth,
            ),
          ],
        );
      },
    ),
  );
  return document.save();
}

pw.Widget _meta(String label, String value) {
  return pw.Padding(
    padding: const pw.EdgeInsets.only(bottom: 2),
    child: pw.Row(
      children: [
        pw.SizedBox(
          width: 62,
          child: pw.Text(
            label,
            style: pw.TextStyle(fontSize: 8, fontWeight: pw.FontWeight.bold),
          ),
        ),
        pw.Text(value, style: const pw.TextStyle(fontSize: 8)),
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
