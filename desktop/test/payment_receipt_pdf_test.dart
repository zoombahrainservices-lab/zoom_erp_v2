import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:zoom_accounting/document_files.dart';
import 'package:zoom_accounting/invoice_word.dart';
import 'package:zoom_accounting/payment_receipt_pdf.dart';
import 'package:zoom_accounting/verticals.dart';

Map<String, dynamic> _receipt({Map<String, dynamic> extra = const {}}) {
  return {
    'id': 'receipt-1',
    'document_number': 'ZGC-REA-RCP-2026-000421',
    'receipt_date': '2026-12-07',
    'state': 'posted',
    'amount': '300.000',
    'bhd_paid': '300.000',
    'reference': 'CHQ 1182',
    'description': 'RENT FOR OCTOBER',
    'customer_name': 'Random Solutions WLL',
    'customer_address': 'Office 22, Bldg 645, Road 3625\nAdliya, Manama',
    'customer_tax_identifier': '',
    'company_legal_name': 'ZOOM REAL ESTATE AND ADVERTISING CO. W.L.L',
    'company_address': 'Office 12, Bldg 656, Road 3625, Block 336, Adliya',
    'company_phone': '38881091',
    'company_email': 'info@example.test',
    'company_tax_identifier': '220012125900002',
    'allocations': [
      {
        'invoice_number': 'ZGC-REA-INV-2025-000221',
        'amount': '300.000',
        'release_date': null,
      },
      {
        'invoice_number': 'ZGC-REA-INV-2025-000199',
        'amount': '50.000',
        'release_date': '2026-12-01',
      },
    ],
    ...extra,
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a receipt document prints the cash received and live invoices', () {
    final document = _receipt();
    final print = paymentReceiptPrint(
      document,
      verticalForDocument(
        '${document['document_number']}',
        '${document['company_legal_name']}',
      ),
    );
    expect(print.number, 'ZGC-REA-RCP-2026-000421');
    expect(print.date, writtenDate('2026-12-07'));
    expect(print.companyName, 'ZOOM REAL ESTATE AND ADVERTISING CO. W.L.L');
    expect(print.customerName, 'Random Solutions WLL');
    expect(print.amount, '300.000');
    expect(print.words, 'Three hundred Bahraini dinars only.');
    expect(print.accountId, 'ZGC-REA');
    // A released allocation no longer pays that invoice.
    expect(print.lines.map((line) => (line.item, line.amount)), [
      ('Invoice ZGC-REA-INV-2025-000221', '300.000'),
    ]);
    expect(print.reference, 'CHQ 1182');
    expect(print.description, 'RENT FOR OCTOBER');
    expect(print.reversed, isFalse);
  });

  test('a foreign settlement prints the BHD paid, not the carrying amount', () {
    final print = paymentReceiptPrint(
      _receipt(
        extra: {
          'amount': '377.000',
          'bhd_paid': '376.250',
          'state': 'reversed',
          'company_tax_identifier': '',
        },
      ),
      verticalForDocument('ZGC-REA-RCP-2026-000421', 'Zoom'),
    );
    expect(print.amount, '376.250');
    expect(print.lines.single.amount, '300.000');
    expect(print.reversed, isTrue);
    expect(print.companyTrn, zoomSellerVat);
  });

  test('a part not yet applied to an invoice prints as its own row', () {
    final print = paymentReceiptPrint(
      _receipt(
        extra: {
          'amount': '400.000',
          'bhd_paid': '400.000',
          'unallocated_amount': '100.000',
        },
      ),
      verticalForDocument('ZGC-REA-RCP-2026-000421', 'Zoom'),
    );
    expect(print.lines.map((line) => (line.item, line.amount)), [
      ('Invoice ZGC-REA-INV-2025-000221', '300.000'),
      ('Not yet applied to an invoice', '100.000'),
    ]);
    final unapplied = paymentReceiptPrint(
      _receipt(
        extra: {'allocations': <Object>[], 'unallocated_amount': '300.000'},
      ),
      verticalForDocument('ZGC-REA-RCP-2026-000421', 'Zoom'),
    );
    // With no invoice at all the pdf prints one "Payment received" row.
    expect(unapplied.lines, isEmpty);
  });

  test(
    'the payment receipt renders as a pdf, with and without contact details',
    () async {
      final logo = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
      );
      final vertical = verticalForDocument('ZGC-REA-RCP-2026-000421', 'Zoom');
      final full = await buildPaymentReceiptPdf(
        paymentReceiptPrint(_receipt(), vertical),
        logoPng: logo,
        stampPng: logo,
        signaturePng: logo,
      );
      expect(utf8.decode(full.sublist(0, 5), allowMalformed: true), '%PDF-');
      final bare = await buildPaymentReceiptPdf(
        paymentReceiptPrint(
          _receipt(
            extra: {
              'company_address': '',
              'company_phone': '',
              'company_email': '',
            },
          ),
          vertical,
        ),
      );
      expect(utf8.decode(bare.sublist(0, 5), allowMalformed: true), '%PDF-');
    },
  );
}
