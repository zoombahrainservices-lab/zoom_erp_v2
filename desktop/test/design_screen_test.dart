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

  testWidgets('the sample list and record form use the production controls', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: SingleChildScrollView(child: DesignScreen())),
      ),
    );

    expect(find.byKey(const Key('design-sample-banner')), findsOneWidget);
    expect(find.byKey(const Key('control-panel')), findsOneWidget);
    expect(find.byKey(const Key('row-SAMPLE-INV-0001')), findsOneWidget);
    expect(find.text('1-4 / 6'), findsOneWidget);

    await tester.enterText(find.byKey(const Key('search-input')), 'Pearl');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pump();
    expect(find.byKey(const Key('row-SAMPLE-INV-0004')), findsOneWidget);
    expect(find.byKey(const Key('row-SAMPLE-INV-0001')), findsNothing);

    final empty = find.descendant(
      of: find.byKey(const Key('design-list-state')),
      matching: find.text('Empty'),
    );
    await tester.ensureVisible(empty);
    await tester.tap(empty);
    await tester.pump();
    expect(find.text('No invoices match these filters.'), findsOneWidget);

    expect(find.text('SAMPLE-INV-0003'), findsWidgets);
    await tester.ensureVisible(find.byKey(const Key('record-next')));
    await tester.tap(find.byKey(const Key('record-next')));
    await tester.pump();
    expect(find.byKey(const Key('record-title')), findsOneWidget);
    expect(
      tester.widget<Text>(find.byKey(const Key('record-title'))).data,
      'SAMPLE-INV-0004',
    );

    bool saveEnabled() => tester
        .widget<FilledButton>(
          find.descendant(
            of: find.byKey(const Key('record-save')),
            matching: find.byType(FilledButton),
          ),
        )
        .enabled;
    expect(saveEnabled(), isFalse);
    await tester.enterText(
      find.descendant(
        of: find.byKey(const Key('design-reference')),
        matching: find.byType(TextFormField),
      ),
      'PO-77',
    );
    await tester.pump();
    expect(saveEnabled(), isTrue);
    await tester.tap(find.byKey(const Key('record-save')));
    await tester.pump();
    expect(saveEnabled(), isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the design page fits a phone', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: SingleChildScrollView(child: DesignScreen())),
      ),
    );
    expect(find.byKey(const Key('design-sample-banner')), findsOneWidget);
    expect(find.byKey(const Key('design-import-mapping')), findsOneWidget);
    expect(find.byKey(const Key('design-import-preview')), findsOneWidget);
    expect(find.byKey(const Key('design-import-duplicates')), findsOneWidget);
    expect(find.byKey(const Key('design-import-errors')), findsOneWidget);
    expect(find.byKey(const Key('design-import-reconciliation')), findsOneWidget);
    expect(find.byKey(const Key('design-import-progress')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('primary button keeps the label inside the shape', (
    tester,
  ) async {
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
