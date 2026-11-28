import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart';

import 'document_images.dart';
import 'file_drop.dart';
import 'invoice_stamps.dart';
import 'ledger_api.dart';
import 'local_files.dart';
import 'verticals.dart';
import 'zoom_design.dart';

String markContentType(String name) {
  final lower = name.toLowerCase();
  if (lower.endsWith('.png')) {
    return 'image/png';
  }
  if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) {
    return 'image/jpeg';
  }
  return 'application/octet-stream';
}

class DocumentMarksPanel extends StatefulWidget {
  const DocumentMarksPanel({
    required this.ledger,
    required this.token,
    required this.companyId,
    required this.canManage,
    this.pickImage = pickStampImage,
    super.key,
  });

  final LedgerApi ledger;
  final String token;
  final String companyId;
  final bool canManage;
  final Future<PickedLocalFile?> Function() pickImage;

  @override
  State<DocumentMarksPanel> createState() => _DocumentMarksPanelState();
}

class _DocumentMarksPanelState extends State<DocumentMarksPanel> {
  final _name = TextEditingController();
  var _kind = 'stamp';
  var _busy = false;
  String? _error;
  String _logoKey = 'group';
  String? _defaultStamp;
  String? _defaultSignature;
  List<Map<String, dynamic>> _marks = const [];
  final _previews = <String, Uint8List>{};

  bool get _canManage => widget.canManage;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final marks = await widget.ledger.documentMarks(
        widget.token,
        widget.companyId,
        includeArchived: true,
      );
      final appearance = await widget.ledger.documentAppearance(
        widget.token,
        widget.companyId,
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _marks = marks;
        _logoKey = '${appearance['logo_key'] ?? 'group'}';
        _defaultStamp = appearance['default_stamp_mark_id'] as String?;
        _defaultSignature = appearance['default_signature_mark_id'] as String?;
        _busy = false;
      });
      await _loadPreviews(marks);
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = error.message;
      });
    }
  }

  Future<void> _loadPreviews(List<Map<String, dynamic>> marks) async {
    for (final mark in marks) {
      final version = mark['current_version_id'];
      if (version is! String || _previews.containsKey(version)) {
        continue;
      }
      try {
        final bytes = await widget.ledger.documentMarkBytes(
          widget.token,
          widget.companyId,
          version,
        );
        if (!mounted) {
          return;
        }
        setState(() => _previews[version] = Uint8List.fromList(bytes));
      } on LedgerException {
        // The row still shows the name when the image cannot be previewed.
      }
    }
  }

  Future<void> _add() async {
    final file = await widget.pickImage();
    if (file == null || !mounted) {
      return;
    }
    await _saveNew(file);
  }

  Future<void> _saveNew(PickedLocalFile file) async {
    final name = _name.text.trim();
    if (name.isEmpty) {
      setState(() => _error = 'Enter a name before uploading the image.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final mark = await widget.ledger.createDocumentMark(
        widget.token,
        widget.companyId,
        kind: _kind,
        name: name,
        fileName: file.name,
        bytes: file.bytes,
        contentType: markContentType(file.name),
      );
      if (!mounted) {
        return;
      }
      _name.clear();
      setState(() {
        _marks = [..._marks.where((row) => row['id'] != mark['id']), mark];
        _busy = false;
      });
      await _loadPreviews([mark]);
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = error.message;
      });
    }
  }

  Future<void> _rename(Map<String, dynamic> mark) async {
    final controller = TextEditingController(text: '${mark['name'] ?? ''}');
    final name = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Rename image'),
        content: TextField(
          controller: controller,
          decoration: const InputDecoration(labelText: 'Name'),
          autofocus: true,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text.trim()),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (name == null || name.isEmpty || !mounted) {
      return;
    }
    await _replaceRow(
      () => widget.ledger.renameDocumentMark(
        widget.token,
        widget.companyId,
        '${mark['id']}',
        name,
      ),
    );
  }

  Future<void> _replace(Map<String, dynamic> mark) async {
    final file = await widget.pickImage();
    if (file == null || !mounted) {
      return;
    }
    await _replaceWith(mark, file);
  }

  Future<void> _replaceWith(Map<String, dynamic> mark, PickedLocalFile file) {
    return _replaceRow(
      () => widget.ledger.replaceDocumentMark(
        widget.token,
        widget.companyId,
        '${mark['id']}',
        fileName: file.name,
        bytes: file.bytes,
        contentType: markContentType(file.name),
      ),
    );
  }

  Future<void> _archive(Map<String, dynamic> mark) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Archive image'),
        content: Text(
          'Archive ${mark['name']}? Documents that already use it keep that image.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Archive'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) {
      return;
    }
    await _replaceRow(
      () => widget.ledger.archiveDocumentMark(
        widget.token,
        widget.companyId,
        '${mark['id']}',
      ),
    );
  }

  Future<void> _replaceRow(
    Future<Map<String, dynamic>> Function() action,
  ) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final mark = await action();
      if (!mounted) {
        return;
      }
      setState(() {
        _marks = [
          for (final row in _marks)
            if (row['id'] == mark['id']) mark else row,
        ];
        if (mark['archived'] == true) {
          if (_defaultStamp == mark['id']) {
            _defaultStamp = null;
          }
          if (_defaultSignature == mark['id']) {
            _defaultSignature = null;
          }
        }
        _busy = false;
      });
      await _loadPreviews([mark]);
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = error.message;
      });
    }
  }

  Future<void> _saveDefaults() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final saved = await widget.ledger.saveDocumentAppearance(
        widget.token,
        widget.companyId,
        logoKey: _logoKey,
        defaultStampMarkId: _defaultStamp,
        defaultSignatureMarkId: _defaultSignature,
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _logoKey = '${saved['logo_key'] ?? _logoKey}';
        _defaultStamp = saved['default_stamp_mark_id'] as String?;
        _defaultSignature = saved['default_signature_mark_id'] as String?;
        _busy = false;
      });
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = error.message;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final activeStamps = _active('stamp');
    final activeSignatures = _active('signature');
    return ZoomFormCard(
      title: 'Stamps, signatures, and logo',
      children: [
        const Text(
          'These are images printed on invoices and other documents. They are not digital signatures. A saved document keeps the image it was given, even if you replace it later.',
          style: ZoomType.body,
        ),
        if (_error != null)
          Text(_error!, style: const TextStyle(color: Color(0xFF8C3A3A))),
        if (_canManage) ...[
          TextField(
            key: const Key('mark-name'),
            controller: _name,
            enabled: !_busy,
            decoration: const InputDecoration(
              labelText: 'Image name',
              hintText: 'Company Stamp',
            ),
          ),
          DropdownButtonFormField<String>(
            key: ValueKey('mark-kind-$_kind'),
            initialValue: _kind,
            decoration: const InputDecoration(labelText: 'Image'),
            items: const [
              DropdownMenuItem(value: 'stamp', child: Text('Stamp')),
              DropdownMenuItem(value: 'signature', child: Text('Signature')),
            ],
            onChanged: _busy
                ? null
                : (value) {
                    if (value != null) {
                      setState(() => _kind = value);
                    }
                  },
          ),
          ZoomFileDrop(
            enabled: !_busy,
            detail: 'PNG or JPEG',
            extensions: const ['png', 'jpg', 'jpeg'],
            onRejected: (message) => setState(() => _error = message),
            onFiles: (files) => _saveNew(files.first),
            child: ZoomPrimaryButton(
              label: 'Add image',
              onPressed: _busy ? null : _add,
            ),
          ),
        ],
        if (_marks.isEmpty)
          const Text('No stamps or signatures yet.')
        else
          for (final mark in _marks) _markRow(mark),
        const Text('Defaults for new documents', style: ZoomType.sectionTitle),
        DropdownButtonFormField<String>(
          key: ValueKey('logo-$_logoKey'),
          initialValue: tradingVerticals.any((item) => item.id == _logoKey)
              ? _logoKey
              : 'group',
          isExpanded: true,
          decoration: const InputDecoration(labelText: 'Company logo'),
          items: [
            for (final vertical in tradingVerticals)
              DropdownMenuItem(value: vertical.id, child: Text(vertical.name)),
          ],
          onChanged: !_canManage || _busy
              ? null
              : (value) {
                  if (value != null) {
                    setState(() => _logoKey = value);
                  }
                },
        ),
        SizedBox(height: 36, child: SvgLogo(asset: logoAssetForKey(_logoKey))),
        _defaultMenu(
          'Default stamp',
          _defaultStamp,
          activeStamps,
          (value) => _defaultStamp = value,
        ),
        _defaultMenu(
          'Default signature',
          _defaultSignature,
          activeSignatures,
          (value) => _defaultSignature = value,
        ),
        if (_canManage)
          Align(
            alignment: Alignment.centerLeft,
            child: ZoomPrimaryButton(
              label: 'Save defaults',
              onPressed: _busy ? null : _saveDefaults,
            ),
          ),
      ],
    );
  }

  List<Map<String, dynamic>> _active(String kind) {
    return [
      for (final mark in _marks)
        if (mark['kind'] == kind && mark['archived'] != true) mark,
    ];
  }

  Widget _defaultMenu(
    String label,
    String? value,
    List<Map<String, dynamic>> marks,
    void Function(String? value) assign,
  ) {
    final selected = marks.any((mark) => mark['id'] == value) ? value : null;
    return DropdownButtonFormField<String?>(
      key: ValueKey('$label-$selected'),
      initialValue: selected,
      isExpanded: true,
      decoration: InputDecoration(labelText: label),
      items: [
        const DropdownMenuItem(value: null, child: Text('None')),
        for (final mark in marks)
          DropdownMenuItem(
            value: mark['id'] as String?,
            child: Text('${mark['name']}'),
          ),
      ],
      onChanged: !_canManage || _busy
          ? null
          : (next) => setState(() => assign(next)),
    );
  }

  Widget _markRow(Map<String, dynamic> mark) {
    final archived = mark['archived'] == true;
    final version = mark['current_version_id'];
    final preview = version is String ? _previews[version] : null;
    return ZoomFileDrop(
      enabled: _canManage && !archived && !_busy,
      compact: true,
      extensions: const ['png', 'jpg', 'jpeg'],
      onRejected: (message) => setState(() => _error = message),
      onFiles: (files) => _replaceWith(mark, files.first),
      child: Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            SizedBox(
              width: 88,
              height: 56,
              child: preview == null
                  ? const SizedBox.shrink()
                  : Image.memory(
                      preview,
                      fit: BoxFit.contain,
                      gaplessPlayback: true,
                    ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                archived ? '${mark['name']} (archived)' : '${mark['name']}',
              ),
            ),
            if (_canManage && !archived) ...[
              TextButton(
                onPressed: _busy ? null : () => _rename(mark),
                child: const Text('Rename'),
              ),
              TextButton(
                onPressed: _busy ? null : () => _replace(mark),
                child: const Text('Replace'),
              ),
              TextButton(
                onPressed: _busy ? null : () => _archive(mark),
                child: const Text('Archive'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class SvgLogo extends StatelessWidget {
  const SvgLogo({required this.asset, this.height = 36, super.key});

  final String asset;
  final double height;

  @override
  Widget build(BuildContext context) {
    if (!knownLogoAssets.contains(asset)) {
      return const Text(
        'The official Zoom Group of Companies logo is missing: assets/logos/logo-zoom-group-of-companies.svg',
      );
    }
    return Align(
      alignment: Alignment.centerLeft,
      child: SvgPicture.asset(
        asset,
        height: height,
        fit: BoxFit.contain,
        alignment: Alignment.centerLeft,
      ),
    );
  }
}

class DocumentMarkSelectors extends StatefulWidget {
  const DocumentMarkSelectors({
    required this.ledger,
    required this.token,
    required this.companyId,
    required this.sourceKind,
    required this.onChanged,
    this.sourceId,
    this.enabled = true,
    this.applyDefaults = false,
    this.builtinStampId = 'template',
    this.alignEnd = false,
    this.showPreview = true,
    super.key,
  });

  final LedgerApi ledger;
  final String token;
  final String companyId;
  final String sourceKind;
  final String? sourceId;
  final bool enabled;
  final bool applyDefaults;
  final String builtinStampId;
  final bool alignEnd;
  final bool showPreview;
  final void Function(DocumentMarkSelection selection) onChanged;

  @override
  State<DocumentMarkSelectors> createState() => _DocumentMarkSelectorsState();
}

class DocumentMarkSelection {
  const DocumentMarkSelection({
    required this.recorded,
    required this.usingLegacy,
    this.stampVersionId,
    this.signatureVersionId,
    this.stampBytes,
    this.signatureBytes,
  });

  final bool recorded;
  final bool usingLegacy;
  final String? stampVersionId;
  final String? signatureVersionId;
  final Uint8List? stampBytes;
  final Uint8List? signatureBytes;
}

class _DocumentMarkSelectorsState extends State<DocumentMarkSelectors> {
  List<Map<String, dynamic>> _marks = const [];
  String? _stampVersion;
  String? _signatureVersion;
  var _usingLegacy = true;
  var _recorded = false;
  var _loading = true;
  String? _error;
  final _bytes = <String, Uint8List>{};
  String? _pinnedStampName;
  String? _pinnedSignatureName;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(DocumentMarkSelectors oldWidget) {
    super.didUpdateWidget(oldWidget);
    final next = 'builtin:${widget.builtinStampId}';
    if (oldWidget.builtinStampId != widget.builtinStampId &&
        _stampVersion != null &&
        _stampVersion!.startsWith('builtin:')) {
      setState(() => _stampVersion = next);
      _ensureBytes(next);
    }
  }

  Future<void> _load() async {
    try {
      final marks = await widget.ledger.documentMarks(
        widget.token,
        widget.companyId,
      );
      Map<String, dynamic>? use;
      if (widget.sourceId != null) {
        use = await widget.ledger.documentMarkUse(
          widget.token,
          widget.companyId,
          widget.sourceKind,
          widget.sourceId!,
        );
      }
      Map<String, dynamic>? appearance;
      if (widget.applyDefaults && use?['recorded'] != true) {
        appearance = await widget.ledger.documentAppearance(
          widget.token,
          widget.companyId,
        );
      }
      if (!mounted) {
        return;
      }
      final recorded = use?['recorded'] == true;
      var stamp = use?['stamp_version_id'] as String?;
      var signature = use?['signature_version_id'] as String?;
      if (!recorded && widget.applyDefaults) {
        stamp ??= _currentVersion(marks, appearance?['default_stamp_mark_id']);
        signature ??= _currentVersion(
          marks,
          appearance?['default_signature_mark_id'],
        );
      }
      if (!recorded) {
        stamp ??= 'builtin:${widget.builtinStampId}';
        signature ??= 'builtin:signature';
      }
      setState(() {
        _marks = marks;
        _recorded = recorded;
        _usingLegacy = false;
        _stampVersion = stamp;
        _signatureVersion = signature;
        _pinnedStampName = use?['stamp_name'] as String?;
        _pinnedSignatureName = use?['signature_name'] as String?;
        _loading = false;
      });
      await _ensureBytes(stamp);
      await _ensureBytes(signature);
      _notify();
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _loading = false;
        _error = error.message;
      });
    }
  }

  String? _currentVersion(List<Map<String, dynamic>> marks, Object? markId) {
    for (final mark in marks) {
      if (mark['id'] == markId && mark['archived'] != true) {
        final version = mark['current_version_id'];
        return version is String ? version : null;
      }
    }
    return null;
  }

  Future<void> _ensureBytes(String? version) async {
    if (version == null || _bytes.containsKey(version)) {
      return;
    }
    if (version.startsWith('builtin:')) {
      final id = version.substring('builtin:'.length);
      final asset = id == 'signature'
          ? invoiceSignatureAsset
          : stampById(id).asset;
      final data = await rootBundle.load(asset);
      if (!mounted) {
        return;
      }
      setState(() => _bytes[version] = data.buffer.asUint8List());
      _notify();
      return;
    }
    try {
      final bytes = await widget.ledger.documentMarkBytes(
        widget.token,
        widget.companyId,
        version,
      );
      if (!mounted) {
        return;
      }
      setState(() => _bytes[version] = Uint8List.fromList(bytes));
      _notify();
    } on LedgerException {
      // The name remains selectable. Preview stays empty until the file loads.
    }
  }

  void _notify() {
    widget.onChanged(
      DocumentMarkSelection(
        recorded: _recorded,
        usingLegacy: _usingLegacy,
        stampVersionId: _usingLegacy ? null : _stampVersion,
        signatureVersionId: _usingLegacy ? null : _signatureVersion,
        stampBytes: _usingLegacy ? null : _bytes[_stampVersion],
        signatureBytes: _usingLegacy ? null : _bytes[_signatureVersion],
      ),
    );
  }

  Future<void> _addNew(bool stamp, [PickedLocalFile? dropped]) async {
    final controller = TextEditingController(
      text: stamp ? 'Company stamp' : 'Company signature',
    );
    final name = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(stamp ? 'Add stamp' : 'Add signature'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(labelText: 'Name'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text.trim()),
            child: Text(dropped == null ? 'Choose image' : 'Save'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (name == null || name.isEmpty || !mounted) {
      return;
    }
    final file = dropped ?? await pickStampImage();
    if (file == null || !mounted) {
      return;
    }
    setState(() => _error = null);
    try {
      final mark = await widget.ledger.createDocumentMark(
        widget.token,
        widget.companyId,
        kind: stamp ? 'stamp' : 'signature',
        name: name,
        fileName: file.name,
        bytes: file.bytes,
        contentType: markContentType(file.name),
      );
      final version = mark['current_version_id'];
      if (version is! String || !mounted) {
        return;
      }
      setState(() {
        _marks = [..._marks.where((row) => row['id'] != mark['id']), mark];
      });
      await _choose(stamp, version);
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() => _error = error.message);
    }
  }

  Future<void> _choose(bool stamp, String? version) async {
    setState(() {
      _usingLegacy = false;
      _recorded = true;
      if (stamp) {
        _stampVersion = version;
      } else {
        _signatureVersion = version;
      }
    });
    await _ensureBytes(version);
    _notify();
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const LinearProgressIndicator(minHeight: 2);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_error != null)
          Text(_error!, style: const TextStyle(color: Color(0xFF8C3A3A))),
        _markControl(
          'Stamp',
          true,
          _stampVersion,
          _pinnedStampName,
          'Add stamp',
        ),
        if (widget.showPreview) _preview(_bytes[_stampVersion], 'No stamp'),
        const SizedBox(height: 8),
        _markControl(
          'Signature',
          false,
          _signatureVersion,
          _pinnedSignatureName,
          'Add signature',
        ),
        if (widget.showPreview)
          _preview(_bytes[_signatureVersion], 'No signature'),
      ],
    );
  }

  Widget _markControl(
    String label,
    bool stamp,
    String? version,
    String? pinnedName,
    String addLabel,
  ) {
    final control = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _menu(label, stamp, version, pinnedName),
        const SizedBox(height: ZoomSpace.chip),
        ZoomFileDrop(
          enabled: widget.enabled,
          compact: true,
          extensions: const ['png', 'jpg', 'jpeg'],
          onRejected: (message) => setState(() => _error = message),
          onFiles: (files) => _addNew(stamp, files.first),
          child: Align(
            alignment: Alignment.centerLeft,
            widthFactor: 1,
            heightFactor: 1,
            child: TextButton(
              onPressed: widget.enabled ? () => _addNew(stamp) : null,
              child: Text(addLabel),
            ),
          ),
        ),
      ],
    );
    if (!widget.alignEnd) {
      return control;
    }
    return Align(
      alignment: Alignment.centerRight,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 280),
        child: control,
      ),
    );
  }

  Widget _menu(String label, bool stamp, String? version, String? pinnedName) {
    final kind = stamp ? 'stamp' : 'signature';
    final options = <DropdownMenuItem<String?>>[
      if (stamp)
        for (final builtIn in invoiceStamps)
          DropdownMenuItem(
            value: 'builtin:${builtIn.id}',
            child: Text(builtIn.label),
          )
      else
        const DropdownMenuItem(
          value: 'builtin:signature',
          child: Text('Existing signature'),
        ),
      for (final mark in _marks)
        if (mark['kind'] == kind && mark['current_version_id'] is String)
          DropdownMenuItem(
            value: mark['current_version_id'] as String,
            child: Text('${mark['name']}'),
          ),
      const DropdownMenuItem(value: null, child: Text('None')),
    ];
    final known = options.any((item) => item.value == version);
    if (version != null && !known) {
      options.add(
        DropdownMenuItem(
          value: version,
          child: Text(pinnedName ?? 'Saved on this document'),
        ),
      );
    }
    final selected =
        version != null && options.any((item) => item.value == version)
        ? version
        : null;
    return DropdownButtonFormField<String?>(
      key: ValueKey('$label-$selected-$_usingLegacy'),
      initialValue: _usingLegacy ? null : selected,
      isExpanded: true,
      decoration: InputDecoration(labelText: label),
      items: options,
      onChanged: !widget.enabled ? null : (value) => _choose(stamp, value),
    );
  }

  Widget _preview(Uint8List? bytes, String empty) {
    if (bytes == null) {
      return Text(empty, style: ZoomType.muted);
    }
    return Align(
      alignment: Alignment.centerLeft,
      child: Image.memory(
        bytes,
        height: 72,
        fit: BoxFit.contain,
        gaplessPlayback: true,
      ),
    );
  }
}
