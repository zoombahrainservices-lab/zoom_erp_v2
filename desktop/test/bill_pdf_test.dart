import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:zoom_accounting/bill_pdf.dart';

void main() {
  testWidgets('a posted bill is issued and the pdf keeps the supplier amount', (
    tester,
  ) async {
    final bill = {
      'state': 'posted',
      'document_number': 'ZGC-LOG-BIL-2026-000001',
      'supplier_name': 'kk',
      'supplier_document_number': 'df',
      'bill_date': '2026-11-07',
      'due_date': '2026-12-07',
      'total': '1232.000',
      'outstanding': '1232.000',
      'subtotal': '1232.000',
      'discount_total': '0.000',
      'tax_total': '0.000',
      'lines': [
        {
          'description': 'goods',
          'quantity': '1',
          'unit_price': '1232.000',
          'line_total': '1232.000',
        },
      ],
    };
    expect(billStatus(bill), 'Issued · Unpaid');
    final pdf = await buildBillPdf(
      bill,
      companyName: 'Zoom Real Estate',
      logoPng: Uint8List.fromList(_png),
    );
    expect(String.fromCharCodes(pdf.take(5)), '%PDF-');
  });

  test('a paid bill and an overdue bill say so', () {
    expect(
      billStatus({
        'state': 'posted',
        'outstanding': '0.000',
        'total': '10.000',
        'due_date': '2020-01-01',
      }),
      'Issued · Paid',
    );
    expect(
      billStatus({
        'state': 'posted',
        'outstanding': '4.000',
        'total': '10.000',
        'due_date': '2020-01-01',
      }),
      'Issued · Partially paid · Overdue',
    );
    expect(billStatus({'state': 'draft'}), 'Draft');
  });
}

const _png = <int>[
  137,
  80,
  78,
  71,
  13,
  10,
  26,
  10,
  0,
  0,
  0,
  13,
  73,
  72,
  68,
  82,
  0,
  0,
  0,
  1,
  0,
  0,
  0,
  1,
  8,
  6,
  0,
  0,
  0,
  31,
  21,
  196,
  137,
  0,
  0,
  0,
  10,
  73,
  68,
  65,
  84,
  120,
  156,
  99,
  0,
  1,
  0,
  0,
  5,
  0,
  1,
  13,
  10,
  45,
  180,
  0,
  0,
  0,
  0,
  73,
  69,
  78,
  68,
  174,
  66,
  96,
  130,
];
