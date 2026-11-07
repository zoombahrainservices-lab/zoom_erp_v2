import 'package:flutter/material.dart';

import 'connection_screen.dart';
import 'field_error.dart';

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
    this.onRowTap,
    this.trailing,
    this.emptyKey,
    super.key,
  });

  final List<String> headers;
  final List<List<String>> rows;
  final String empty;

  /// Columns from this index align to the right. Use it for amounts.
  final int? amountFrom;

  /// Called with the row index. The checkbox column stays hidden.
  final void Function(int index)? onRowTap;

  /// One widget per row, shown in a final column. Use it for Open.
  final List<Widget>? trailing;

  final Key? emptyKey;

  @override
  State<ZoomTable> createState() => _ZoomTableState();
}

class _ZoomTableState extends State<ZoomTable> {
  final _scroll = ScrollController();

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
    final trailing = widget.trailing;
    return Scrollbar(
      controller: _scroll,
      thumbVisibility: true,
      child: SingleChildScrollView(
        controller: _scroll,
        scrollDirection: Axis.horizontal,
        child: DataTable(
          showCheckboxColumn: false,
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
                numeric:
                    widget.amountFrom != null && index >= widget.amountFrom!,
                label: Text(widget.headers[index], style: ZoomType.tableHeader),
              ),
            if (trailing != null) const DataColumn(label: Text('')),
          ],
          rows: [
            for (var index = 0; index < widget.rows.length; index += 1)
              DataRow(
                onSelectChanged: widget.onRowTap == null
                    ? null
                    : (_) => widget.onRowTap!(index),
                cells: [
                  for (final cell in widget.rows[index]) DataCell(Text(cell)),
                  if (trailing != null) DataCell(trailing[index]),
                ],
              ),
          ],
        ),
      ),
    );
  }
}
