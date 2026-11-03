import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zoom_accounting/companies_screen.dart';
import 'package:zoom_accounting/invoice_word.dart';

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

  testWidgets('the companies page lists every vertical', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(child: CompaniesScreen()),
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
