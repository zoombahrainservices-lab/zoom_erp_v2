import 'package:flutter/material.dart';

import 'auth_api.dart';
import 'zoom_design.dart';

const _dark = Color(0xFF065274);

class MfaScreen extends StatefulWidget {
  const MfaScreen({required this.api, required this.token, super.key});

  final AuthApi api;
  final String token;

  @override
  State<MfaScreen> createState() => _MfaScreenState();
}

class _MfaScreenState extends State<MfaScreen> {
  final _code = TextEditingController();
  MfaState? _state;
  MfaEnrollment? _enrollment;
  List<String>? _recoveryCodes;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _code.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final state = await widget.api.mfaState(widget.token);
      if (!mounted) {
        return;
      }
      setState(() {
        _state = state;
        _busy = false;
      });
    } on AuthException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = error.message;
      });
    }
  }

  Future<void> _begin() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final enrollment = await widget.api.beginMfa(widget.token);
      if (!mounted) {
        return;
      }
      setState(() {
        _enrollment = enrollment;
        _busy = false;
      });
    } on AuthException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = error.message;
      });
    }
  }

  Future<void> _confirm() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final codes = await widget.api.confirmMfa(
        widget.token,
        _code.text.trim(),
      );
      if (!mounted) {
        return;
      }
      _code.clear();
      setState(() {
        _recoveryCodes = codes;
        _enrollment = null;
        _state = const MfaState(enrolled: true, pending: false);
        _busy = false;
      });
    } on AuthException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = error.message;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = _state;
    final enrollment = _enrollment;
    final recovery = _recoveryCodes;
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 40),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 560),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton(
                      onPressed: () => Navigator.of(context).pop(),
                      child: const Text('Back'),
                    ),
                  ),
                  const Text(
                    'Authenticator',
                    style: TextStyle(
                      color: _dark,
                      fontSize: 28,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 12),
                  const Text(
                    'Remote sign-in asks for a code from an authenticator app after the password. '
                    'Set it up on the accounting server computer. The secret is shown once.',
                  ),
                  const SizedBox(height: 24),
                  if (state == null)
                    const Text('Checking the authenticator...')
                  else if (state.enrolled)
                    const Text('An authenticator is on for this account.')
                  else if (enrollment == null)
                    FilledButton(
                      key: const Key('mfa-begin'),
                      onPressed: _busy ? null : _begin,
                      style: zoomPrimaryButtonStyle(),
                      child: const Text('Create authenticator'),
                    )
                  else ...[
                    const Text('Secret'),
                    const SizedBox(height: 8),
                    SelectableText(enrollment.secret),
                    const SizedBox(height: 12),
                    const Text('Setup link'),
                    const SizedBox(height: 8),
                    SelectableText(enrollment.otpauthUri),
                    const SizedBox(height: 16),
                    TextField(
                      key: const Key('mfa-confirm-code'),
                      controller: _code,
                      enabled: !_busy,
                      decoration: const InputDecoration(
                        labelText: 'Code from the authenticator app',
                      ),
                      onSubmitted: (_) => _confirm(),
                    ),
                    const SizedBox(height: 16),
                    FilledButton(
                      key: const Key('mfa-confirm'),
                      onPressed: _busy ? null : _confirm,
                      style: zoomPrimaryButtonStyle(),
                      child: const Text('Turn on authenticator'),
                    ),
                  ],
                  if (recovery != null) ...[
                    const SizedBox(height: 24),
                    const Text(
                      'Save these recovery codes. Each code works once and they are not shown again.',
                    ),
                    const SizedBox(height: 8),
                    for (final code in recovery)
                      SelectableText(code, key: Key('recovery-$code')),
                  ],
                  if (_error != null) ...[
                    const SizedBox(height: 16),
                    Text(
                      _error!,
                      key: const Key('mfa-error'),
                      style: const TextStyle(color: Color(0xFF8A2B2B)),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
