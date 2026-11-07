import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:zoom_accounting/money.dart';
import 'package:zoom_accounting/sales_math.dart';

// The same cases run against the Rust API and the PostgreSQL posting functions.
// See docs/PRICING.md.
final Map<String, dynamic> _cases =
    jsonDecode(File('../docs/pricing_golden_cases.json').readAsStringSync())
        as Map<String, dynamic>;

SalesLineAmounts _price(Map<String, dynamic> line) {
  final kind = line['discount_kind'] as String;
  return priceSalesLine(
    quantity: parseQuantity(line['quantity'] as String),
    unitPrice: parseBhd(line['unit_price'] as String),
    discountKind: kind,
    discountValue: kind == 'percent'
        ? parsePercent(line['discount_value'] as String)
        : parseBhd(line['discount_value'] as String),
    taxRate: parseTaxRate(line['tax_rate'] as String),
  );
}

void main() {
  test('golden cases use calculation version 1', () {
    expect(_cases['calculation_version'], 1);
  });

  final priced = <String, SalesLineAmounts>{};
  for (final raw in _cases['lines'] as List<dynamic>) {
    final line = raw as Map<String, dynamic>;
    final name = line['name'] as String;
    test('line $name', () {
      if (line.containsKey('error')) {
        expect(() => _price(line), throwsA(isA<MoneyException>()));
        return;
      }
      final amounts = _price(line);
      final expected = line['expect'] as Map<String, dynamic>;
      expect(formatBhd(amounts.extended), expected['extended']);
      expect(formatBhd(amounts.discount), expected['discount']);
      expect(formatBhd(amounts.net), expected['net']);
      expect(formatBhd(amounts.tax), expected['tax']);
      expect(formatBhd(amounts.total), expected['total']);
    });
    if (!line.containsKey('error')) {
      priced[name] = _price(line);
    }
  }

  for (final raw in _cases['documents'] as List<dynamic>) {
    final document = raw as Map<String, dynamic>;
    test('document ${document['name']}', () {
      final repeat = document['repeat'] as int? ?? 1;
      final lines = [
        for (var i = 0; i < repeat; i++)
          for (final name in document['lines'] as List<dynamic>)
            priced[name as String]!,
      ];
      if (document.containsKey('error')) {
        expect(() => sumSalesLines(lines), throwsA(isA<MoneyException>()));
        return;
      }
      final totals = sumSalesLines(lines);
      final expected = document['expect'] as Map<String, dynamic>;
      expect(formatBhd(totals.subtotal), expected['subtotal']);
      expect(formatBhd(totals.discount), expected['discount']);
      expect(formatBhd(totals.tax), expected['tax']);
      expect(formatBhd(totals.total), expected['total']);
    });
  }

  for (final raw in _cases['purchase_costs'] as List<dynamic>) {
    final purchase = raw as Map<String, dynamic>;
    test('purchase cost ${purchase['name']}', () {
      final net = parseBhd(purchase['net'] as String);
      final tax = parseBhd(purchase['tax'] as String);
      final posted = purchaseLineCost(
        SalesLineAmounts(
          extended: net,
          discount: BigInt.zero,
          net: net,
          tax: tax,
          total: net + tax,
        ),
        recoverable: purchase['recoverable'] as bool,
      );
      final expected = purchase['expect'] as Map<String, dynamic>;
      expect(formatBhd(posted.cost), expected['cost']);
      expect(formatBhd(posted.inputVat), expected['input_vat']);
      expect(formatBhd(net + tax), expected['payable']);
    });
  }
}
