import 'money.dart';

final BigInt _quantityScale = BigInt.from(10000);
final BigInt _percentScale = BigInt.from(10000);
final BigInt _rateScale = BigInt.from(1000);
final BigInt _taxDivisor = BigInt.from(100000);
final BigInt _percentDivisor = BigInt.from(1000000);

class SalesLineAmounts {
  const SalesLineAmounts({
    required this.extended,
    required this.discount,
    required this.net,
    required this.tax,
    required this.total,
  });

  final BigInt extended;
  final BigInt discount;
  final BigInt net;
  final BigInt tax;
  final BigInt total;
}

class SalesTotals {
  const SalesTotals({
    required this.subtotal,
    required this.discount,
    required this.tax,
    required this.total,
  });

  final BigInt subtotal;
  final BigInt discount;
  final BigInt tax;
  final BigInt total;
}

BigInt parseQuantity(String input) {
  return _parseScaled(
    input,
    scale: 4,
    example: '1.5000',
    allowZero: false,
    max: BigInt.parse('9999999999999999'),
  );
}

BigInt parsePercent(String input) {
  final value = _parseScaled(
    input,
    scale: 4,
    example: '10.0000',
    allowZero: true,
    max: BigInt.from(1000000),
  );
  if (value > BigInt.from(1000000)) {
    throw const MoneyException('Enter a percentage from 0 to 100.');
  }
  return value;
}

BigInt parseTaxRate(String input) {
  final value = _parseScaled(
    input,
    scale: 3,
    example: '10.000',
    allowZero: true,
    max: BigInt.from(100000),
  );
  if (value > BigInt.from(100000)) {
    throw const MoneyException('Enter a tax rate from 0 to 100.');
  }
  return value;
}

SalesLineAmounts priceSalesLine({
  required BigInt quantity,
  required BigInt unitPrice,
  required String discountKind,
  required BigInt discountValue,
  required BigInt taxRate,
}) {
  final extended = _roundDiv(quantity * unitPrice, _quantityScale);
  if (extended > maxBhdMillimes) {
    throw const MoneyException(
      'That line amount is outside the supported range.',
    );
  }
  final BigInt discount;
  if (discountKind == 'percent') {
    discount = _roundDiv(extended * discountValue, _percentDivisor);
  } else if (discountKind == 'amount') {
    discount = discountValue;
  } else {
    throw const MoneyException('Choose a percent or amount discount.');
  }
  if (discount > extended) {
    throw const MoneyException('The discount cannot exceed the line amount.');
  }
  final net = extended - discount;
  final tax = _roundDiv(net * taxRate, _taxDivisor);
  return SalesLineAmounts(
    extended: extended,
    discount: discount,
    net: net,
    tax: tax,
    total: net + tax,
  );
}

SalesTotals sumSalesLines(List<SalesLineAmounts> lines) {
  if (lines.isEmpty || lines.length > 40) {
    throw const MoneyException('Add between 1 and 40 lines.');
  }
  var subtotal = BigInt.zero;
  var discount = BigInt.zero;
  var tax = BigInt.zero;
  var total = BigInt.zero;
  for (final line in lines) {
    subtotal += line.extended;
    discount += line.discount;
    tax += line.tax;
    total += line.total;
  }
  if (total <= BigInt.zero) {
    throw const MoneyException('The document total must be greater than zero.');
  }
  if (total > maxBhdMillimes) {
    throw const MoneyException(
      'The document total cannot exceed 99999999999999999.999 BHD.',
    );
  }
  return SalesTotals(
    subtotal: subtotal,
    discount: discount,
    tax: tax,
    total: total,
  );
}

/// Purchase cost and input VAT for one priced line, as posted by the server.
({BigInt cost, BigInt inputVat}) purchaseLineCost(
  SalesLineAmounts line, {
  required bool recoverable,
}) {
  return recoverable
      ? (cost: line.net, inputVat: line.tax)
      : (cost: line.net + line.tax, inputVat: BigInt.zero);
}

BigInt _parseScaled(
  String input, {
  required int scale,
  required String example,
  required bool allowZero,
  required BigInt max,
}) {
  final text = input.trim();
  if (text.isEmpty) {
    throw MoneyException('Enter a number such as $example.');
  }
  var seenDigit = false;
  var seenDot = false;
  var fraction = 0;
  for (final code in text.codeUnits) {
    if (code == 46 && !seenDot) {
      seenDot = true;
      continue;
    }
    if (code < 48 || code > 57) {
      throw MoneyException('Enter a number such as $example.');
    }
    seenDigit = true;
    if (seenDot) {
      fraction += 1;
      if (fraction > scale) {
        throw MoneyException('Use at most $scale decimal places.');
      }
    }
  }
  if (!seenDigit || (seenDot && fraction == 0)) {
    throw MoneyException('Enter a number such as $example.');
  }
  final parts = text.split('.');
  final digits = seenDot
      ? '${parts.first}${parts.last.padRight(scale, '0')}'
      : '${parts.first}${'0' * scale}';
  final value = BigInt.parse(digits);
  if ((!allowZero && value <= BigInt.zero) || value > max) {
    throw MoneyException('Enter a number such as $example.');
  }
  return value;
}

BigInt _roundDiv(BigInt numerator, BigInt denominator) {
  final negative = numerator.isNegative;
  final absolute = numerator.abs();
  final rounded = (absolute + (denominator ~/ BigInt.two)) ~/ denominator;
  return negative ? -rounded : rounded;
}

String formatQuantity(BigInt quantity) {
  final whole = quantity ~/ _quantityScale;
  final fraction = (quantity % _quantityScale).toString().padLeft(4, '0');
  return '$whole.$fraction';
}

String formatPercent(BigInt percent) {
  final whole = percent ~/ _percentScale;
  final fraction = (percent % _percentScale).toString().padLeft(4, '0');
  return '$whole.$fraction';
}

String formatTaxRate(BigInt rate) {
  final whole = rate ~/ _rateScale;
  final fraction = (rate % _rateScale).toString().padLeft(3, '0');
  return '$whole.$fraction';
}
