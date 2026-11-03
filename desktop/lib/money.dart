class MoneyException implements Exception {
  const MoneyException(this.message);

  final String message;
}

final BigInt bhdScale = BigInt.from(1000);
final BigInt maxBhdMillimes = BigInt.parse('99999999999999999999');

BigInt parseBhd(String input) {
  final text = input.trim();
  if (text.isEmpty || text.length > 21) {
    throw const MoneyException('Enter a BHD amount such as 100.000.');
  }
  var seenDigit = false;
  var seenDot = false;
  var fraction = 0;
  var integerDigits = 0;
  for (final code in text.codeUnits) {
    if (code == 46 && !seenDot) {
      seenDot = true;
      continue;
    }
    if (code < 48 || code > 57) {
      throw const MoneyException('Enter a BHD amount such as 100.000.');
    }
    seenDigit = true;
    if (seenDot) {
      fraction += 1;
      if (fraction > 3) {
        throw const MoneyException(
          'BHD amounts use at most three decimal places.',
        );
      }
    } else {
      integerDigits += 1;
      if (integerDigits > 17) {
        throw const MoneyException(
          'That amount is outside the supported range.',
        );
      }
    }
  }
  if (!seenDigit || (seenDot && fraction == 0)) {
    throw const MoneyException('Enter a BHD amount such as 100.000.');
  }
  final integer = text.split('.').first;
  if (integer.length > 1 && integer.startsWith('0')) {
    throw const MoneyException('Enter a BHD amount such as 100.000.');
  }
  final padded = seenDot
      ? '$integer${text.split('.').last.padRight(3, '0')}'
      : '${integer}000';
  final value = BigInt.parse(padded);
  if (value > maxBhdMillimes) {
    throw const MoneyException('That amount is outside the supported range.');
  }
  return value;
}

String formatBhd(BigInt millimes) {
  final negative = millimes.isNegative;
  final absolute = millimes.abs();
  final whole = absolute ~/ bhdScale;
  final fraction = (absolute % bhdScale).toString().padLeft(3, '0');
  return '${negative ? '-' : ''}$whole.$fraction';
}

BigInt addBhd(BigInt left, BigInt right) => left + right;

class BhdColumnTotals {
  const BhdColumnTotals({
    required this.debit,
    required this.credit,
    required this.difference,
    this.error,
  });

  final String debit;
  final String credit;
  final String difference;
  final String? error;
}

BhdColumnTotals bhdTotals(List<String> debits, List<String> credits) {
  if (debits.length != credits.length) {
    return const BhdColumnTotals(
      debit: '0.000',
      credit: '0.000',
      difference: '0.000',
      error: 'Each line needs a debit and a credit.',
    );
  }
  var debit = BigInt.zero;
  var credit = BigInt.zero;
  for (var index = 0; index < debits.length; index += 1) {
    try {
      debit = addBhd(debit, _blankZero(debits[index]));
      credit = addBhd(credit, _blankZero(credits[index]));
    } on MoneyException catch (error) {
      return BhdColumnTotals(
        debit: '0.000',
        credit: '0.000',
        difference: '0.000',
        error: error.message,
      );
    }
  }
  return BhdColumnTotals(
    debit: formatBhd(debit),
    credit: formatBhd(credit),
    difference: formatBhd(debit - credit),
  );
}

BigInt _blankZero(String input) {
  if (input.trim().isEmpty) {
    return BigInt.zero;
  }
  return parseBhd(input);
}

String canonicalBhd(String input) {
  if (input.trim().isEmpty) {
    return '0.000';
  }
  return formatBhd(parseBhd(input));
}
