class InvoiceWordLine {
  const InvoiceWordLine({
    required this.item,
    required this.quantity,
    required this.price,
    required this.vat,
    required this.amount,
  });

  final String item;
  final String quantity;
  final String price;
  final String vat;
  final String amount;
}

const zoomSellerVat = '220012125900002';
const _bankTitle = 'Al Salam Bank Details';
const _accountNumber = '0100507417001';
const _bankName = 'KHALEEJI BANK B.S.C.';
const _iban = 'BH37KHCB00100507417001';
const _swift = 'KHCBBHBM';

String invoiceWordDocument({
  required String sellerName,
  required String number,
  required String issueDate,
  required String customer,
  required String address,
  required String contact,
  required String customerVat,
  required String reference,
  required String description,
  required List<InvoiceWordLine> lines,
  required String subtotal,
  required String vat,
  required String total,
}) {
  final rows = <String>[];
  for (var index = 0; index < lines.length; index += 1) {
    final line = lines[index];
    rows.add(
      '<tr>'
      '<td>${index + 1}</td>'
      '<td>${_xml(line.item)}</td>'
      '<td>${_xml(line.quantity)}</td>'
      '<td>${_xml(line.price)}</td>'
      '<td>${_xml(line.vat)}</td>'
      '<td>${_xml(line.amount)}</td>'
      '</tr>',
    );
  }
  final scope = description.trim().isEmpty ? reference : description;
  return '''
<html xmlns:o="urn:schemas-microsoft-com:office:office" xmlns:w="urn:schemas-microsoft-com:office:word">
<head><meta charset="utf-8"><title>${_xml(number)}</title>
<style>
body { font-family: Calibri, Arial, sans-serif; color: #1a365d; }
h1 { font-size: 22pt; letter-spacing: 1px; margin-bottom: 8px; }
table.meta td { padding: 2px 12px 2px 0; vertical-align: top; }
table.lines { border-collapse: collapse; width: 100%; margin-top: 12px; }
table.lines th, table.lines td { border: 1px solid #1a365d; padding: 6px; }
table.lines th { background: #1a365d; color: white; text-align: left; }
td.num, th.num { text-align: right; }
</style></head>
<body>
<h1>TAX INVOICE</h1>
<table class="meta">
<tr><td>No:</td><td>${_xml(number)}</td></tr>
<tr><td>Date:</td><td>${_xml(writtenDate(issueDate))}</td></tr>
<tr><td>Account ID:</td><td>—</td></tr>
</table>
<p>${_xml(sellerName)} VAT No: $zoomSellerVat</p>
<p><b>Client / Company</b><br/>${_xml(customer.isEmpty ? '—' : customer)}<br/>
<b>Address</b><br/>${_xml(address.trim().isEmpty ? '—' : address)}<br/>
<b>Contact</b><br/>${_xml(contact.trim().isEmpty ? '—' : contact)}<br/>
<b>Reference</b><br/>${_xml(reference.trim().isEmpty ? '—' : reference)}<br/>
<b>Customer VAT No:</b> ${_xml(customerVat.trim())}</p>
<table class="lines">
<tr>
<th>No.</th>
<th>Item Name / Description</th>
<th class="num">Qty</th>
<th class="num">Price / Unit (BHD)</th>
<th class="num">VAT</th>
<th class="num">Amount (BHD)</th>
</tr>
${rows.join()}
</table>
<p style="text-align:right">Subtotal: ${_xml(subtotal)}<br/>
VAT: ${_xml(vat)}<br/>
<b>Total: ${_xml(total)}</b></p>
<p><b>In words:</b> ${_xml(bhdInWords(total))}</p>
<p><b>Invoice Description:</b> ${_xml(scope.trim().isEmpty ? '—' : scope)}</p>
<p><b>Bank Details:</b><br/>
$_bankTitle<br/>
Account Number: $_accountNumber<br/>
Bank Name: $_bankName<br/>
IBAN: $_iban<br/>
SWIFT Code: $_swift</p>
<p>Thank you for using our services.</p>
</body>
</html>
''';
}

String invoiceDisplayNumber(String? documentNumber, String companyCode) {
  final value = documentNumber?.trim() ?? '';
  if (value.isNotEmpty && value.toLowerCase() != 'draft') {
    return value;
  }
  final now = DateTime.now();
  final year = (now.year % 100).toString().padLeft(2, '0');
  final month = now.month.toString().padLeft(2, '0');
  final day = now.day.toString().padLeft(2, '0');
  return 'ZGC-$companyCode-$year$month$day';
}

String writtenDate(String value) {
  final parts = value.trim().split('-');
  if (parts.length != 3) {
    return value;
  }
  final year = int.tryParse(parts[0]);
  final month = int.tryParse(parts[1]);
  final day = int.tryParse(parts[2]);
  if (year == null || month == null || day == null || month < 1 || month > 12) {
    return value;
  }
  const months = [
    'January',
    'February',
    'March',
    'April',
    'May',
    'June',
    'July',
    'August',
    'September',
    'October',
    'November',
    'December',
  ];
  return '$day ${months[month - 1]} $year';
}

String bhdInWords(String amount) {
  final negative = amount.trim().startsWith('-');
  final cleaned = amount.replaceAll(',', '').replaceAll('-', '').trim();
  final pieces = cleaned.split('.');
  final dinars = int.tryParse(pieces.first.isEmpty ? '0' : pieces.first) ?? 0;
  final filsText = pieces.length > 1 ? pieces[1] : '';
  final fils = int.tryParse('${filsText}000'.substring(0, 3)) ?? 0;
  final dinarLabel = dinars == 1 ? 'Bahraini dinar' : 'Bahraini dinars';
  final sentence = fils == 0
      ? '${_wholeWords(dinars)} $dinarLabel only.'
      : '${_wholeWords(dinars)} $dinarLabel and ${_wholeWords(fils)} ${fils == 1 ? 'fil' : 'fils'} only.';
  final text = sentence[0].toUpperCase() + sentence.substring(1);
  return negative ? 'Minus $text' : text;
}

const _ones = [
  '',
  'one',
  'two',
  'three',
  'four',
  'five',
  'six',
  'seven',
  'eight',
  'nine',
  'ten',
  'eleven',
  'twelve',
  'thirteen',
  'fourteen',
  'fifteen',
  'sixteen',
  'seventeen',
  'eighteen',
  'nineteen',
];
const _tens = [
  '',
  '',
  'twenty',
  'thirty',
  'forty',
  'fifty',
  'sixty',
  'seventy',
  'eighty',
  'ninety',
];

String _underThousand(int value) {
  if (value < 20) {
    return _ones[value];
  }
  if (value < 100) {
    final rest = value % 10;
    final head = _tens[value ~/ 10];
    return rest == 0 ? head : '$head-${_ones[rest]}';
  }
  final rest = value % 100;
  final head = '${_ones[value ~/ 100]} hundred';
  return rest == 0 ? head : '$head and ${_underThousand(rest)}';
}

String _wholeWords(int value) {
  if (value == 0) {
    return 'zero';
  }
  final parts = <String>[];
  final million = value ~/ 1000000;
  final thousand = (value % 1000000) ~/ 1000;
  final rest = value % 1000;
  if (million > 0) {
    parts.add('${_underThousand(million)} million');
  }
  if (thousand > 0) {
    parts.add('${_underThousand(thousand)} thousand');
  }
  if (rest > 0) {
    parts.add(_underThousand(rest));
  }
  return parts.join(' ');
}

String _xml(String value) {
  return value
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;');
}
