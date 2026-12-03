import 'package:flutter/material.dart';

import '../money.dart';
import '../zoom_design.dart';
import '../zoom_layout.dart';

class ZoomColumn<T> {
  const ZoomColumn({
    required this.id,
    required this.label,
    required this.text,
    this.build,
    this.numeric = false,
    this.width = 140,
    this.flex = 1,
    this.sortable = false,
    this.optional = false,
    this.hiddenByDefault = false,
  });

  final String id;
  final String label;

  /// Plain text for the cell. Also used for the phone card and for exports.
  final String Function(T row) text;

  /// A richer cell, such as a status tag. Falls back to [text].
  final Widget Function(T row)? build;

  /// Right-aligned with tabular figures. Use it for amounts and counts.
  final bool numeric;

  /// Minimum width before the table scrolls sideways.
  final double width;

  /// Share of any extra width.
  final int flex;
  final bool sortable;

  /// Can be hidden from the column menu.
  final bool optional;
  final bool hiddenByDefault;
}

/// Rows grouped by the server, with the server's own subtotals.
class ZoomListGroup<T> {
  const ZoomListGroup({
    required this.label,
    required this.rows,
    this.totals = const {},
  });

  final String label;
  final List<T> rows;
  final Map<String, String> totals;
}

class ZoomBulkAction {
  const ZoomBulkAction(this.label, this.onPressed, {this.key});

  final String label;
  final void Function(Set<String> keys)? onPressed;
  final Key? key;
}

class ZoomRowAction {
  const ZoomRowAction({
    required this.label,
    required this.onSelected,
    this.key,
    this.enabled = true,
    this.reason,
  });

  final String label;
  final VoidCallback onSelected;
  final Key? key;

  /// False when the person may see the action but the record cannot use it.
  final bool enabled;

  /// Short explanation shown under a blocked action.
  final String? reason;
}

/// The business list used on every screen. It draws what it is given: it does
/// not add up amounts or group rows itself, so totals always come from the
/// server for the whole filtered result.
class ZoomListView<T> extends StatefulWidget {
  const ZoomListView({
    required this.columns,
    required this.rows,
    this.groups,
    this.rowKey,
    this.onOpen,
    this.loading = false,
    this.error,
    this.onRetry,
    this.empty = 'Nothing to show.',
    this.emptyHint,
    this.emptyAction,
    this.onEmptyAction,
    this.sortColumn,
    this.ascending = true,
    this.onSort,
    this.totals = const {},
    this.totalsLabel = 'Total',
    this.bulkActions = const [],
    this.selecting = true,
    this.selected,
    this.onSelectionChanged,
    this.showClearSelection = true,
    this.selectAllValue,
    this.onSelectAll,
    this.highlight,
    this.rowActions,
    super.key,
  });

  final List<ZoomColumn<T>> columns;
  final List<T> rows;

  /// When set, rows are drawn under these server groups instead of [rows].
  final List<ZoomListGroup<T>>? groups;
  final String Function(T row)? rowKey;
  final void Function(T row)? onOpen;
  final bool loading;
  final String? error;
  final VoidCallback? onRetry;
  final String empty;
  final String? emptyHint;
  final String? emptyAction;
  final VoidCallback? onEmptyAction;
  final String? sortColumn;
  final bool ascending;
  final ValueChanged<String>? onSort;

  /// Server totals keyed by column id, for the whole filtered result.
  final Map<String, String> totals;
  final String totalsLabel;

  /// Selection is offered only when there is an authorised bulk action.
  final List<ZoomBulkAction> bulkActions;

  /// The checkbox column stays hidden until the screen turns this on.
  final bool selecting;
  final Set<String>? selected;
  final ValueChanged<Set<String>>? onSelectionChanged;

  /// The selection bar can offer the bulk action alone, without Clear selection.
  final bool showClearSelection;

  /// When set, the header checkbox selects the whole filtered result.
  /// [selectAllValue] is true only when that result is fully selected.
  final bool? selectAllValue;
  final ValueChanged<bool>? onSelectAll;

  /// Marks a row, such as the record just opened.
  final bool Function(T row)? highlight;

  /// Trailing Actions menu. The labels come from the screen; the server
  /// still decides whether the action is allowed.
  final List<ZoomRowAction> Function(T row)? rowActions;

  @override
  State<ZoomListView<T>> createState() => _ZoomListViewState<T>();
}

class _ZoomListViewState<T> extends State<ZoomListView<T>> {
  static const _rowHeight = 38.0;
  final _horizontal = ScrollController();
  late final Set<String> _hidden = {
    for (final column in widget.columns)
      if (column.optional && column.hiddenByDefault) column.id,
  };
  String? _localSort;
  var _localAscending = false;

  @override
  void dispose() {
    _horizontal.dispose();
    super.dispose();
  }

  bool get _selectable =>
      widget.bulkActions.isNotEmpty &&
      widget.rowKey != null &&
      widget.onSelectionChanged != null;

  bool get _showBoxes => _selectable && widget.selecting;

  List<ZoomColumn<T>> get _visible => [
    for (final column in widget.columns)
      if (!_hidden.contains(column.id)) column,
  ];

  List<T> get _allRows => widget.groups == null
      ? widget.rows
      : [for (final group in widget.groups!) ...group.rows];

  bool _canSort(ZoomColumn<T> column) {
    if (widget.onSort != null) {
      return column.sortable;
    }
    final label = column.label.toLowerCase();
    return column.sortable || label == 'date' || label.contains('date');
  }

  bool _sortedBy(ZoomColumn<T> column) => widget.onSort != null
      ? widget.sortColumn == column.id
      : _localSort == column.id;

  bool get _sortedAscending =>
      widget.onSort != null ? widget.ascending : _localAscending;

  List<T> _ordered(List<T> rows) {
    if (widget.onSort != null || _localSort == null) {
      return rows;
    }
    ZoomColumn<T>? column;
    for (final item in widget.columns) {
      if (item.id == _localSort) {
        column = item;
      }
    }
    if (column == null) {
      return rows;
    }
    final copy = List<T>.of(rows);
    final chosen = column;
    copy.sort(
      (a, b) => compareDisplayedValues(
        chosen.text(a),
        chosen.text(b),
        ascending: _localAscending,
      ),
    );
    return copy;
  }

  void _tapSort(String id) {
    if (widget.onSort != null) {
      widget.onSort!(id);
      return;
    }
    setState(() {
      if (_localSort == id) {
        _localAscending = !_localAscending;
      } else {
        _localSort = id;
        _localAscending = false;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final rows = _ordered(_allRows);
    final children = <Widget>[];
    if (widget.loading) {
      children.add(const LinearProgressIndicator(minHeight: 2));
    }
    if (widget.error != null) {
      children.add(
        ZoomNotice(
          widget.error!,
          key: const Key('list-error'),
          tone: ZoomTone.danger,
          action: widget.onRetry == null ? null : 'Retry',
          onAction: widget.onRetry,
        ),
      );
      if (rows.isEmpty) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: children,
        );
      }
      children.add(const SizedBox(height: 8));
    }
    if (rows.isEmpty) {
      if (widget.loading) {
        children.add(
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 24),
            child: Text(
              'Loading...',
              key: Key('list-loading'),
              style: ZoomType.muted,
            ),
          ),
        );
      } else {
        children.add(_emptyState());
      }
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      );
    }
    final selected = widget.selected ?? const <String>{};
    if (_showBoxes && selected.isNotEmpty) {
      children.add(_selectionBar(selected));
    }
    children.add(zoomPhone(context) ? _cards(rows) : _table(rows));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: children,
    );
  }

  Widget _emptyState() {
    return Container(
      key: const Key('list-empty'),
      padding: const EdgeInsets.symmetric(vertical: 32, horizontal: 16),
      alignment: Alignment.center,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            widget.empty,
            style: ZoomType.sectionTitle,
            textAlign: TextAlign.center,
          ),
          if (widget.emptyHint != null) ...[
            const SizedBox(height: 6),
            Text(
              widget.emptyHint!,
              style: ZoomType.muted,
              textAlign: TextAlign.center,
            ),
          ],
          if (widget.emptyAction != null && widget.onEmptyAction != null) ...[
            const SizedBox(height: 12),
            ZoomPrimaryButton(
              label: widget.emptyAction!,
              onPressed: widget.onEmptyAction,
            ),
          ],
        ],
      ),
    );
  }

  Widget _selectionBar(Set<String> selected) {
    return Container(
      key: const Key('list-selection'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      color: ZoomColors.selectedRow,
      child: Wrap(
        spacing: 12,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text('${selected.length} selected', style: ZoomType.body),
          for (final action in widget.bulkActions)
            ZoomOutlineButton(
              key: action.key,
              label: action.label,
              onPressed: action.onPressed == null
                  ? null
                  : () => action.onPressed!(selected),
            ),
          if (widget.showClearSelection)
            ZoomQuietButton(
              label: 'Clear selection',
              onPressed: () => widget.onSelectionChanged!(<String>{}),
            ),
        ],
      ),
    );
  }

  double get _minWidth {
    var width = _showBoxes ? 40.0 : 0.0;
    for (final column in _visible) {
      width += column.width;
    }
    return width + (_hasOptional ? 36 : 0);
  }

  bool get _hasOptional => widget.columns.any((column) => column.optional);

  Widget _table(List<T> rows) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final available = constraints.maxWidth.isFinite
            ? constraints.maxWidth
            : _minWidth;
        final width = available < _minWidth ? _minWidth : available;
        final table = SizedBox(
          width: width,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _header(),
              if (widget.groups != null)
                for (final group in widget.groups!) ...[
                  _groupRow(group),
                  for (final row in _ordered(group.rows)) _row(row),
                ]
              else
                for (final row in rows) _row(row),
              if (widget.totals.isNotEmpty)
                _totalsRow(widget.totals, widget.totalsLabel),
            ],
          ),
        );
        if (width <= available) {
          return table;
        }
        return Scrollbar(
          controller: _horizontal,
          thumbVisibility: true,
          child: SingleChildScrollView(
            controller: _horizontal,
            scrollDirection: Axis.horizontal,
            child: table,
          ),
        );
      },
    );
  }

  Widget _cells(List<Widget> cells, {Widget? trailing}) {
    final columns = _visible;
    return Row(
      children: [
        if (_showBoxes) SizedBox(width: 40, child: cells.first),
        for (var index = 0; index < columns.length; index += 1)
          Expanded(
            flex: (columns[index].width * columns[index].flex).round(),
            child: cells[index + (_showBoxes ? 1 : 0)],
          ),
        if (trailing != null) SizedBox(width: 40, child: trailing),
        if (_hasOptional) SizedBox(width: 36, child: cells.last),
      ],
    );
  }

  Widget? get _headerTrailing =>
      widget.rowActions == null ? null : const SizedBox.shrink();

  Widget _actionLabel(ZoomRowAction action) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(action.label),
        if (action.reason != null)
          Text(
            action.reason!,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: ZoomColors.muted,
              fontSize: 12,
              height: 1.25,
            ),
          ),
      ],
    );
  }

  Widget _rowMenu(T row) {
    final actions = widget.rowActions?.call(row) ?? const <ZoomRowAction>[];
    if (actions.isEmpty) {
      return const SizedBox.shrink();
    }
    return PopupMenuButton<int>(
      key: Key('row-actions-${widget.rowKey?.call(row) ?? ''}'),
      tooltip: 'Actions',
      padding: EdgeInsets.zero,
      icon: const Icon(Icons.more_horiz, size: 18, color: ZoomColors.ink),
      onSelected: (index) => actions[index].onSelected(),
      itemBuilder: (context) => [
        for (var index = 0; index < actions.length; index += 1)
          PopupMenuItem<int>(
            key: actions[index].key,
            value: index,
            enabled: actions[index].enabled,
            height: actions[index].reason == null
                ? kMinInteractiveDimension
                : 96,
            child: _actionLabel(actions[index]),
          ),
      ],
    );
  }

  Widget _header() {
    final selected = widget.selected ?? const <String>{};
    final keys = {
      if (widget.rowKey != null)
        for (final row in _allRows) widget.rowKey!(row),
    };
    final all = keys.isNotEmpty && keys.every(selected.contains);
    return Container(
      key: const Key('list-header'),
      height: _rowHeight,
      decoration: const BoxDecoration(
        color: ZoomColors.heading,
        border: Border(bottom: BorderSide(color: ZoomColors.line)),
      ),
      child: _cells([
        if (_showBoxes)
          Tooltip(
            message: widget.onSelectAll == null
                ? 'Select this page'
                : 'Select every matching row',
            child: Checkbox(
              key: const Key('select-all'),
              value: widget.onSelectAll == null
                  ? all
                  : widget.selectAllValue == true,
              onChanged: (value) {
                if (widget.onSelectAll != null) {
                  widget.onSelectAll!(value == true);
                  return;
                }
                final next = {...?widget.selected};
                if (value == true) {
                  next.addAll(keys);
                } else {
                  next.removeAll(keys);
                }
                widget.onSelectionChanged!(next);
              },
            ),
          ),
        for (final column in _visible) _headerCell(column),
        if (_hasOptional) _columnMenu(),
      ], trailing: _headerTrailing),
    );
  }

  Widget _headerCell(ZoomColumn<T> column) {
    final sorted = _sortedBy(column);
    final label = Row(
      mainAxisAlignment: column.numeric
          ? MainAxisAlignment.end
          : MainAxisAlignment.start,
      children: [
        Flexible(
          child: Text(
            column.label,
            overflow: TextOverflow.ellipsis,
            style: ZoomType.tableHeader,
          ),
        ),
        if (sorted)
          Icon(
            _sortedAscending ? Icons.arrow_upward : Icons.arrow_downward,
            size: 14,
            color: ZoomColors.ink,
          ),
      ],
    );
    final padded = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10),
      child: label,
    );
    if (!_canSort(column)) {
      return padded;
    }
    return InkWell(
      key: Key('sort-${column.id}'),
      onTap: () => _tapSort(column.id),
      child: SizedBox(
        height: _rowHeight,
        child: Align(
          alignment: column.numeric
              ? Alignment.centerRight
              : Alignment.centerLeft,
          child: padded,
        ),
      ),
    );
  }

  Widget _columnMenu() {
    return PopupMenuButton<String>(
      key: const Key('list-columns'),
      tooltip: 'Optional columns',
      padding: EdgeInsets.zero,
      icon: const Icon(Icons.tune, size: 16, color: ZoomColors.ink),
      onSelected: (id) => setState(() {
        if (!_hidden.remove(id)) {
          _hidden.add(id);
        }
      }),
      itemBuilder: (context) => [
        for (final column in widget.columns)
          if (column.optional)
            CheckedPopupMenuItem<String>(
              value: column.id,
              checked: !_hidden.contains(column.id),
              child: Text(column.label),
            ),
      ],
    );
  }

  Widget _row(T row) {
    final key = widget.rowKey?.call(row);
    final selected = key != null && (widget.selected?.contains(key) ?? false);
    final marked = selected || (widget.highlight?.call(row) ?? false);
    final content = Container(
      height: _rowHeight,
      decoration: BoxDecoration(
        color: marked ? ZoomColors.selectedRow : ZoomColors.surface,
        border: const Border(bottom: BorderSide(color: ZoomColors.lineSoft)),
      ),
      child: _cells([
        if (_showBoxes)
          Checkbox(
            value: selected,
            onChanged: (value) {
              final next = {...?widget.selected};
              if (value == true) {
                next.add(key!);
              } else {
                next.remove(key);
              }
              widget.onSelectionChanged!(next);
            },
          ),
        for (final column in _visible) _cell(column, row),
        if (_hasOptional) const SizedBox.shrink(),
      ], trailing: widget.rowActions == null ? null : _rowMenu(row)),
    );
    if (widget.onOpen == null) {
      return content;
    }
    return InkWell(
      key: key == null ? null : Key('row-$key'),
      onTap: () => widget.onOpen!(row),
      child: content,
    );
  }

  String _shown(ZoomColumn<T> column, String text) {
    if (!column.numeric || _notMoney(column.id)) {
      return text;
    }
    return groupAmount(text);
  }

  bool _notMoney(String id) {
    return id == 'quantity' ||
        id == 'minutes' ||
        id == 'count' ||
        id == 'days' ||
        id == 'rate';
  }

  Widget _cell(ZoomColumn<T> column, T row) {
    final custom = column.build?.call(row);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10),
      child: Align(
        alignment: column.numeric
            ? Alignment.centerRight
            : Alignment.centerLeft,
        child:
            custom ??
            Text(
              _shown(column, column.text(row)),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: column.numeric ? TextAlign.right : TextAlign.left,
              style: column.numeric
                  ? ZoomType.tableCell.copyWith(
                      fontFeatures: const [FontFeature.tabularFigures()],
                    )
                  : ZoomType.tableCell,
            ),
      ),
    );
  }

  Widget _groupRow(ZoomListGroup<T> group) {
    return Container(
      height: _rowHeight,
      color: ZoomColors.neutralSoft,
      child: _cells([
        if (_showBoxes) const SizedBox.shrink(),
        for (var index = 0; index < _visible.length; index += 1)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            child: Align(
              alignment: _visible[index].numeric
                  ? Alignment.centerRight
                  : Alignment.centerLeft,
              child: Text(
                index == 0
                    ? '${group.label} (${group.rows.length})'
                    : _shown(
                        _visible[index],
                        group.totals[_visible[index].id] ?? '',
                      ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: ZoomType.tableHeader,
              ),
            ),
          ),
        if (_hasOptional) const SizedBox.shrink(),
      ], trailing: _headerTrailing),
    );
  }

  Widget _totalsRow(Map<String, String> totals, String label) {
    return Container(
      key: const Key('list-totals'),
      height: _rowHeight,
      decoration: const BoxDecoration(
        color: ZoomColors.heading,
        border: Border(top: BorderSide(color: ZoomColors.line)),
      ),
      child: _cells([
        if (_showBoxes) const SizedBox.shrink(),
        for (var index = 0; index < _visible.length; index += 1)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            child: Align(
              alignment: _visible[index].numeric
                  ? Alignment.centerRight
                  : Alignment.centerLeft,
              child: Text(
                _shown(
                  _visible[index],
                  totals[_visible[index].id] ?? (index == 0 ? label : ''),
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: ZoomType.tableHeader.copyWith(
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ),
        if (_hasOptional) const SizedBox.shrink(),
      ], trailing: _headerTrailing),
    );
  }

  /// Phones show each row as a short card: the first column as the title and
  /// the rest as label and value lines.
  Widget _cards(List<T> rows) {
    final columns = _visible;
    Widget card(T row) {
      final key = widget.rowKey?.call(row);
      final body = Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: const BoxDecoration(
          color: ZoomColors.surface,
          border: Border(bottom: BorderSide(color: ZoomColors.lineSoft)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                if (_showBoxes)
                  Checkbox(
                    value:
                        key != null &&
                        (widget.selected?.contains(key) ?? false),
                    onChanged: (value) {
                      final next = {...?widget.selected};
                      if (value == true) {
                        next.add(key!);
                      } else {
                        next.remove(key);
                      }
                      widget.onSelectionChanged!(next);
                    },
                  ),
                Expanded(
                  child: Text(
                    columns.first.text(row),
                    style: ZoomType.body.copyWith(fontWeight: FontWeight.w600),
                  ),
                ),
                if (widget.rowActions != null) _rowMenu(row),
              ],
            ),
            for (final column in columns.skip(1))
              if (column.text(row).isNotEmpty || column.build != null)
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Row(
                    children: [
                      SizedBox(
                        width: 120,
                        child: Text(column.label, style: ZoomType.muted),
                      ),
                      Expanded(
                        child: Align(
                          alignment: column.numeric
                              ? Alignment.centerRight
                              : Alignment.centerLeft,
                          child:
                              column.build?.call(row) ??
                              Text(
                                _shown(column, column.text(row)),
                                style: ZoomType.tableCell,
                              ),
                        ),
                      ),
                    ],
                  ),
                ),
          ],
        ),
      );
      if (widget.onOpen == null) {
        return body;
      }
      return InkWell(
        key: key == null ? null : Key('row-$key'),
        onTap: () => widget.onOpen!(row),
        child: body,
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (widget.groups != null)
          for (final group in widget.groups!) ...[
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              color: ZoomColors.neutralSoft,
              child: Text(
                '${group.label} (${group.rows.length})',
                style: ZoomType.tableHeader,
              ),
            ),
            for (final row in group.rows) card(row),
          ]
        else
          for (final row in rows) card(row),
        if (widget.totals.isNotEmpty)
          Container(
            key: const Key('list-totals'),
            padding: const EdgeInsets.all(12),
            color: ZoomColors.heading,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final column in columns)
                  if (widget.totals[column.id] != null)
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            '${widget.totalsLabel} ${column.label.toLowerCase()}',
                            style: ZoomType.tableHeader,
                          ),
                        ),
                        Text(
                          widget.totals[column.id]!,
                          style: ZoomType.tableHeader,
                        ),
                      ],
                    ),
              ],
            ),
          ),
      ],
    );
  }
}
