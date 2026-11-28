import 'package:flutter/widgets.dart';

import '../ui/zoom_control_panel.dart';
import 'zoom_navigation.dart';

/// What a menu entry should open with, such as one customer's statement or
/// a new invoice for a customer.
class ZoomOpenArgs {
  const ZoomOpenArgs({
    this.partyId,
    this.recordId,
    this.editor = false,
    this.filters = const {},
  });

  final String? partyId;
  final String? recordId;
  final bool editor;
  final Map<String, String> filters;
}

/// The open menu entry, shared with every page drawn inside the shell.
class ZoomNav extends InheritedWidget {
  const ZoomNav({
    required this.location,
    required this.access,
    required this.onOpen,
    required super.child,
    super.key,
  });

  final ZoomLocation location;
  final ZoomAccess access;
  final void Function(String entryId, ZoomOpenArgs args) onOpen;

  static ZoomNav? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<ZoomNav>();

  void open(String entryId, [ZoomOpenArgs args = const ZoomOpenArgs()]) =>
      onOpen(entryId, args);

  /// Module, submenu group, and page, then the open record if there is one.
  /// The module crumb opens the module's first page. The page crumb returns
  /// from a record to its list.
  List<ZoomCrumb> crumbs({String? record, VoidCallback? onBack}) {
    final first = firstEntry(location.module, access);
    final labels = location.breadcrumbs;
    return [
      ZoomCrumb(
        labels.first,
        onTap: first == null || first.id == location.item.id
            ? null
            : () => open(first.id),
      ),
      for (final label in labels.sublist(1, labels.length - 1))
        ZoomCrumb(label),
      ZoomCrumb(
        labels.last,
        onTap: record == null ? null : onBack ?? () => open(location.item.id),
      ),
      if (record != null) ZoomCrumb(record),
    ];
  }

  @override
  bool updateShouldNotify(ZoomNav oldWidget) =>
      oldWidget.location.item.id != location.item.id ||
      oldWidget.access != access;
}
