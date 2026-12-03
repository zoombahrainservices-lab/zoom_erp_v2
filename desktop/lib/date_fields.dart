import 'package:flutter/material.dart';

import 'connection_screen.dart';
import 'date_dom_stub.dart' if (dart.library.html) 'date_dom_web.dart';
import 'field_error.dart';

final _apiDate = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$');
final _displayDate = RegExp(r'^(\d{2})/(\d{2})/(\d{4})$');

DateTime? dateFromApi(String value) {
  final match = _apiDate.firstMatch(value.trim());
  if (match == null) {
    return null;
  }
  return _validDate(
    int.parse(match.group(1)!),
    int.parse(match.group(2)!),
    int.parse(match.group(3)!),
  );
}

String dateToApi(DateTime date) {
  final month = date.month.toString().padLeft(2, '0');
  final day = date.day.toString().padLeft(2, '0');
  return '${date.year}-$month-$day';
}

/// Newest document date first, then id, so report downloads stay in date order.
List<Map<String, dynamic>> sortRowsNewestFirst(
  List<Map<String, dynamic>> rows,
  String dateKey,
) {
  final sorted = [...rows];
  sorted.sort((left, right) {
    final byDate = '${right[dateKey] ?? ''}'.compareTo('${left[dateKey] ?? ''}');
    if (byDate != 0) {
      return byDate;
    }
    return '${right['id'] ?? ''}'.compareTo('${left['id'] ?? ''}');
  });
  return sorted;
}

/// A stored date plus a number of calendar days, or the original text when
/// it is not a real date.
String dateAfterDays(String apiDate, int days) {
  final date = dateFromApi(apiDate.trim());
  if (date == null) {
    return apiDate;
  }
  final due = DateTime(date.year, date.month, date.day + days);
  return dateToApi(due);
}

String dateToDisplay(DateTime date) {
  final day = date.day.toString().padLeft(2, '0');
  final month = date.month.toString().padLeft(2, '0');
  return '$day/$month/${date.year}';
}

/// Local wall time of an RFC 3339 instant, with its UTC offset so readers in
/// different time zones can compare entries.
String instantToDisplay(String value) {
  final parsed = DateTime.tryParse(value);
  if (parsed == null) {
    return value;
  }
  final local = parsed.toLocal();
  String two(int number) => number.toString().padLeft(2, '0');
  final offset = local.timeZoneOffset;
  final minutes = offset.inMinutes.abs();
  final sign = offset.isNegative ? '-' : '+';
  return '${dateToDisplay(local)} '
      '${two(local.hour)}:${two(local.minute)}:${two(local.second)} '
      'UTC$sign${two(minutes ~/ 60)}:${two(minutes % 60)}';
}

DateTime? _validDate(int year, int month, int day) {
  if (year < 1900 || year > 2200 || month < 1 || month > 12 || day < 1) {
    return null;
  }
  final date = DateTime(year, month, day);
  if (date.year != year || date.month != month || date.day != day) {
    return null;
  }
  return date;
}

/// A missing date, a date that is not a calendar day, or a start after the
/// end. An as-of report uses only the end date.
String? validateReportRange(String start, String end, {bool asOf = false}) {
  if (asOf) {
    if (dateFromApi(end.trim()) == null) {
      return 'Enter an as of date.';
    }
    return null;
  }
  final from = dateFromApi(start.trim());
  final to = dateFromApi(end.trim());
  if (from == null || to == null) {
    return 'Enter a start date and an end date.';
  }
  if (from.isAfter(to)) {
    return 'The start date cannot be after the end date.';
  }
  return null;
}

DateTime? _parseTyped(String value) {
  final text = value.trim();
  final api = _apiDate.firstMatch(text);
  if (api != null) {
    return _validDate(
      int.parse(api.group(1)!),
      int.parse(api.group(2)!),
      int.parse(api.group(3)!),
    );
  }
  final shown = _displayDate.firstMatch(text);
  if (shown == null) {
    return null;
  }
  return _validDate(
    int.parse(shown.group(3)!),
    int.parse(shown.group(2)!),
    int.parse(shown.group(1)!),
  );
}

class AccountingDateField extends StatefulWidget {
  const AccountingDateField({
    required this.controller,
    required this.label,
    this.enabled = true,
    this.error,
    this.focusNode,
    this.onEdited,
    super.key,
  });

  final TextEditingController controller;
  final String label;
  final bool enabled;
  final String? error;
  final FocusNode? focusNode;
  final VoidCallback? onEdited;

  @override
  State<AccountingDateField> createState() => _AccountingDateFieldState();
}

class _AccountingDateFieldState extends State<AccountingDateField> {
  static final _live = <_AccountingDateFieldState>{};

  late final TextEditingController _display;
  late final void Function(String label, String value) _onDomValue = _applyDom;
  FocusNode? _ownFocus;
  var _writing = false;

  FocusNode get _focus => widget.focusNode ?? _ownFocus!;

  @override
  void initState() {
    super.initState();
    if (widget.focusNode == null) {
      _ownFocus = FocusNode();
    }
    _display = TextEditingController(text: _shown(widget.controller.text));
    widget.controller.addListener(_fromApi);
    _live.add(this);
    bindDateDom(_onDomValue);
  }

  @override
  void didUpdateWidget(AccountingDateField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_fromApi);
      widget.controller.addListener(_fromApi);
      _fromApi();
    }
  }

  @override
  void dispose() {
    unbindDateDom(_onDomValue);
    _live.remove(this);
    widget.controller.removeListener(_fromApi);
    _display.dispose();
    _ownFocus?.dispose();
    super.dispose();
  }

  void _fromApi() {
    if (_writing) {
      return;
    }
    final shown = _shown(widget.controller.text);
    if (_display.text != shown) {
      _display.text = shown;
    }
  }

  String _shown(String api) {
    final date = dateFromApi(api);
    return date == null ? api : dateToDisplay(date);
  }

  void _applyDom(String label, String value) {
    if (!mounted || label != widget.label) {
      return;
    }
    final peers = _live
        .where((field) => field.mounted && field.widget.label == label)
        .length;
    if (peers != 1 && !_focus.hasFocus) {
      return;
    }
    // An empty semantics box usually means the browser has not mirrored the
    // field yet. A date that is actually shown is copied in below.
    if (value.trim().isEmpty && _display.text.isNotEmpty) {
      return;
    }
    _typed(value);
  }

  void _typed(String value) {
    final date = _parseTyped(value);
    final next = date == null ? value.trim() : dateToApi(date);
    final shown = date == null ? value.trim() : dateToDisplay(date);
    final storedSame = widget.controller.text == next;
    final displaySame = _display.text == shown || _display.text == value.trim();
    if (storedSame && displaySame) {
      return;
    }
    _writing = true;
    widget.controller.text = next;
    if (_display.text != shown) {
      _display.text = shown;
    }
    _writing = false;
    if (!storedSame) {
      widget.onEdited?.call();
    }
    if (mounted) {
      setState(() {});
    }
  }

  Future<void> _pick() async {
    final current = _parseTyped(_display.text) ?? DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: current,
      firstDate: DateTime(1900),
      lastDate: DateTime(2200, 12, 31),
      helpText: widget.label,
    );
    if (picked == null) {
      return;
    }
    final local = DateTime(picked.year, picked.month, picked.day);
    _writing = true;
    widget.controller.text = dateToApi(local);
    _display.text = dateToDisplay(local);
    _writing = false;
    widget.onEdited?.call();
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final typed = _display.text.trim();
    final invalid = typed.isNotEmpty && _parseTyped(typed) == null;
    final shown = widget.error ?? (invalid ? 'Use a real date.' : null);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        FieldErrorText(shown),
        TextField(
          focusNode: _focus,
          controller: _display,
          enabled: widget.enabled,
          decoration: InputDecoration(
            labelText: widget.label,
            hintText: 'DD/MM/YYYY',
            isDense: false,
            floatingLabelBehavior: FloatingLabelBehavior.always,
            filled: true,
            fillColor: Colors.white,
            contentPadding: const EdgeInsets.fromLTRB(12, 18, 12, 14),
            enabledBorder: OutlineInputBorder(
              borderSide: BorderSide(
                color: shown == null
                    ? const Color(0xFFD0D7DC)
                    : fieldErrorColor,
                width: shown == null ? 1 : 1.5,
              ),
            ),
            disabledBorder: OutlineInputBorder(
              borderSide: BorderSide(
                color: shown == null
                    ? const Color(0xFFD0D7DC)
                    : fieldErrorColor,
              ),
            ),
            focusedBorder: OutlineInputBorder(
              borderSide: BorderSide(
                color: shown == null ? zoomLightBlue : fieldErrorColor,
                width: 1.5,
              ),
            ),
            border: const OutlineInputBorder(),
            suffixIcon: IconButton(
              tooltip: 'Choose date',
              onPressed: widget.enabled ? _pick : null,
              icon: const Icon(
                Icons.calendar_month,
                color: zoomDarkBlue,
                size: 20,
              ),
            ),
          ),
          onChanged: _typed,
        ),
      ],
    );
  }
}

class ZoomChoiceBar extends StatelessWidget {
  const ZoomChoiceBar({
    required this.options,
    required this.selected,
    required this.onSelected,
    super.key,
  });

  final List<String> options;
  final String selected;
  final ValueChanged<String>? onSelected;

  @override
  Widget build(BuildContext context) {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        for (final option in options)
          TextButton(
            style: TextButton.styleFrom(
              foregroundColor: option == selected ? Colors.white : zoomDarkBlue,
              backgroundColor: option == selected
                  ? zoomLightBlue
                  : Colors.white,
              side: BorderSide(
                color: option == selected
                    ? zoomLightBlue
                    : const Color(0xFFD0D7DC),
              ),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              minimumSize: const Size(0, 36),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(6),
              ),
            ),
            onPressed: onSelected == null ? null : () => onSelected!(option),
            child: Text(option),
          ),
      ],
    );
  }
}

/// Today, the current week, the whole month, the last three months, and the year.
List<(String, DateTime, DateTime)> businessResultsDatePresets(DateTime today) {
  final day = DateTime(today.year, today.month, today.day);
  final weekStart = day.subtract(Duration(days: day.weekday - 1));
  final monthStart = DateTime(day.year, day.month, 1);
  final monthEnd = DateTime(day.year, day.month + 1, 0);
  return [
    ('Today', day, day),
    ('This week', weekStart, weekStart.add(const Duration(days: 6))),
    ('Month', monthStart, monthEnd),
    ('3 months', DateTime(day.year, day.month - 2, 1), monthEnd),
    ('Year', DateTime(day.year, 1, 1), DateTime(day.year, 12, 31)),
  ];
}

class AccountingDateRange extends StatefulWidget {
  const AccountingDateRange({
    required this.from,
    required this.to,
    this.enabled = true,
    this.financialYearStart,
    this.financialYearEnd,
    this.today,
    this.startLabel = 'Start Date',
    this.endLabel = 'End Date',
    this.presets,
    this.onPreset,
    super.key,
  });

  final TextEditingController from;
  final TextEditingController to;
  final bool enabled;
  final DateTime? financialYearStart;
  final DateTime? financialYearEnd;
  final DateTime? today;
  final String startLabel;
  final String endLabel;
  final List<(String, DateTime, DateTime)> Function(DateTime today)? presets;
  final void Function(String label)? onPreset;

  @override
  State<AccountingDateRange> createState() => _AccountingDateRangeState();
}

class _AccountingDateRangeState extends State<AccountingDateRange> {
  @override
  void initState() {
    super.initState();
    widget.from.addListener(_changed);
    widget.to.addListener(_changed);
  }

  @override
  void didUpdateWidget(AccountingDateRange oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.from != widget.from) {
      oldWidget.from.removeListener(_changed);
      widget.from.addListener(_changed);
    }
    if (oldWidget.to != widget.to) {
      oldWidget.to.removeListener(_changed);
      widget.to.addListener(_changed);
    }
  }

  @override
  void dispose() {
    widget.from.removeListener(_changed);
    widget.to.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (mounted) {
      setState(() {});
    }
  }

  void _set(DateTime start, DateTime end) {
    widget.from.text = dateToApi(start);
    widget.to.text = dateToApi(end);
  }

  bool _selected(DateTime start, DateTime end) {
    return widget.from.text == dateToApi(start) &&
        widget.to.text == dateToApi(end);
  }

  @override
  Widget build(BuildContext context) {
    final now = widget.today ?? DateTime.now();
    final localToday = DateTime(now.year, now.month, now.day);
    final yesterday = localToday.subtract(const Duration(days: 1));
    final thisMonthStart = DateTime(localToday.year, localToday.month);
    final thisMonthEnd = DateTime(localToday.year, localToday.month + 1, 0);
    final lastMonthStart = DateTime(localToday.year, localToday.month - 1);
    final lastMonthEnd = DateTime(localToday.year, localToday.month, 0);
    final thisYearStart = DateTime(localToday.year, 1, 1);
    final thisYearEnd = DateTime(localToday.year, 12, 31);
    final presets =
        widget.presets?.call(localToday) ??
        <(String, DateTime, DateTime)>[
          ('Today', localToday, localToday),
          ('Yesterday', yesterday, yesterday),
          ('This month', thisMonthStart, thisMonthEnd),
          ('Last month', lastMonthStart, lastMonthEnd),
          ('This year', thisYearStart, thisYearEnd),
          if (widget.financialYearStart != null &&
              widget.financialYearEnd != null)
            (
              'Financial year',
              widget.financialYearStart!,
              widget.financialYearEnd!,
            ),
        ];
    final selected = presets
        .where((preset) => _selected(preset.$2, preset.$3))
        .map((preset) => preset.$1)
        .firstOrNull;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ZoomChoiceBar(
          options: [for (final preset in presets) preset.$1, 'Custom'],
          selected: selected ?? 'Custom',
          onSelected: widget.enabled
              ? (label) {
                  if (label == 'Custom') {
                    return;
                  }
                  final preset = presets.firstWhere(
                    (preset) => preset.$1 == label,
                  );
                  _set(preset.$2, preset.$3);
                  widget.onPreset?.call(label);
                }
              : null,
        ),
        const SizedBox(height: 12),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: AccountingDateField(
                controller: widget.from,
                label: widget.startLabel,
                enabled: widget.enabled,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: AccountingDateField(
                controller: widget.to,
                label: widget.endLabel,
                enabled: widget.enabled,
              ),
            ),
          ],
        ),
      ],
    );
  }
}
