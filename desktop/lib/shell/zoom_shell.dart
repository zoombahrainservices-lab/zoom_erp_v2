import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../auth_api.dart';
import '../connection_screen.dart';
import '../document_images.dart';
import '../work_context.dart';
import '../zoom_design.dart';
import '../zoom_layout.dart';
import 'zoom_navigation.dart';

/// The application frame: top bar with the app switcher, company and
/// vertical selectors, and user menu; a collapsible module rail with the
/// open module's pages listed under it; and the page. Phones get a drawer
/// instead of the rail.
class ZoomShell extends StatelessWidget {
  const ZoomShell({
    required this.access,
    required this.location,
    required this.company,
    required this.companies,
    required this.username,
    required this.onOpen,
    required this.onCreate,
    required this.onSignOut,
    required this.body,
    this.scope,
    this.scopeOptions = const [],
    this.onScope,
    this.onCompany,
    this.onCompanyList,
    this.onConnection,
    this.onAuthenticator,
    this.railExpanded = true,
    this.onToggleRail,
    super.key,
  });

  final ZoomAccess access;
  final ZoomLocation location;
  final CompanyAccess company;
  final List<CompanyAccess> companies;
  final String username;
  final ValueChanged<String> onOpen;
  final ValueChanged<String> onCreate;
  final VoidCallback onSignOut;
  final Widget body;
  final WorkScope? scope;
  final List<WorkScope> scopeOptions;
  final ValueChanged<WorkScope>? onScope;
  final ValueChanged<CompanyAccess>? onCompany;
  final VoidCallback? onCompanyList;
  final VoidCallback? onConnection;
  final VoidCallback? onAuthenticator;
  final bool railExpanded;
  final VoidCallback? onToggleRail;

  @override
  Widget build(BuildContext context) {
    final phone = zoomPhone(context);
    final modules = modulesFor(access);
    return Scaffold(
      backgroundColor: ZoomColors.canvas,
      drawer: phone ? _drawer(context, modules) : null,
      body: SafeArea(
        child: Column(
          children: [
            _topBar(context, phone, modules),
            Expanded(
              child: phone
                  ? body
                  : Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _ModuleRail(
                          modules: modules,
                          access: access,
                          current: location.module.id,
                          currentItem: location.item.id,
                          expanded: railExpanded,
                          canCreate: access.canWrite,
                          onToggle: onToggleRail,
                          onOpen: (module) => _openModule(module),
                          onOpenItem: onOpen,
                          onCreate: onCreate,
                        ),
                        Expanded(
                          child: DecoratedBox(
                            decoration: const BoxDecoration(
                              border: Border(
                                left: BorderSide(color: ZoomColors.line),
                              ),
                            ),
                            child: body,
                          ),
                        ),
                      ],
                    ),
            ),
          ],
        ),
      ),
    );
  }

  void _openModule(ZoomModule module) {
    final first = firstEntry(module, access);
    if (first != null) {
      onOpen(first.id);
    }
  }

  Widget _topBar(BuildContext context, bool phone, List<ZoomModule> modules) {
    final width = MediaQuery.sizeOf(context).width;
    return Container(
      key: const Key('shell-top-bar'),
      height: 52,
      color: ZoomColors.shell,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: Row(
        children: [
          if (phone)
            Builder(
              builder: (context) => IconButton(
                tooltip: 'Menu',
                color: ZoomColors.shellText,
                onPressed: () => Scaffold.of(context).openDrawer(),
                icon: const Icon(Icons.menu),
              ),
            )
          else
            IconButton(
              key: const Key('app-switcher'),
              tooltip: 'Apps',
              color: ZoomColors.shellText,
              onPressed: () => _showSwitcher(context, modules),
              icon: const Icon(Icons.apps),
            ),
          const SizedBox(width: 4),
          Container(
            height: 34,
            constraints: BoxConstraints(maxWidth: phone ? 96 : 132),
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(6),
            ),
            child: SvgPicture.asset(
              officialGroupLogoAsset,
              height: 28,
              semanticsLabel: 'Zoom Group of Companies',
            ),
          ),
          const SizedBox(width: 12),
          if (width >= 1000)
            Text(
              location.module.label,
              key: const Key('shell-module'),
              style: const TextStyle(
                color: ZoomColors.shellText,
                fontSize: 15,
                fontWeight: FontWeight.w700,
              ),
            ),
          const SizedBox(width: 12),
          Expanded(
            child: Align(
              alignment: phone ? Alignment.centerLeft : Alignment.centerRight,
              child: _CompanySelector(
                company: company,
                companies: companies,
                onCompany: onCompany,
                onCompanyList: onCompanyList,
              ),
            ),
          ),
          if (!phone && scope != null) ...[
            const SizedBox(width: 8),
            Flexible(
              child: _ScopeSelector(
                scope: scope!,
                options: scopeOptions,
                onScope: onScope,
              ),
            ),
          ],
          if (!phone) ...[
            const SizedBox(width: 8),
            Text(
              company.roleLabel,
              key: const Key('company-role'),
              style: const TextStyle(color: ZoomColors.shellText, fontSize: 12),
            ),
          ],
          const SizedBox(width: 4),
          _UserMenu(
            username: username,
            compact: width < 1200,
            onAuthenticator: onAuthenticator,
            onConnection: onConnection,
            onSignOut: onSignOut,
          ),
        ],
      ),
    );
  }

  Future<void> _showSwitcher(
    BuildContext context,
    List<ZoomModule> modules,
  ) async {
    final chosen = await showDialog<ZoomModule>(
      context: context,
      builder: (context) => Dialog(
        key: const Key('app-switcher-dialog'),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 640),
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Wrap(
              spacing: 12,
              runSpacing: 12,
              children: [
                for (final module in modules)
                  SizedBox(
                    width: 132,
                    height: 104,
                    child: InkWell(
                      key: Key('module-${module.id}'),
                      borderRadius: BorderRadius.circular(8),
                      onTap: () => Navigator.pop(context, module),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Container(
                            width: 52,
                            height: 52,
                            decoration: BoxDecoration(
                              color: module.id == location.module.id
                                  ? zoomDarkBlue
                                  : ZoomColors.infoSoft,
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: Icon(
                              module.icon,
                              color: module.id == location.module.id
                                  ? Colors.white
                                  : zoomDarkBlue,
                            ),
                          ),
                          const SizedBox(height: 8),
                          Text(
                            module.label,
                            textAlign: TextAlign.center,
                            style: ZoomType.body,
                          ),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
    if (chosen != null) {
      _openModule(chosen);
    }
  }

  Widget _drawer(BuildContext context, List<ZoomModule> modules) {
    return Drawer(
      child: SafeArea(
        child: ListView(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
              child: Align(
                alignment: Alignment.centerLeft,
                child: SvgPicture.asset(
                  officialGroupLogoAsset,
                  height: 36,
                  semanticsLabel: 'Zoom Group of Companies',
                ),
              ),
            ),
            if (scope != null)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: _ScopeSelector(
                    scope: scope!,
                    options: scopeOptions,
                    onScope: (value) {
                      Navigator.pop(context);
                      onScope?.call(value);
                    },
                    light: true,
                  ),
                ),
              ),
            for (final module in modules)
              ExpansionTile(
                key: PageStorageKey('drawer-module-${module.id}'),
                initiallyExpanded: module.id == location.module.id,
                leading: Icon(module.icon),
                title: Text(module.label),
                children: [
                  for (final item in module.itemsFor(access))
                    ListTile(
                      key: Key('drawer-${item.id}'),
                      dense: true,
                      selected: item.id == location.item.id,
                      contentPadding: const EdgeInsets.only(
                        left: 56,
                        right: 8,
                      ),
                      title: Row(
                        children: [
                          Expanded(
                            child: Text(
                              item.label,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          if (item.creates && access.canWrite)
                            IconButton(
                              key: Key('drawer-create-${item.id}'),
                              tooltip: 'New ${item.label}',
                              visualDensity: VisualDensity.compact,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints.tightFor(
                                width: 32,
                                height: 32,
                              ),
                              onPressed: () {
                                Navigator.pop(context);
                                onCreate(item.id);
                              },
                              icon: const Icon(Icons.add, size: 18),
                            )
                          else if (item.kind == ZoomEntryKind.window)
                            const Icon(Icons.open_in_new, size: 16),
                        ],
                      ),
                      subtitle: item.group == null ? null : Text(item.group!),
                      onTap: () {
                        Navigator.pop(context);
                        onOpen(item.id);
                      },
                    ),
                ],
              ),
          ],
        ),
      ),
    );
  }
}

class _ModuleRail extends StatefulWidget {
  const _ModuleRail({
    required this.modules,
    required this.access,
    required this.current,
    required this.currentItem,
    required this.expanded,
    required this.canCreate,
    required this.onOpen,
    required this.onOpenItem,
    required this.onCreate,
    this.onToggle,
  });

  final List<ZoomModule> modules;
  final ZoomAccess access;
  final String current;
  final String currentItem;
  final bool expanded;
  final bool canCreate;
  final ValueChanged<ZoomModule> onOpen;
  final ValueChanged<String> onOpenItem;
  final ValueChanged<String> onCreate;
  final VoidCallback? onToggle;

  @override
  State<_ModuleRail> createState() => _ModuleRailState();
}

class _ModuleRailState extends State<_ModuleRail> {
  final Set<String> _open = {};

  @override
  void initState() {
    super.initState();
    _open.add(widget.current);
  }

  @override
  void didUpdateWidget(covariant _ModuleRail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.current != widget.current) {
      _open
        ..clear()
        ..add(widget.current);
    }
  }

  void _onHeader(ZoomModule module) {
    final pages = module.itemsFor(widget.access);
    if (!widget.expanded || pages.length <= 1) {
      widget.onOpen(module);
      return;
    }
    setState(() {
      if (_open.contains(module.id)) {
        _open.remove(module.id);
      } else {
        _open
          ..clear()
          ..add(module.id);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      key: const Key('module-rail'),
      width: widget.expanded ? 248 : 60,
      color: Colors.white,
      child: Column(
        children: [
          Expanded(
            child: ListView(
              padding: const EdgeInsets.symmetric(vertical: 8),
              children: [
                for (final module in widget.modules)
                  _RailItem(
                    module: module,
                    access: widget.access,
                    selected: module.id == widget.current,
                    expanded: widget.expanded,
                    opened: _open.contains(module.id),
                    currentItem: widget.currentItem,
                    canCreate: widget.canCreate,
                    onTap: () => _onHeader(module),
                    onOpenItem: widget.onOpenItem,
                    onCreate: widget.onCreate,
                  ),
              ],
            ),
          ),
          const Divider(height: 1),
          IconButton(
            key: const Key('rail-toggle'),
            tooltip: widget.expanded ? 'Collapse menu' : 'Expand menu',
            onPressed: widget.onToggle,
            icon: Icon(
              widget.expanded ? Icons.chevron_left : Icons.chevron_right,
            ),
          ),
        ],
      ),
    );
  }
}

class _RailItem extends StatelessWidget {
  const _RailItem({
    required this.module,
    required this.access,
    required this.selected,
    required this.expanded,
    required this.opened,
    required this.currentItem,
    required this.canCreate,
    required this.onTap,
    required this.onOpenItem,
    required this.onCreate,
  });

  final ZoomModule module;
  final ZoomAccess access;
  final bool selected;
  final bool expanded;
  final bool opened;
  final String currentItem;
  final bool canCreate;
  final VoidCallback onTap;
  final ValueChanged<String> onOpenItem;
  final ValueChanged<String> onCreate;

  @override
  Widget build(BuildContext context) {
    final pages = module.itemsFor(access);
    final nested = expanded && pages.length > 1;
    final showPages = nested && opened;
    final color = selected ? zoomDarkBlue : ZoomColors.muted;
    final item = InkWell(
      key: Key('rail-${module.id}'),
      onTap: onTap,
      borderRadius: BorderRadius.circular(6),
      child: Container(
        height: 40,
        margin: const EdgeInsets.symmetric(horizontal: 8, vertical: 1),
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          color: selected && !showPages ? ZoomColors.selectedRow : null,
          borderRadius: BorderRadius.circular(6),
        ),
        child: Row(
          children: [
            Icon(module.icon, size: 20, color: color),
            if (expanded) ...[
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  module.label,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: selected ? zoomDarkBlue : ZoomColors.ink,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  ),
                ),
              ),
              if (nested)
                Icon(
                  opened ? Icons.expand_less : Icons.expand_more,
                  size: 18,
                  color: selected ? zoomDarkBlue : ZoomColors.muted,
                ),
            ],
          ],
        ),
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          selected: selected,
          button: true,
          label: module.label,
          child: expanded ? item : Tooltip(message: module.label, child: item),
        ),
        if (showPages)
          _PageList(
            items: pages,
            currentItem: currentItem,
            canCreate: canCreate,
            onOpen: onOpenItem,
            onCreate: onCreate,
          ),
      ],
    );
  }
}

/// Pages of one side-panel module, listed under that module.
class _PageList extends StatelessWidget {
  const _PageList({
    required this.items,
    required this.currentItem,
    required this.canCreate,
    required this.onOpen,
    required this.onCreate,
  });

  final List<ZoomMenuItem> items;
  final String currentItem;
  final bool canCreate;
  final ValueChanged<String> onOpen;
  final ValueChanged<String> onCreate;

  @override
  Widget build(BuildContext context) {
    final rows = <Widget>[];
    String? group;
    for (final item in items) {
      if (item.group != null && item.group != group) {
        group = item.group;
        rows.add(
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 10, 8, 2),
            child: Text(
              group!.toUpperCase(),
              style: const TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w700,
                letterSpacing: 0.4,
                color: ZoomColors.muted,
              ),
            ),
          ),
        );
      }
      if (item.group == null) {
        group = null;
      }
      final active = item.id == currentItem;
      rows.add(
        Padding(
          padding: const EdgeInsets.fromLTRB(28, 1, 8, 1),
          child: Material(
            color: active ? ZoomColors.selectedRow : Colors.transparent,
            borderRadius: BorderRadius.circular(6),
            child: InkWell(
              key: Key('menu-${item.id}'),
              onTap: () => onOpen(item.id),
              borderRadius: BorderRadius.circular(6),
              child: SizedBox(
                height: 34,
                child: Row(
                  children: [
                    Container(
                      width: 3,
                      height: 16,
                      margin: const EdgeInsets.only(left: 6),
                      decoration: BoxDecoration(
                        color: active ? zoomDarkBlue : Colors.transparent,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        item.label,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: active
                              ? FontWeight.w700
                              : FontWeight.w500,
                          color: active ? zoomDarkBlue : ZoomColors.body,
                        ),
                      ),
                    ),
                    if (item.creates && canCreate)
                      IconButton(
                        key: Key('menu-create-${item.id}'),
                        tooltip: 'New ${item.label}',
                        visualDensity: VisualDensity.compact,
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(
                          minWidth: 28,
                          minHeight: 28,
                        ),
                        onPressed: () => onCreate(item.id),
                        icon: const Icon(Icons.add, size: 16),
                        color: ZoomColors.muted,
                      )
                    else
                      const SizedBox(width: 8),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: rows,
      ),
    );
  }
}
class _CompanySelector extends StatelessWidget {
  const _CompanySelector({
    required this.company,
    required this.companies,
    this.onCompany,
    this.onCompanyList,
  });

  final CompanyAccess company;
  final List<CompanyAccess> companies;
  final ValueChanged<CompanyAccess>? onCompany;
  final VoidCallback? onCompanyList;

  @override
  Widget build(BuildContext context) {
    final others = [
      for (final other in companies)
        if (other.id != company.id) other,
    ];
    return PopupMenuButton<String>(
      key: const Key('company-selector'),
      tooltip: 'Company',
      enabled: others.isNotEmpty || onCompanyList != null,
      onSelected: (value) {
        if (value == '_list') {
          onCompanyList?.call();
          return;
        }
        for (final other in others) {
          if (other.id == value) {
            onCompany?.call(other);
          }
        }
      },
      itemBuilder: (context) => [
        CheckedPopupMenuItem(
          value: company.id,
          checked: true,
          enabled: false,
          child: Text(company.name),
        ),
        for (final other in others)
          PopupMenuItem(
            key: Key('company-option-${other.id}'),
            value: other.id,
            enabled: onCompany != null,
            child: Text(other.name),
          ),
        if (onCompanyList != null) ...[
          const PopupMenuDivider(),
          const PopupMenuItem(
            key: Key('company-list'),
            value: '_list',
            child: Text('Company list'),
          ),
        ],
      ],
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(
              Icons.apartment_outlined,
              size: 18,
              color: ZoomColors.shellText,
            ),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                company.name,
                key: const Key('company-name'),
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: ZoomColors.shellText,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            const Icon(Icons.arrow_drop_down, color: ZoomColors.shellText),
          ],
        ),
      ),
    );
  }
}

class _ScopeSelector extends StatelessWidget {
  const _ScopeSelector({
    required this.scope,
    required this.options,
    this.onScope,
    this.light = false,
  });

  final WorkScope scope;
  final List<WorkScope> options;
  final ValueChanged<WorkScope>? onScope;
  final bool light;

  @override
  Widget build(BuildContext context) {
    final color = light ? ZoomColors.ink : ZoomColors.shellText;
    return PopupMenuButton<String>(
      key: const Key('vertical-selector'),
      tooltip: 'Business vertical',
      enabled: options.length > 1 && onScope != null,
      onSelected: (value) {
        final choice = options.where((option) => option.key == value);
        if (choice.isNotEmpty) {
          onScope?.call(choice.first);
        }
      },
      itemBuilder: (context) => [
        for (final option in options)
          CheckedPopupMenuItem(
            key: Key('vertical-option-${option.key}'),
            value: option.key,
            checked: option.key == scope.key,
            child: Text(option.label),
          ),
      ],
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          border: Border.all(color: color.withValues(alpha: 0.5)),
          borderRadius: BorderRadius.circular(4),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: Text(
                scope.label,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: color, fontSize: 12),
              ),
            ),
            Icon(Icons.arrow_drop_down, size: 16, color: color),
          ],
        ),
      ),
    );
  }
}

class _UserMenu extends StatelessWidget {
  const _UserMenu({
    required this.username,
    required this.compact,
    required this.onSignOut,
    this.onAuthenticator,
    this.onConnection,
  });

  final String username;
  final bool compact;
  final VoidCallback onSignOut;
  final VoidCallback? onAuthenticator;
  final VoidCallback? onConnection;

  @override
  Widget build(BuildContext context) {
    final name = username.isEmpty ? 'Account' : username;
    return PopupMenuButton<String>(
      key: const Key('user-menu'),
      tooltip: 'Account',
      onSelected: (value) {
        switch (value) {
          case 'authenticator':
            onAuthenticator?.call();
          case 'connection':
            onConnection?.call();
          case 'sign-out':
            onSignOut();
        }
      },
      itemBuilder: (context) => [
        PopupMenuItem(enabled: false, child: Text(name)),
        const PopupMenuDivider(),
        if (onAuthenticator != null)
          const PopupMenuItem(
            value: 'authenticator',
            child: Text('Authenticator'),
          ),
        if (onConnection != null)
          const PopupMenuItem(
            value: 'connection',
            child: Text('About and connection'),
          ),
        const PopupMenuItem(
          key: Key('sign-out'),
          value: 'sign-out',
          child: Text('Sign out'),
        ),
      ],
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircleAvatar(
              radius: 13,
              backgroundColor: zoomLightBlue,
              child: Text(
                name.substring(0, 1).toUpperCase(),
                style: const TextStyle(color: Colors.white, fontSize: 12),
              ),
            ),
            if (!compact) ...[
              const SizedBox(width: 6),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 140),
                child: Text(
                  name,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: ZoomColors.shellText),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
