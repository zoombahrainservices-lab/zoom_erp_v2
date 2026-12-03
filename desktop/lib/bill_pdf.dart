import 'dart:typed_data';

import 'date_fields.dart';
import 'document_images.dart';
import 'invoice_word.dart';
import 'ledger_api.dart';
import 'logo_png.dart';
import 'tax_invoice_docx.dart';
import 'tax_invoice_pdf.dart';
import 'verticals.dart';

/// Status shown on the bills table and on the downloaded bill.
String billStatus(Map<String, dynamic> row) {
  final state = '${row['state'] ?? ''}'.toLowerCase();
  if (state != 'posted') {
    return switch (state) {
      'draft' => 'Draft',
      'cancelled' => 'Cancelled',
      '' => '',
      _ => state,
    };
  }
  final open = '${row['outstanding'] ?? ''}'.trim();
  final total = '${row['total'] ?? ''}'.trim();
  final settlement = !_stillOpen(open)
      ? 'Paid'
      : total.isEmpty || open == total
      ? 'Unpaid'
      : 'Partially paid';
  final due = dateFromApi('${row['due_date'] ?? ''}');
  final today = DateTime.now();
  final start = DateTime(today.year, today.month, today.day);
  final overdue = _stillOpen(open) && due != null && due.isBefore(start);
  return overdue ? 'Issued · $settlement · Overdue' : 'Issued · $settlement';
}

bool _stillOpen(String outstanding) {
  return outstanding.isNotEmpty &&
      outstanding != '0' &&
      outstanding != '0.0' &&
      outstanding != '0.00' &&
      outstanding != '0.000';
}

/// The supplier bill uses the tax invoice page: letterhead, line table, totals, stamp, and footer.
Future<Uint8List> buildBillPdf(
  Map<String, dynamic> bill, {
  required String companyName,
  Uint8List? logoPng,
  LedgerApi? ledger,
  String? token,
  String? companyId,
}) async {
  final number = _text(bill['document_number'], empty: 'Assigned when posted');
  final vertical = verticalForDocument(number, companyName);
  final id = bill['id'];
  Uint8List? stamp;
  Uint8List? signature;
  var logo = logoPng;
  if (ledger != null &&
      token != null &&
      companyId != null &&
      id is String &&
      id.isNotEmpty) {
    final images = await resolveDocumentImages(
      ledger: ledger,
      token: token,
      companyId: companyId,
      sourceKind: 'bills',
      sourceId: id,
      legacyVertical: vertical,
    );
    logo ??= images.logo;
    stamp = images.marks.stamp;
    signature = images.marks.signature;
  } else {
    logo ??= await verticalLogoPng(officialGroupLogoAsset);
    final legacy = await legacyMarkImages(vertical);
    stamp = legacy.stamp;
    signature = legacy.signature;
  }
  final description = [
    _text(bill['description']),
    if (_text(bill['journal_reference']).isNotEmpty)
      'Journal: ${_text(bill['journal_reference'])}',
    'Outstanding: ${_text(bill['outstanding'])}',
  ].where((line) => line.isNotEmpty).join('\n');
  final items = bill['lines'];
  return buildTaxInvoicePdf(
    TaxInvoicePrint(
      number: number,
      date: writtenDate(_text(bill['bill_date'])),
      accountId: writtenDate(_text(bill['due_date'])),
      sellerName: vertical.name,
      clientName: _text(bill['supplier_name']),
      address: _text(bill['supply_date']).isEmpty
          ? '-'
          : writtenDate(_text(bill['supply_date'])),
      contact: billStatus(bill),
      reference: _text(bill['supplier_document_number'], empty: '-'),
      customerVat: '-',
      description: description.isEmpty ? '-' : description,
      lines: [
        if (items is List)
          for (final item in items)
            if (item is Map)
              InvoiceWordLine(
                item: _text(item['description'], empty: 'Item'),
                quantity: _text(item['quantity']),
                price: _text(item['unit_price']),
                vat: _text(item['tax_amount'], empty: '0.000'),
                amount: _text(item['line_total']),
              ),
      ],
      subtotal: _text(bill['subtotal']),
      vat: _text(bill['tax_total'], empty: '0.000'),
      total: _text(bill['total']),
    ),
    logoPng: logo,
    stampPng: stamp,
    signaturePng: signature,
    heading: '${bill['state'] ?? ''}'.toLowerCase() == 'draft'
        ? 'DRAFT SUPPLIER BILL'
        : 'SUPPLIER BILL',
    thirdLabel: 'Due:',
    partyLabel: 'Supplier',
    addressLabel: 'Supply date',
    contactLabel: 'Status',
    referenceLabel: 'Supplier invoice',
    vatLabel: 'Supplier VAT No:',
    descriptionLabel: 'Description:',
    discount: _text(bill['discount_total'], empty: '0.000'),
  );
}

/// A one-page expense voucher using the same letterhead as a supplier bill.
Future<Uint8List> buildExpensePdf(
  Map<String, dynamic> expense, {
  required String companyName,
  LedgerApi? ledger,
  String? token,
  String? companyId,
  Uint8List? logoPng,
}) async {
  final number = _text(expense['document_number'], empty: 'Draft');
  final method = switch ('${expense['payment_method'] ?? ''}') {
    'bank' => 'Bank',
    'cash' => 'Cash',
    'cheque' => 'Cheque',
    _ => '-',
  };
  final logo =
      logoPng ?? await companyLogoPng(ledger, token ?? '', companyId ?? '');
  final items = expense['lines'];
  final posted = '${expense['state'] ?? ''}'.toLowerCase() == 'posted';
  final payee = _text(
    expense['payee_name'],
    empty: _text(
      expense['customer_name'],
      empty: _text(expense['category_name'], empty: '-'),
    ),
  );
  return buildTaxInvoicePdf(
    TaxInvoicePrint(
      number: number,
      date: writtenDate(_text(expense['expense_date'])),
      accountId: method,
      sellerName: companyName.trim().isEmpty ? 'Expense' : companyName.trim(),
      clientName: payee,
      address: _text(expense['category_name'], empty: '-'),
      contact: posted ? 'Posted' : 'Draft',
      reference: _text(expense['reference'], empty: '-'),
      customerVat: '-',
      description: _text(expense['description'], empty: '-'),
      lines: [
        if (items is List)
          for (final item in items)
            if (item is Map)
              InvoiceWordLine(
                item: _text(item['description'], empty: 'Item'),
                quantity: _text(item['quantity']),
                price: _text(item['unit_price']),
                vat: _text(item['tax_amount'], empty: '0.000'),
                amount: _text(item['line_total']),
              ),
      ],
      subtotal: _text(expense['subtotal']),
      vat: _text(expense['tax_total'], empty: '0.000'),
      total: _text(expense['total']),
    ),
    logoPng: logo,
    heading: posted ? 'EXPENSE' : 'DRAFT EXPENSE',
    thirdLabel: 'Paid by:',
    partyLabel: 'Payee',
    addressLabel: 'Category',
    contactLabel: 'Status',
    referenceLabel: '',
    vatLabel: ' ',
    descriptionLabel: 'Description:',
    discount: _text(expense['discount_total'], empty: '0.000'),
  );
}

String _text(Object? value, {String empty = ''}) {
  final text = '$value'.trim();
  if (text.isEmpty || text == 'null') {
    return empty;
  }
  return text;
}
