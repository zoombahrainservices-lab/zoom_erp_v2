import 'package:flutter_test/flutter_test.dart';
import 'package:zoom_accounting/staff_centre.dart';

void main() {
  test('document expiry uses one colour rule and does not invent a date', () {
    final cases = <(int, String, String)>[
      (15, 'neutral', '15 days remaining'),
      (14, 'warning', '14 days remaining'),
      (8, 'warning', '8 days remaining'),
      (7, 'danger', '7 days remaining'),
      (1, 'danger', '1 day remaining'),
      (0, 'danger', 'Expires today'),
      (-1, 'danger', 'Expired 1 day ago'),
    ];
    for (final row in cases) {
      final shown = expiryPresentation(state: 'dated', days: row.$1);
      expect(shown.tone, row.$2);
      expect(shown.label, row.$3);
    }
    expect(
      expiryPresentation(state: 'unknown', days: null).label,
      'Expiry needs review',
    );
    expect(
      expiryPresentation(state: 'dated', days: 4, confirmed: false).label,
      'Expiry needs review',
    );
    expect(expiryPresentation(state: 'no_expiry').label, 'No expiry');
  });
}
