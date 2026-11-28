import 'local_files_types.dart';

class FileDropZone {
  FileDropZone({
    required this.bounds,
    required this.onHover,
    required this.onFiles,
    required this.onRejected,
  });

  bool enabled = true;
  bool multiple = false;
  Set<String> extensions = const {};
  void Function(List<String> names)? onRejectedNames;
  final ({double left, double top, double width, double height})? Function()
  bounds;
  final void Function(bool hovering) onHover;
  final void Function(List<PickedLocalFile> files) onFiles;
  final void Function(String message) onRejected;
  bool hovering = false;
}
