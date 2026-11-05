import 'package:flutter/material.dart';

class DemonstrationBanner extends StatelessWidget {
  const DemonstrationBanner({super.key});

  @override
  Widget build(BuildContext context) {
    return const ColoredBox(
      color: Color(0xFF8A5A00),
      child: Padding(
        padding: EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Text(
          'Demonstration environment. Fictional records only. This is not the company books.',
          key: Key('demonstration-banner'),
          textAlign: TextAlign.center,
          style: TextStyle(color: Colors.white, fontWeight: FontWeight.w700),
        ),
      ),
    );
  }
}

class DemonstrationFrame extends StatelessWidget {
  const DemonstrationFrame({
    required this.enabled,
    required this.child,
    super.key,
  });

  final bool enabled;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!enabled) {
      return child;
    }
    return Column(
      children: [
        const DemonstrationBanner(),
        Expanded(child: child),
      ],
    );
  }
}
