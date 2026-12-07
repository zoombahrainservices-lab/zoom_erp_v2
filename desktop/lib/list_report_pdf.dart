import 'dart:typed_data';

import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

/// A further titled table printed under the main one.
class ListReportSection {
  const ListReportSection({
    required this.title,
    required this.headers,
    required this.rows,
    this.amountFrom = 0,
    this.boldRows = const {},
  });

  final String title;
  final List<String> headers;
  final List<List<String>> rows;
  final int amountFrom;
  final Set<int> boldRows;
}

/// The on-screen list, including its total row, on A4 landscape pages.
///
/// When [boldRows] is empty, the last data row is bold (typical totals row).
/// Each of [sections] follows as its own titled table.
Future<Uint8List> buildListReportPdf({
  required String title,
  required String companyName,
  required List<String> details,
  required List<String> headers,
  required List<List<String>> rows,
  int amountFrom = 0,
  Set<int> boldRows = const {},
  List<ListReportSection> sections = const [],
}) async {
  final navy = PdfColor.fromHex('#0E4F6B');
  final pale = PdfColor.fromHex('#F4F8FA');
  final line = PdfColor.fromHex('#D5DEE3');
  final defaultBold = rows.isEmpty ? <int>{} : {rows.length - 1};
  final strong = boldRows.isEmpty ? defaultBold : boldRows;
  pw.Widget table(
    List<String> headers,
    List<List<String>> rows,
    int amountFrom,
    Set<int> strong,
  ) => pw.TableHelper.fromTextArray(
    headers: headers,
    // The built-in Helvetica font writes WinAnsi bytes via Latin-1.
    // Encode the em dash in the VAT mapping notice as WinAnsi 0x97.
    data: [
      for (final row in rows)
        [for (final cell in row) cell.replaceAll('—', '\x97')],
    ],
    border: pw.TableBorder.all(color: line, width: 0.4),
    headerDecoration: pw.BoxDecoration(color: navy),
    headerStyle: pw.TextStyle(
      color: PdfColors.white,
      fontSize: 8,
      fontWeight: pw.FontWeight.bold,
    ),
    headerAlignment: pw.Alignment.centerLeft,
    cellPadding: const pw.EdgeInsets.symmetric(horizontal: 4, vertical: 3),
    cellStyle: const pw.TextStyle(fontSize: 8),
    oddRowDecoration: pw.BoxDecoration(color: pale),
    cellAlignments: {
      for (var index = amountFrom; index < headers.length; index += 1)
        index: pw.Alignment.centerRight,
    },
    textStyleBuilder: (index, data, rowNum) {
      // TableHelper includes the header in rowNum; boldRows indexes data.
      if (!strong.contains(rowNum - 1)) {
        return null;
      }
      return pw.TextStyle(fontSize: 8, fontWeight: pw.FontWeight.bold);
    },
  );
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
        table(headers, rows, amountFrom, strong),
        for (final section in sections) ...[
          pw.SizedBox(height: 16),
          pw.Text(
            section.title,
            style: pw.TextStyle(
              fontSize: 10,
              fontWeight: pw.FontWeight.bold,
              color: navy,
            ),
          ),
          pw.SizedBox(height: 6),
          table(
            section.headers,
            section.rows,
            section.amountFrom,
            section.boldRows,
          ),
        ],
      ],
    ),
  );
  return document.save();
}
