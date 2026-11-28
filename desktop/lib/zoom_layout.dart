import 'package:flutter/material.dart';

/// Width classes for the shared Flutter interface.
/// Wide is a desktop workspace, tablet keeps the side rail, and phone uses a drawer.
enum ZoomWindow { wide, tablet, phone }

ZoomWindow zoomWindowOf(BuildContext context) {
  final width = MediaQuery.sizeOf(context).width;
  if (width >= 1100) {
    return ZoomWindow.wide;
  }
  if (width >= 760) {
    return ZoomWindow.tablet;
  }
  return ZoomWindow.phone;
}

bool zoomPhone(BuildContext context) =>
    zoomWindowOf(context) == ZoomWindow.phone;

double zoomPagePadding(BuildContext context) {
  return zoomWindowOf(context) == ZoomWindow.wide ? 24 : 12;
}

/// Puts fields in a row on a wide or tablet window and stacks them on a phone.
class ZoomFields extends StatelessWidget {
  const ZoomFields({required this.children, this.spacing = 8, super.key});

  final List<Widget> children;
  final double spacing;

  @override
  Widget build(BuildContext context) {
    if (zoomPhone(context)) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var index = 0; index < children.length; index += 1) ...[
            if (index > 0) SizedBox(height: spacing),
            children[index],
          ],
        ],
      );
    }
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        for (var index = 0; index < children.length; index += 1) ...[
          if (index > 0) SizedBox(width: spacing),
          Expanded(child: children[index]),
        ],
      ],
    );
  }
}
