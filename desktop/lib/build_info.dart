/// Set by scripts\Build-Web.ps1 and scripts\Build-Windows.ps1. Empty for
/// `flutter run`, which compiles whatever is in the folder at that moment.
const clientBuild = String.fromEnvironment('ZOOM_CLIENT_BUILD');
const clientBuiltAt = String.fromEnvironment('ZOOM_CLIENT_BUILT_AT');
