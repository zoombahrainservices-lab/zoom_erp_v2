import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zoom_accounting/staff_centre.dart';

void main() {
  testWidgets('the sample staff profile shows the checklist and expiry tags', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: SingleChildScrollView(child: StaffCentre.sample())),
      ),
    );

    expect(find.text('Layla Hassan'), findsWidgets);
    expect(find.text('CPR / Bahrain ID'), findsOneWidget);
    expect(find.text('16 days remaining'), findsOneWidget);
    expect(find.text('No login'), findsOneWidget);
    expect(
      find.text('Saving staff does not create a login. Missing documents stay on the checklist.'),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const Key('tab-Documents')));
    await tester.pump();
    expect(find.text('Add document'), findsOneWidget);
    expect(find.text('Download ZIP'), findsOneWidget);

    await tester.tap(find.text('Add document'));
    await tester.pump();
    expect(find.text('No expiry'), findsWidgets);
    expect(find.text('Expiry needs review'), findsOneWidget);
    expect(find.text('Read file locally'), findsOneWidget);
  });
}
