import 'dart:typed_data';

import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

/// The on-screen list, including its total row, on A4 landscape pages.
Future<Uint8List> buildListReportPdf({
  required String title,
  required String companyName,
  required List<String> details,
  required List<String> headers,
  required List<List<String>> rows,
  int amountFrom = 0,
}) async {
  final navy = PdfColor.fromHex('#0E4F6B');
  final pale = PdfColor.fromHex('#F4F8FA');
  final line = PdfColor.fromHex('#D5DEE3');
  final totalIndex = rows.isEmpty ? -1 : rows.length - 1;
  final document = pw.Document();
  document.addPage(
    pw.MultiPage(
      pageFormat: PdfPageFormat.a4.landscape,
      margin: const pw.EdgeInsets.fromLTRB(28, 24, 28, 24),
      header: (context) => pw.Column(
        crossAxisAlignment: pw.CrossAxisAlignment.start,
        children: [
          pw.Text(
            companyName.trim().isEmpty ? title : companyName.trim(),
            style: pw.TextStyle(
              fontSize: 14,
              fontWeight: pw.FontWeight.bold,
              color: navy,
            ),
          ),
          pw.SizedBox(height: 2),
          pw.Text(
            title,
            style: pw.TextStyle(fontSize: 11, fontWeight: pw.FontWeight.bold),
          ),
          for (final detail in details) ...[
            pw.SizedBox(height: 2),
            pw.Text(detail, style: const pw.TextStyle(fontSize: 9)),
          ],
          pw.SizedBox(height: 8),
        ],
      ),
      footer: (context) => pw.Align(
        alignment: pw.Alignment.centerRight,
        child: pw.Text(
          'Page ${context.pageNumber} of ${context.pagesCount}',
          style: const pw.TextStyle(fontSize: 8),
        ),
      ),
      build: (context) => [
        pw.TableHelper.fromTextArray(
          headers: headers,
          data: rows,
          border: pw.TableBorder.all(color: line, width: 0.4),
          headerDecoration: pw.BoxDecoration(color: navy),
          headerStyle: pw.TextStyle(
            color: PdfColors.white,
            fontSize: 8,
            fontWeight: pw.FontWeight.bold,
          ),
          headerAlignment: pw.Alignment.centerLeft,
          cellPadding: const pw.EdgeInsets.symmetric(
            horizontal: 4,
            vertical: 3,
          ),
          cellStyle: const pw.TextStyle(fontSize: 8),
          oddRowDecoration: pw.BoxDecoration(color: pale),
          cellAlignments: {
            for (var index = amountFrom; index < headers.length; index += 1)
              index: pw.Alignment.centerRight,
          },
          textStyleBuilder: (index, data, rowNum) {
            if (rowNum != totalIndex) {
              return null;
            }
            return pw.TextStyle(fontSize: 8, fontWeight: pw.FontWeight.bold);
          },
        ),
      ],
    ),
  );
  return document.save();
}
