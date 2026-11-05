class Vertical {
  const Vertical({
    required this.id,
    required this.code,
    required this.name,
    required this.description,
    required this.website,
    required this.logoAsset,
  });

  final String id;
  final String code;
  final String name;
  final String description;
  final String website;
  final String logoAsset;
}

/// Logos, websites, and short descriptions for the official codes.
/// The backend reference registry decides which codes exist. This list does not.
const tradingVerticals = <Vertical>[
  Vertical(
    id: 'real-estate',
    code: 'REA',
    name: 'Zoom Real Estate',
    description: 'Property management and real estate solutions.',
    website: 'https://zoombahrain.co/real-estate',
    logoAsset: 'assets/logos/logo-realty.svg',
  ),
  Vertical(
    id: 'events',
    code: 'EVN',
    name: 'Zoom Events',
    description: 'Corporate Events, Conferences & Exhibitions',
    website: 'https://zoombahrain.com/events',
    logoAsset: 'assets/logos/logo-events.svg',
  ),
  Vertical(
    id: 'advertising',
    code: 'ADV',
    name: 'Zoom Advertising',
    description: 'Advertising Campaigns, Media & Brand Communication',
    website: 'https://zoombahrain.com/advertising',
    logoAsset: 'assets/logos/logo-advertising.svg',
  ),
  Vertical(
    id: 'professional-services',
    code: 'PRS',
    name: 'Zoom Professional Services',
    description: 'Customized Projects & Professional Solutions',
    website: 'https://zoombahrain.co/professional-services',
    logoAsset: 'assets/logos/logo-services.svg',
  ),
  Vertical(
    id: 'business-consultancy',
    code: 'BCN',
    name: 'Zoom Business Consultancy',
    description: 'Strategy, Operations & Management Improvement',
    website: 'https://zoombahrain.co/business-consultancy',
    logoAsset: 'assets/logos/logo-consulting.svg',
  ),
  Vertical(
    id: 'e-commerce',
    code: 'ECM',
    name: 'Zoom E-Commerce',
    description: 'Online Retail & Digital Commerce',
    website: 'https://helloonebahrain.com',
    logoAsset: 'assets/logos/logo-e-commerce.svg',
  ),
  Vertical(
    id: 'software-solutions',
    code: 'SFS',
    name: 'Zoom Software Solutions',
    description: 'Websites, Applications & Custom Software',
    website: 'https://zoombahrain.com/software-solutions',
    logoAsset: 'assets/logos/logo-software.svg',
  ),
  Vertical(
    id: 'technology-solutions',
    code: 'TSL',
    name: 'Zoom Technology Solutions',
    description: 'Digitalization, Backend Systems, Automation & AI',
    website: 'https://zoombahrain.com/technology-solutions',
    logoAsset: 'assets/logos/logo-technology.svg',
  ),
  Vertical(
    id: 'sports',
    code: 'SPT',
    name: 'Zoom Sports',
    description: 'Sports Instruction, Coaching, Programs & Camps',
    website: 'https://zoombahrain.com/sports',
    logoAsset: 'assets/logos/logo-sports.svg',
  ),
  Vertical(
    id: 'education-training',
    code: 'EDT',
    name: 'Zoom Education & Training',
    description: 'Learning Programs, Workshops & Skills Development',
    website: 'https://nextskillbahrain.com',
    logoAsset: 'assets/logos/logo-education.svg',
  ),
  Vertical(
    id: 'logistics',
    code: 'LOG',
    name: 'Zoom Logistics',
    description: 'Cargo Handling & Coordinated Logistics',
    website: 'https://zoombahrain.co/logistics',
    logoAsset: 'assets/logos/logo-logistics.svg',
  ),
  Vertical(
    id: 'warehousing',
    code: 'WHS',
    name: 'Zoom Warehousing',
    description: 'Warehousing, Storage & Inventory Operations',
    website: 'https://zoombahrain.co/warehousing',
    logoAsset: 'assets/logos/logo-warehousing.svg',
  ),
  Vertical(
    id: 'group',
    code: 'ZGC',
    name: 'Zoom Group of Companies',
    description:
        'Integrated Business Solutions Across Twelve Specialized Companies',
    website: 'https://zoomgroupofcompanies.com',
    logoAsset: 'assets/logos/logo-zoom-group-of-companies.svg',
  ),
];

Vertical verticalById(String id) {
  for (final vertical in tradingVerticals) {
    if (vertical.id == id) {
      return vertical;
    }
  }
  return tradingVerticals.last;
}

Vertical verticalForCompany(String companyName) {
  final folded = companyName.toLowerCase().replaceAll(RegExp(r'[^a-z]'), '');
  if (folded.contains('realestate') || folded.contains('realty')) {
    return verticalById('real-estate');
  }
  for (final vertical in tradingVerticals) {
    final key = vertical.id.replaceAll('-', '');
    if (key != 'group' && folded.contains(key)) {
      return vertical;
    }
  }
  return verticalById('group');
}

Vertical presentationForCode(String code) {
  for (final vertical in tradingVerticals) {
    if (vertical.code == code) {
      return vertical;
    }
  }
  return Vertical(
    id: code.toLowerCase(),
    code: code,
    name: code,
    description: '',
    website: '',
    logoAsset: 'assets/logos/logo-group.svg',
  );
}
