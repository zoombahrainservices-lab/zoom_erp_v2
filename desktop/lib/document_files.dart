import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'document_images.dart';
import 'invoice_word.dart';
import 'ledger_api.dart';
import 'local_files.dart';
import 'logo_png.dart';
import 'money.dart';
import 'party_form.dart';
import 'logistics_invoice_pdf.dart';
import 'payment_receipt_pdf.dart';
import 'quotation_pdf.dart';
import 'sales_api.dart';
import 'tax_invoice_docx.dart';
import 'tax_invoice_pdf.dart';
import 'verticals.dart';
import 'zoom_design.dart';

class SavedDocumentFile {
  const SavedDocumentFile({required this.name, required this.bytes});

  final String name;
  final List<int> bytes;
}

/// PDF or Word for an invoice, quotation, or receipt. Supplier bills are excluded.
Future<SavedDocumentFile> customerDocumentFile({
  required SalesApi sales,
  required String token,
  required String companyId,
  required String companyName,
  required String collection,
  required String id,
  required String number,
  required bool word,
  LedgerApi? ledger,
}) async {
  if (collection == 'bills') {
    throw const FormatException('A supplier bill is downloaded as a PDF.');
  }
  final safeNumber = number.trim().isEmpty ? 'document' : number.trim();
  final document = await sales.document(token, companyId, collection, id);
  if (!word && collection == 'receipts') {
    final vertical = _vertical(document, companyName);
    final legacy = await legacyMarkImages(vertical);
    return SavedDocumentFile(
      name: sanitizeDownloadName('$safeNumber.pdf'),
      bytes: await buildPaymentReceiptPdf(
        paymentReceiptPrint(document, vertical),
        logoPng: await companyLogoPng(ledger, token, companyId),
        stampPng: legacy.stamp,
        signaturePng: legacy.signature,
      ),
    );
  }
  final bytes = word
      ? await _word(collection, document, companyName, token, companyId, ledger)
      : await _pdf(collection, document, companyName, token, companyId, ledger);
  final extension = word
      ? collection == 'invoices'
            ? 'docx'
            : 'doc'
      : 'pdf';
  return SavedDocumentFile(
    name: sanitizeDownloadName('$safeNumber.$extension'),
    bytes: bytes,
  );
}

Widget documentFileActions({
  required bool word,
  required bool busy,
  required VoidCallback onPdf,
  required VoidCallback onWord,
  VoidCallback? onShare,
}) {
  return Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      ZoomQuietButton(label: 'PDF', onPressed: busy ? null : onPdf),
      if (word) ...[
        const SizedBox(width: ZoomSpace.chip),
        ZoomQuietButton(label: 'Word', onPressed: busy ? null : onWord),
      ],
      if (onShare != null) ...[
        const SizedBox(width: ZoomSpace.chip),
        ZoomQuietButton(label: 'Share', onPressed: busy ? null : onShare),
      ],
    ],
  );
}

Future<List<int>> _pdf(
  String collection,
  Map<String, dynamic> document,
  String companyName,
  String token,
  String companyId,
  LedgerApi? ledger,
) async {
  final vertical = _vertical(document, companyName);
  final id = '${document['id'] ?? ''}'.trim();
  if (collection == 'invoices' && ledger != null && id.isNotEmpty) {
    final images = await resolveDocumentImages(
      ledger: ledger,
      token: token,
      companyId: companyId,
      sourceKind: 'customer-invoices',
      sourceId: id,
      legacyVertical: vertical,
    );
    return _salesInvoicePdf(
      document,
      vertical,
      logo: images.logo,
      stamp: images.marks.stamp,
      signature: images.marks.signature,
    );
  }
  final logo = await companyLogoPng(ledger, token, companyId);
  if (collection == 'quotations') {
    final legacy = await legacyMarkImages(vertical);
    return buildQuotationPdf(
      _quotation(document, vertical),
      logoPng: logo,
      stampPng: legacy.stamp,
      signaturePng: legacy.signature,
    );
  }
  final legacy = await legacyMarkImages(vertical);
  if (collection == 'invoices') {
    return _salesInvoicePdf(
      document,
      vertical,
      logo: logo,
      stamp: legacy.stamp,
      signature: legacy.signature,
    );
  }
  return buildTaxInvoicePdf(
    _invoice(document, vertical),
    logoPng: logo,
    stampPng: legacy.stamp,
    signaturePng: legacy.signature,
  );
}

Future<Uint8List> _salesInvoicePdf(
  Map<String, dynamic> document,
  Vertical vertical, {
  Uint8List? logo,
  Uint8List? stamp,
  Uint8List? signature,
}) async {
  final invoice = _invoice(document, vertical);
  if (vertical.id != 'logistics') {
    return buildTaxInvoicePdf(
      invoice,
      logoPng: logo,
      stampPng: stamp,
      signaturePng: signature,
    );
  }
  return buildLogisticsInvoicePdf(
    invoice,
    logoPng: await verticalLogoPng(vertical.logoAsset),
    stampPng: stamp,
    signaturePng: signature,
  );
}

Future<List<int>> _word(
  String collection,
  Map<String, dynamic> document,
  String companyName,
  String token,
  String companyId,
  LedgerApi? ledger,
) async {
  final vertical = _vertical(document, companyName);
  if (collection == 'invoices') {
    final id = '${document['id'] ?? ''}'.trim();
    final images = ledger == null || id.isEmpty
        ? null
        : await resolveDocumentImages(
            ledger: ledger,
            token: token,
            companyId: companyId,
            sourceKind: 'customer-invoices',
            sourceId: id,
            legacyVertical: vertical,
          );
    final logo = images?.logo ?? await companyLogoPng(ledger, token, companyId);
    final legacy = images == null ? await legacyMarkImages(vertical) : null;
    return buildTaxInvoiceDocx(
      _invoice(document, vertical),
      logoPng: logo,
      stampPng: images?.marks.stamp ?? legacy?.stamp,
    );
  }
  final print = collection == 'quotations'
      ? _quotation(document, vertical)
      : null;
  final lines = collection == 'receipts'
      ? _receiptLines(document)
      : [
          for (final line in print!.lines)
            InvoiceWordLine(
              item: line.description,
              quantity: line.quantity,
              price: line.rate,
              vat: '0.000',
              amount: line.amount,
            ),
        ];
  final seller = _text(document['company_legal_name']).isEmpty
      ? vertical.name
      : _text(document['company_legal_name']);
  final html = invoiceWordDocument(
    heading: collection == 'quotations' ? 'QUOTATION' : 'RECEIPT',
    sellerName: seller,
    number: invoiceDisplayNumber(
      document['document_number'] as String?,
      vertical.code,
    ),
    issueDate: _text(document['quotation_date'] ?? document['receipt_date']),
    customer: _text(document['customer_name']),
    address: _text(document['customer_address']),
    contact: _text(document['contact_name']),
    customerVat: _text(document['customer_tax_identifier']),
    reference: _text(document['reference']),
    description: _text(document['description']),
    lines: lines,
    subtotal: _text(document['subtotal'] ?? document['amount'], empty: '0.000'),
    vat: _text(document['tax_total'], empty: '0.000'),
    total: _text(document['total'] ?? document['amount'], empty: '0.000'),
  );
  return utf8.encode(html);
}

TaxInvoicePrint _invoice(Map<String, dynamic> document, Vertical vertical) {
  final legal = _text(document['company_legal_name']);
  return TaxInvoicePrint(
    number: invoiceDisplayNumber(
      document['document_number'] as String?,
      vertical.code,
    ),
    date: writtenDate(_text(document['invoice_date'])),
    accountId: 'ZGC-${vertical.code}',
    sellerName: legal.isEmpty ? vertical.name : legal,
    clientName: invoiceCustomerHeading(_text(document['customer_name'])),
    address: _text(document['customer_address']),
    contact: _text(document['contact_name']),
    reference: _text(document['reference']),
    customerVat: _text(document['customer_tax_identifier']),
    description: _text(document['description']),
    lines: [
      for (final line in _maps(document['lines']))
        InvoiceWordLine(
          item: _text(line['description'], empty: 'Item'),
          quantity: _text(line['quantity']),
          unit: _text(line['unit']),
          price: _text(line['unit_price'], empty: '0.000'),
          vat: invoiceVatCell(
            invoiceVatTitle(
              treatment: _text(line['tax_treatment']),
              rate: _text(line['tax_rate']),
              name: _text(line['tax_name']),
            ),
            _text(line['tax_amount'], empty: '0.000'),
          ),
          amount: _text(line['line_total'], empty: '0.000'),
        ),
    ],
    subtotal: _text(document['subtotal'], empty: '0.000'),
    vat: _text(document['tax_total'], empty: '0.000'),
    total: _text(document['total'], empty: '0.000'),
    bank: invoiceBankFrom(document),
  );
}

QuotationPrint _quotation(Map<String, dynamic> document, Vertical vertical) {
  return QuotationPrint(
    number: invoiceDisplayNumber(
      document['document_number'] as String?,
      vertical.code,
    ),
    date: writtenDate(_text(document['quotation_date'])),
    validUntil: _text(document['valid_until']).isEmpty
        ? '-'
        : writtenDate(_text(document['valid_until'])),
    accountId: 'ZGC-${vertical.code}',
    clientName: _text(document['customer_name']),
    address: _text(document['customer_address']),
    contact: _text(document['contact_name']),
    reference: _text(document['reference']),
    scope: _text(document['description']),
    lines: [
      for (final line in _maps(document['lines']))
        QuotationPrintLine(
          description: _text(line['description'], empty: 'Item'),
          quantity: _text(line['quantity'], empty: '1'),
          rate: _text(line['unit_price'], empty: '0.000'),
          amount: _text(
            line['line_total'] ?? line['net_amount'],
            empty: '0.000',
          ),
        ),
    ],
    total: _text(document['total'], empty: '0.000'),
  );
}

/// A receipt or a credit or debit note with the stamp and signature chosen
/// for this copy. [kind] is `receipts`, `customer-corrections`, or
/// `supplier-corrections`.
Future<Uint8List> markedDocumentPdf({
  required String kind,
  required Map<String, dynamic> document,
  required String companyName,
  required LedgerApi ledger,
  required String token,
  required String companyId,
  Uint8List? stampPng,
  Uint8List? signaturePng,
}) async {
  final vertical = _vertical(document, companyName);
  final legal = _text(document['company_legal_name']);
  final logo = await companyLogoPng(ledger, token, companyId);
  if (kind == 'receipts') {
    return buildPaymentReceiptPdf(
      paymentReceiptPrint(document, vertical),
      logoPng: logo,
      stampPng: stampPng,
      signaturePng: signaturePng,
    );
  }
  final supplier = kind == 'supplier-corrections';
  final credit = _text(document['kind']) == 'credit';
  final print = TaxInvoicePrint(
    number: _text(document['document_number'], empty: '-'),
    date: writtenDate(_text(document['correction_date'])),
    accountId: 'ZGC-${vertical.code}',
    sellerName: legal.isEmpty ? vertical.name : legal,
    clientName: _text(document['party_name']),
    address: _text(document['customer_address']),
    contact: '',
    reference: _text(document['reference']),
    customerVat: _text(document['customer_tax_identifier']),
    description: [
      _text(document['meaning']),
      _text(document['description']),
    ].where((part) => part.isNotEmpty).join(' '),
    lines: [
      for (final line in _maps(document['lines']))
        InvoiceWordLine(
          item: _text(
            line['description'],
            empty: 'Line ${line['line_number']}',
          ),
          quantity: _text(line['basis']) == 'quantity'
              ? _text(line['quantity'], empty: '-')
              : '-',
          price: _text(line['net_amount'], empty: '0.000'),
          vat: _text(line['tax_amount'], empty: '0.000'),
          amount: _text(line['line_total'], empty: '0.000'),
        ),
    ],
    subtotal: _text(document['net_total'], empty: '0.000'),
    vat: _text(document['tax_total'], empty: '0.000'),
    total: _text(document['total'], empty: '0.000'),
  );
  return buildTaxInvoicePdf(
    print,
    logoPng: logo,
    stampPng: stampPng,
    signaturePng: signaturePng,
    heading: credit
        ? (supplier ? 'SUPPLIER CREDIT NOTE' : 'CREDIT NOTE')
        : (supplier ? 'SUPPLIER DEBIT NOTE' : 'DEBIT NOTE'),
    partyLabel: supplier ? 'Supplier' : 'Customer',
    vatLabel: supplier ? 'Supplier VAT No:' : 'Customer VAT No:',
    descriptionLabel: 'Reason:',
    showBank: false,
  );
}

/// The payment receipt for a customer receipt document from the API.
PaymentReceiptPrint paymentReceiptPrint(
  Map<String, dynamic> document,
  Vertical vertical,
) {
  final legal = _text(document['company_legal_name']);
  final unapplied = _text(document['unallocated_amount']);
  final lines = <PaymentReceiptLine>[
    // A released allocation no longer pays that invoice.
    for (final allocation in _maps(document['allocations']))
      if (_text(allocation['release_date']).isEmpty)
        PaymentReceiptLine(
          item:
              'Invoice ${_text(allocation['invoice_number'], empty: 'without a number')}',
          // A foreign-currency settlement prints the BHD cash it applied.
          amount: _text(
            allocation['cash_amount'],
            empty: _text(allocation['amount'], empty: '0.000'),
          ),
        ),
    if (_positiveBhd(unapplied) && _maps(document['allocations']).isNotEmpty)
      PaymentReceiptLine(
        item: 'Not yet applied to an invoice',
        amount: unapplied,
      ),
  ];
  return PaymentReceiptPrint(
    number: invoiceDisplayNumber(
      document['document_number'] as String?,
      vertical.code,
    ),
    date: writtenDate(_text(document['receipt_date'])),
    accountId: 'ZGC-${vertical.code}',
    companyName: legal.isEmpty ? vertical.name : legal,
    // Invoices print this seller VAT number when the company has none stored.
    companyTrn: _text(document['company_tax_identifier'], empty: zoomSellerVat),
    customerName: invoiceCustomerHeading(_text(document['customer_name'])),
    customerAddress: _text(document['customer_address']),
    customerVat: _text(document['customer_tax_identifier']),
    lines: lines,
    reference: _text(document['reference']),
    description: _text(document['description']),
    // Cash received in BHD. It differs from the carrying amount only when the
    // receipt settled a foreign-currency invoice.
    amount: _text(
      document['bhd_paid'],
      empty: _text(document['amount'], empty: '0.000'),
    ),
    reversed: _text(document['state']) == 'reversed',
  );
}

/// Whether the server's BHD text is above zero. Unreadable text is not.
bool _positiveBhd(String text) {
  try {
    return parseBhd(text) > BigInt.zero;
  } on MoneyException {
    return false;
  }
}

List<InvoiceWordLine> _receiptLines(Map<String, dynamic> document) {
  final allocations = _maps(document['allocations']);
  if (allocations.isEmpty) {
    return [
      InvoiceWordLine(
        item: 'Receipt',
        quantity: '1',
        price: _text(document['amount'], empty: '0.000'),
        vat: '0.000',
        amount: _text(document['amount'], empty: '0.000'),
      ),
    ];
  }
  return [
    for (final allocation in allocations)
      InvoiceWordLine(
        item: _text(allocation['invoice_number'], empty: 'Receipt'),
        quantity: '1',
        price: _text(allocation['amount'], empty: '0.000'),
        vat: '0.000',
        amount: _text(allocation['amount'], empty: '0.000'),
      ),
  ];
}

Vertical _vertical(Map<String, dynamic> document, String companyName) {
  final legal = _text(document['company_legal_name']);
  return verticalForDocument(
    _text(document['document_number']),
    legal.isEmpty ? companyName : legal,
  );
}

List<Map<String, dynamic>> _maps(Object? value) {
  if (value is! List) {
    return const [];
  }
  return [
    for (final item in value)
      if (item is Map) item.cast<String, dynamic>(),
  ];
}

String _text(Object? value, {String empty = ''}) {
  final text = '${value ?? ''}'.trim();
  if (text.isEmpty || text == 'null') {
    return empty;
  }
  return text;
}
