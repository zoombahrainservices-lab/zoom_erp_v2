import 'package:flutter/material.dart';

import '../money.dart';
import '../work_context.dart';
import '../zoom_design.dart';
import '../zoom_layout.dart';
import 'zoom_control_panel.dart';

class ZoomWorkflowState {
  const ZoomWorkflowState(this.id, this.label);

  final String id;
  final String label;
}

/// The document's workflow, using the states the server actually has. The
/// current state is filled; earlier states are marked as passed. A state that
/// sits outside the normal path, such as Cancelled, is shown on its own.
class ZoomStatusBar extends StatelessWidget {
  const ZoomStatusBar({
    required this.states,
    required this.current,
    this.outside,
    super.key,
  });

  final List<ZoomWorkflowState> states;
  final String current;

  /// A state not on the path, such as `cancelled` or `reversed`.
  final ZoomWorkflowState? outside;

  @override
  Widget build(BuildContext context) {
    final position = states.indexWhere((state) => state.id == current);
    return Wrap(
      key: const Key('status-bar'),
      spacing: 0,
      runSpacing: 4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        if (outside != null)
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: ZoomStatusTag(
              outside!.label,
              tone: zoomStateTone(outside!.id),
              key: Key('status-${outside!.id}'),
            ),
          ),
        for (var index = 0; index < states.length; index += 1)
          _Step(
            key: Key('status-${states[index].id}'),
            label: states[index].label,
            active: outside == null && index == position,
            passed: outside == null && position >= 0 && index < position,
            first: index == 0,
          ),
      ],
    );
  }
}

class _Step extends StatelessWidget {
  const _Step({
    required this.label,
    required this.active,
    required this.passed,
    required this.first,
    super.key,
  });

  final String label;
  final bool active;
  final bool passed;
  final bool first;

  @override
  Widget build(BuildContext context) {
    final fill = active ? ZoomColors.action : ZoomColors.surface;
    final ink = active
        ? Colors.white
        : passed
        ? ZoomColors.ink
        : ZoomColors.muted;
    return Container(
      height: 30,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: fill,
        border: Border.all(color: active ? ZoomColors.action : ZoomColors.line),
        borderRadius: BorderRadius.horizontal(
          left: Radius.circular(first ? 4 : 0),
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (passed) ...[
            const Icon(Icons.check, size: 14, color: ZoomColors.ink),
            const SizedBox(width: 4),
          ],
          Text(
            label,
            semanticsLabel: active ? '$label, current' : label,
            style: TextStyle(
              color: ink,
              fontSize: 13,
              fontWeight: active ? FontWeight.w700 : FontWeight.w500,
            ),
          ),
        ],
      ),
    );
  }
}

/// Opens records linked to this one, such as the receipts on an invoice.
class ZoomRelatedButton extends StatelessWidget {
  const ZoomRelatedButton({
    required this.icon,
    required this.label,
    required this.count,
    this.onPressed,
    this.value,
    super.key,
  });

  final IconData icon;
  final String label;
  final int count;
  final VoidCallback? onPressed;

  /// Shown instead of the count, such as an amount.
  final String? value;

  @override
  Widget build(BuildContext context) {
    return OutlinedButton(
      onPressed: onPressed,
      style: OutlinedButton.styleFrom(
        foregroundColor: ZoomColors.ink,
        backgroundColor: ZoomColors.surface,
        minimumSize: const Size(0, 44),
        padding: const EdgeInsets.symmetric(horizontal: 12),
        side: const BorderSide(color: ZoomColors.line),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 20, color: ZoomColors.action),
          const SizedBox(width: 8),
          Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                value ?? '$count',
                style: const TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  color: ZoomColors.ink,
                ),
              ),
              Text(
                label,
                style: const TextStyle(fontSize: 12, color: ZoomColors.muted),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// A label and its value or input, aligned with the other fields in a group.
class ZoomField {
  const ZoomField(this.label, this.child, {this.key});

  final String label;
  final Widget child;
  final Key? key;

  /// Read-only text, such as a saved document number.
  factory ZoomField.text(String label, String value, {Key? key}) {
    final shown = _amountLabel(label) ? groupMoneyLabel(value) : value;
    return ZoomField(
      label,
      Text(shown.isEmpty ? '—' : shown, style: ZoomType.body),
      key: key,
    );
  }
}

bool _amountLabel(String label) {
  final name = label.toLowerCase();
  const skipped = [
    'quantity',
    'qty',
    'percent',
    'minute',
    'phone',
    'date',
    'number',
    'code',
    'reference',
    'invoice',
    'status',
    'name',
    'email',
    'address',
  ];
  for (final word in skipped) {
    if (name.contains(word)) {
      return false;
    }
  }
  return true;
}

class ZoomFieldGroup extends StatelessWidget {
  const ZoomFieldGroup({
    required this.fields,
    this.title,
    this.labelWidth = 150,
    super.key,
  });

  final String? title;
  final List<ZoomField> fields;
  final double labelWidth;

  @override
  Widget build(BuildContext context) {
    final phone = zoomPhone(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (title != null) ...[
          Text(
            title!.toUpperCase(),
            style: const TextStyle(
              color: ZoomColors.muted,
              fontSize: 12,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.4,
            ),
          ),
          const Divider(height: 12),
        ],
        for (final field in fields)
          Padding(
            key: field.key,
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: phone
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(field.label, style: ZoomType.tableHeader),
                      const SizedBox(height: 4),
                      field.child,
                    ],
                  )
                : Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      SizedBox(
                        width: labelWidth,
                        child: Text(field.label, style: ZoomType.tableHeader),
                      ),
                      Expanded(child: field.child),
                    ],
                  ),
          ),
      ],
    );
  }
}

/// Two field groups side by side on a wide window, stacked on a narrow one.
class ZoomTwoColumns extends StatelessWidget {
  const ZoomTwoColumns({required this.left, required this.right, super.key});

  final Widget left;
  final Widget right;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxWidth < 760) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [left, const SizedBox(height: 16), right],
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(child: left),
            const SizedBox(width: 32),
            Expanded(child: right),
          ],
        );
      },
    );
  }
}

class ZoomFormTab {
  const ZoomFormTab(this.label, this.builder, {this.count});

  final String label;
  final WidgetBuilder builder;
  final int? count;
}

/// Tabs inside a record. Only the open tab is built.
class ZoomFormTabs extends StatefulWidget {
  const ZoomFormTabs({required this.tabs, this.initial = 0, super.key});

  final List<ZoomFormTab> tabs;
  final int initial;

  @override
  State<ZoomFormTabs> createState() => _ZoomFormTabsState();
}

class _ZoomFormTabsState extends State<ZoomFormTabs> {
  late var _index = widget.initial;

  @override
  Widget build(BuildContext context) {
    final index = _index.clamp(0, widget.tabs.length - 1);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          decoration: const BoxDecoration(
            border: Border(bottom: BorderSide(color: ZoomColors.line)),
          ),
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (var tab = 0; tab < widget.tabs.length; tab += 1)
                  InkWell(
                    key: Key('tab-${widget.tabs[tab].label}'),
                    onTap: () => setState(() => _index = tab),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 10,
                      ),
                      decoration: BoxDecoration(
                        border: Border(
                          bottom: BorderSide(
                            color: tab == index
                                ? ZoomColors.action
                                : Colors.transparent,
                            width: 2,
                          ),
                        ),
                      ),
                      child: Text(
                        widget.tabs[tab].count == null
                            ? widget.tabs[tab].label
                            : '${widget.tabs[tab].label} (${widget.tabs[tab].count})',
                        style: TextStyle(
                          color: tab == index
                              ? ZoomColors.ink
                              : ZoomColors.muted,
                          fontWeight: tab == index
                              ? FontWeight.w700
                              : FontWeight.w500,
                          fontSize: 14,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        Builder(builder: widget.tabs[index].builder),
      ],
    );
  }
}

class ZoomRecordPager {
  const ZoomRecordPager({
    required this.position,
    required this.count,
    this.onPrevious,
    this.onNext,
  });

  /// One-based position among the rows of the list it was opened from.
  final int position;
  final int count;
  final VoidCallback? onPrevious;
  final VoidCallback? onNext;
}

/// A saved or new record: where it came from, its actions and workflow, then
/// the sheet with its number, related records, fields, and tabs, and the
/// record history panel underneath.
class ZoomRecordForm extends StatelessWidget {
  const ZoomRecordForm({
    required this.crumbs,
    required this.title,
    required this.children,
    this.kind,
    this.actions = const [],
    this.statusBar,
    this.related = const [],
    this.pager,
    this.dirty = false,
    this.onSave,
    this.onDiscard,
    this.saving = false,
    this.notice,
    this.panel,
    this.titleTag,
    super.key,
  });

  final List<ZoomCrumb> crumbs;

  /// The document number, or "New" before one is assigned.
  final String title;

  /// The record type, such as Customer invoice.
  final String? kind;
  final Widget? titleTag;
  final List<Widget> actions;
  final Widget? statusBar;
  final List<Widget> related;
  final ZoomRecordPager? pager;
  final bool dirty;
  final VoidCallback? onSave;
  final VoidCallback? onDiscard;
  final bool saving;
  final Widget? notice;
  final List<Widget> children;

  /// History, notes, attachments, and activities.
  final Widget? panel;

  @override
  Widget build(BuildContext context) {
    final phone = zoomPhone(context);
    final saveBar = <Widget>[
      if (onSave != null)
        ZoomPrimaryButton(
          key: const Key('record-save'),
          label: saving ? 'Saving...' : 'Save',
          onPressed: saving || !dirty ? null : onSave,
        ),
      if (onDiscard != null)
        ZoomQuietButton(
          key: const Key('record-discard'),
          label: 'Discard',
          onPressed: saving || !dirty ? null : onDiscard,
        ),
    ];
    final pagerRow = pager == null
        ? null
        : Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '${pager!.position} / ${pager!.count}',
                style: ZoomType.body,
              ),
              IconButton(
                key: const Key('record-previous'),
                tooltip: 'Previous record',
                visualDensity: VisualDensity.compact,
                onPressed: pager!.onPrevious,
                icon: const Icon(Icons.chevron_left),
              ),
              IconButton(
                key: const Key('record-next'),
                tooltip: 'Next record',
                visualDensity: VisualDensity.compact,
                onPressed: pager!.onNext,
                icon: const Icon(Icons.chevron_right),
              ),
            ],
          );
    return Column(
      key: const Key('record-form'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(child: ZoomBreadcrumbs(crumbs)),
            ?pagerRow,
          ],
        ),
        const SizedBox(height: 10),
        if (actions.isNotEmpty || saveBar.isNotEmpty || statusBar != null)
          Container(
            padding: const EdgeInsets.only(bottom: 10),
            decoration: const BoxDecoration(
              border: Border(bottom: BorderSide(color: ZoomColors.lineSoft)),
            ),
            child: phone || statusBar == null
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [...saveBar, ...actions],
                      ),
                      if (statusBar != null) ...[
                        const SizedBox(height: 8),
                        statusBar!,
                      ],
                    ],
                  )
                : Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      Expanded(
                        child: Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [...saveBar, ...actions],
                        ),
                      ),
                      const SizedBox(width: 12),
                      Flexible(
                        child: Align(
                          alignment: Alignment.centerRight,
                          child: statusBar!,
                        ),
                      ),
                    ],
                  ),
          ),
        if (notice != null) ...[const SizedBox(height: 8), notice!],
        const SizedBox(height: 12),
        Container(
          key: const Key('record-sheet'),
          padding: EdgeInsets.all(phone ? 12 : 20),
          decoration: BoxDecoration(
            color: ZoomColors.surface,
            border: Border.all(color: ZoomColors.line),
            borderRadius: BorderRadius.circular(4),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (related.isNotEmpty) ...[
                Align(
                  alignment: Alignment.centerRight,
                  child: Wrap(spacing: 8, runSpacing: 8, children: related),
                ),
                const SizedBox(height: 12),
              ],
              if (kind != null) Text(kind!, style: ZoomType.muted),
              Row(
                children: [
                  Flexible(
                    child: Text(
                      title,
                      key: const Key('record-title'),
                      style: ZoomType.pageTitle.copyWith(fontSize: 24),
                    ),
                  ),
                  if (titleTag != null) ...[
                    const SizedBox(width: 12),
                    titleTag!,
                  ],
                ],
              ),
              const SizedBox(height: 16),
              ...children,
            ],
          ),
        ),
        if (panel != null) ...[const SizedBox(height: 16), panel!],
      ],
    );
  }
}

/// Reports this editor's unsaved input to the workspace so leaving the page
/// or switching company asks first.
class ZoomUnsavedGuard extends StatefulWidget {
  const ZoomUnsavedGuard({required this.dirty, required this.child, super.key});

  final bool dirty;
  final Widget child;

  @override
  State<ZoomUnsavedGuard> createState() => _ZoomUnsavedGuardState();
}

class _ZoomUnsavedGuardState extends State<ZoomUnsavedGuard> {
  UnsavedWork? _work;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _work = UnsavedWorkScope.of(context);
    _work?.report(this, widget.dirty);
  }

  @override
  void didUpdateWidget(ZoomUnsavedGuard oldWidget) {
    super.didUpdateWidget(oldWidget);
    _work?.report(this, widget.dirty);
  }

  @override
  void dispose() {
    _work?.report(this, false);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
