import 'package:flutter/widgets.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

import '../zoom_design.dart';

/// shadcn_ui 0.60 theme in Zoom's colours.
///
/// Screens keep the Odoo-style shell and the Zoom component layer.
/// Shadcn widgets on the design page and in new controls read this theme.
ShadThemeData zoomShadTheme() {
  return ShadThemeData(
    brightness: Brightness.light,
    radius: const BorderRadius.all(Radius.circular(8)),
    colorScheme: const ShadBlueColorScheme.light(
      foreground: ZoomColors.ink,
      cardForeground: ZoomColors.ink,
      popoverForeground: ZoomColors.ink,
      primary: ZoomColors.action,
      primaryForeground: Color(0xFFFFFFFF),
      ring: ZoomColors.action,
      selection: Color(0xFFD6F0FB),
      border: ZoomColors.line,
      input: ZoomColors.line,
    ),
  );
}
