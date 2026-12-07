import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:zoom_accounting/invoice_word.dart';
import 'package:zoom_accounting/logistics_invoice_pdf.dart';
import 'package:zoom_accounting/tax_invoice_docx.dart';

void main() {
  test('a logistics invoice is its own pdf', () async {
    final logo = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
    );
    const invoice = TaxInvoicePrint(
      number: 'INV-6200-26',
      date: '2026-11-04',
      accountId: 'ZGC-LOG',
      sellerName: 'Zoom Logistics',
      clientName: 'FIRST BRIDGE FOR SPARE PARTS',
      address: 'BLDG. 4739, ST. 666, BLK. 606',
      contact: '38816222',
      reference: '',
      customerVat: '220012125900002',
      description: 'Road freight',
      lines: [
        InvoiceWordLine(
          item: 'ROAD FREIGHT CHARGES',
          quantity: '1',
          price: '185.000',
          vat: 'No VAT',
          amount: '185.000',
        ),
        InvoiceWordLine(
          item: 'CAUSEWAY TOLL CHARGES',
          quantity: '1',
          price: '5.500',
          vat: 'VAT 10%',
          amount: '5.500',
        ),
      ],
      subtotal: '190.500',
      vat: '0.550',
      total: '191.050',
      bank: InvoiceBank(
        title: 'Arab Bank',
        accountNumber: '2002-667224-510',
        bankName: 'ARAB BANK',
        iban: 'BH47 ARAB 0200 2667 2245 10',
      ),
    );
    final pdf = await buildLogisticsInvoicePdf(
      invoice,
      logoPng: Uint8List.fromList(logo),
      cargo: const LogisticsCargo(
        accountCode: '12010769',
        shipper: 'EXPRESS TRADING',
        shipperAddress: 'MUHARRAQ, Block 224, Building 23',
        consignee: 'FIRST BRIDGE FOR SPARE PARTS',
        consigneeAddress: 'BLDG. 4739, ST. 666, BLK. 606',
        weight: '584.000 KGS',
        volume: '1 CBM',
        packages: '1',
        jobNo: 'CL/750/26',
      ),
    );
    expect(String.fromCharCodes(pdf.take(5)), '%PDF-');
  });

  test('a draft logistics invoice omits an empty shipment', () async {
    const invoice = TaxInvoicePrint(
      number: draftNumberLabel,
      date: '10 November 2026',
      accountId: 'ZGC-LOG',
      sellerName: 'Zoom Logistics',
      clientName: 'AADITH VIJAYAN - 39991028',
      address: '',
      contact: '',
      reference: '',
      customerVat: '',
      description: 'psc',
      lines: [
        InvoiceWordLine(
          item: 'psc',
          quantity: '1',
          price: '1000',
          vat: 'VAT 10%',
          amount: '1100.000',
        ),
      ],
      subtotal: '1000.000',
      vat: '100.000',
      total: '1100.000',
      bank: InvoiceBank(
        title: 'alsalam',
        accountNumber: '312654987445544',
        bankName: 'alsalam',
        iban: '',
      ),
    );
    final pdf = await buildLogisticsInvoicePdf(invoice);
    expect(String.fromCharCodes(pdf.take(5)), '%PDF-');
  });
}
