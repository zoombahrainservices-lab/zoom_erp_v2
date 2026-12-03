import 'dart:typed_data';

import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import 'money.dart';

Future<Uint8List> buildCommercialPdf({
  required String heading,
  required String notice,
  required String number,
  required String date,
  required String customer,
  required List<CommercialPdfLine> lines,
  String total = '',
  String address = '',
  String reference = '',
}) async {
  final document = pw.Document();
  final navy = PdfColor.fromInt(0x0B3A6A);
  document.addPage(
    pw.MultiPage(
      pageFormat: PdfPageFormat.a4,
      build: (context) => [
        pw.Container(
          color: navy,
          padding: const pw.EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: pw.Text(
            heading,
            style: pw.TextStyle(
              color: PdfColors.white,
              fontSize: 18,
              fontWeight: pw.FontWeight.bold,
            ),
          ),
        ),
        pw.SizedBox(height: 8),
        pw.Text(notice, style: const pw.TextStyle(fontSize: 10)),
        pw.SizedBox(height: 10),
        pw.Text('Number: ${number.isEmpty ? 'Draft' : number}'),
        pw.Text('Date: $date'),
        pw.Text('Customer: $customer'),
        if (address.isNotEmpty) pw.Text('Delivery address: $address'),
        if (reference.isNotEmpty) pw.Text('Invoice reference: $reference'),
        pw.SizedBox(height: 12),
        pw.TableHelper.fromTextArray(
          headers: const ['Description', 'Quantity', 'Amount'],
          data: [
            for (final line in lines) [line.description, line.quantity, line.amount],
          ],
          headerStyle: pw.TextStyle(fontWeight: pw.FontWeight.bold, color: PdfColors.white),
          headerDecoration: pw.BoxDecoration(color: navy),
          cellStyle: const pw.TextStyle(fontSize: 9),
        ),
        if (total.isNotEmpty) ...[
          pw.SizedBox(height: 8),
          pw.Align(
            alignment: pw.Alignment.centerRight,
            child: pw.Text('Total ${groupAmount(total)}', style: pw.TextStyle(fontWeight: pw.FontWeight.bold)),
          ),
        ],
      ],
    ),
  );
  return document.save();
}

class CommercialPdfLine {
  const CommercialPdfLine({
    required this.description,
    required this.quantity,
    this.amount = '',
  });

  final String description;
  final String quantity;
  final String amount;
}
