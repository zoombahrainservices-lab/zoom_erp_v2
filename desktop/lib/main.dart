import 'package:flutter/material.dart' hide ThemeMode;
import 'package:material_ui/material_ui.dart' show ThemeMode;
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:http/http.dart' as http;
import 'package:shadcn_ui/shadcn_ui.dart';

import 'api_base.dart';
import 'auth_api.dart';
import 'connection_api.dart';
import 'context_preferences.dart';
import 'home_screen.dart';
import 'server_store.dart';
import 'session_store.dart';
import 'ui/zoom_shadcn.dart';
import 'work_context.dart';
import 'zoom_design.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final saved = await readSavedServerAddress();
  final configured = saved ?? const String.fromEnvironment('BACKEND_BASE_URL');
  runApp(PhoneServerApp(configured: configured));
}

/// Holds the phone's chosen server. A new address replaces the session.
class PhoneServerApp extends StatefulWidget {
  const PhoneServerApp({required this.configured, super.key});

  final String configured;

  @override
  State<PhoneServerApp> createState() => _PhoneServerAppState();
}

class _PhoneServerAppState extends State<PhoneServerApp> {
  final _client = http.Client();
  final _sessions = localSessionStore();
  late Uri _base = resolveApiBase(configured: widget.configured);
  var _epoch = 0;

  void _saved(String address) {
    final next = Uri.parse(address.trim());
    if (next.origin == _base.origin && _base.host.isNotEmpty) {
      return;
    }
    _sessions.clear();
    setState(() {
      _base = next;
      _epoch += 1;
    });
  }

  @override
  Widget build(BuildContext context) {
    return ZoomAccountingApp(
      key: ValueKey(_epoch),
      connectionApi: ConnectionApi(client: _client, baseUri: _base),
      authApi: AuthApi(client: _client, baseUri: _base),
      preferences: localContextPreferences(),
      sessions: _sessions,
      onServerSaved: _saved,
    );
  }
}

class ZoomAccountingApp extends StatelessWidget {
  const ZoomAccountingApp({
    required this.connectionApi,
    required this.authApi,
    this.preferences,
    this.sessions,
    this.onServerSaved,
    super.key,
  });

  final ConnectionApi connectionApi;
  final AuthApi authApi;
  final ContextPreferences? preferences;
  final SessionStore? sessions;

  /// Replaces the API address after a phone saves a different server.
  final void Function(String address)? onServerSaved;

  @override
  Widget build(BuildContext context) {
    return ShadApp.custom(
      themeMode: ThemeMode.light,
      theme: zoomShadTheme(),
      appBuilder: (context) {
        return MaterialApp(
          title: 'Zoom Accounting',
          debugShowCheckedModeBanner: false,
          locale: const Locale('en', 'GB'),
          localizationsDelegates: const [
            GlobalShadLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          supportedLocales: const [Locale('en', 'GB')],
          theme: zoomTheme(),
          builder: (context, child) => ShadAppBuilder(child: child),
          home: HomeScreen(
            connectionApi: connectionApi,
            authApi: authApi,
            preferences: preferences,
            sessions: sessions,
            onServerSaved: onServerSaved,
          ),
        );
      },
    );
  }
}
