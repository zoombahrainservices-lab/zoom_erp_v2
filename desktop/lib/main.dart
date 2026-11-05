import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:http/http.dart' as http;

import 'api_base.dart';
import 'auth_api.dart';
import 'connection_api.dart';
import 'context_preferences.dart';
import 'home_screen.dart';
import 'work_context.dart';
import 'zoom_design.dart';

void main() {
  final client = http.Client();
  final baseUri = resolveApiBase();
  runApp(
    ZoomAccountingApp(
      connectionApi: ConnectionApi(client: client, baseUri: baseUri),
      authApi: AuthApi(client: client, baseUri: baseUri),
      preferences: localContextPreferences(),
    ),
  );
}

class ZoomAccountingApp extends StatelessWidget {
  const ZoomAccountingApp({
    required this.connectionApi,
    required this.authApi,
    this.preferences,
    super.key,
  });

  final ConnectionApi connectionApi;
  final AuthApi authApi;
  final ContextPreferences? preferences;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Zoom Accounting',
      debugShowCheckedModeBanner: false,
      locale: const Locale('en', 'GB'),
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      supportedLocales: const [Locale('en', 'GB')],
      theme: zoomTheme(),
      home: HomeScreen(
        connectionApi: connectionApi,
        authApi: authApi,
        preferences: preferences,
      ),
    );
  }
}
