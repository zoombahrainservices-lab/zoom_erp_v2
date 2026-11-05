import 'context_preferences_io.dart'
    if (dart.library.html) 'context_preferences_web.dart';
import 'work_context.dart';

ContextPreferences localContextPreferences() => createContextPreferences();
