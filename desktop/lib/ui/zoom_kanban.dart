import 'package:flutter/material.dart';

import '../zoom_design.dart';

/// Records in columns by stage. Columns scroll sideways on narrow screens.
class ZoomKanban<T> extends StatelessWidget {
  const ZoomKanban({
    required this.columns,
    required this.items,
    required this.columnOf,
    required this.card,
    this.columnWidth = 260,
    super.key,
  });

  /// Stage id and label, in order.
  final List<(String, String)> columns;
  final List<T> items;
  final String Function(T item) columnOf;
  final Widget Function(T item) card;
  final double columnWidth;

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final column in columns)
            Container(
              key: Key('board-${column.$1}'),
              width: columnWidth,
              margin: const EdgeInsets.only(right: 12),
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: ZoomColors.card,
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: ZoomColors.lineSoft),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    '${column.$2} (${items.where((item) => columnOf(item) == column.$1).length})',
                    style: ZoomType.sectionTitle,
                  ),
                  const SizedBox(height: 8),
                  for (final item in items)
                    if (columnOf(item) == column.$1) card(item),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// A card on a [ZoomKanban] board.
class ZoomKanbanCard extends StatelessWidget {
  const ZoomKanbanCard({
    required this.title,
    required this.lines,
    this.amount,
    this.menu,
    this.onTap,
    super.key,
  });

  final String title;
  final List<String> lines;
  final String? amount;
  final Widget? menu;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      title,
                      style: const TextStyle(
                        fontWeight: FontWeight.w700,
                        color: ZoomColors.ink,
                      ),
                    ),
                  ),
                  ?menu,
                ],
              ),
              for (final (index, line) in lines.indexed)
                if (line.isNotEmpty)
                  Text(
                    line,
                    style: index == 0 ? ZoomType.body : ZoomType.muted,
                  ),
              if (amount != null) ...[
                const SizedBox(height: 6),
                Text(
                  amount!,
                  style: const TextStyle(
                    fontWeight: FontWeight.w600,
                    color: ZoomColors.ink,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
