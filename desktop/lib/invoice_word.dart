import 'money.dart';

class InvoiceWordLine {
  const InvoiceWordLine({
    required this.item,
    required this.quantity,
    required this.price,
    required this.vat,
    required this.amount,
    this.unit = '',
  });

  final String item;
  final String quantity;
  final String price;
  final String vat;
  final String amount;
  final String unit;
}

const invoiceUnits = <(String, String)>[
  ('', 'None'),
  ('pcs', 'Piece'),
  ('box', 'Box'),
  ('ltr', 'Liter'),
  ('kg', 'Kilogram'),
  ('g', 'Gram'),
  ('m', 'Meter'),
  ('sqm', 'Square meter'),
  ('cbm', 'Cubic meter'),
  ('hr', 'Hour'),
  ('day', 'Day'),
  ('month', 'Month'),
  ('set', 'Set'),
  ('ctn', 'Carton'),
  ('pack', 'Pack'),
  ('roll', 'Roll'),
  ('pair', 'Pair'),
  ('trip', 'Trip'),
  ('ton', 'Ton'),
];

String invoiceUnitLabel(String code) {
  for (final option in invoiceUnits) {
    if (option.$1 == code) {
      return option.$1.isEmpty ? '' : option.$2;
    }
  }
  return '';
}

String invoiceQuantityLabel(String quantity, String unit) {
  final qty = quantity.trim().isEmpty ? '1' : quantity.trim();
  final label = invoiceUnitLabel(unit);
  if (label.isEmpty) {
    return qty;
  }
  return '$qty $label';
}

String invoiceVatTitle({
  String key = '',
  String treatment = '',
  String rate = '',
  String name = '',
}) {
  if (key.isNotEmpty) {
    return switch (key) {
      'standard_5' => 'VAT 5%',
      'standard' => 'VAT 10%',
      'zero_rated' => 'Zero-rated',
      'exempt' => 'Exempt',
      _ => 'No VAT',
    };
  }
  if (treatment == 'standard') {
    final numeric = double.tryParse(rate.trim());
    if (numeric != null && numeric > 0 && numeric < 7.5) {
      return 'VAT 5%';
    }
    return 'VAT 10%';
  }
  if (treatment == 'zero_rated') {
    return 'Zero-rated';
  }
  if (treatment == 'exempt') {
    return 'Exempt';
  }
  final title = name.trim();
  if (title.isNotEmpty && treatment != 'out_of_scope') {
    return title;
  }
  return 'No VAT';
}

String invoiceVatCell(String title, String amount) {
  if (title == 'VAT 5%' || title == 'VAT 10%') {
    final money = amount.trim().isEmpty ? '0.000' : amount.trim();
    return '$title  $money';
  }
  return title;
}

const zoomSellerVat = '220012125900002';

class InvoiceBank {
  const InvoiceBank({
    this.id = '',
    required this.title,
    required this.accountNumber,
    required this.bankName,
    required this.iban,
    this.swift = '',
    this.holder = '',
  });

  final String id;
  final String title;
  final String accountNumber;
  final String bankName;
  final String iban;
  final String swift;
  final String holder;

  static const fallback = InvoiceBank(
    title: 'Al Salam Bank Details',
    accountNumber: '0100507417001',
    bankName: 'KHALEEJI BANK B.S.C.',
    iban: 'BH37KHCB00100507417001',
    swift: 'KHCBBHBM',
  );

  String get heading => title.trim().isEmpty ? bankName : title.trim();
}

InvoiceBank invoiceBankFrom(Map<String, dynamic>? document) {
  if (document == null) {
    return InvoiceBank.fallback;
  }
  final number = '${document['bank_account_number'] ?? ''}'.trim();
  if (number.isEmpty) {
    return InvoiceBank.fallback;
  }
  final title = '${document['bank_display_name'] ?? ''}'.trim();
  final name = '${document['bank_name'] ?? ''}'.trim();
  return InvoiceBank(
    id: '${document['bank_account_id'] ?? ''}',
    title: title.isEmpty ? name : title,
    accountNumber: number,
    bankName: name,
    iban: '${document['bank_iban'] ?? ''}'.trim(),
    holder: '${document['bank_holder'] ?? ''}'.trim(),
  );
}

String invoiceWordDocument({
  String heading = 'TAX INVOICE',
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
  InvoiceBank bank = InvoiceBank.fallback,
}) {
  final rows = <String>[];
  for (var index = 0; index < lines.length; index += 1) {
    final line = lines[index];
    rows.add(
      '<tr>'
      '<td>${index + 1}</td>'
      '<td>${_xml(line.item)}</td>'
      '<td>${_xml(invoiceQuantityLabel(line.quantity, line.unit))}</td>'
      '<td>${_xml(groupAmount(line.price))}</td>'
      '<td>${_xml(line.vat)}</td>'
      '<td>${_xml(groupAmount(line.amount))}</td>'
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
<h1>${_xml(heading)}</h1>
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
<p style="text-align:right">Subtotal: ${_xml(groupAmount(subtotal))}<br/>
VAT: ${_xml(groupAmount(vat))}<br/>
<b>Total: ${_xml(groupAmount(total))}</b></p>
<p><b>In words:</b> ${_xml(bhdInWords(total))}</p>
<p><b>Invoice Description:</b> ${_xml(scope.trim().isEmpty ? '—' : scope)}</p>
<p><b>Bank Details:</b><br/>
${_xml(bank.heading)}<br/>
Account Number: ${_xml(bank.accountNumber)}<br/>
Bank Name: ${_xml(bank.bankName)}<br/>
IBAN: ${_xml(bank.iban.trim().isEmpty ? '-' : bank.iban)}<br/>
${bank.swift.trim().isEmpty ? 'Account holder' : 'SWIFT Code'}: ${_xml(bank.swift.trim().isEmpty ? (bank.holder.trim().isEmpty ? '-' : bank.holder) : bank.swift)}</p>
<p>Thank you for using our services.</p>
</body>
</html>
''';
}

const draftNumberLabel = 'Draft — number assigned on issue/post';

String invoiceDisplayNumber(String? documentNumber, String _) {
  final value = documentNumber?.trim() ?? '';
  if (value.isNotEmpty && value.toLowerCase() != 'draft') {
    return value;
  }
  return draftNumberLabel;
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
