import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zoom_accounting/design_screen.dart';
import 'package:zoom_accounting/zoom_design.dart';

void main() {
  testWidgets('shows the shared controls and updates the choice', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: SingleChildScrollView(child: DesignScreen())),
      ),
    );

    expect(find.text('Design'), findsOneWidget);
    expect(find.text('Buttons in a row'), findsOneWidget);
    expect(find.text('Post'), findsWidgets);
    expect(find.text('Showing Bills'), findsOneWidget);

    final payments = find.descendant(
      of: find.byKey(const Key('design-choices')),
      matching: find.text('Payments'),
    );
    await tester.ensureVisible(payments);
    await tester.pump();
    await tester.tap(payments);
    await tester.pump();

    expect(find.text('Showing Payments'), findsOneWidget);
    expect(find.text('No bills in this period.'), findsOneWidget);
  });

  testWidgets('primary button keeps the label inside the shape', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.topRight,
            child: FilledButton(
              style: zoomPrimaryButtonStyle(),
              onPressed: () {},
              child: const Text('+ Add Sale'),
            ),
          ),
        ),
      ),
    );

    final button = tester.getSize(find.byType(FilledButton));
    final label = tester.getSize(find.text('+ Add Sale'));
    expect(button.width, greaterThan(label.width + 16));
    expect(button.height, greaterThanOrEqualTo(40));
  });
}
