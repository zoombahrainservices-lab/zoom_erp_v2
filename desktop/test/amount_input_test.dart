import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zoom_accounting/amount_input.dart';
import 'package:zoom_accounting/money.dart';
import 'package:zoom_accounting/report_excel.dart';

void main() {
  const formatter = AmountInputFormatter();

  TextEditingValue edit(String old, String next, {int? cursor, int? oldCursor}) {
    return formatter.formatEditUpdate(
      TextEditingValue(
        text: old,
        selection: TextSelection.collapsed(offset: oldCursor ?? old.length),
      ),
      TextEditingValue(
        text: next,
        selection: TextSelection.collapsed(offset: cursor ?? next.length),
      ),
    );
  }

  test('typing 100000 groups while the cursor stays at the end', () {
    var value = const TextEditingValue();
    for (final digit in ['1', '0', '0', '0', '0', '0']) {
      final next = '${value.text}$digit';
      value = formatter.formatEditUpdate(
        value,
        TextEditingValue(
          text: next,
          selection: TextSelection.collapsed(offset: next.length),
        ),
      );
    }
    expect(value.text, '100,000');
    expect(value.selection.extentOffset, value.text.length);
  });

  test('a typed comma may stay incomplete until save', () {
    var value = edit('100', '100,');
    expect(value.text, '100,');
    value = edit(value.text, '100,0');
    expect(value.text, '100,0');
    value = edit(value.text, '100,00');
    expect(value.text, '100,00');
    expect(() => plainAmount(value.text), throwsA(isA<MoneyException>()));
    value = edit(value.text, '100,000');
    expect(value.text, '100,000');
    expect(plainAmount(value.text), '100000');
  });

  test('paste keeps a valid group and a malformed group', () {
    expect(edit('', '100000').text, '100,000');
    expect(edit('', '100,000.125').text, '100,000.125');
    expect(edit('', '10,00').text, '10,00');
    expect(plainAmount('100,000.125'), '100000.125');
    expect(
      () => plainAmount('10,00'),
      throwsA(
        predicate(
          (error) =>
              error is MoneyException && error.message.contains('10,000'),
        ),
      ),
    );
  });

  test('editing a digit in the middle regroups and keeps the caret', () {
    final edited = edit('100,000', '1500,000', cursor: 2);
    expect(edited.text, '1,500,000');
    expect(edited.selection.extentOffset, 3);
  });

  test('backspace and a decimal point stay usable', () {
    final deleted = edit('100,000', '100,00');
    expect(deleted.text, '10,000');
    final dotted = edit('100,000', '100,000.');
    expect(dotted.text, '100,000.');
    final fraction = edit(dotted.text, '100,000.125');
    expect(fraction.text, '100,000.125');
    final selected = formatter.formatEditUpdate(
      const TextEditingValue(
        text: '100,000',
        selection: TextSelection(baseOffset: 2, extentOffset: 5),
      ),
      const TextEditingValue(
        text: '1000',
        selection: TextSelection.collapsed(offset: 2),
      ),
    );
    expect(selected.text, '1,000');
  });

  testWidgets('an amount field groups typed and pasted values', (tester) async {
    final controller = TextEditingController();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TextField(
            key: const Key('amount'),
            controller: controller,
            inputFormatters: amountInputFormatters,
          ),
        ),
      ),
    );
    await tester.enterText(find.byKey(const Key('amount')), '100000');
    await tester.pump();
    expect(controller.text, '100,000');
    await tester.enterText(find.byKey(const Key('amount')), '100,000.125');
    await tester.pump();
    expect(controller.text, '100,000.125');
    expect(plainAmount(controller.text), '100000.125');
    await tester.enterText(find.byKey(const Key('amount')), '10,00');
    await tester.pump();
    expect(controller.text, '10,00');
  });

  test('excel amount cells stay numeric and use a number format', () {
    final bytes = buildReportXlsx(
      sheetName: 'Amounts',
      headers: const ['Number', 'BHD', 'USD'],
      rows: const [
        ['INV-1001', '100000.000', '100000.00'],
        ['INV-1002', '-4000.000', '66.67'],
        ['INV-1003', '100,000.125', '1000'],
      ],
      amountFrom: 1,
    );
    final text = utf8.decode(bytes, allowMalformed: true);
    expect(text, contains('<v>100000.000</v>'));
    expect(text, contains('<v>100000.00</v>'));
    expect(text, contains('<v>100000.125</v>'));
    expect(text, contains('<v>-4000.000</v>'));
    expect(text, isNot(contains('<v>100,000')));
    expect(text, contains('#,##0.000'));
    expect(text, contains('#,##0.00'));
    expect(text, contains('t="inlineStr"'));
    expect(text, contains('INV-1001'));
    expect(text, contains('<c r="C4" s="11"><v>100000.00</v></c>'));
    expect(text, contains('<c r="B4" s="2"><v>100000.000</v></c>'));
  });
}
