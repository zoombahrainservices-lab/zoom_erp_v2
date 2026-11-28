import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zoom_accounting/company_details.dart';
import 'package:zoom_accounting/staff_centre.dart';

void main() {
  testWidgets('add company details asks for the Bahrain certificate dates', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: CompanyDetailsSection(
              sales: null,
              token: '',
              companyId: '',
              canEdit: true,
              sample: true,
            ),
          ),
        ),
      ),
    );

    expect(find.text('Add company details'), findsOneWidget);
    await tester.tap(find.text('Add company details'));
    await tester.pumpAndSettle();

    expect(find.text('Commercial registration number'), findsOneWidget);
    expect(find.text('Legal name (English)'), findsOneWidget);
    expect(find.text('Legal name (Arabic)'), findsOneWidget);
    expect(find.text('Legal form'), findsOneWidget);
    expect(find.text('Issue date'), findsOneWidget);
    expect(find.text('Expiry date'), findsOneWidget);
    expect(find.text('Legal representative'), findsOneWidget);
    expect(find.text('Commercial address'), findsOneWidget);
    expect(find.text('VAT account number'), findsOneWidget);
    expect(find.text('With limited liability (W.L.L.)'), findsNothing);

    await tester.tap(find.text('Legal form'));
    await tester.pumpAndSettle();
    expect(find.text('With limited liability (W.L.L.)'), findsOneWidget);
    expect(find.text('Virtual commercial registration (Sijili)'), findsOneWidget);
  });

  testWidgets('an accountant sees why company details cannot be added', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: CompanyDetailsSection(
            sales: null,
            token: '',
            companyId: '',
            canEdit: false,
            sample: true,
          ),
        ),
      ),
    );

    expect(find.text('Add company details'), findsNothing);
    expect(
      find.text('A company administrator can add or change these details.'),
      findsOneWidget,
    );
  });

  testWidgets('the company view shows add company details', (tester) async {
    tester.view.physicalSize = const Size(1440, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(child: StaffCentre.sample()),
        ),
      ),
    );

    await tester.tap(find.text('Company/Branch'));
    await tester.pumpAndSettle();
    expect(find.text('Add company details'), findsOneWidget);
    expect(find.text('Issue date'), findsNothing);

    await tester.tap(find.text('Add company details'));
    await tester.pumpAndSettle();
    expect(find.text('Issue date'), findsOneWidget);
    expect(find.text('Expiry date'), findsOneWidget);
  });
}
