import 'dart:convert';
import 'dart:typed_data';

import 'package:pdf/widgets.dart' as pw;

import 'logistics_invoice_pdf.dart';
import 'tax_invoice_docx.dart';
import 'tax_invoice_pdf.dart';

/// Selected invoices in the list order, then any selected invoice the current
/// filter no longer shows, in the order they were selected.
List<String> orderedSelectedIds(
  List<String> listedIds,
  Iterable<String> selected,
) {
  final wanted = selected.toSet();
  final seen = <String>{};
  final ordered = <String>[];
  for (final id in listedIds) {
    if (wanted.contains(id) && seen.add(id)) {
      ordered.add(id);
    }
  }
  for (final id in selected) {
    if (wanted.contains(id) && seen.add(id)) {
      ordered.add(id);
    }
  }
  return ordered;
}

bool invoicePackNeedsConfirm(Iterable<String> customerKeys) {
  return customerKeys.toSet().length > 1;
}

String invoicePackConfirmMessage(int invoiceCount, int customerCount) {
  final invoices = invoiceCount == 1 ? 'invoice' : 'invoices';
  final customers = customerCount == 1 ? 'customer' : 'customers';
  return 'These $invoiceCount $invoices are for $customerCount $customers. Download them as one PDF?';
}

String invoicePackFileName({
  required int count,
  required String singleNumber,
  required DateTime utcNow,
}) {
  if (count <= 1) {
    final name = singleNumber.trim().isEmpty ? 'invoice' : singleNumber.trim();
    return '$name.pdf';
  }
  final bahrain = utcNow.toUtc().add(const Duration(hours: 3));
  final year = bahrain.year.toString().padLeft(4, '0');
  final month = bahrain.month.toString().padLeft(2, '0');
  final day = bahrain.day.toString().padLeft(2, '0');
  return 'Zoom_Invoices_$year-$month-${day}_$count.pdf';
}

class InvoicePackItem {
  const InvoicePackItem({
    required this.invoice,
    required this.logistics,
    this.logoPng,
    this.stampPng,
    this.signaturePng,
  });

  final TaxInvoicePrint invoice;
  final bool logistics;
  final Uint8List? logoPng;
  final Uint8List? stampPng;
  final Uint8List? signaturePng;
}

/// One PDF. Each invoice is drawn by its own renderer and starts on a new page.
Future<Uint8List> buildInvoicePack(
  List<InvoicePackItem> items, {
  void Function(String message)? onProgress,
}) async {
  if (items.isEmpty) {
    throw const FormatException('Choose an invoice.');
  }
  final document = pw.Document();
  for (var index = 0; index < items.length; index += 1) {
    final item = items[index];
    onProgress?.call('Combining invoice ${index + 1} of ${items.length}...');
    await Future<void>.delayed(Duration.zero);
    if (item.logistics) {
      addLogisticsInvoicePdf(
        document,
        item.invoice,
        logoPng: item.logoPng,
        stampPng: item.stampPng,
        signaturePng: item.signaturePng,
      );
    } else {
      await addTaxInvoicePdf(
        document,
        item.invoice,
        logoPng: item.logoPng,
        stampPng: item.stampPng,
        signaturePng: item.signaturePng,
      );
    }
  }
  onProgress?.call('Saving the PDF...');
  await Future<void>.delayed(Duration.zero);
  final bytes = await document.save();
  if (bytes.length < 5 || latin1.decode(bytes.take(5).toList()) != '%PDF-') {
    throw const FormatException('The invoices could not be prepared.');
  }
  return bytes;
}

int pdfPageCount(List<int> bytes) {
  final text = latin1.decode(bytes, allowInvalid: true);
  return RegExp(r'/Type\s*/Page(?!s)').allMatches(text).length;
}
