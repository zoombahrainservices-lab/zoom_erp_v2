import 'package:flutter/services.dart';

import 'invoice_stamps.dart';
import 'ledger_api.dart';
import 'logo_png.dart';
import 'verticals.dart';

const officialGroupLogoAsset = 'assets/logos/logo-zoom-group-of-companies.svg';

const knownLogoAssets = <String>{
  officialGroupLogoAsset,
  'assets/logos/logo-realty.svg',
  'assets/logos/logo-events.svg',
  'assets/logos/logo-advertising.svg',
  'assets/logos/logo-services.svg',
  'assets/logos/logo-consulting.svg',
  'assets/logos/logo-e-commerce.svg',
  'assets/logos/logo-software.svg',
  'assets/logos/logo-technology.svg',
  'assets/logos/logo-sports.svg',
  'assets/logos/logo-education.svg',
  'assets/logos/logo-logistics.svg',
  'assets/logos/logo-warehousing.svg',
};

String logoAssetForKey(String? key) {
  final trimmed = (key ?? '').trim();
  if (trimmed.isEmpty || trimmed == 'group') {
    return officialGroupLogoAsset;
  }
  for (final vertical in tradingVerticals) {
    if (vertical.id == trimmed &&
        knownLogoAssets.contains(vertical.logoAsset)) {
      return vertical.logoAsset;
    }
  }
  return officialGroupLogoAsset;
}

String appearanceLogoAsset(Map<String, dynamic>? appearance) {
  final asset = '${appearance?['logo_asset'] ?? ''}'.trim();
  if (knownLogoAssets.contains(asset)) {
    return asset;
  }
  return logoAssetForKey('${appearance?['logo_key'] ?? 'group'}');
}

class DocumentMarkImages {
  const DocumentMarkImages({
    required this.recorded,
    this.stamp,
    this.signature,
  });

  final bool recorded;
  final Uint8List? stamp;
  final Uint8List? signature;
}

/// Issued documents with no saved choice keep the images they already printed.
/// A recorded choice, including none, is what preview and PDF both use.
DocumentMarkImages marksForPrint({
  required bool recorded,
  Uint8List? stamp,
  Uint8List? signature,
  required DocumentMarkImages legacy,
}) {
  if (!recorded) {
    return legacy;
  }
  return DocumentMarkImages(recorded: true, stamp: stamp, signature: signature);
}

Future<DocumentMarkImages> legacyMarkImages(Vertical vertical) async {
  final stampAsset = switch (vertical.id) {
    'real-estate' => stampById('real-estate-advertising').asset,
    'solutions' => stampById('solutions').asset,
    _ => stampById('template').asset,
  };
  return DocumentMarkImages(
    recorded: false,
    stamp: (await rootBundle.load(stampAsset)).buffer.asUint8List(),
    signature: (await rootBundle.load(invoiceSignatureAsset)).buffer
        .asUint8List(),
  );
}

Future<({Uint8List logo, DocumentMarkImages marks})> resolveDocumentImages({
  required LedgerApi ledger,
  required String token,
  required String companyId,
  required String sourceKind,
  required String sourceId,
  required Vertical legacyVertical,
}) async {
  Map<String, dynamic>? appearance;
  Map<String, dynamic>? use;
  try {
    appearance = await ledger.documentAppearance(token, companyId);
  } on LedgerException {
    appearance = null;
  }
  try {
    use = await ledger.documentMarkUse(token, companyId, sourceKind, sourceId);
  } on LedgerException {
    use = null;
  }
  final logo = await verticalLogoPng(appearanceLogoAsset(appearance));
  final legacy = await legacyMarkImages(legacyVertical);
  final recorded = use?['recorded'] == true;
  Uint8List? stamp;
  Uint8List? signature;
  if (recorded) {
    stamp = await _versionBytes(
      ledger,
      token,
      companyId,
      use?['stamp_version_id'],
    );
    signature = await _versionBytes(
      ledger,
      token,
      companyId,
      use?['signature_version_id'],
    );
  }
  return (
    logo: logo,
    marks: marksForPrint(
      recorded: recorded,
      stamp: stamp,
      signature: signature,
      legacy: legacy,
    ),
  );
}

Future<Uint8List> companyLogoPng(
  LedgerApi? ledger,
  String token,
  String companyId,
) async {
  if (ledger == null) {
    return verticalLogoPng(officialGroupLogoAsset);
  }
  try {
    final appearance = await ledger.documentAppearance(token, companyId);
    return await verticalLogoPng(appearanceLogoAsset(appearance));
  } on LedgerException {
    return await verticalLogoPng(officialGroupLogoAsset);
  }
}

Future<Uint8List?> _versionBytes(
  LedgerApi ledger,
  String token,
  String companyId,
  Object? versionId,
) async {
  final id = '$versionId'.trim();
  if (versionId == null || id.isEmpty || id == 'null') {
    return null;
  }
  final bytes = await ledger.documentMarkBytes(token, companyId, id);
  return Uint8List.fromList(bytes);
}
