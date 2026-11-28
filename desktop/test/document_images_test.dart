import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:zoom_accounting/document_images.dart';

void main() {
  test('the official group logo is the default and keeps its asset path', () {
    expect(
      logoAssetForKey(null),
      'assets/logos/logo-zoom-group-of-companies.svg',
    );
    expect(
      logoAssetForKey('group'),
      'assets/logos/logo-zoom-group-of-companies.svg',
    );
    expect(
      logoAssetForKey('unknown-company'),
      'assets/logos/logo-zoom-group-of-companies.svg',
    );
    expect(logoAssetForKey('real-estate'), 'assets/logos/logo-realty.svg');
    expect(
      appearanceLogoAsset({
        'logo_asset': 'assets/logos/logo-zoom-group-of-companies.svg',
        'logo_key': 'group',
      }),
      'assets/logos/logo-zoom-group-of-companies.svg',
    );
  });

  test(
    'a recorded document keeps its images and an old one keeps the legacy pair',
    () {
      final legacy = DocumentMarkImages(
        recorded: false,
        stamp: Uint8List.fromList([1]),
        signature: Uint8List.fromList([2]),
      );
      final historical = marksForPrint(
        recorded: false,
        stamp: null,
        signature: null,
        legacy: legacy,
      );
      expect(historical.stamp, legacy.stamp);
      expect(historical.signature, legacy.signature);

      final issued = marksForPrint(
        recorded: true,
        stamp: Uint8List.fromList([9]),
        signature: null,
        legacy: legacy,
      );
      expect(issued.stamp, [9]);
      expect(issued.signature, isNull);
    },
  );
}
