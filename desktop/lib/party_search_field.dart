import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'ledger_api.dart';
import 'party_form.dart';

/// Searchable customer or supplier field. Results come from the company
/// party search, filtered by role, and stay on that company's books.
class PartySearchField extends StatefulWidget {
  const PartySearchField({
    required this.ledger,
    required this.token,
    required this.companyId,
    required this.role,
    required this.label,
    required this.onSelected,
    this.selectedId,
    this.selectedParty,
    this.enabled = true,
    this.focusNode,
    this.allowEmpty = false,
    this.emptySelectionLabel,
    this.hintText,
    this.nameOnly = false,
    super.key,
  });

  final LedgerApi ledger;
  final String token;
  final String companyId;
  final String role;
  final String label;
  final String? selectedId;
  final Map<String, dynamic>? selectedParty;
  final ValueChanged<Map<String, dynamic>?> onSelected;
  final bool enabled;
  final FocusNode? focusNode;
  final bool allowEmpty;
  final String? emptySelectionLabel;
  final String? hintText;

  /// Invoice headings show the customer name without a party id or phone.
  final bool nameOnly;

  @override
  State<PartySearchField> createState() => _PartySearchFieldState();
}

class _PartySearchFieldState extends State<PartySearchField> {
  String _partySubtitle(Map<String, dynamic> party) {
    final detail = partySearchSubtitle(party);
    if (widget.role != 'all') {
      return detail;
    }
    final roles = [
      if (party['is_customer'] == true) 'Customer',
      if (party['is_supplier'] == true) 'Supplier',
    ].join(' and ');
    if (roles.isEmpty) {
      return detail;
    }
    return detail.isEmpty ? roles : '$roles · $detail';
  }

  String _label(Map<String, dynamic> party) {
    if (widget.nameOnly) {
      return invoiceCustomerHeading('${party['name'] ?? ''}');
    }
    return partySelectorLabel(party);
  }

  late final TextEditingController _text = TextEditingController();
  late final FocusNode _focus = widget.focusNode ?? FocusNode();
  KeyEventResult Function(FocusNode, KeyEvent)? _previousKey;
  Timer? _debounce;
  Timer? _closeTimer;
  var _request = 0;
  var _open = false;
  var _loading = false;
  var _highlight = -1;
  String? _error;
  String? _nextCursor;
  var _total = 0;
  var _query = '';
  List<Map<String, dynamic>> _rows = const [];
  Map<String, dynamic>? _selected;

  bool get _ownsNode => widget.focusNode == null;

  @override
  void initState() {
    super.initState();
    _previousKey = _focus.onKeyEvent;
    _focus.onKeyEvent = _onKey;
    _focus.addListener(_onFocus);
    _applySelected(widget.selectedId, widget.selectedParty, notify: false);
  }

  @override
  void didUpdateWidget(PartySearchField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.selectedId != _selected?['id'] ||
        (widget.selectedParty != null &&
            widget.selectedParty?['id'] == widget.selectedId &&
            widget.selectedParty?['name'] != _selected?['name'])) {
      _applySelected(widget.selectedId, widget.selectedParty, notify: false);
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _closeTimer?.cancel();
    _focus.removeListener(_onFocus);
    _focus.onKeyEvent = _previousKey;
    if (_ownsNode) {
      _focus.dispose();
    }
    _text.dispose();
    super.dispose();
  }

  void _applySelected(
    String? id,
    Map<String, dynamic>? party, {
    required bool notify,
  }) {
    if (id == null || id.isEmpty) {
      _selected = null;
      if (!_open) {
        _text.text = '';
      }
      return;
    }
    if (party != null && party['id'] == id) {
      _selected = party;
      if (!_open) {
        _text.text = _label(party);
      }
      if (notify) {
        widget.onSelected(party);
      }
      return;
    }
    _loadSelected(id);
  }

  Future<void> _loadSelected(String id) async {
    final request = ++_request;
    try {
      final party = await widget.ledger.organization(
        widget.token,
        widget.companyId,
        id,
      );
      if (!mounted || request != _request || widget.selectedId != id) {
        return;
      }
      setState(() {
        _selected = party;
        if (!_open) {
          _text.text = _label(party);
        }
      });
    } on LedgerException {
      if (!mounted || request != _request) {
        return;
      }
      setState(() {
        _selected = {'id': id, 'name': widget.label};
        if (!_open) {
          _text.text = widget.label;
        }
      });
    }
  }

  void _onFocus() {
    if (_focus.hasFocus) {
      _closeTimer?.cancel();
      setState(() => _open = true);
      final showingSelection =
          _selected != null && _text.text == _label(_selected!);
      _text.selection = TextSelection(
        baseOffset: 0,
        extentOffset: _text.text.length,
      );
      if (showingSelection) {
        _search('');
        return;
      }
      _schedule(immediate: _rows.isEmpty);
      return;
    }
    _closeTimer?.cancel();
    _closeTimer = Timer(const Duration(milliseconds: 200), () {
      if (!mounted || _focus.hasFocus) {
        return;
      }
      setState(() {
        _open = false;
        _text.text = _selected == null ? '' : _label(_selected!);
      });
    });
  }

  void _schedule({required bool immediate}) {
    _debounce?.cancel();
    if (immediate) {
      _search(_text.text);
      return;
    }
    _debounce = Timer(const Duration(milliseconds: 300), () {
      _search(_text.text);
    });
  }

  Future<void> _search(String query, {String? cursor}) async {
    final request = ++_request;
    final append = cursor != null;
    setState(() {
      _loading = !append;
      _error = null;
      _query = query.trim();
      if (!append) {
        _highlight = -1;
      }
    });
    try {
      final page = await widget.ledger.organizationPage(
        widget.token,
        widget.companyId,
        query: query.trim(),
        role: widget.role,
        cursor: cursor,
        limit: 20,
      );
      if (!mounted || request != _request) {
        return;
      }
      setState(() {
        _loading = false;
        _rows = append ? [..._rows, ...page.organizations] : page.organizations;
        _nextCursor = page.nextCursor;
        _total = page.total;
      });
    } on LedgerException catch (error) {
      if (!mounted || request != _request) {
        return;
      }
      setState(() {
        _loading = false;
        _error = error.message;
        if (!append) {
          _rows = const [];
          _nextCursor = null;
          _total = 0;
        }
      });
    }
  }

  void _choose(Map<String, dynamic>? party) {
    _debounce?.cancel();
    setState(() {
      _selected = party;
      _open = false;
      _text.text = party == null ? '' : _label(party);
    });
    _focus.unfocus();
    widget.onSelected(party);
  }

  void _clear() {
    _debounce?.cancel();
    _text.clear();
    setState(() {
      _selected = null;
      _query = '';
      _open = true;
    });
    widget.onSelected(null);
    _focus.requestFocus();
    _search('');
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent || !_open) {
      return KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowDown) {
      setState(() {
        if (_rows.isEmpty) {
          return;
        }
        _highlight = (_highlight + 1).clamp(0, _rows.length - 1);
      });
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
      setState(() {
        if (_rows.isEmpty) {
          return;
        }
        _highlight = (_highlight - 1).clamp(0, _rows.length - 1);
      });
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.enter) {
      if (_highlight >= 0 && _highlight < _rows.length) {
        _choose(_rows[_highlight]);
      }
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.escape) {
      setState(() => _open = false);
      _focus.unfocus();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _openField() {
    if (!widget.enabled) {
      return;
    }
    setState(() => _open = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _focus.requestFocus();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final noun = switch (widget.role) {
      'supplier' => 'supplier',
      'all' => 'party',
      _ => 'customer',
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          key: Key('party-search-${widget.label.toLowerCase()}'),
          controller: _text,
          focusNode: _focus,
          enabled: widget.enabled,
          onTap: widget.enabled ? _openField : null,
          onChanged: (_) {
            setState(() => _open = true);
            _schedule(immediate: false);
          },
          decoration: InputDecoration(
            labelText: widget.label,
            hintText:
                widget.hintText ??
                widget.emptySelectionLabel ??
                (widget.allowEmpty ? 'Search ${noun}s' : 'Search $noun'),
            suffixIcon: _clearButton(),
          ),
        ),
        if (_open)
          Material(
            elevation: 2,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 280),
              child: _results(noun),
            ),
          ),
      ],
    );
  }

  Widget _clearButton() {
    return IconButton(
      key: Key('party-search-clear-${widget.label.toLowerCase()}'),
      tooltip: 'Clear search',
      onPressed: widget.enabled ? _clear : null,
      icon: const Icon(Icons.close),
    );
  }

  Widget _results(String noun) {
    if (_loading && _rows.isEmpty) {
      return const ListTile(
        dense: true,
        title: Text('Searching…'),
        leading: SizedBox(
          width: 18,
          height: 18,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      );
    }
    if (_error != null) {
      return ListTile(dense: true, title: Text(_error!));
    }
    if (_rows.isEmpty) {
      final message = _query.isEmpty
          ? (noun == 'party' ? 'No customers or suppliers yet.' : 'No ${noun}s yet.')
          : (noun == 'party'
                ? 'No matching customer or supplier.'
                : 'No matching $noun.');
      return ListTile(dense: true, title: Text(message));
    }
    return ListView(
      shrinkWrap: true,
      children: [
        for (var index = 0; index < _rows.length; index++)
          ListTile(
            key: Key('party-option-${_rows[index]['id']}'),
            dense: true,
            selected:
                index == _highlight || _rows[index]['id'] == _selected?['id'],
            title: Text(
              '${_rows[index]['name'] ?? ''}',
              overflow: TextOverflow.ellipsis,
            ),
            subtitle: _partySubtitle(_rows[index]).isEmpty
                ? null
                : Text(
                    _partySubtitle(_rows[index]),
                    overflow: TextOverflow.ellipsis,
                  ),
            onTap: () => _choose(_rows[index]),
          ),
        if (_nextCursor != null)
          ListTile(
            key: const Key('party-search-more'),
            dense: true,
            title: Text(_loading ? 'Searching…' : 'Show more of $_total'),
            onTap: _loading ? null : () => _search(_query, cursor: _nextCursor),
          ),
      ],
    );
  }
}
