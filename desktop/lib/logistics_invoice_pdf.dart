import 'dart:typed_data';

import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import 'invoice_word.dart';
import 'money.dart';
import 'pdf_images.dart';
import 'tax_invoice_docx.dart';
import 'verticals.dart';

/// Shipment block on the logistics tax invoice. Empty fields stay blank.
class LogisticsCargo {
  const LogisticsCargo({
    this.ourRef = '',
    this.yourRef = '',
    this.accountCode = '',
    this.salesman = '',
    this.shipper = '',
    this.shipperAddress = '',
    this.consignee = '',
    this.consigneeAddress = '',
    this.mawb = '',
    this.waybill = '',
    this.weight = '',
    this.volume = '',
    this.packages = '',
    this.marks = '',
    this.jobNo = '',
  });

  final String ourRef;
  final String yourRef;
  final String accountCode;
  final String salesman;
  final String shipper;
  final String shipperAddress;
  final String consignee;
  final String consigneeAddress;
  final String mawb;
  final String waybill;
  final String weight;
  final String volume;
  final String packages;
  final String marks;
  final String jobNo;
}

const _blue = PdfColor.fromInt(0xFF1A6FBE);
const _ink = PdfColor.fromInt(0xFF1C2430);
const _muted = PdfColor.fromInt(0xFF8B939C);
const _band = PdfColor.fromInt(0xFFF4F6F8);
const _bar = PdfColor.fromInt(0xFFE7EDF2);
const _line = PdfColor.fromInt(0xFFE3E7EB);
const _headFill = PdfColor.fromInt(0xFFF7F8FA);

/// Freight tax invoice. The standard tax invoice is a separate document.
Future<Uint8List> buildLogisticsInvoicePdf(
  TaxInvoicePrint invoice, {
  Uint8List? logoPng,
  Uint8List? stampPng,
  Uint8List? signaturePng,
  LogisticsCargo cargo = const LogisticsCargo(),
  bool duplicateCopy = false,
}) {
  final document = pw.Document();
  addLogisticsInvoicePdf(
    document,
    invoice,
    logoPng: logoPng,
    stampPng: stampPng,
    signaturePng: signaturePng,
    cargo: cargo,
    duplicateCopy: duplicateCopy,
  );
  return document.save();
}

/// Adds one complete freight invoice to [document].
void addLogisticsInvoicePdf(
  pw.Document document,
  TaxInvoicePrint invoice, {
  Uint8List? logoPng,
  Uint8List? stampPng,
  Uint8List? signaturePng,
  LogisticsCargo cargo = const LogisticsCargo(),
  bool duplicateCopy = false,
}) {
  final yourRef = cargo.yourRef.trim().isNotEmpty
      ? cargo.yourRef.trim()
      : invoice.reference.trim();
  final margin = const pw.EdgeInsets.fromLTRB(28, 22, 28, 22);
  final body = <pw.Widget>[
    _letterhead(logoPng),
    pw.SizedBox(height: 12),
    _titleBand(
      invoice,
      ourRef: cargo.ourRef.trim(),
      yourRef: yourRef,
      duplicateCopy: duplicateCopy,
    ),
    pw.SizedBox(height: 10),
    _parties(invoice, cargo),
    if (_hasShipment(cargo)) ...[pw.SizedBox(height: 8), _shipment(cargo)],
    pw.SizedBox(height: 8),
    _lines(invoice),
    pw.SizedBox(height: 10),
    _totals(invoice),
    pw.SizedBox(height: 4),
    pw.Align(
      alignment: pw.Alignment.centerRight,
      child: pw.Text(
        'Amount in words: ${invoice.words}',
        textAlign: pw.TextAlign.right,
        style: const pw.TextStyle(color: _muted, fontSize: 7),
      ),
    ),
    if (signaturePng != null || stampPng != null) ...[
      pw.SizedBox(height: 6),
      pw.Align(
        alignment: pw.Alignment.centerRight,
        child: pw.Row(
          mainAxisSize: pw.MainAxisSize.min,
          crossAxisAlignment: pw.CrossAxisAlignment.end,
          children: [
            if (signaturePng != null)
              pw.Image(
                sharedPdfImage(signaturePng),
                height: 42,
                fit: pw.BoxFit.contain,
              ),
            if (signaturePng != null && stampPng != null) pw.SizedBox(width: 8),
            if (stampPng != null)
              pw.Image(
                sharedPdfImage(stampPng),
                height: 88,
                fit: pw.BoxFit.contain,
              ),
          ],
        ),
      ),
    ],
  ];
  if (invoice.lines.length > 14) {
    document.addPage(
      pw.MultiPage(
        pageFormat: PdfPageFormat.a4,
        margin: margin,
        build: (context) => [
          ...body,
          pw.SizedBox(height: 18),
          _bank(invoice),
        ],
      ),
    );
  } else {
    document.addPage(
      pw.Page(
        pageFormat: PdfPageFormat.a4,
        margin: margin,
        build: (context) => pw.Column(
          crossAxisAlignment: pw.CrossAxisAlignment.stretch,
          children: [
            ...body,
            pw.SizedBox(height: 18),
            _bank(invoice),
          ],
        ),
      ),
    );
  }
}

pw.Widget _letterhead(Uint8List? logoPng) {
  final phone = groupHeadquarters.phones.isEmpty
      ? ''
      : groupHeadquarters.phones.first;
  return pw.Row(
    mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
    crossAxisAlignment: pw.CrossAxisAlignment.center,
    children: [
      logoPng == null
          ? pw.SizedBox(width: 220, height: 34)
          : pw.Image(
              sharedPdfImage(logoPng),
              width: 220,
              height: 34,
              fit: pw.BoxFit.contain,
              alignment: pw.Alignment.centerLeft,
            ),
      pw.SizedBox(
        width: 250,
        child: pw.Column(
          crossAxisAlignment: pw.CrossAxisAlignment.end,
          children: [
            pw.Text(
              groupHeadquarters.address,
              textAlign: pw.TextAlign.right,
              style: const pw.TextStyle(color: _muted, fontSize: 6.5),
            ),
            pw.SizedBox(height: 2),
            pw.Text(
              'VAT No: $zoomSellerVat  |  Tel: $phone',
              textAlign: pw.TextAlign.right,
              style: const pw.TextStyle(color: _muted, fontSize: 6.5),
            ),
          ],
        ),
      ),
    ],
  );
}

pw.Widget _titleBand(
  TaxInvoicePrint invoice, {
  required String ourRef,
  required String yourRef,
  required bool duplicateCopy,
}) {
  return pw.Container(
    decoration: pw.BoxDecoration(
      color: _band,
      borderRadius: pw.BorderRadius.circular(8),
    ),
    child: pw.Row(
      crossAxisAlignment: pw.CrossAxisAlignment.center,
      children: [
        pw.Container(
          width: 8,
          height: 52,
          decoration: const pw.BoxDecoration(
            color: _blue,
            borderRadius: pw.BorderRadius.only(
              topLeft: pw.Radius.circular(8),
              bottomLeft: pw.Radius.circular(8),
            ),
          ),
        ),
        pw.SizedBox(width: 12),
        pw.Padding(
          padding: const pw.EdgeInsets.symmetric(vertical: 12),
          child: pw.Text(
            'TAX INVOICE',
            style: pw.TextStyle(
              color: _ink,
              fontSize: 16,
              fontWeight: pw.FontWeight.bold,
            ),
          ),
        ),
        pw.SizedBox(width: 12),
        pw.Expanded(
          child: pw.Padding(
            padding: const pw.EdgeInsets.fromLTRB(8, 10, 12, 10),
            child: pw.Column(
              crossAxisAlignment: pw.CrossAxisAlignment.end,
              children: [
                if (duplicateCopy)
                  pw.Text(
                    'DUPLICATE',
                    style: pw.TextStyle(
                      color: _blue,
                      fontSize: 9,
                      fontWeight: pw.FontWeight.bold,
                    ),
                  ),
                pw.Text(
                  _invoiceNumber(invoice.number),
                  textAlign: pw.TextAlign.right,
                  style: pw.TextStyle(
                    color: _blue,
                    fontSize: 9,
                    fontWeight: pw.FontWeight.bold,
                  ),
                ),
                pw.Text(
                  invoice.date,
                  textAlign: pw.TextAlign.right,
                  style: const pw.TextStyle(color: _ink, fontSize: 8),
                ),
                if (ourRef.isNotEmpty)
                  pw.Text(
                    ourRef,
                    textAlign: pw.TextAlign.right,
                    style: const pw.TextStyle(fontSize: 8),
                  ),
                if (yourRef.isNotEmpty)
                  pw.Text(
                    yourRef,
                    textAlign: pw.TextAlign.right,
                    style: const pw.TextStyle(fontSize: 8),
                  ),
              ],
            ),
          ),
        ),
      ],
    ),
  );
}

/// The draft sentence uses an em dash the invoice font cannot draw, and it
/// does not fit the invoice-number column. A posted number is shown as-is.
String _invoiceNumber(String value) {
  final text = value.trim();
  if (text.isEmpty || text == draftNumberLabel) {
    return 'DRAFT';
  }
  return text.replaceAll('—', '-').replaceAll('–', '-');
}

pw.Widget _parties(TaxInvoicePrint invoice, LogisticsCargo cargo) {
  final cards = <pw.Widget>[
    _card('RECIPIENT / BILL TO', [
      _strong(invoice.clientName),
      ..._facts([
        ('A/C Code', cargo.accountCode),
        ('Contact', invoice.contact),
        ('Address', invoice.address),
        ('VAT', invoice.customerVat),
        ('Salesman', cargo.salesman),
      ]),
    ]),
  ];
  if (cargo.shipper.trim().isNotEmpty ||
      cargo.shipperAddress.trim().isNotEmpty) {
    cards.add(
      _card('SHIPPER DETAILS', [
        _strong(cargo.shipper),
        if (cargo.shipperAddress.trim().isNotEmpty)
          _plain(cargo.shipperAddress),
      ]),
    );
  }
  if (cargo.consignee.trim().isNotEmpty ||
      cargo.consigneeAddress.trim().isNotEmpty) {
    cards.add(
      _card('CONSIGNEE DETAILS', [
        _strong(cargo.consignee),
        if (cargo.consigneeAddress.trim().isNotEmpty)
          _plain(cargo.consigneeAddress),
      ]),
    );
  }
  return pw.Row(
    crossAxisAlignment: pw.CrossAxisAlignment.start,
    children: [
      for (var index = 0; index < cards.length; index += 1) ...[
        if (index > 0) pw.SizedBox(width: 8),
        pw.Expanded(child: cards[index]),
      ],
      if (cards.length < 3) pw.Spacer(flex: 3 - cards.length),
    ],
  );
}

pw.Widget _card(String title, List<pw.Widget> lines) {
  return pw.Container(
    constraints: const pw.BoxConstraints(minHeight: 108),
    padding: const pw.EdgeInsets.fromLTRB(8, 7, 8, 8),
    decoration: pw.BoxDecoration(
      borderRadius: pw.BorderRadius.circular(6),
      border: pw.Border.all(color: _line, width: 0.8),
    ),
    child: pw.Column(
      crossAxisAlignment: pw.CrossAxisAlignment.start,
      children: [
        pw.Text(
          title,
          style: pw.TextStyle(
            color: _blue,
            fontSize: 7,
            fontWeight: pw.FontWeight.bold,
          ),
        ),
        pw.SizedBox(height: 5),
        ...lines,
      ],
    ),
  );
}

pw.Widget _strong(String value) {
  final text = value.trim();
  if (text.isEmpty) {
    return pw.SizedBox(height: 4);
  }
  return pw.Padding(
    padding: const pw.EdgeInsets.only(bottom: 2),
    child: pw.Text(
      text,
      style: pw.TextStyle(
        color: _ink,
        fontSize: 8,
        fontWeight: pw.FontWeight.bold,
      ),
    ),
  );
}

pw.Widget _plain(String value) {
  return pw.Text(
    value.trim(),
    style: const pw.TextStyle(color: _ink, fontSize: 7.5),
  );
}

List<pw.Widget> _facts(List<(String, String)> pairs) {
  return [
    for (final pair in pairs)
      if (pair.$2.trim().isNotEmpty) _fact(pair.$1, pair.$2),
  ];
}

pw.Widget _fact(String label, String value) {
  return pw.Padding(
    padding: const pw.EdgeInsets.only(bottom: 1),
    child: pw.RichText(
      text: pw.TextSpan(
        children: [
          pw.TextSpan(
            text: '$label: ',
            style: pw.TextStyle(
              color: _ink,
              fontSize: 7.5,
              fontWeight: pw.FontWeight.bold,
            ),
          ),
          pw.TextSpan(
            text: value.trim(),
            style: const pw.TextStyle(color: _ink, fontSize: 7.5),
          ),
        ],
      ),
    ),
  );
}

bool _hasShipment(LogisticsCargo cargo) {
  return [
    cargo.mawb,
    cargo.waybill,
    cargo.weight,
    cargo.volume,
    cargo.packages,
    cargo.marks,
    cargo.jobNo,
  ].any((value) => value.trim().isNotEmpty);
}

pw.Widget _shipment(LogisticsCargo cargo) {
  return pw.Container(
    padding: const pw.EdgeInsets.symmetric(horizontal: 8, vertical: 6),
    decoration: pw.BoxDecoration(
      color: _bar,
      borderRadius: pw.BorderRadius.circular(4),
    ),
    child: pw.Row(
      children: [
        _pair('MAWB NO', cargo.mawb),
        _pair('WAYBILL / BL', cargo.waybill),
        _pair('WEIGHT', cargo.weight),
        _pair('VOLUME', cargo.volume),
        _pair('PKGS', cargo.packages),
        _pair('MARKS', cargo.marks),
        _pair('Job No', cargo.jobNo),
      ],
    ),
  );
}

pw.Widget _pair(String label, String value) {
  return pw.Expanded(
    child: pw.RichText(
      text: pw.TextSpan(
        children: [
          pw.TextSpan(
            text: '$label: ',
            style: pw.TextStyle(
              color: _ink,
              fontSize: 6.5,
              fontWeight: pw.FontWeight.bold,
            ),
          ),
          pw.TextSpan(
            text: value.trim(),
            style: const pw.TextStyle(color: _ink, fontSize: 6.5),
          ),
        ],
      ),
    ),
  );
}

pw.Widget _lines(TaxInvoicePrint invoice) {
  const headers = ['SL#', 'DESCRIPTION', 'QTY', 'PRICE', 'TAX %', 'TOTAL'];
  return pw.Table(
    border: pw.TableBorder.all(color: _line, width: 0.6),
    columnWidths: const {
      0: pw.FixedColumnWidth(28),
      1: pw.FlexColumnWidth(4),
      2: pw.FixedColumnWidth(42),
      3: pw.FixedColumnWidth(64),
      4: pw.FixedColumnWidth(46),
      5: pw.FixedColumnWidth(72),
    },
    children: [
      pw.TableRow(
        decoration: const pw.BoxDecoration(color: _headFill),
        children: [
          for (var index = 0; index < headers.length; index += 1)
            _cell(
              headers[index],
              header: true,
              align: index < 2 ? pw.TextAlign.left : pw.TextAlign.right,
            ),
        ],
      ),
      for (var index = 0; index < invoice.lines.length; index += 1)
        pw.TableRow(
          children: [
            _cell('${index + 1}'),
            _cell(invoice.lines[index].item),
            _cell(invoice.lines[index].quantity, align: pw.TextAlign.right),
            _cell(invoice.lines[index].price, align: pw.TextAlign.right),
            _cell(
              _taxPercent(invoice.lines[index].vat),
              align: pw.TextAlign.right,
            ),
            _cell(invoice.lines[index].amount, align: pw.TextAlign.right),
          ],
        ),
    ],
  );
}

pw.Widget _cell(
  String value, {
  bool header = false,
  pw.TextAlign align = pw.TextAlign.left,
}) {
  return pw.Padding(
    padding: const pw.EdgeInsets.symmetric(horizontal: 5, vertical: 4),
    child: pw.Text(
      value,
      textAlign: align,
      style: pw.TextStyle(
        color: _ink,
        fontSize: 7.5,
        fontWeight: header ? pw.FontWeight.bold : pw.FontWeight.normal,
      ),
    ),
  );
}

String _taxPercent(String vat) {
  final match = RegExp(r'(\d+(?:\.\d+)?)%').firstMatch(vat);
  if (match == null) {
    return vat.toLowerCase().contains('zero') ? '0' : '';
  }
  final raw = match.group(1)!;
  return raw.endsWith('.0') ? raw.substring(0, raw.length - 2) : raw;
}

pw.Widget _totals(TaxInvoicePrint invoice) {
  return pw.Align(
    alignment: pw.Alignment.centerRight,
    child: pw.SizedBox(
      width: 250,
      child: pw.Column(
        children: [
          _totalLine('Total Excl. VAT', invoice.subtotal),
          pw.SizedBox(height: 2),
          _totalLine('VAT Amount', invoice.vat),
          pw.SizedBox(height: 4),
          pw.Container(height: 1.4, color: _blue),
          pw.SizedBox(height: 4),
          _totalLine('Total Amount', invoice.total, emphasis: true),
        ],
      ),
    ),
  );
}

pw.Widget _totalLine(String label, String amount, {bool emphasis = false}) {
  final style = pw.TextStyle(
    color: emphasis ? _blue : _ink,
    fontSize: emphasis ? 12 : 8,
    fontWeight: pw.FontWeight.bold,
  );
  return pw.Row(
    mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
    children: [
      pw.Text(label, style: style),
      pw.Text(_money(amount), style: style),
    ],
  );
}

String _money(String amount) {
  final value = amount.trim().isEmpty ? '0.000' : amount.trim();
  final hasCurrency = value.toUpperCase().endsWith('BHD');
  final number = hasCurrency
      ? value.substring(0, value.length - 3).trim()
      : value;
  return '${groupAmount(number)} BHD';
}

pw.Widget _bank(TaxInvoicePrint invoice) {
  final bank = invoice.bank;
  final box = pw.Container(
    padding: const pw.EdgeInsets.fromLTRB(10, 10, 10, 12),
    decoration: pw.BoxDecoration(
      borderRadius: pw.BorderRadius.circular(6),
      border: pw.Border.all(color: _line, width: 0.8),
    ),
    child: pw.Row(
      crossAxisAlignment: pw.CrossAxisAlignment.center,
      children: [
        pw.SizedBox(
          width: 70,
          child: pw.Text(
            'BANK\nDETAILS',
            style: pw.TextStyle(
              color: _blue,
              fontSize: 9,
              fontWeight: pw.FontWeight.bold,
            ),
          ),
        ),
        pw.Expanded(
          child: pw.Column(
            crossAxisAlignment: pw.CrossAxisAlignment.start,
            children: [
              _bankLabel('BANK NAME'),
              pw.Text(
                bank.bankName.trim().isEmpty ? bank.heading : bank.bankName,
                style: pw.TextStyle(
                  color: _ink,
                  fontSize: 8,
                  fontWeight: pw.FontWeight.bold,
                ),
              ),
              pw.SizedBox(height: 8),
              pw.Row(
                crossAxisAlignment: pw.CrossAxisAlignment.start,
                children: [
                  pw.Expanded(
                    child: pw.Column(
                      crossAxisAlignment: pw.CrossAxisAlignment.start,
                      children: [
                        _bankLabel('ACCOUNT NUMBER'),
                        pw.Text(
                          bank.accountNumber,
                          style: pw.TextStyle(
                            color: _ink,
                            fontSize: 8,
                            fontWeight: pw.FontWeight.bold,
                          ),
                        ),
                      ],
                    ),
                  ),
                  pw.Expanded(
                    child: pw.Column(
                      crossAxisAlignment: pw.CrossAxisAlignment.start,
                      children: [
                        _bankLabel('IBAN NUMBER'),
                        pw.Text(
                          bank.iban.trim().isEmpty ? '-' : bank.iban,
                          style: pw.TextStyle(
                            color: _ink,
                            fontSize: 8,
                            fontWeight: pw.FontWeight.bold,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    ),
  );
  return box;
}

pw.Widget _bankLabel(String label) {
  return pw.Padding(
    padding: const pw.EdgeInsets.only(bottom: 1),
    child: pw.Text(
      label,
      style: pw.TextStyle(
        color: _ink,
        fontSize: 6.5,
        fontWeight: pw.FontWeight.bold,
      ),
    ),
  );
}
