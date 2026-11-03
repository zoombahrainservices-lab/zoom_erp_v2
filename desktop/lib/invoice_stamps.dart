class InvoiceStamp {
  const InvoiceStamp({
    required this.id,
    required this.label,
    required this.asset,
  });

  final String id;
  final String label;
  final String asset;
}

const invoiceStamps = <InvoiceStamp>[
  InvoiceStamp(
    id: 'template',
    label: 'Template stamp and signature',
    asset: 'assets/stamps/template.png',
  ),
  InvoiceStamp(
    id: 'real-estate-advertising',
    label: 'Zoom Real Estate & Advertising stamp and signature',
    asset: 'assets/stamps/real-estate-advertising.png',
  ),
  InvoiceStamp(
    id: 'solutions',
    label: 'Zoom Solutions stamp and signature',
    asset: 'assets/stamps/solutions.png',
  ),
];

const invoiceSignatureAsset = 'assets/stamps/signature.png';

InvoiceStamp stampById(String id) {
  for (final stamp in invoiceStamps) {
    if (stamp.id == id) {
      return stamp;
    }
  }
  return invoiceStamps.first;
}
