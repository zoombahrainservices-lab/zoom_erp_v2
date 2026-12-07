import 'dart:async';

import 'package:flutter/material.dart';

import '../zoom_design.dart';
import '../zoom_layout.dart';

class ZoomCrumb {
  const ZoomCrumb(this.label, {this.onTap});

  final String label;
  final VoidCallback? onTap;
}

/// Breadcrumbs: earlier levels are links, the last is the current page.
class ZoomBreadcrumbs extends StatelessWidget {
  const ZoomBreadcrumbs(this.crumbs, {super.key});

  final List<ZoomCrumb> crumbs;

  @override
  Widget build(BuildContext context) {
    return Wrap(
      key: const Key('breadcrumbs'),
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        for (var index = 0; index < crumbs.length; index += 1) ...[
          if (index > 0)
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 6),
              child: Text('/', style: ZoomType.muted),
            ),
          if (index < crumbs.length - 1 && crumbs[index].onTap != null)
            InkWell(
              onTap: crumbs[index].onTap,
              child: Text(
                crumbs[index].label,
                style: const TextStyle(color: ZoomColors.action, fontSize: 14),
              ),
            )
          else
            Text(
              crumbs[index].label,
              style: index == crumbs.length - 1
                  ? ZoomType.sectionTitle.copyWith(fontSize: 18)
                  : ZoomType.muted.copyWith(fontSize: 14),
            ),
        ],
      ],
    );
  }
}

/// An applied search or filter, shown as a removable chip in the search box.
class ZoomFacet {
  const ZoomFacet({
    required this.label,
    required this.value,
    required this.onRemove,
  });

  final String label;
  final String value;
  final VoidCallback onRemove;
}

/// One option in the Filters or Group by menu.
class ZoomMenuOption {
  const ZoomMenuOption({
    required this.id,
    required this.label,
    required this.selected,
    this.group,
  });

  final String id;
  final String label;
  final bool selected;

  /// Options in the same group exclude one another, such as payment status.
  final String? group;
}

class ZoomActionItem {
  const ZoomActionItem({
    required this.label,
    required this.onPressed,
    this.danger = false,
    this.key,
  });

  final String label;
  final VoidCallback? onPressed;
  final bool danger;
  final Key? key;
}

class ZoomPager {
  const ZoomPager({
    required this.first,
    required this.last,
    this.total,
    this.onPrevious,
    this.onNext,
  });

  /// One-based position of the first and last rows shown.
  final int first;
  final int last;

  /// Shown when the server reports it. Cursor lists may only know there is more.
  final int? total;
  final VoidCallback? onPrevious;
  final VoidCallback? onNext;

  String get label {
    if (last == 0) {
      return '0';
    }
    final range = first == last ? '$first' : '$first-$last';
    return total == null ? range : '$range / $total';
  }
}

class ZoomViewOption {
  const ZoomViewOption(this.id, this.label, this.icon);

  final String id;
  final String label;
  final IconData icon;
}

/// The bar above every list and report: where you are, the main action, the
/// search with its filters, paging, and the view. Only pass what the screen
/// supports; anything left null is not drawn.
class ZoomControlPanel extends StatelessWidget {
  const ZoomControlPanel({
    required this.crumbs,
    this.primaryLabel,
    this.onPrimary,
    this.primaryKey,
    this.secondaryLabel,
    this.onSecondary,
    this.secondaryKey,
    this.extraLabel,
    this.onExtra,
    this.extraKey,
    this.toolbarActions = const [],
    this.actions = const [],
    this.search,
    this.pager,
    this.views = const [],
    this.view,
    this.onView,
    this.onRefresh,
    this.refreshing = false,
    super.key,
  });

  final List<ZoomCrumb> crumbs;
  final String? primaryLabel;
  final VoidCallback? onPrimary;
  final Key? primaryKey;
  final String? secondaryLabel;
  final VoidCallback? onSecondary;
  final Key? secondaryKey;
  final String? extraLabel;
  final VoidCallback? onExtra;
  final Key? extraKey;

  /// Always-visible outline buttons in the top row (for example downloads).
  final List<ZoomActionItem> toolbarActions;
  final List<ZoomActionItem> actions;
  final ZoomSearchBar? search;
  final ZoomPager? pager;
  final List<ZoomViewOption> views;
  final String? view;
  final ValueChanged<String>? onView;
  final VoidCallback? onRefresh;
  final bool refreshing;

  @override
  Widget build(BuildContext context) {
    final phone = zoomPhone(context);
    final buttons = Wrap(
      alignment: phone ? WrapAlignment.start : WrapAlignment.end,
      spacing: 8,
      runSpacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        if (primaryLabel != null)
          FilledButton(
            key: primaryKey ?? const Key('control-primary'),
            style: zoomPrimaryButtonStyle(),
            onPressed: onPrimary,
            child: Text(primaryLabel!),
          ),
        if (secondaryLabel != null)
          OutlinedButton(
            key: secondaryKey ?? const Key('control-secondary'),
            style: zoomOutlineButtonStyle(),
            onPressed: onSecondary,
            child: Text(secondaryLabel!),
          ),
        if (extraLabel != null)
          OutlinedButton(
            key: extraKey ?? const Key('control-extra'),
            style: zoomOutlineButtonStyle(),
            onPressed: onExtra,
            child: Text(extraLabel!),
          ),
        for (final action in toolbarActions)
          OutlinedButton(
            key: action.key,
            style: zoomOutlineButtonStyle(),
            onPressed: action.onPressed,
            child: Text(
              action.label,
              style: action.danger
                  ? const TextStyle(color: ZoomColors.danger)
                  : null,
            ),
          ),
        if (actions.isNotEmpty)
          PopupMenuButton<int>(
            key: const Key('control-actions'),
            tooltip: 'Actions',
            onSelected: (index) => actions[index].onPressed?.call(),
            itemBuilder: (context) => [
              for (var index = 0; index < actions.length; index += 1)
                PopupMenuItem(
                  key: actions[index].key,
                  value: index,
                  enabled: actions[index].onPressed != null,
                  child: Text(
                    actions[index].label,
                    style: actions[index].danger
                        ? const TextStyle(color: ZoomColors.danger)
                        : null,
                  ),
                ),
            ],
            child: const _ToolbarChip(
              icon: Icons.settings_outlined,
              label: 'Actions',
            ),
          ),
        if (onRefresh != null)
          IconButton(
            key: const Key('control-refresh'),
            tooltip: 'Refresh',
            onPressed: refreshing ? null : onRefresh,
            icon: refreshing
                ? const SizedBox.square(
                    dimension: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.refresh, size: 20),
          ),
      ],
    );
    final paging = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (pager != null) ...[
          Text(
            pager!.label,
            key: const Key('pager-label'),
            style: ZoomType.body,
          ),
          IconButton(
            key: const Key('pager-previous'),
            tooltip: 'Previous page',
            visualDensity: VisualDensity.compact,
            onPressed: pager!.onPrevious,
            icon: const Icon(Icons.chevron_left),
          ),
          IconButton(
            key: const Key('pager-next'),
            tooltip: 'Next page',
            visualDensity: VisualDensity.compact,
            onPressed: pager!.onNext,
            icon: const Icon(Icons.chevron_right),
          ),
        ],
        if (views.length > 1)
          for (final option in views)
            IconButton(
              key: Key('view-${option.id}'),
              tooltip: option.label,
              isSelected: option.id == view,
              color: option.id == view ? ZoomColors.action : ZoomColors.muted,
              onPressed: onView == null ? null : () => onView!(option.id),
              icon: Icon(option.icon),
            ),
      ],
    );
    final top = phone
        ? Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ZoomBreadcrumbs(crumbs),
              const SizedBox(height: 8),
              buttons,
            ],
          )
        // The buttons wrap onto a second line instead of running past the
        // edge when a screen has more of them than the width allows.
        : LayoutBuilder(
            builder: (context, constraints) => Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Flexible(child: ZoomBreadcrumbs(crumbs)),
                const SizedBox(width: 16),
                ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: constraints.maxWidth * 0.75,
                  ),
                  child: buttons,
                ),
              ],
            ),
          );
    final bottom = <Widget>[];
    if (search != null || pager != null || views.length > 1) {
      bottom.add(const SizedBox(height: 10));
      if (phone) {
        if (search != null) {
          bottom.add(search!);
        }
        if (pager != null || views.length > 1) {
          bottom.add(Align(alignment: Alignment.centerRight, child: paging));
        }
      } else {
        bottom.add(
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              if (search != null) Expanded(child: search!) else const Spacer(),
              const SizedBox(width: 12),
              paging,
            ],
          ),
        );
      }
    }
    return Container(
      key: const Key('control-panel'),
      padding: const EdgeInsets.fromLTRB(0, 0, 0, 12),
      decoration: const BoxDecoration(
        border: Border(bottom: BorderSide(color: ZoomColors.lineSoft)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [top, ...bottom],
      ),
    );
  }
}

class _ToolbarChip extends StatelessWidget {
  const _ToolbarChip({required this.icon, required this.label});

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 40,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: ZoomColors.surface,
        border: Border.all(color: ZoomColors.line),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 18, color: ZoomColors.ink),
          const SizedBox(width: 6),
          Text(
            label,
            style: const TextStyle(color: ZoomColors.ink, fontSize: 14),
          ),
        ],
      ),
    );
  }
}

/// The search box with its filter chips and the Filters, Group by, and saved
/// filter menus. Typing searches after a short pause; Enter searches at once.
class ZoomSearchBar extends StatefulWidget {
  const ZoomSearchBar({
    required this.onSearch,
    this.text = '',
    this.hint = 'Search...',
    this.facets = const [],
    this.filters = const [],
    this.filterLabel = 'Filters',
    this.filterIcon = Icons.filter_alt_outlined,
    this.filterMenuKey = const Key('filters-menu'),
    this.onFilter,
    this.altFilters = const [],
    this.altFilterLabel = 'Filters',
    this.altFilterIcon = Icons.flag_outlined,
    this.altFilterMenuKey = const Key('status-menu'),
    this.groupBy = const [],
    this.onGroupBy,
    this.saved = const [],
    this.onSaved,
    this.onSaveCurrent,
    this.debounce = const Duration(milliseconds: 350),
    super.key,
  });

  final ValueChanged<String> onSearch;
  final String text;
  final String hint;
  final List<ZoomFacet> facets;
  final List<ZoomMenuOption> filters;
  final String filterLabel;
  final IconData filterIcon;
  final Key filterMenuKey;
  final ValueChanged<String>? onFilter;

  /// A second list menu, used when a screen separates two kinds of filter.
  final List<ZoomMenuOption> altFilters;
  final String altFilterLabel;
  final IconData altFilterIcon;
  final Key altFilterMenuKey;
  final List<ZoomMenuOption> groupBy;
  final ValueChanged<String>? onGroupBy;

  /// Saved filters for this list. Only shown when the screen keeps them.
  final List<ZoomMenuOption> saved;
  final ValueChanged<String>? onSaved;
  final VoidCallback? onSaveCurrent;
  final Duration debounce;

  @override
  State<ZoomSearchBar> createState() => _ZoomSearchBarState();
}

class _ZoomSearchBarState extends State<ZoomSearchBar> {
  late final _controller = TextEditingController(text: widget.text);
  Timer? _timer;

  @override
  void didUpdateWidget(ZoomSearchBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.text != oldWidget.text && widget.text != _controller.text) {
      _controller.text = widget.text;
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _controller.dispose();
    super.dispose();
  }

  void _typed(String value) {
    _timer?.cancel();
    _timer = Timer(widget.debounce, () => widget.onSearch(value.trim()));
  }

  void _submit(String value) {
    _timer?.cancel();
    widget.onSearch(value.trim());
  }

  @override
  Widget build(BuildContext context) {
    final hasFilterMenu =
        widget.filters.isNotEmpty ||
        widget.saved.isNotEmpty ||
        widget.onSaveCurrent != null;
    return Container(
      key: const Key('search-bar'),
      constraints: const BoxConstraints(minHeight: 40),
      decoration: BoxDecoration(
        color: ZoomColors.surface,
        border: Border.all(color: ZoomColors.line),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Row(
        children: [
          const Padding(
            padding: EdgeInsets.only(left: 10, right: 4),
            child: Icon(Icons.search, size: 18, color: ZoomColors.muted),
          ),
          Expanded(
            child: Wrap(
              spacing: 6,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                for (final facet in widget.facets)
                  InputChip(
                    key: Key('facet-${facet.label}'),
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    backgroundColor: ZoomColors.infoSoft,
                    side: BorderSide.none,
                    label: Text(
                      '${facet.label}: ${facet.value}',
                      style: const TextStyle(
                        fontSize: 12,
                        color: ZoomColors.ink,
                      ),
                    ),
                    onDeleted: facet.onRemove,
                    deleteButtonTooltipMessage: 'Remove ${facet.label}',
                  ),
                ConstrainedBox(
                  constraints: const BoxConstraints(
                    minWidth: 140,
                    maxWidth: 420,
                  ),
                  child: TextField(
                    key: const Key('search-input'),
                    controller: _controller,
                    onChanged: _typed,
                    onSubmitted: _submit,
                    textInputAction: TextInputAction.search,
                    decoration: InputDecoration(
                      hintText: widget.hint,
                      isDense: true,
                      filled: false,
                      border: InputBorder.none,
                      enabledBorder: InputBorder.none,
                      focusedBorder: InputBorder.none,
                      contentPadding: const EdgeInsets.symmetric(vertical: 10),
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (_controller.text.isNotEmpty)
            IconButton(
              key: const Key('search-clear'),
              tooltip: 'Clear search',
              visualDensity: VisualDensity.compact,
              onPressed: () {
                _controller.clear();
                _submit('');
                setState(() {});
              },
              icon: const Icon(Icons.close, size: 18),
            ),
          if (hasFilterMenu)
            _menu(
              key: widget.filterMenuKey,
              icon: widget.filterIcon,
              label: widget.filterLabel,
              children: [
                for (final option in widget.filters)
                  CheckedPopupMenuItem<String>(
                    value: 'filter:${option.id}',
                    checked: option.selected,
                    child: Text(option.label),
                  ),
                if (widget.saved.isNotEmpty) ...[
                  const PopupMenuDivider(),
                  const PopupMenuItem<String>(
                    enabled: false,
                    child: Text('Saved filters', style: ZoomType.muted),
                  ),
                  for (final option in widget.saved)
                    CheckedPopupMenuItem<String>(
                      value: 'saved:${option.id}',
                      checked: option.selected,
                      child: Text(option.label),
                    ),
                ],
                if (widget.onSaveCurrent != null) ...[
                  const PopupMenuDivider(),
                  const PopupMenuItem<String>(
                    value: 'save-current',
                    child: Text('Save current search'),
                  ),
                ],
              ],
            ),
          if (widget.altFilters.isNotEmpty)
            _menu(
              key: widget.altFilterMenuKey,
              icon: widget.altFilterIcon,
              label: widget.altFilterLabel,
              children: [
                for (final option in widget.altFilters)
                  CheckedPopupMenuItem<String>(
                    value: 'filter:${option.id}',
                    checked: option.selected,
                    child: Text(option.label),
                  ),
              ],
            ),
          if (widget.groupBy.isNotEmpty && widget.onGroupBy != null)
            _menu(
              key: const Key('group-by-menu'),
              icon: Icons.layers_outlined,
              label: 'Group by',
              children: [
                for (final option in widget.groupBy)
                  CheckedPopupMenuItem<String>(
                    value: 'group:${option.id}',
                    checked: option.selected,
                    child: Text(option.label),
                  ),
              ],
            ),
        ],
      ),
    );
  }

  Widget _menu({
    required Key key,
    required IconData icon,
    required String label,
    required List<PopupMenuEntry<String>> children,
  }) {
    return PopupMenuButton<String>(
      key: key,
      tooltip: label,
      onSelected: (value) {
        if (value == 'save-current') {
          widget.onSaveCurrent?.call();
        } else if (value.startsWith('filter:')) {
          widget.onFilter?.call(value.substring(7));
        } else if (value.startsWith('saved:')) {
          widget.onSaved?.call(value.substring(6));
        } else if (value.startsWith('group:')) {
          widget.onGroupBy?.call(value.substring(6));
        }
      },
      itemBuilder: (context) => children,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 18, color: ZoomColors.ink),
            if (!zoomPhone(context)) ...[
              const SizedBox(width: 4),
              Text(
                label,
                style: const TextStyle(color: ZoomColors.ink, fontSize: 13),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
