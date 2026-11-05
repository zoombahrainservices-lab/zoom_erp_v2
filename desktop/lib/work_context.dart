import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import 'auth_api.dart';
import 'ledger_api.dart';

enum ScopeKind { company, vertical, unassigned }

/// What the workspace is limited to inside one company.
class WorkScope {
  const WorkScope.company() : kind = ScopeKind.company, vertical = null;

  const WorkScope.unassigned() : kind = ScopeKind.unassigned, vertical = null;

  const WorkScope.vertical(BusinessVertical this.vertical)
    : kind = ScopeKind.vertical;

  final ScopeKind kind;
  final BusinessVertical? vertical;

  String get key => switch (kind) {
    ScopeKind.company => 'company',
    ScopeKind.unassigned => 'unassigned',
    ScopeKind.vertical => vertical!.id,
  };

  String get label => switch (kind) {
    ScopeKind.company => 'Whole company',
    ScopeKind.unassigned => 'Unassigned records',
    ScopeKind.vertical =>
      '${vertical!.name} (${vertical!.code})${vertical!.active ? '' : ' - inactive'}',
  };

  bool get complete => kind == ScopeKind.company;

  ApiScope get api => switch (kind) {
    ScopeKind.company => const ApiScope(),
    ScopeKind.unassigned => const ApiScope(query: 'unassigned'),
    ScopeKind.vertical => ApiScope(
      query: vertical!.id,
      verticalId: vertical!.id,
    ),
  };

  String get readNote => switch (kind) {
    ScopeKind.company => 'Complete company books: every vertical and unassigned company-level records.',
    ScopeKind.unassigned => 'Unassigned company-level records only. These are not complete company statements.',
    ScopeKind.vertical =>
      'This vertical only. Reports here are not complete company statements.',
  };

  String get writeNote => kind == ScopeKind.vertical
      ? 'New records are saved to ${vertical!.name}.'
      : 'New records are saved as unassigned company-level records.';
}

/// Members with every vertical may also work on the whole company or on
/// unassigned records. Everyone else only sees their granted verticals.
List<WorkScope> scopeOptions(VerticalAccess access) {
  return [
    if (access.allVerticals) const WorkScope.company(),
    for (final vertical in access.verticals) WorkScope.vertical(vertical),
    if (access.allVerticals) const WorkScope.unassigned(),
  ];
}

/// A remembered choice is used only while it is still one of the options the
/// service currently grants.
WorkScope? pickScope(List<WorkScope> options, String? remembered) {
  if (options.isEmpty) {
    return null;
  }
  for (final option in options) {
    if (option.key == remembered) {
      return option;
    }
  }
  return options.firstWhere(
    (option) => option.kind != ScopeKind.vertical || option.vertical!.active,
    orElse: () => options.first,
  );
}

class ContextChoice {
  const ContextChoice({required this.companyId, required this.scopeKey});

  final String companyId;
  final String scopeKey;
}

/// The last company and vertical chosen by each user on this computer. It is
/// a preference only: it grants nothing and is checked against the service.
abstract class ContextPreferences {
  Future<ContextChoice?> read(String username);

  Future<void> write(String username, ContextChoice choice);
}

class MemoryContextPreferences implements ContextPreferences {
  final _choices = <String, ContextChoice>{};

  @override
  Future<ContextChoice?> read(String username) async => _choices[username];

  @override
  Future<void> write(String username, ContextChoice choice) async {
    _choices[username] = choice;
  }
}

class FileContextPreferences implements ContextPreferences {
  FileContextPreferences(this.file);

  factory FileContextPreferences.forCurrentUser() {
    final base = Platform.environment['APPDATA'] ?? Directory.systemTemp.path;
    return FileContextPreferences(
      File(
        '$base${Platform.pathSeparator}ZoomAccounting'
        '${Platform.pathSeparator}last-context.json',
      ),
    );
  }

  final File file;

  @override
  Future<ContextChoice?> read(String username) async {
    final entry = (await _all())[username];
    if (entry is Map<String, dynamic> &&
        entry['company_id'] is String &&
        entry['scope'] is String) {
      return ContextChoice(
        companyId: entry['company_id'] as String,
        scopeKey: entry['scope'] as String,
      );
    }
    return null;
  }

  @override
  Future<void> write(String username, ContextChoice choice) async {
    try {
      final all = await _all();
      all[username] = {
        'company_id': choice.companyId,
        'scope': choice.scopeKey,
      };
      await file.parent.create(recursive: true);
      await file.writeAsString(jsonEncode(all));
    } on FileSystemException {
      // The preference is optional; the next sign-in simply asks again.
    }
  }

  Future<Map<String, dynamic>> _all() async {
    try {
      final decoded = jsonDecode(await file.readAsString());
      return decoded is Map<String, dynamic> ? decoded : {};
    } on FileSystemException {
      return {};
    } on FormatException {
      return {};
    }
  }
}

/// Editors report when they hold unsaved input so a company or vertical
/// switch can warn before discarding it.
class UnsavedWork {
  final _editors = <Object>{};

  bool get any => _editors.isNotEmpty;

  void report(Object editor, bool editing) {
    if (editing) {
      _editors.add(editor);
    } else {
      _editors.remove(editor);
    }
  }

  void clear() => _editors.clear();
}

class UnsavedWorkScope extends InheritedWidget {
  const UnsavedWorkScope({required this.work, required super.child, super.key});

  final UnsavedWork work;

  static UnsavedWork? of(BuildContext context) {
    return context.getInheritedWidgetOfExactType<UnsavedWorkScope>()?.work;
  }

  @override
  bool updateShouldNotify(UnsavedWorkScope oldWidget) => false;
}

/// Asks before a company, vertical, or page change throws away an open editor.
/// Returns true when there is nothing unsaved or the user chooses to discard it.
Future<bool> confirmLeaveUnsaved(
  BuildContext context,
  UnsavedWork? work,
) async {
  if (work == null || !work.any) {
    return true;
  }
  final discard = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('Unsaved adjustment'),
      content: const Text(
        'This adjustment has entries that are not saved. Stay on this screen to keep them.',
      ),
      actions: [
        TextButton(
          key: const Key('keep-unsaved-work'),
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Stay'),
        ),
        TextButton(
          key: const Key('discard-unsaved-work'),
          onPressed: () => Navigator.pop(context, true),
          child: const Text('Discard'),
        ),
      ],
    ),
  );
  return discard == true;
}
