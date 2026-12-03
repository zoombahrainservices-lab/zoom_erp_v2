import 'package:flutter/material.dart';

import 'money.dart';
import 'zoom_design.dart';

/// One coloured series in a report graph, such as revenue or cost.
class ReportMeasure {
  const ReportMeasure(this.label, this.color);

  final String label;
  final Color color;
}

/// One category on the graph. Amounts line up with [ReportChart.measures].
class ReportBarGroup {
  const ReportBarGroup(this.label, this.amounts, {this.color});

  final String label;
  final List<String> amounts;

  /// Used when the graph has a single series and this bar needs its own colour.
  final Color? color;
}

/// A figure shown above the bars.
class ReportKpi {
  const ReportKpi(this.label, this.value, {this.color});

  final String label;
  final String value;
  final Color? color;
}

/// Horizontal bar graph used on report pages. Amounts are BHD strings.
class ReportChart extends StatelessWidget {
  const ReportChart({
    required this.measures,
    required this.groups,
    this.subtitle,
    this.kpis = const [],
    super.key,
  });

  final String? subtitle;
  final List<ReportMeasure> measures;
  final List<ReportBarGroup> groups;
  final List<ReportKpi> kpis;

  @override
  Widget build(BuildContext context) {
    if (kpis.isEmpty && groups.isEmpty) {
      return const SizedBox.shrink();
    }
    final peak = _peak(groups);
    return Container(
      key: const Key('report-chart'),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: ZoomColors.surface,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: ZoomColors.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('Graph', style: ZoomType.sectionTitle),
          if (subtitle != null && subtitle!.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(subtitle!, style: ZoomType.muted),
          ],
          if (kpis.isNotEmpty) ...[
            const SizedBox(height: 12),
            Wrap(
              spacing: 20,
              runSpacing: 12,
              children: [
                for (final kpi in kpis)
                  SizedBox(
                    width: 180,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(kpi.label, style: ZoomType.muted),
                        const SizedBox(height: 2),
                        Text(
                          kpi.value,
                          style: TextStyle(
                            color: kpi.color ?? ZoomColors.ink,
                            fontSize: 18,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ],
          if (groups.isNotEmpty && measures.length > 1) ...[
            const SizedBox(height: 12),
            Wrap(
              spacing: 16,
              runSpacing: 6,
              children: [
                for (final measure in measures)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 10,
                        height: 10,
                        decoration: BoxDecoration(
                          color: measure.color,
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(measure.label, style: ZoomType.muted),
                    ],
                  ),
              ],
            ),
          ],
          if (groups.isNotEmpty) ...[
            const SizedBox(height: 12),
            for (final group in groups) _group(group, peak),
          ],
        ],
      ),
    );
  }

  Widget _group(ReportBarGroup group, BigInt peak) {
    if (measures.length <= 1) {
      final color = group.color ??
          (measures.isEmpty ? ZoomColors.action : measures.first.color);
      final raw = group.amounts.isEmpty ? '0.000' : group.amounts.first;
      return _bar(group.label, raw, color, peak);
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(group.label, style: ZoomType.tableHeader),
          const SizedBox(height: 6),
          for (var index = 0; index < measures.length; index += 1)
            _bar(
              measures[index].label,
              index < group.amounts.length ? group.amounts[index] : '0.000',
              group.color ?? measures[index].color,
              peak,
            ),
        ],
      ),
    );
  }

  Widget _bar(String label, String raw, Color color, BigInt peak) {
    final amount = reportAmount(raw);
    final tone = amount.isNegative ? ZoomColors.danger : color;
    final share = peak == BigInt.zero
        ? 0.0
        : (amount.abs().toDouble() / peak.toDouble()).clamp(0.0, 1.0);
    final shown = amount == BigInt.zero ? 0.0 : (share < 0.02 ? 0.02 : share);
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(child: Text(label, style: ZoomType.body)),
              const SizedBox(width: 12),
              Text(
                reportBhd(raw),
                style: TextStyle(color: tone, fontWeight: FontWeight.w700),
              ),
            ],
          ),
          const SizedBox(height: 4),
          LayoutBuilder(
            builder: (context, constraints) {
              return Stack(
                children: [
                  Container(
                    height: 8,
                    decoration: BoxDecoration(
                      color: ZoomColors.lineSoft,
                      borderRadius: BorderRadius.circular(4),
                    ),
                  ),
                  Container(
                    width: constraints.maxWidth * shown,
                    height: 8,
                    decoration: BoxDecoration(
                      color: tone,
                      borderRadius: BorderRadius.circular(4),
                    ),
                  ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}

BigInt reportAmount(Object? value) {
  var text = '${value ?? ''}'.trim().replaceAll(',', '');
  if (text.startsWith('BHD ')) {
    text = text.substring(4).trim();
  }
  if (text.isEmpty || text == '—' || text == '-') {
    return BigInt.zero;
  }
  final negative = text.startsWith('-');
  if (negative) {
    text = text.substring(1);
  }
  try {
    final parsed = parseBhd(text);
    return negative ? -parsed : parsed;
  } on MoneyException {
    return BigInt.zero;
  }
}

String reportBhd(Object? value) =>
    'BHD ${groupAmount(formatBhd(reportAmount(value)))}';

String reportBhdDifference(Object? left, Object? right) {
  return 'BHD ${groupAmount(formatBhd(reportAmount(left) - reportAmount(right)))}';
}

Color reportTone(Object? value) {
  final amount = reportAmount(value);
  if (amount.isNegative) {
    return ZoomColors.danger;
  }
  if (amount > BigInt.zero) {
    return ZoomColors.success;
  }
  return ZoomColors.muted;
}

BigInt _peak(List<ReportBarGroup> groups) {
  var peak = BigInt.zero;
  for (final group in groups) {
    for (final raw in group.amounts) {
      final size = reportAmount(raw).abs();
      if (size > peak) {
        peak = size;
      }
    }
  }
  return peak;
}
