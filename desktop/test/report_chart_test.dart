import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zoom_accounting/report_chart.dart';

void main() {
  testWidgets('a report graph shows profit, cost, and a negative bar', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ReportChart(
              subtitle: 'Revenue, cost, and profit.',
              kpis: [
                ReportKpi('Revenue', 'BHD 100.000'),
                ReportKpi('Net profit', 'BHD -12.000'),
              ],
              measures: [
                ReportMeasure('Revenue', Color(0xFF2E86AB)),
                ReportMeasure('Cost', Color(0xFF8A5A00)),
                ReportMeasure('Profit', Color(0xFF1E7B4A)),
              ],
              groups: [
                ReportBarGroup('Office Rent', ['100.000', '40.000', '60.000']),
                ReportBarGroup('Not on a job', ['25.000', '49.500', '-24.500']),
              ],
            ),
          ),
        ),
      ),
    );

    expect(find.text('Graph'), findsOneWidget);
    expect(find.text('BHD 100.000'), findsWidgets);
    expect(find.text('BHD -12.000'), findsOneWidget);
    expect(find.text('BHD -24.500'), findsOneWidget);
    expect(find.text('Office Rent'), findsOneWidget);
    expect(find.text('Not on a job'), findsOneWidget);
    expect(find.text('Revenue'), findsWidgets);
  });
}
