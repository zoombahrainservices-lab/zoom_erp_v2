import 'package:flutter_test/flutter_test.dart';
import 'package:zoom_accounting/quotation_pdf.dart';

void main() {
  test('a quotation total is written in full', () {
    const quotation = QuotationPrint(
      number: 'ZGC-OPS-00004',
      date: '28 October 2026',
      validUntil: '28 November 2026',
      accountId: 'ZGC-EVN',
      clientName: 'MI TECHNICAL TRADING CO. W.L.L.',
      address: 'Al Juffair, Kingdom of Bahrain',
      contact: 'Mr. Muhammed, CEO',
      reference: 'Staff UMRA follow-up',
      scope: 'test q',
      lines: [
        QuotationPrintLine(
          description: 'test',
          quantity: '1.0000',
          rate: '2222.000',
          amount: '2222.000',
        ),
      ],
      total: '2222.000',
    );
    expect(
      quotation.words,
      'TWO THOUSAND TWO HUNDRED AND TWENTY-TWO BAHRAINI DINARS ONLY',
    );
  });

  testWidgets('a quotation pdf uses the invoice letterhead', (tester) async {
    const quotation = QuotationPrint(
      number: 'ZGC-OPS-00004',
      date: '28 October 2026',
      validUntil: '28 November 2026',
      accountId: 'ZGC-EVN',
      clientName: 'MI TECHNICAL TRADING CO. W.L.L.',
      address: 'Al Juffair',
      contact: 'Mr. Muhammed',
      reference: 'Staff UMRA follow-up',
      scope: 'test q',
      lines: [
        QuotationPrintLine(
          description: 'test',
          quantity: '1',
          rate: '2222.000',
          amount: '2222.000',
        ),
      ],
      total: '2222.000',
    );
    final pdf = await buildQuotationPdf(quotation);
    expect(String.fromCharCodes(pdf.take(5)), '%PDF-');
    expect(pdf.length, greaterThan(10000));
  });
}
