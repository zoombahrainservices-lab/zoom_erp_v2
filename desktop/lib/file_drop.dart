import 'package:flutter/material.dart';

import 'file_drop_hub.dart';
import 'file_drop_zone.dart';
import 'local_files_types.dart';
import 'zoom_design.dart';

class ZoomFileDrop extends StatefulWidget {
  const ZoomFileDrop({
    required this.child,
    required this.onFiles,
    this.enabled = true,
    this.multiple = false,
    this.compact = false,
    this.dense = false,
    this.extensions = const [],
    this.detail,
    this.onRejected,
    this.onRejectedNames,
    super.key,
  });

  final Widget child;
  final ValueChanged<List<PickedLocalFile>> onFiles;
  final bool enabled;
  final bool multiple;
  final bool compact;
  final bool dense;
  final List<String> extensions;
  final String? detail;
  final ValueChanged<String>? onRejected;
  final ValueChanged<List<String>>? onRejectedNames;

  @override
  State<ZoomFileDrop> createState() => _ZoomFileDropState();
}

class _ZoomFileDropState extends State<ZoomFileDrop> {
  final _boxKey = GlobalKey();
  late final FileDropZone _zone;
  var _hover = false;

  @override
  void initState() {
    super.initState();
    _zone = FileDropZone(
      bounds: _bounds,
      onHover: (hovering) {
        if (mounted && _hover != hovering) {
          setState(() => _hover = hovering);
        }
      },
      onFiles: (files) {
        if (!mounted || !widget.enabled || files.isEmpty) {
          return;
        }
        widget.onFiles(files);
      },
      onRejected: (message) {
        if (!mounted || !widget.enabled) {
          return;
        }
        widget.onRejected?.call(message);
      },
    );
    _copy();
    FileDropHub.add(_zone);
  }

  @override
  void didUpdateWidget(ZoomFileDrop oldWidget) {
    super.didUpdateWidget(oldWidget);
    _copy();
  }

  @override
  void dispose() {
    FileDropHub.remove(_zone);
    super.dispose();
  }

  void _copy() {
    _zone.enabled = widget.enabled;
    _zone.multiple = widget.multiple;
    _zone.onRejectedNames = widget.onRejectedNames;
    _zone.extensions = {
      for (final extension in widget.extensions) extension.toLowerCase(),
    };
  }

  ({double left, double top, double width, double height})? _bounds() {
    final box = _boxKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.attached || !box.hasSize) {
      return null;
    }
    final origin = box.localToGlobal(Offset.zero);
    return (
      left: origin.dx,
      top: origin.dy,
      width: box.size.width,
      height: box.size.height,
    );
  }

  @override
  Widget build(BuildContext context) {
    final border = _hover ? ZoomColors.action : ZoomColors.line;
    final fill = _hover ? ZoomColors.infoSoft : ZoomColors.surface;
    if (widget.compact) {
      return CustomPaint(
        key: _boxKey,
        painter: _DropBoxPainter(color: border, fill: fill, radius: 8),
        child: Padding(
          padding: const EdgeInsets.all(ZoomSpace.chip),
          child: widget.child,
        ),
      );
    }
    final dense = widget.dense;
    return CustomPaint(
      key: _boxKey,
      painter: _DropBoxPainter(color: border, fill: fill, radius: dense ? 8 : 12),
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: dense ? 12 : ZoomSpace.page,
          vertical: dense ? 8 : ZoomSpace.section,
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              _hover ? Icons.file_download_outlined : Icons.cloud_upload_outlined,
              size: dense ? 22 : 36,
              color: _hover ? ZoomColors.action : ZoomColors.ink,
            ),
            SizedBox(height: dense ? 4 : ZoomSpace.button),
            Text(
              _hover
                  ? 'Release to upload'
                  : widget.multiple
                  ? 'Drag and drop files here'
                  : 'Drag and drop a file here',
              style: dense
                  ? ZoomType.body.copyWith(fontWeight: FontWeight.w700)
                  : ZoomType.sectionTitle,
              textAlign: TextAlign.center,
            ),
            if (widget.detail != null) ...[
              SizedBox(height: dense ? 4 : ZoomSpace.chip),
              Text(
                widget.detail!,
                style: ZoomType.muted,
                textAlign: TextAlign.center,
                maxLines: dense ? 2 : null,
                overflow: dense ? TextOverflow.ellipsis : null,
              ),
            ],
            SizedBox(height: dense ? 8 : ZoomSpace.field),
            widget.child,
          ],
        ),
      ),
    );
  }
}

class _DropBoxPainter extends CustomPainter {
  const _DropBoxPainter({
    required this.color,
    required this.fill,
    required this.radius,
  });

  final Color color;
  final Color fill;
  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final box = RRect.fromRectAndRadius(rect.deflate(1), Radius.circular(radius));
    canvas.drawRRect(box, Paint()..color = fill);
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5;
    final path = Path()..addRRect(box);
    for (final metric in path.computeMetrics()) {
      var start = 0.0;
      while (start < metric.length) {
        final end = start + 7;
        canvas.drawPath(metric.extractPath(start, end), paint);
        start += 12;
      }
    }
  }

  @override
  bool shouldRepaint(_DropBoxPainter oldDelegate) {
    return oldDelegate.color != color ||
        oldDelegate.fill != fill ||
        oldDelegate.radius != radius;
  }
}
