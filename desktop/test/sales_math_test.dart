import 'package:flutter_test/flutter_test.dart';
import 'package:zoom_accounting/money.dart';
import 'package:zoom_accounting/sales_math.dart';

void main() {
  test('sales rounding matches the ledger fixtures', () {
    final tiny = priceSalesLine(
      quantity: parseQuantity('1.5'),
      unitPrice: parseBhd('0.001'),
      discountKind: 'amount',
      discountValue: parseBhd('0'),
      taxRate: parseTaxRate('0'),
    );
    expect(formatBhd(tiny.total), '0.002');

    final discounted = priceSalesLine(
      quantity: parseQuantity('1'),
      unitPrice: parseBhd('10.005'),
      discountKind: 'percent',
      discountValue: parsePercent('10'),
      taxRate: parseTaxRate('10'),
    );
    expect(formatBhd(discounted.discount), '1.001');
    expect(formatBhd(discounted.net), '9.004');
    expect(formatBhd(discounted.tax), '0.900');
    expect(formatBhd(discounted.total), '9.904');

    final plain = priceSalesLine(
      quantity: parseQuantity('1'),
      unitPrice: parseBhd('100'),
      discountKind: 'amount',
      discountValue: parseBhd('0'),
      taxRate: parseTaxRate('0'),
    );
    expect(formatBhd(plain.total), '100.000');

    final standard = priceSalesLine(
      quantity: parseQuantity('1'),
      unitPrice: parseBhd('100'),
      discountKind: 'amount',
      discountValue: parseBhd('0'),
      taxRate: parseTaxRate('10'),
    );
    expect(formatBhd(standard.tax), '10.000');
    expect(formatBhd(standard.total), '110.000');

    final halfFil = priceSalesLine(
      quantity: parseQuantity('1'),
      unitPrice: parseBhd('0.005'),
      discountKind: 'amount',
      discountValue: parseBhd('0'),
      taxRate: parseTaxRate('10'),
    );
    expect(formatBhd(halfFil.tax), '0.001');

    final summed = sumSalesLines([tiny, discounted]);
    expect(formatBhd(summed.tax), '0.900');
    expect(formatBhd(summed.total), '9.906');
  });

  test('a discount above the line is rejected', () {
    expect(
      () => priceSalesLine(
        quantity: parseQuantity('1'),
        unitPrice: parseBhd('1.000'),
        discountKind: 'amount',
        discountValue: parseBhd('2.000'),
        taxRate: parseTaxRate('0'),
      ),
      throwsA(isA<MoneyException>()),
    );
  });
}
