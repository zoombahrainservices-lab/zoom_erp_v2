import 'package:flutter/widgets.dart';

/// What a list remembers between visits: the search, the filters, the sort,
/// and where it was scrolled to. Rows, totals, and statuses are never kept;
/// they are always fetched again so nothing stale is shown.
class ListState {
  ListState();

  String search = '';
  final filters = <String, String>{};
  String? sort;
  bool ascending = true;
  String? groupBy;
  double scroll = 0;
}

/// In-memory list state for one signed-in session. The workspace creates one
/// per company and scope, so switching company starts with clean filters.
class ListMemory {
  final _lists = <String, ListState>{};

  /// [newestFirst] names the date column a list starts sorted by, newest
  /// first. It applies only the first time the list opens; after that the
  /// person's own choice is kept.
  ListState of(String list, {String? newestFirst}) => _lists.putIfAbsent(
    list,
    () => newestFirst == null
        ? ListState()
        : (ListState()
            ..sort = newestFirst
            ..ascending = false),
  );

  void clear() => _lists.clear();
}

class ListMemoryScope extends InheritedWidget {
  const ListMemoryScope({
    required this.memory,
    required super.child,
    super.key,
  });

  final ListMemory memory;

  static ListMemory of(BuildContext context) =>
      context.getInheritedWidgetOfExactType<ListMemoryScope>()?.memory ??
      _fallback;

  static final _fallback = ListMemory();

  @override
  bool updateShouldNotify(ListMemoryScope oldWidget) =>
      oldWidget.memory != memory;
}

/// Numbers each load so an older response can never replace a newer one.
class LoadGeneration {
  var _value = 0;

  /// Starts a load and returns its number.
  int begin() => ++_value;

  /// Whether [generation] is still the latest load.
  bool current(int generation) => generation == _value;

  /// Drops every load still in flight.
  void cancel() => _value += 1;
}

/// Tells open screens that books may have changed: after one of our own
/// writes, when the person asks to refresh, and when the app becomes active
/// again. It does not receive another employee's changes as they happen.
class WorkRefresh extends ChangeNotifier {
  var _revision = 0;

  int get revision => _revision;

  void changed() {
    _revision += 1;
    notifyListeners();
  }
}

class WorkRefreshScope extends InheritedNotifier<WorkRefresh> {
  const WorkRefreshScope({
    required WorkRefresh refresh,
    required super.child,
    super.key,
  }) : super(notifier: refresh);

  /// Rebuilds the caller when a refresh is requested.
  static WorkRefresh? watch(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<WorkRefreshScope>()?.notifier;

  /// Reads the notifier without listening, for use after a write.
  static WorkRefresh? read(BuildContext context) =>
      context.getInheritedWidgetOfExactType<WorkRefreshScope>()?.notifier;
}

/// Reloads a screen whenever [WorkRefresh] fires, without rebuilding it from
/// scratch, so its filters and scroll position stay where they were.
mixin RefreshOnChange<T extends StatefulWidget> on State<T> {
  WorkRefresh? _refresh;
  var _seen = -1;

  /// Called after a refresh request. Load again and keep the current filters.
  void refreshData();

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final next = WorkRefreshScope.read(context);
    if (next == _refresh) {
      return;
    }
    _refresh?.removeListener(_onRefresh);
    _refresh = next;
    _seen = next?.revision ?? -1;
    next?.addListener(_onRefresh);
  }

  void _onRefresh() {
    final refresh = _refresh;
    if (!mounted || refresh == null || refresh.revision == _seen) {
      return;
    }
    _seen = refresh.revision;
    refreshData();
  }

  /// Reports a successful write so other open screens load again.
  void announceChange() {
    final refresh = _refresh;
    if (refresh == null) {
      return;
    }
    refresh.changed();
    _seen = refresh.revision;
  }

  @override
  void dispose() {
    _refresh?.removeListener(_onRefresh);
    super.dispose();
  }
}
