import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:zoom_accounting/money.dart';

const maximumLine = '99999999999999999.999';
const oneFilAboveMaximum = '100000000000000000.000';
const signed64BitBoundary = '9223372036854775.807';
const oneFilAbove64BitBoundary = '9223372036854775.808';
const halfOf64BitBoundary = '5000000000000000.000';

void main() {
  test('adds and formats BHD without binary floating point', () {
    expect(formatBhd(addBhd(parseBhd('0.1'), parseBhd('0.2'))), '0.300');
    expect(formatBhd(parseBhd('100')), '100.000');
    expect(formatBhd(parseBhd('100.5')), '100.500');
    final totals = bhdTotals(['100.000', ''], ['', '100.000']);
    expect(totals.debit, '100.000');
    expect(totals.credit, '100.000');
    expect(totals.difference, '0.000');
    expect(totals.error, isNull);
  });

  test('rejects amounts the ledger will not store', () {
    expect(() => parseBhd('100.0001'), throwsA(isA<MoneyException>()));
    expect(() => parseBhd('-1.000'), throwsA(isA<MoneyException>()));
    expect(() => parseBhd('1e2'), throwsA(isA<MoneyException>()));
    expect(() => parseBhd('01.000'), throwsA(isA<MoneyException>()));
    expect(
      () => parseBhd('100000000000000000.000'),
      throwsA(isA<MoneyException>()),
    );
    final totals = bhdTotals(['1.0001'], ['1.0001']);
    expect(totals.error, isNotNull);
  });

  test('keeps the maximum line and rejects one fils above it', () {
    expect(() => int.parse('99999999999999999999'), throwsFormatException);
    expect(parseBhd(maximumLine), BigInt.parse('99999999999999999999'));
    expect(formatBhd(parseBhd(maximumLine)), maximumLine);
    expect(() => parseBhd(oneFilAboveMaximum), throwsA(isA<MoneyException>()));
  });

  test('journal totals cross the signed 64-bit boundary exactly', () {
    expect(formatBhd(parseBhd(signed64BitBoundary)), signed64BitBoundary);
    expect(
      formatBhd(parseBhd(oneFilAbove64BitBoundary)),
      oneFilAbove64BitBoundary,
    );
    expect(() => int.parse('9223372036854775808'), throwsFormatException);

    final crossed = bhdTotals(
      [halfOf64BitBoundary, halfOf64BitBoundary],
      [halfOf64BitBoundary, halfOf64BitBoundary],
    );
    expect(crossed.error, isNull);
    expect(crossed.debit, '10000000000000000.000');
    expect(crossed.credit, '10000000000000000.000');
    expect(crossed.difference, '0.000');

    final balanced = bhdTotals(
      [maximumLine, maximumLine],
      [maximumLine, maximumLine],
    );
    expect(balanced.debit, '199999999999999999.998');
    expect(balanced.credit, '199999999999999999.998');
    expect(balanced.difference, '0.000');

    final unbalanced = bhdTotals([maximumLine], ['99999999999999999.998']);
    expect(unbalanced.debit, maximumLine);
    expect(unbalanced.credit, '99999999999999999.998');
    expect(unbalanced.difference, '0.001');
  });

  test('a difference of exactly 0.001 is kept', () {
    expect(formatBhd(parseBhd('0.001')), '0.001');
    expect(formatBhd(parseBhd('10.000') - parseBhd('9.999')), '0.001');
    final totals = bhdTotals(['1.000'], ['0.999']);
    expect(totals.error, isNull);
    expect(totals.difference, '0.001');
    final large = bhdTotals([maximumLine], ['99999999999999999.998']);
    expect(large.difference, '0.001');
  });

  test('groups display amounts without changing stored decimals', () {
    expect(groupAmount('100000.000'), '100,000.000');
    expect(groupAmount('100000.00'), '100,000.00');
    expect(groupAmount('-100000.125'), '-100,000.125');
    expect(groupAmount('100,000.000'), '100,000.000');
    expect(groupAmount('10,00'), '10,00');
    expect(groupAmount('1000'), '1000');
    expect(groupMoneyLabel('BHD 13780.000'), 'BHD 13,780.000');
    expect(displayBhd(parseBhd('100000')), '100,000.000');
    expect(formatBhd(parseBhd('100,000')), '100000.000');
    expect(formatBhd(parseBhd('100000.125')), '100000.125');
    expect(canonicalBhd('100,000.125'), '100000.125');
    expect(canonicalBhd('100000'), '100000.000');
    expect(
      () => parseBhd('10,00'),
      throwsA(
        predicate(
          (error) =>
              error is MoneyException &&
              error.message.contains('10,000') &&
              error.message.contains('10000'),
        ),
      ),
    );
    expect(() => ungroupAmount('10,00.125'), throwsA(isA<MoneyException>()));
    expect(ungroupAmount('1,000,000.125'), '1000000.125');
    expect(parseBhd('99,999,999,999,999,999.999'), parseBhd(maximumLine));
  });

  test('serializes money as decimal strings', () {
    final payload = jsonEncode({
      'debit': canonicalBhd(maximumLine),
      'credit': canonicalBhd(oneFilAbove64BitBoundary),
      'small': canonicalBhd('0.1'),
    });
    expect(
      payload,
      '{"debit":"$maximumLine","credit":"$oneFilAbove64BitBoundary","small":"0.100"}',
    );
    final decoded = jsonDecode(payload) as Map<String, dynamic>;
    expect(decoded['debit'], isA<String>());
    expect(formatBhd(parseBhd(decoded['debit'] as String)), maximumLine);
    expect(
      formatBhd(parseBhd(decoded['credit'] as String)),
      oneFilAbove64BitBoundary,
    );
    expect(formatBhd(parseBhd(decoded['small'] as String)), '0.100');
  });
}
