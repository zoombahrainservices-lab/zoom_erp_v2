import 'dart:convert';

import 'package:web/web.dart' as web;
import 'package:zoom_accounting/money.dart';

const maximumLine = '99999999999999999.999';

void main() {
  final lines = <String>[];
  void check(String name, String actual, String expected) {
    lines.add(
      actual == expected
          ? 'PASS $name'
          : 'FAIL $name actual=$actual expected=$expected',
    );
  }

  check('one-fil', formatBhd(parseBhd('0.001')), '0.001');
  check(
    'ten-minus-nine-nine-nine-nine',
    formatBhd(parseBhd('10.000') - parseBhd('9.999')),
    '0.001',
  );
  check('column-difference', bhdTotals(['1.000'], ['0.999']).difference, '0.001');
  check(
    'large-difference',
    bhdTotals([maximumLine], ['99999999999999999.998']).difference,
    '0.001',
  );
  check(
    'decimal-json',
    jsonEncode({'amount': canonicalBhd('0.001')}),
    '{"amount":"0.001"}',
  );
  final failed = lines.where((line) => line.startsWith('FAIL')).length;
  lines.add(failed == 0 ? 'BROWSER_MONEY_OK' : 'BROWSER_MONEY_FAILED $failed');
  web.document.body?.textContent = lines.join('\n');
}
