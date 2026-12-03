class MoneyException implements Exception {
  const MoneyException(this.message);

  final String message;
}

final BigInt bhdScale = BigInt.from(1000);
final BigInt maxBhdMillimes = BigInt.parse('99999999999999999999');

/// Shown when thousands separators are not complete groups of three.
const amountGroupingMessage = 'Enter an amount such as 10,000 or 10000.';

/// Removes valid thousands separators. Calculation and storage use the result.
///
/// An incomplete group is allowed in the field while typing. On save this
/// rejects malformed grouping such as `10,00`. Values without commas pass
/// through unchanged, including an empty string.
String ungroupAmount(String input) {
  final text = input.trim();
  if (!text.contains(',')) {
    return text;
  }
  final match = RegExp(r'^(-?)(\d{1,3}(?:,\d{3})+)(\.\d*)?$').firstMatch(text);
  if (match == null) {
    throw const MoneyException(amountGroupingMessage);
  }
  return '${match.group(1)}${match.group(2)!.replaceAll(',', '')}${match.group(3) ?? ''}';
}

/// Groups the integer part of an exact decimal for display.
///
/// `100000.000` becomes `100,000.000` and `100000.00` becomes `100,000.00`.
/// The fraction, sign, and scale are unchanged. Non-amounts, including
/// integers such as account codes, are returned unchanged.
String groupAmount(String value) {
  final text = value.trim();
  if (text.isEmpty || text == '—') {
    return value;
  }
  final match = RegExp(
    r'^(-?)(\d{1,3}(?:,\d{3})*|\d+)(\.\d+)$',
  ).firstMatch(text);
  if (match == null) {
    return value;
  }
  final rawInteger = match.group(2)!;
  if (rawInteger.contains(',') &&
      !RegExp(r'^\d{1,3}(?:,\d{3})+$').hasMatch(rawInteger)) {
    return value;
  }
  final digits = rawInteger.replaceAll(',', '');
  return '${match.group(1)}${groupDigits(digits)}${match.group(3)}';
}

/// Display grouping for a BHD amount or a `BHD 100000.000` label.
String groupMoneyLabel(String value) {
  final text = value.trim();
  final prefixed = RegExp(
    r'^(BHD|USD|EUR|GBP|SAR|AED|KWD|QAR|OMR|JPY|CNY|INR|CHF|CAD|AUD)\s+(-?\d[\d,]*\.\d+)$',
  ).firstMatch(text);
  if (prefixed != null) {
    return '${prefixed.group(1)} ${groupAmount(prefixed.group(2)!)}';
  }
  final suffixed = RegExp(
    r'^(-?\d[\d,]*\.\d+)\s+(BHD|USD|EUR|GBP|SAR|AED|KWD|QAR|OMR|JPY|CNY|INR|CHF|CAD|AUD)$',
  ).firstMatch(text);
  if (suffixed != null) {
    return '${groupAmount(suffixed.group(1)!)} ${suffixed.group(2)}';
  }
  return groupAmount(value);
}

String groupDigits(String digits) {
  if (digits.length <= 3) {
    return digits;
  }
  final buffer = StringBuffer();
  final lead = digits.length % 3;
  if (lead > 0) {
    buffer.write(digits.substring(0, lead));
  }
  for (var index = lead; index < digits.length; index += 3) {
    if (buffer.isNotEmpty) {
      buffer.write(',');
    }
    buffer.write(digits.substring(index, index + 3));
  }
  return buffer.toString();
}

String bhdText(Object? value) {
  final text = '${value ?? ''}'.trim();
  if (text.isEmpty || text == '—') {
    return text.isEmpty ? '' : text;
  }
  return 'BHD ${groupAmount(text)}';
}

BigInt parseBhd(String input) {
  final text = ungroupAmount(input);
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

/// Display form of a BHD amount. Calculations and API values use [formatBhd].
String displayBhd(BigInt millimes) => groupAmount(formatBhd(millimes));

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
