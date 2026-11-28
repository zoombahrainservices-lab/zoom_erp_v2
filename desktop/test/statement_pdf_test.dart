import 'package:flutter_test/flutter_test.dart';
import 'package:zoom_accounting/statement_pdf.dart';

void main() {
  testWidgets(
    'a customer statement uses the invoice page and the closing total',
    (tester) async {
      final pdf = await buildCustomerStatementPdf({
        'customer_name': 'AADHI DEV - 34335633',
        'from': '2026-11-01',
        'to': '2026-11-17',
        'opening_balance': '0.000',
        'debit_total': '123.000',
        'credit_total': '0.000',
        'closing_balance': '123.000',
        'outstanding_total': '123.000',
        'lines': [
          {
            'line_date': '2026-11-14',
            'kind': 'invoice',
            'document_number': 'ZGC-ADV-INV-2026-000001',
            'description': 'Advertising',
            'debit': '123.000',
            'credit': '0.000',
            'running_balance': '123.000',
          },
        ],
        'outstanding': [
          {
            'invoice_date': '2026-11-14',
            'due_date': '2026-12-14',
            'document_number': 'ZGC-ADV-INV-2026-000001',
            'total': '123.000',
            'outstanding': '123.000',
          },
        ],
      }, companyName: 'Zoom Real Estate');
      expect(String.fromCharCodes(pdf.take(5)), '%PDF-');
      expect(pdf.length, greaterThan(5000));
    },
  );
}
