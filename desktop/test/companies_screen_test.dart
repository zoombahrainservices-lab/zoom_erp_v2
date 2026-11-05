import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zoom_accounting/companies_screen.dart';
import 'package:zoom_accounting/invoice_word.dart';
import 'package:zoom_accounting/tax_invoice_docx.dart';
import 'package:zoom_accounting/tax_invoice_pdf.dart';
import 'package:zoom_accounting/verticals.dart';

void main() {
  test('a tax invoice uses the Zoom letterhead', () {
    final html = invoiceWordDocument(
      sellerName: 'Zoom Real Estate',
      number: 'INV-1',
      issueDate: '2026-10-31',
      customer: 'MI TECHNICAL TRADING CO. W.L.L.',
      address: 'Manama',
      contact: 'Ms Fathima',
      customerVat: '220020725600002',
      reference: 'Hire',
      description: 'Sale Invoices',
      lines: const [
        InvoiceWordLine(
          item: 'Service',
          quantity: '1',
          price: '1.000',
          vat: '0.000',
          amount: '1.000',
        ),
      ],
      subtotal: '1.000',
      vat: '0.000',
      total: '1.000',
    );
    expect(html, contains('TAX INVOICE'));
    expect(html, contains('31 October 2026'));
    expect(html, contains('Zoom Real Estate VAT No: 220012125900002'));
    expect(html, contains('Item Name / Description'));
    expect(html, contains('KHALEEJI BANK B.S.C.'));
    expect(html, contains('One Bahraini dinar only.'));
  });

  testWidgets('word and pdf use the tax invoice template', (tester) async {
    const invoice = TaxInvoicePrint(
      number: 'ZGC-SPT-261103',
      date: '3 November 2026',
      accountId: 'ZGC-SPT',
      sellerName: 'Zoom Sports',
      clientName: 'jjk',
      address: 'ug',
      contact: '-',
      reference: 'test 1',
      customerVat: 'sorcerer',
      description: 'test 1',
      lines: [
        InvoiceWordLine(
          item: 't',
          quantity: '1',
          price: '1111',
          vat: '111.100',
          amount: '1222.100',
        ),
      ],
      subtotal: '1111.000',
      vat: '111.100',
      total: '1222.100',
    );
    final word = await buildTaxInvoiceDocx(invoice);
    final text = String.fromCharCodes(word);
    expect(text, contains('ZGC-SPT-261103'));
    expect(text, contains('Zoom Sports VAT No: 220012125900002'));
    expect(text, contains('jjk'));
    expect(text.contains('Draft'), isFalse);
    expect(text.contains('name="image2.png"'), isTrue);
    expect(text.contains('name="image1.png"'), isTrue);
    expect(text.contains('name="image3.png"'), isTrue);
    final pdf = await buildTaxInvoicePdf(invoice);
    expect(String.fromCharCodes(pdf.take(5)), '%PDF-');
  });

  testWidgets('the companies page lists every vertical', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: CompaniesScreen(verticals: tradingVerticals),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Companies'), findsOneWidget);
    expect(find.text('Zoom Real Estate'), findsOneWidget);
    expect(find.text('Zoom Group of Companies'), findsOneWidget);
    expect(find.text('REA'), findsOneWidget);
  });
}
