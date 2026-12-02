import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:zoom_accounting/invoice_pack.dart';
import 'package:zoom_accounting/invoice_word.dart';
import 'package:zoom_accounting/tax_invoice_docx.dart';
import 'package:zoom_accounting/tax_invoice_pdf.dart';

TaxInvoicePrint sample(String number, String client, int lines) {
  return TaxInvoicePrint(
    number: number,
    date: '30 November 2026',
    accountId: 'ZGC-REA',
    sellerName: 'Zoom Real Estate',
    clientName: client,
    address: 'Manama, Bahrain',
    contact: 'Accounts',
    reference: 'Shipment $number',
    customerVat: '200000000000003',
    description: 'Shipment handling',
    lines: [
      for (var index = 0; index < lines; index += 1)
        InvoiceWordLine(
          item: 'Handling line ${index + 1} for $number',
          quantity: '1',
          price: '10.000',
          vat: '1.000',
          amount: '11.000',
        ),
    ],
    subtotal: '10.000',
    vat: '1.000',
    total: '11.000',
  );
}

void main() {
  test('selection stays in list order and only mixed customers need confirmation', () {
    final selected = <String>{'c', 'a'};
    expect(
      orderedSelectedIds(['a', 'b', 'c', 'a'], selected),
      ['a', 'c'],
    );
    expect(invoicePackNeedsConfirm(['harbour', 'harbour']), isFalse);
    expect(invoicePackNeedsConfirm(['harbour', 'atlas']), isTrue);
    expect(
      invoicePackConfirmMessage(5, 2),
      'These 5 invoices are for 2 customers. Download them as one PDF?',
    );
  });

  test('one invoice keeps its filename and several use the dated pack name', () {
    expect(
      invoicePackFileName(
        count: 1,
        singleNumber: 'ZGC-REA-INV-2026-000152',
        utcNow: DateTime.utc(2026, 11, 30, 12),
      ),
      'ZGC-REA-INV-2026-000152.pdf',
    );
    expect(
      invoicePackFileName(
        count: 5,
        singleNumber: 'unused',
        utcNow: DateTime.utc(2026, 11, 30, 12),
      ),
      'Zoom_Invoices_2026-11-30_5.pdf',
    );
    expect(
      invoicePackFileName(
        count: 5,
        singleNumber: 'unused',
        utcNow: DateTime.utc(2026, 11, 30, 21, 30),
      ),
      'Zoom_Invoices_2026-12-01_5.pdf',
    );
  });

  test('an empty pack is not a PDF', () {
    expect(buildInvoicePack(const []), throwsA(isA<FormatException>()));
  });

  testWidgets('a two-page invoice followed by a one-page invoice is three pages', (
    tester,
  ) async {
    Future<int> pages(int lines) async {
      final bytes = await buildTaxInvoicePdf(sample('INV-LONG-2PAGE', 'Harbour Customer', lines));
      return pdfPageCount(bytes);
    }

    var lines = 1;
    var longPages = await pages(lines);
    while (longPages < 2 && lines < 80) {
      lines += 1;
      longPages = await pages(lines);
    }
    expect(longPages, 2);
    final short = sample('INV-SHORT-1PAGE', 'Atlas Customer', 1);
    expect(pdfPageCount(await buildTaxInvoicePdf(short)), 1);

    final document = pw.Document();
    await addTaxInvoicePdf(document, sample('INV-LONG-2PAGE', 'Harbour Customer', lines));
    await addTaxInvoicePdf(document, short);
    final packed = await document.save();
    expect(String.fromCharCodes(packed.take(5)), '%PDF-');
    expect(pdfPageCount(packed), 3);
    final streams = _contentStreams(packed);
    expect(streams, hasLength(3));
    expect(streams[0].contains('Harbour'), isTrue);
    expect(streams[0].contains('INV-LONG'), isTrue);
    expect(streams[0].contains('[(1)]TJ'), isTrue);
    expect(streams[1].contains('Atlas'), isFalse);
    expect(streams[1].contains('Harbour'), isFalse);
    expect(streams[1].contains('[(2)]TJ'), isTrue);
    expect(streams[2].contains('Atlas'), isTrue);
    expect(streams[2].contains('INV-SHORT'), isTrue);
    expect(streams[2].contains('[(3)]TJ'), isTrue);
    expect(streams.join().contains('Zoom_Invoices'), isFalse);
  });
}

List<String> _contentStreams(List<int> bytes) {
  final streams = <String>[];
  var cursor = 0;
  while (cursor < bytes.length) {
    final start = _indexOf(bytes, utf8.encode('stream'), cursor);
    if (start < 0) {
      break;
    }
    var dataStart = start + 'stream'.length;
    if (dataStart + 1 < bytes.length && bytes[dataStart] == 13 && bytes[dataStart + 1] == 10) {
      dataStart += 2;
    } else if (dataStart < bytes.length && bytes[dataStart] == 10) {
      dataStart += 1;
    }
    final end = _indexOf(bytes, utf8.encode('endstream'), dataStart);
    if (end < 0) {
      break;
    }
    var dataEnd = end;
    if (dataEnd > dataStart && bytes[dataEnd - 1] == 10) {
      dataEnd -= 1;
    }
    if (dataEnd > dataStart && bytes[dataEnd - 1] == 13) {
      dataEnd -= 1;
    }
    try {
      final text = latin1.decode(zlib.decode(bytes.sublist(dataStart, dataEnd)), allowInvalid: true);
      if (text.contains('BT /F')) {
        streams.add(text);
      }
    } catch (_) {}
    cursor = end + 'endstream'.length;
  }
  return streams;
}

int _indexOf(List<int> data, List<int> needle, int from) {
  for (var index = from; index <= data.length - needle.length; index += 1) {
    var matches = true;
    for (var offset = 0; offset < needle.length; offset += 1) {
      if (data[index + offset] != needle[offset]) {
        matches = false;
        break;
      }
    }
    if (matches) {
      return index;
    }
  }
  return -1;
}
