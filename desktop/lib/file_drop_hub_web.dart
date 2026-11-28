import 'dart:js_interop';
import 'dart:typed_data';

import 'package:web/web.dart';

import 'file_drop_zone.dart';
import 'local_files_types.dart';

class FileDropHub {
  static final _zones = <FileDropZone>[];
  static var _installed = false;

  static void add(FileDropZone zone) {
    _zones.add(zone);
    if (_installed) {
      return;
    }
    _installed = true;
    document.addEventListener('dragover', _over.toJS);
    document.addEventListener('drop', _dropped.toJS);
    window.addEventListener('dragleave', _leftWindow.toJS);
  }

  static void remove(FileDropZone zone) {
    _zones.remove(zone);
  }

  static void _over(Event event) {
    event.preventDefault();
    final drag = event as DragEvent;
    final transfer = drag.dataTransfer;
    if (transfer != null) {
      transfer.dropEffect = 'copy';
    }
    final hit = _hit(drag.clientX.toDouble(), drag.clientY.toDouble());
    for (final zone in _zones) {
      final next = identical(zone, hit);
      if (zone.hovering == next) {
        continue;
      }
      zone.hovering = next;
      zone.onHover(next);
    }
  }

  static void _dropped(Event event) {
    event.preventDefault();
    final drag = event as DragEvent;
    final hit = _hit(drag.clientX.toDouble(), drag.clientY.toDouble());
    _clearHover();
    if (hit == null) {
      return;
    }
    final files = drag.dataTransfer?.files;
    if (files == null || files.length == 0) {
      return;
    }
    _read(hit, files);
  }

  static void _leftWindow(Event event) {
    final mouse = event as MouseEvent;
    if (mouse.relatedTarget != null) {
      return;
    }
    _clearHover();
  }

  static void _clearHover() {
    for (final zone in _zones) {
      if (!zone.hovering) {
        continue;
      }
      zone.hovering = false;
      zone.onHover(false);
    }
  }

  static FileDropZone? _hit(double x, double y) {
    FileDropZone? best;
    var bestArea = double.infinity;
    for (final zone in _zones) {
      if (!zone.enabled) {
        continue;
      }
      final bounds = zone.bounds();
      if (bounds == null || bounds.width <= 0 || bounds.height <= 0) {
        continue;
      }
      final inside =
          x >= bounds.left &&
          y >= bounds.top &&
          x <= bounds.left + bounds.width &&
          y <= bounds.top + bounds.height;
      if (!inside) {
        continue;
      }
      final area = bounds.width * bounds.height;
      if (area < bestArea) {
        best = zone;
        bestArea = area;
      }
    }
    return best;
  }

  static Future<void> _read(FileDropZone zone, FileList files) async {
    final accepted = <PickedLocalFile>[];
    final rejected = <String>[];
    final count = zone.multiple ? files.length : 1;
    for (var index = 0; index < count; index++) {
      final file = files.item(index);
      if (file == null) {
        continue;
      }
      final name = file.name.trim().isEmpty ? 'upload' : file.name.trim();
      final dot = name.lastIndexOf('.');
      final extension = dot < 0 ? '' : name.substring(dot + 1).toLowerCase();
      if (zone.extensions.isNotEmpty && !zone.extensions.contains(extension)) {
        rejected.add(name);
        continue;
      }
      try {
        final buffer = await file.arrayBuffer().toDart;
        accepted.add(
          PickedLocalFile(
            name: name,
            bytes: Uint8List.fromList(buffer.toDart.asUint8List()),
          ),
        );
      } catch (_) {
        rejected.add(name);
      }
    }
    if (accepted.isNotEmpty) {
      zone.onFiles(accepted);
    }
    if (rejected.isNotEmpty) {
      final names = zone.onRejectedNames;
      if (names != null) {
        names(rejected);
      } else {
        final allowed = zone.extensions.join(', ');
        zone.onRejected(
          allowed.isEmpty
              ? 'That file could not be read. Choose it again.'
              : 'Use a $allowed file.',
        );
      }
    }
  }
}
