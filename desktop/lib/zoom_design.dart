import 'package:flutter/material.dart';

import 'connection_screen.dart';
import 'field_error.dart';
import 'money.dart';

final _sortApiDate = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$');
final _sortDisplayDate = RegExp(r'^(\d{2})/(\d{2})/(\d{4})$');

DateTime? _sortDate(String value) {
  final text = value.trim();
  final api = _sortApiDate.firstMatch(text);
  if (api != null) {
    return DateTime.utc(
      int.parse(api.group(1)!),
      int.parse(api.group(2)!),
      int.parse(api.group(3)!),
    );
  }
  final shown = _sortDisplayDate.firstMatch(text);
  if (shown == null) {
    return null;
  }
  return DateTime.utc(
    int.parse(shown.group(3)!),
    int.parse(shown.group(2)!),
    int.parse(shown.group(1)!),
  );
}

/// Blank dates stay at the bottom. Real dates compare in [ascending] order.
int compareDisplayedValues(
  String left,
  String right, {
  required bool ascending,
}) {
  final ad = _sortDate(left);
  final bd = _sortDate(right);
  if (ad != null || bd != null) {
    if (ad == null) {
      return 1;
    }
    if (bd == null) {
      return -1;
    }
    final result = ad.compareTo(bd);
    return ascending ? result : -result;
  }
  final result = left.trim().toLowerCase().compareTo(
    right.trim().toLowerCase(),
  );
  return ascending ? result : -result;
}

/// Shared layout for every screen.
///
/// New pages use these widgets and styles. Do not invent a local button
/// height, gap, table border, or card padding.
class ZoomSpace {
  static const chip = 8.0;
  static const button = 12.0;
  static const field = 16.0;
  static const section = 16.0;
  static const page = 24.0;
}

class ZoomColors {
  static const ink = zoomDarkBlue;
  static const action = zoomLightBlue;
  static const canvas = Color(0xFFF4F8FA);
  static const card = Color(0xFFF7F9FA);
  static const surface = Colors.white;
  static const line = Color(0xFFD0D7DC);
  static const lineSoft = Color(0xFFE4EAEE);
  static const heading = Color(0xFFE7EEF2);
  static const muted = Color(0xFF5C6B73);
  static const body = Color(0xFF1C2B33);
  static const danger = fieldErrorColor;

  /// Shell bar and active menu marks. Zoom's own blues, not a new theme.
  static const shell = zoomDarkBlue;
  static const shellText = Color(0xFFD6E7EF);
  static const selectedRow = Color(0xFFE3F3FB);

  static const success = Color(0xFF1E7B4A);
  static const successSoft = Color(0xFFE4F4EA);
  static const warning = Color(0xFF8A5A00);
  static const warningSoft = Color(0xFFFFF3D6);
  static const dangerSoft = Color(0xFFFBE7E7);
  static const info = zoomDarkBlue;
  static const infoSoft = Color(0xFFE3F0F6);
  static const neutralSoft = Color(0xFFEDF1F3);
}

/// The meaning of a status tag. Colours carry meaning only, never decoration.
enum ZoomTone { neutral, info, success, warning, danger }

(Color, Color) zoomToneColors(ZoomTone tone) => switch (tone) {
  ZoomTone.neutral => (ZoomColors.muted, ZoomColors.neutralSoft),
  ZoomTone.info => (ZoomColors.info, ZoomColors.infoSoft),
  ZoomTone.success => (ZoomColors.success, ZoomColors.successSoft),
  ZoomTone.warning => (ZoomColors.warning, ZoomColors.warningSoft),
  ZoomTone.danger => (ZoomColors.danger, ZoomColors.dangerSoft),
};

/// Tone for the states the server returns. Unknown states stay neutral.
ZoomTone zoomStateTone(String state) => switch (state) {
  'posted' ||
  'issued' ||
  'paid' ||
  'accepted' ||
  'done' ||
  'current' ||
  'available' ||
  'passed' ||
  'confirmed' => ZoomTone.success,
  'part_paid' ||
  'partially_paid' ||
  'part_settled' ||
  'in_progress' ||
  'open' ||
  'assigned' ||
  'upcoming' ||
  'due_soon' => ZoomTone.info,
  'overdue' ||
  'rejected' ||
  'reversed' ||
  'failed' ||
  'failed_inspection' ||
  'expired' ||
  'revoked' ||
  'disposed' => ZoomTone.danger,
  'draft' ||
  'unpaid' ||
  'pending' ||
  'no_due_date' ||
  'dates_unknown' ||
  'needs_review' ||
  'under_maintenance' ||
  'conditional' => ZoomTone.warning,
  _ => ZoomTone.neutral,
};

/// A readable label for a server state such as `part_paid`.
String zoomStateLabel(String state) {
  if (state.isEmpty) {
    return '';
  }
  final words = state.replaceAll('_', ' ');
  return '${words[0].toUpperCase()}${words.substring(1)}';
}

class ZoomStatusTag extends StatelessWidget {
  const ZoomStatusTag(this.label, {this.tone, this.state, super.key});

  /// Builds the tag from a server state such as `issued`.
  factory ZoomStatusTag.state(String state, {Key? key}) => ZoomStatusTag(
    zoomStateLabel(state),
    tone: zoomStateTone(state),
    key: key,
  );

  final String label;
  final ZoomTone? tone;
  final String? state;

  @override
  Widget build(BuildContext context) {
    final (ink, fill) = zoomToneColors(tone ?? ZoomTone.neutral);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: fill,
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(color: ink, fontSize: 12, fontWeight: FontWeight.w600),
      ),
    );
  }
}

/// A one-line message above a list or form: a warning, a saved notice, or a
/// load failure with Retry.
class ZoomNotice extends StatelessWidget {
  const ZoomNotice(
    this.message, {
    this.tone = ZoomTone.info,
    this.action,
    this.onAction,
    super.key,
  });

  final String message;
  final ZoomTone tone;
  final String? action;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final (ink, fill) = zoomToneColors(tone);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: fill,
        border: Border(left: BorderSide(color: ink, width: 3)),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              message,
              style: TextStyle(color: ink, fontSize: 13, height: 1.3),
            ),
          ),
          if (action != null && onAction != null)
            TextButton(onPressed: onAction, child: Text(action!)),
        ],
      ),
    );
  }
}

class ZoomType {
  static const brand = TextStyle(
    color: ZoomColors.ink,
    fontSize: 28,
    fontWeight: FontWeight.w700,
  );
  static const pageTitle = TextStyle(
    color: ZoomColors.ink,
    fontSize: 22,
    fontWeight: FontWeight.w700,
  );
  static const subtitle = TextStyle(color: ZoomColors.action, fontSize: 20);
  static const sectionTitle = TextStyle(
    color: ZoomColors.ink,
    fontSize: 16,
    fontWeight: FontWeight.w700,
  );
  static const muted = TextStyle(color: ZoomColors.muted, fontSize: 13);
  static const body = TextStyle(color: ZoomColors.body, fontSize: 14);
  static const tableHeader = TextStyle(
    color: ZoomColors.ink,
    fontSize: 13,
    fontWeight: FontWeight.w700,
  );
  static const tableCell = TextStyle(color: ZoomColors.body, fontSize: 13);
  static const button = TextStyle(fontSize: 14, fontWeight: FontWeight.w600);
}

/// Light-blue form action. One of these per button row.
ButtonStyle zoomPrimaryButtonStyle() {
  return FilledButton.styleFrom(
    backgroundColor: ZoomColors.action,
    foregroundColor: Colors.white,
    disabledBackgroundColor: ZoomColors.action.withValues(alpha: 0.55),
    disabledForegroundColor: Colors.white,
    elevation: 0,
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
    minimumSize: const Size(0, 40),
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    textStyle: ZoomType.button,
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
  );
}

/// Dark-blue button used beside a filter or a table.
ButtonStyle zoomToolbarButtonStyle() {
  return FilledButton.styleFrom(
    backgroundColor: ZoomColors.ink,
    foregroundColor: Colors.white,
    disabledBackgroundColor: ZoomColors.ink.withValues(alpha: 0.4),
    disabledForegroundColor: Colors.white,
    elevation: 0,
    padding: const EdgeInsets.symmetric(horizontal: 18),
    minimumSize: const Size(0, 44),
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    textStyle: ZoomType.button,
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
  );
}

ButtonStyle zoomOutlineButtonStyle() {
  return OutlinedButton.styleFrom(
    foregroundColor: ZoomColors.ink,
    backgroundColor: ZoomColors.surface,
    disabledForegroundColor: const Color(0xFF8AA0A8),
    elevation: 0,
    padding: const EdgeInsets.symmetric(horizontal: 18),
    minimumSize: const Size(0, 44),
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    textStyle: ZoomType.button,
    side: const BorderSide(color: Color(0xFFB7C4CB)),
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
  );
}

ButtonStyle zoomQuietButtonStyle() {
  return TextButton.styleFrom(
    foregroundColor: ZoomColors.ink,
    textStyle: ZoomType.button,
    minimumSize: const Size(0, 44),
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
  );
}

ButtonStyle zoomDangerButtonStyle() {
  return TextButton.styleFrom(
    foregroundColor: ZoomColors.danger,
    textStyle: ZoomType.button,
    minimumSize: const Size(0, 44),
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
  );
}

ThemeData zoomTheme() {
  return ThemeData(
    useMaterial3: true,
    scaffoldBackgroundColor: ZoomColors.canvas,
    colorScheme: ColorScheme.fromSeed(
      seedColor: ZoomColors.ink,
      primary: ZoomColors.action,
    ),
    filledButtonTheme: FilledButtonThemeData(style: zoomPrimaryButtonStyle()),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: zoomOutlineButtonStyle(),
    ),
    textButtonTheme: TextButtonThemeData(style: zoomQuietButtonStyle()),
    inputDecorationTheme: const InputDecorationTheme(
      isDense: true,
      filled: true,
      fillColor: ZoomColors.surface,
      contentPadding: EdgeInsets.fromLTRB(12, 16, 12, 12),
      border: OutlineInputBorder(
        borderSide: BorderSide(color: ZoomColors.line),
      ),
      enabledBorder: OutlineInputBorder(
        borderSide: BorderSide(color: ZoomColors.line),
      ),
      focusedBorder: OutlineInputBorder(
        borderSide: BorderSide(color: ZoomColors.action, width: 1.5),
      ),
    ),
    dataTableTheme: const DataTableThemeData(
      headingRowHeight: 40,
      dataRowMinHeight: 40,
      dataRowMaxHeight: 56,
      headingRowColor: WidgetStatePropertyAll(ZoomColors.heading),
      headingTextStyle: ZoomType.tableHeader,
      dataTextStyle: ZoomType.tableCell,
    ),
    dividerColor: ZoomColors.line,
  );
}

class ZoomAmountRow extends StatelessWidget {
  const ZoomAmountRow(
    this.label,
    this.amount, {
    this.strong = false,
    super.key,
  });

  final String label;
  final String amount;
  final bool strong;

  @override
  Widget build(BuildContext context) {
    final style = strong ? ZoomType.sectionTitle : ZoomType.body;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          Expanded(child: Text(label, style: style)),
          Text(
            amount.isEmpty ? '—' : groupMoneyLabel(amount),
            textAlign: TextAlign.right,
            style: style,
          ),
        ],
      ),
    );
  }
}

class ZoomButtonRow extends StatelessWidget {
  const ZoomButtonRow({required this.children, this.expand = false, super.key});

  final List<Widget> children;

  /// Form footers share the row equally. Toolbars leave each button at its label width.
  final bool expand;

  @override
  Widget build(BuildContext context) {
    if (!expand) {
      return Wrap(
        spacing: ZoomSpace.button,
        runSpacing: ZoomSpace.button,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: children,
      );
    }
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (var index = 0; index < children.length; index += 1) ...[
          if (index > 0) const SizedBox(width: ZoomSpace.button),
          Expanded(child: children[index]),
        ],
      ],
    );
  }
}

class ZoomPrimaryButton extends StatelessWidget {
  const ZoomPrimaryButton({
    required this.label,
    required this.onPressed,
    super.key,
  });

  final String label;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    return FilledButton(
      onPressed: onPressed,
      style: zoomPrimaryButtonStyle(),
      child: Text(label),
    );
  }
}

class ZoomToolbarButton extends StatelessWidget {
  const ZoomToolbarButton({
    required this.label,
    required this.onPressed,
    super.key,
  });

  final String label;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    return FilledButton(
      onPressed: onPressed,
      style: zoomToolbarButtonStyle(),
      child: Text(label),
    );
  }
}

class ZoomPlusButton extends StatelessWidget {
  const ZoomPlusButton({required this.onPressed, super.key});

  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: ZoomSpace.field),
      child: IconButton(
        tooltip: 'Add line',
        onPressed: onPressed,
        style: IconButton.styleFrom(
          foregroundColor: ZoomColors.action,
          backgroundColor: ZoomColors.surface,
          side: const BorderSide(color: ZoomColors.line),
          minimumSize: const Size(36, 36),
          padding: const EdgeInsets.all(4),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
        icon: const Icon(Icons.add),
      ),
    );
  }
}

class ZoomOutlineButton extends StatelessWidget {
  const ZoomOutlineButton({
    required this.label,
    required this.onPressed,
    super.key,
  });

  final String label;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    return OutlinedButton(
      onPressed: onPressed,
      style: zoomOutlineButtonStyle(),
      child: Text(label),
    );
  }
}

class ZoomQuietButton extends StatelessWidget {
  const ZoomQuietButton({
    required this.label,
    required this.onPressed,
    super.key,
  });

  final String label;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    return TextButton(
      onPressed: onPressed,
      style: zoomQuietButtonStyle(),
      child: Text(label),
    );
  }
}

class ZoomDangerButton extends StatelessWidget {
  const ZoomDangerButton({
    required this.label,
    required this.onPressed,
    super.key,
  });

  final String label;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    return TextButton(
      onPressed: onPressed,
      style: zoomDangerButtonStyle(),
      child: Text(label),
    );
  }
}

class ZoomSection extends StatelessWidget {
  const ZoomSection({
    required this.title,
    required this.child,
    this.note,
    super.key,
  });

  final String title;
  final String? note;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(title, style: ZoomType.sectionTitle),
        if (note != null) ...[
          const SizedBox(height: 4),
          Text(note!, style: ZoomType.muted),
        ],
        const SizedBox(height: ZoomSpace.section),
        child,
      ],
    );
  }
}

class ZoomFormCard extends StatelessWidget {
  const ZoomFormCard({
    required this.title,
    required this.children,
    this.note,
    super.key,
  });

  final String title;
  final String? note;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: ZoomColors.card,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
        side: const BorderSide(color: ZoomColors.line),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(title, style: ZoomType.sectionTitle),
            if (note != null) ...[
              const SizedBox(height: 4),
              Text(note!, style: ZoomType.muted),
            ],
            const SizedBox(height: ZoomSpace.field),
            for (var index = 0; index < children.length; index += 1) ...[
              if (index > 0) const SizedBox(height: ZoomSpace.field),
              children[index],
            ],
          ],
        ),
      ),
    );
  }
}

class ZoomRecordCard extends StatelessWidget {
  const ZoomRecordCard({
    required this.title,
    required this.detail,
    required this.children,
    super.key,
  });

  final String title;
  final String detail;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
      decoration: BoxDecoration(
        color: ZoomColors.surface,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: ZoomColors.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(title, style: ZoomType.sectionTitle),
          if (detail.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(detail, style: ZoomType.muted),
          ],
          if (children.isNotEmpty) ...[
            const SizedBox(height: ZoomSpace.button),
            ...children,
          ],
        ],
      ),
    );
  }
}

class ZoomTable extends StatefulWidget {
  const ZoomTable({
    required this.headers,
    required this.rows,
    this.empty = 'Nothing to show.',
    this.amountFrom,
    this.amountUntil,
    this.onRowTap,
    this.trailing,
    this.actionsWidth = 220,
    this.emptyKey,
    this.fitWidth = false,
    this.columnFlex,
    this.fixedRows,
    super.key,
  });

  final List<String> headers;
  final List<List<String>> rows;
  final String empty;

  /// Columns from this index align to the right. Use it for amounts.
  final int? amountFrom;

  /// Stops right alignment before this index. Status columns after the amounts stay left.
  final int? amountUntil;

  /// Width of the actions column when [trailing] is set.
  final double actionsWidth;

  /// Called with the row index. The checkbox column stays hidden.
  final void Function(int index)? onRowTap;

  /// One widget per row, shown in a final column. Use it for Open.
  final List<Widget>? trailing;

  final Key? emptyKey;

  /// Draws every column inside the available width. The table does not scroll sideways.
  final bool fitWidth;

  /// Relative column widths used when [fitWidth] is set. One value per header.
  final List<double>? columnFlex;

  /// Keeps this many data rows at one height. A shorter page does not shrink the table.
  final int? fixedRows;

  @override
  State<ZoomTable> createState() => _ZoomTableState();
}

class _ZoomTableState extends State<ZoomTable> {
  static const _lockedRowHeight = 40.0;

  final _scroll = ScrollController();
  int? _sortColumn;
  var _ascending = false;

  bool _isDateHeader(int index) {
    if (index < 0 || index >= widget.headers.length) {
      return false;
    }
    final label = widget.headers[index].toLowerCase();
    return label == 'date' || label.contains('date');
  }

  void _toggleSort(int index) {
    setState(() {
      if (_sortColumn == index) {
        _ascending = !_ascending;
      } else {
        _sortColumn = index;
        _ascending = false;
      }
    });
  }

  List<int> _rowOrder() {
    final order = [
      for (var index = 0; index < widget.rows.length; index += 1) index,
    ];
    final column = _sortColumn;
    if (column == null || !_isDateHeader(column)) {
      return order;
    }
    order.sort((a, b) {
      final left = column < widget.rows[a].length ? widget.rows[a][column] : '';
      final right = column < widget.rows[b].length
          ? widget.rows[b][column]
          : '';
      return compareDisplayedValues(left, right, ascending: _ascending);
    });
    return order;
  }

  String _headerText(int index) {
    final label = widget.headers[index];
    if (_sortColumn != index) {
      return label;
    }
    return _ascending ? '$label \u2191' : '$label \u2193';
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.rows.isEmpty) {
      return Text(widget.empty, key: widget.emptyKey, style: ZoomType.body);
    }
    if (widget.fitWidth) {
      return LayoutBuilder(
        builder: (context, constraints) {
          final width = constraints.maxWidth;
          final table = _fittedTable();
          if (!width.isFinite) {
            return table;
          }
          return SizedBox(width: width, child: table);
        },
      );
    }
    final trailing = widget.trailing;
    return Scrollbar(
      controller: _scroll,
      thumbVisibility: true,
      child: SingleChildScrollView(
        controller: _scroll,
        scrollDirection: Axis.horizontal,
        child: DataTable(
          showCheckboxColumn: false,
          sortColumnIndex: _sortColumn,
          sortAscending: _ascending,
          headingRowHeight: 40,
          dataRowMinHeight: 40,
          dataRowMaxHeight: 56,
          headingRowColor: const WidgetStatePropertyAll(ZoomColors.heading),
          headingTextStyle: ZoomType.tableHeader,
          dataTextStyle: ZoomType.tableCell,
          border: TableBorder.all(color: ZoomColors.line),
          columns: [
            for (var index = 0; index < widget.headers.length; index += 1)
              DataColumn(
                numeric: _isAmount(index),
                label: Text(widget.headers[index], style: ZoomType.tableHeader),
                onSort: _isDateHeader(index)
                    ? (columnIndex, _) => _toggleSort(columnIndex)
                    : null,
              ),
            if (trailing != null)
              DataColumn(
                label: SizedBox(
                  width: widget.actionsWidth,
                  child: const Text('Actions', style: ZoomType.tableHeader),
                ),
              ),
          ],
          rows: [
            for (final index in _rowOrder())
              DataRow(
                onSelectChanged: widget.onRowTap == null
                    ? null
                    : (_) => widget.onRowTap!(index),
                cells: [
                  for (
                    var column = 0;
                    column < widget.rows[index].length;
                    column += 1
                  )
                    DataCell(
                      Text(_shownCell(column, widget.rows[index][column])),
                    ),
                  if (trailing != null)
                    DataCell(
                      SizedBox(
                        width: widget.actionsWidth,
                        child: Align(
                          alignment: Alignment.centerRight,
                          child: trailing[index],
                        ),
                      ),
                    ),
                ],
              ),
          ],
        ),
      ),
    );
  }

  Widget _fittedTable() {
    final trailing = widget.trailing;
    final columnCount = widget.headers.length + (trailing == null ? 0 : 1);
    final flex = widget.columnFlex;
    final reserved = widget.fixedRows;
    final rowCount = reserved == null || reserved < widget.rows.length
        ? widget.rows.length
        : reserved;
    return Table(
      border: TableBorder.all(color: ZoomColors.line),
      defaultVerticalAlignment: TableCellVerticalAlignment.middle,
      columnWidths: {
        for (var index = 0; index < columnCount; index += 1)
          index: trailing != null && index == columnCount - 1
              ? FixedColumnWidth(widget.actionsWidth)
              : FlexColumnWidth(
                  flex != null && index < flex.length ? flex[index] : 1,
                ),
      },
      children: [
        TableRow(
          decoration: const BoxDecoration(color: ZoomColors.heading),
          children: [
            for (var index = 0; index < widget.headers.length; index += 1)
              _fitCell(
                _headerText(index),
                header: true,
                end: _isAmount(index),
                onTap: _isDateHeader(index) ? () => _toggleSort(index) : null,
              ),
            if (trailing != null) _fitCell('Actions', header: true, end: true),
          ],
        ),
        for (final index in _fittedRowIndexes(rowCount))
          if (index < widget.rows.length)
            TableRow(
              children: [
                for (
                  var column = 0;
                  column < widget.rows[index].length;
                  column += 1
                )
                  _fitCell(
                    _shownCell(column, widget.rows[index][column]),
                    header: false,
                    end: _isAmount(column),
                    onTap: widget.onRowTap == null
                        ? null
                        : () => widget.onRowTap!(index),
                  ),
                if (trailing != null) trailing[index],
              ],
            )
          else
            TableRow(
              children: [
                for (var column = 0; column < columnCount; column += 1)
                  const SizedBox(height: _lockedRowHeight),
              ],
            ),
      ],
    );
  }

  List<int> _fittedRowIndexes(int rowCount) {
    final data = _rowOrder();
    if (rowCount <= data.length) {
      return data;
    }
    return [
      ...data,
      for (var index = data.length; index < rowCount; index += 1) index,
    ];
  }

  bool _isAmount(int index) {
    return widget.amountFrom != null &&
        index >= widget.amountFrom! &&
        (widget.amountUntil == null || index < widget.amountUntil!);
  }

  String _shownCell(int column, String text) {
    return _isAmount(column) ? groupAmount(text) : text;
  }

  Widget _fitCell(
    String text, {
    required bool header,
    required bool end,
    VoidCallback? onTap,
  }) {
    final locked = widget.fixedRows != null && !header;
    final child = Padding(
      padding: EdgeInsets.symmetric(horizontal: 10, vertical: locked ? 0 : 8),
      child: Text(
        text,
        maxLines: locked ? 1 : null,
        overflow: locked ? TextOverflow.ellipsis : null,
        softWrap: !locked,
        style: header ? ZoomType.tableHeader : ZoomType.tableCell,
        textAlign: end ? TextAlign.right : TextAlign.left,
      ),
    );
    if (locked) {
      final box = SizedBox(
        height: _lockedRowHeight,
        child: Align(
          alignment: end ? Alignment.centerRight : Alignment.centerLeft,
          child: child,
        ),
      );
      if (onTap == null) {
        return box;
      }
      return InkWell(onTap: onTap, child: box);
    }
    if (onTap == null) {
      return child;
    }
    return InkWell(onTap: onTap, child: child);
  }
}
