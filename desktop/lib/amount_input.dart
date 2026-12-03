import 'package:flutter/services.dart';

import 'money.dart';

/// Amount fields. Grouping is display-only; save with [plainAmount].
const List<TextInputFormatter> amountInputFormatters = [AmountInputFormatter()];

/// Exact decimal for an API payload or parser, after grouping is checked.
String plainAmount(String input) => ungroupAmount(input);

/// Groups digits as staff type, and leaves a pasted `10,00` for save to reject.
class AmountInputFormatter extends TextInputFormatter {
  const AmountInputFormatter();

  @override
  TextEditingValue formatEditUpdate(
    TextEditingValue oldValue,
    TextEditingValue newValue,
  ) {
    if (newValue.text == oldValue.text) {
      return newValue;
    }
    final cleaned = _sanitize(newValue, dropCommas: false);
    if (cleaned.text.isEmpty || cleaned.text == '-') {
      return cleaned;
    }
    if (!_shouldRegroup(oldValue, newValue)) {
      return cleaned;
    }
    return _regroup(cleaned);
  }

  bool _shouldRegroup(TextEditingValue oldValue, TextEditingValue newValue) {
    if (_inserted(oldValue.text, newValue.text).contains(',')) {
      return false;
    }
    final lengthChange = (newValue.text.length - oldValue.text.length).abs();
    if (_incomplete(oldValue.text) &&
        lengthChange <= 1 &&
        newValue.text.contains(',')) {
      return false;
    }
    return true;
  }

  bool _incomplete(String text) =>
      text.contains(',') && !_fullyGrouped(text);

  bool _fullyGrouped(String text) {
    return RegExp(r'^-?\d{1,3}(?:,\d{3})+(\.\d*)?$').hasMatch(text) ||
        RegExp(r'^-?\d+(\.\d*)?$').hasMatch(text);
  }

  String _inserted(String oldText, String newText) {
    var start = 0;
    final oldEndLimit = oldText.length;
    final newEndLimit = newText.length;
    while (start < oldEndLimit &&
        start < newEndLimit &&
        oldText.codeUnitAt(start) == newText.codeUnitAt(start)) {
      start += 1;
    }
    var oldEnd = oldEndLimit;
    var newEnd = newEndLimit;
    while (oldEnd > start &&
        newEnd > start &&
        oldText.codeUnitAt(oldEnd - 1) == newText.codeUnitAt(newEnd - 1)) {
      oldEnd -= 1;
      newEnd -= 1;
    }
    return newText.substring(start, newEnd);
  }

  TextEditingValue _regroup(TextEditingValue value) {
    final raw = value.text;
    final negative = raw.startsWith('-');
    final body = (negative ? raw.substring(1) : raw).replaceAll(',', '');
    final dot = body.indexOf('.');
    final whole = dot < 0 ? body : body.substring(0, dot);
    final fraction = dot < 0 ? '' : body.substring(dot);
    final grouped = '${negative ? '-' : ''}${groupDigits(whole)}$fraction';
    return TextEditingValue(
      text: grouped,
      selection: _mapSelection(raw, grouped, value.selection),
    );
  }

  TextSelection _mapSelection(
    String raw,
    String grouped,
    TextSelection selection,
  ) {
    if (!selection.isValid) {
      return TextSelection.collapsed(offset: grouped.length);
    }
    return TextSelection(
      baseOffset: _offsetAfter(grouped, _significantBefore(raw, selection.baseOffset)),
      extentOffset: _offsetAfter(
        grouped,
        _significantBefore(raw, selection.extentOffset),
      ),
    );
  }

  int _significantBefore(String text, int offset) {
    final end = offset.clamp(0, text.length);
    var count = 0;
    for (var index = 0; index < end; index += 1) {
      final code = text.codeUnitAt(index);
      final digit = code >= 48 && code <= 57;
      final dot = code == 46;
      final minus = code == 45 && index == 0;
      if (digit || dot || minus) {
        count += 1;
      }
    }
    return count;
  }

  int _offsetAfter(String text, int count) {
    if (count <= 0) {
      return 0;
    }
    var seen = 0;
    for (var index = 0; index < text.length; index += 1) {
      final code = text.codeUnitAt(index);
      final digit = code >= 48 && code <= 57;
      final dot = code == 46;
      final minus = code == 45 && index == 0;
      if (digit || dot || minus) {
        seen += 1;
        if (seen == count) {
          return index + 1;
        }
      }
    }
    return text.length;
  }
}

TextEditingValue _sanitize(TextEditingValue value, {required bool dropCommas}) {
  final text = value.text;
  final buffer = StringBuffer();
  final mapped = List<int>.filled(text.length + 1, 0);
  var seenDot = false;
  for (var index = 0; index < text.length; index += 1) {
    mapped[index] = buffer.length;
    final char = text[index];
    if (char == '-' && buffer.isEmpty) {
      buffer.write(char);
      continue;
    }
    if (char == ',' && !dropCommas) {
      buffer.write(char);
      continue;
    }
    if (char == '.' && !seenDot) {
      seenDot = true;
      buffer.write(char);
      continue;
    }
    final code = char.codeUnitAt(0);
    if (code >= 48 && code <= 57) {
      buffer.write(char);
    }
  }
  mapped[text.length] = buffer.length;
  final sanitized = buffer.toString();
  if (sanitized == text) {
    return value;
  }
  int mapOffset(int offset) {
    if (offset <= 0) {
      return 0;
    }
    if (offset >= text.length) {
      return sanitized.length;
    }
    return mapped[offset];
  }

  final selection = value.selection;
  return TextEditingValue(
    text: sanitized,
    selection: selection.isValid
        ? TextSelection(
            baseOffset: mapOffset(selection.baseOffset),
            extentOffset: mapOffset(selection.extentOffset),
          )
        : TextSelection.collapsed(offset: sanitized.length),
  );
}
