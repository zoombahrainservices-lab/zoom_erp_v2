import 'package:flutter/material.dart';

import 'zoom_design.dart';

class LedgerPage extends StatelessWidget {
  const LedgerPage({
    required this.title,
    required this.children,
    this.embedded = false,
    super.key,
  });

  final String title;
  final List<Widget> children;
  final bool embedded;

  @override
  Widget build(BuildContext context) {
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(title, style: ZoomType.pageTitle),
        const SizedBox(height: ZoomSpace.section),
        ...children,
      ],
    );
    if (embedded) {
      return Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 980),
          child: content,
        ),
      );
    }
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 32),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 880),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text(
                    'Zoom Accounting',
                    textAlign: TextAlign.center,
                    style: ZoomType.brand,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    title,
                    textAlign: TextAlign.center,
                    style: ZoomType.subtitle,
                  ),
                  const SizedBox(height: 24),
                  ...children,
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

ButtonStyle ledgerButtonStyle() => zoomPrimaryButtonStyle();

ButtonStyle statementActionStyle() => zoomToolbarButtonStyle();

ButtonStyle statementOutlineStyle() => zoomOutlineButtonStyle();

class LedgerErrorText extends StatelessWidget {
  const LedgerErrorText(this.message, {super.key});

  final String? message;

  @override
  Widget build(BuildContext context) {
    if (message == null) {
      return const SizedBox.shrink();
    }
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Text(
        message!,
        key: const Key('ledger-error'),
        style: const TextStyle(
          color: Color(0xFF8A2B2B),
          fontSize: 13,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}
