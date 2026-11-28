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
    description: 'Leasing, sales and property management in Bahrain.',
    website: 'https://zoombahrain.co/realestate/',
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
    description: 'PRO, visas and corporate administration.',
    website: 'https://zoombahrain.co/professional-services/',
    logoAsset: 'assets/logos/logo-services.svg',
  ),
  Vertical(
    id: 'business-consultancy',
    code: 'BCN',
    name: 'Zoom Business Consultancy',
    description: 'Advisory, strategy and company formation.',
    website: 'https://zoombahrain.co/consultancy/',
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
    description:
        'Air, sea and GCC freight, with customs clearance coordination.',
    website: 'https://zoombahrain.co/logistics/',
    logoAsset: 'assets/logos/logo-logistics.svg',
  ),
  Vertical(
    id: 'warehousing',
    code: 'WHS',
    name: 'Zoom Warehousing',
    description: '900 m² and 1,300 m² units in Sitra Industrial Area.',
    website: 'https://zoombahrain.co/warehouse-for-rent-bahrain-sitra/',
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

/// Each activity belongs to one company code. Office rent stays on real estate.
/// The other activities do not share that invoice series.
String? verticalIdForActivity(Iterable<Map<String, dynamic>> activities, String? activityId) {
  if (activityId == null || activityId.isEmpty) {
    return null;
  }
  String name = '';
  for (final activity in activities) {
    if ('${activity['id'] ?? ''}' == activityId) {
      name = '${activity['name'] ?? ''}'.trim();
      break;
    }
  }
  return switch (name) {
    'Office Rent' => 'real-estate',
    'Warehouse Rent' => 'warehousing',
    'Advertising' => 'advertising',
    'Events' => 'events',
    'Martial Arts' => 'sports',
    'Consultancy' => 'business-consultancy',
    'Zoom IT' => 'software-solutions',
    'Logistics' => 'logistics',
    _ => null,
  };
}

/// The company printed on a numbered document, such as `ZGC-REA-INV-2026-000002`.
/// The code in the number wins. The company name is the fallback.
Vertical verticalForDocument(String documentNumber, String companyName) {
  final parts = documentNumber.split('-');
  if (parts.length >= 2) {
    for (final vertical in tradingVerticals) {
      if (vertical.code == parts[1]) {
        return vertical;
      }
    }
  }
  return verticalForCompany(companyName);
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

/// A licensed company published on zoombahrain.co, with the catalog
/// verticals that sit under its commercial registration.
class CommercialRegistration {
  const CommercialRegistration({
    required this.number,
    required this.legalName,
    required this.activity,
    required this.verticalCodes,
    this.note = '',
  });

  final String number;
  final String legalName;
  final String activity;
  final List<String> verticalCodes;
  final String note;
}

/// Headquarters and the five registrations from the corporate information page.
const groupHeadquarters = GroupHeadquarters(
  name: 'Zoom Group of Companies',
  founded:
      'Founded in Manama in 2008 by Kamal Mohiyuddin, Founder and Chairman.',
  management: 'Neaz Ahmed, General Manager.',
  address: 'Office 12, Building 656, Road 3625, Adliya 336, Manama, Kingdom of Bahrain',
  phones: ['+973 3881 4222', '+973 3881 5222', '+973 3881 6222'],
  email: 'info@zoombahrain.co',
  hours: 'Sunday–Thursday · 08:30–17:30',
  website: 'https://zoombahrain.co',
);

class GroupHeadquarters {
  const GroupHeadquarters({
    required this.name,
    required this.founded,
    required this.management,
    required this.address,
    required this.phones,
    required this.email,
    required this.hours,
    required this.website,
  });

  final String name;
  final String founded;
  final String management;
  final String address;
  final List<String> phones;
  final String email;
  final String hours;
  final String website;
}

const licensedRegistrations = <CommercialRegistration>[
  CommercialRegistration(
    number: '68542-01',
    legalName: 'ZOOM REAL ESTATE & ADVERTISING CO. WLL',
    activity: 'Real Estate',
    verticalCodes: ['REA', 'ADV'],
  ),
  CommercialRegistration(
    number: '68542-02',
    legalName: 'ZOOM CONSULTANCY W.L.L.',
    activity: 'Business Consultancy and Professional Services',
    verticalCodes: ['BCN', 'PRS'],
  ),
  CommercialRegistration(
    number: '68542-03',
    legalName: 'ZOOM TECHNOLOGY W.L.L.',
    activity: 'Registered company',
    note: 'Licensed Zoom company. Not published as a service page on zoombahrain.co.',
    verticalCodes: ['TSL', 'SFS', 'ECM'],
  ),
  CommercialRegistration(
    number: '68542-04',
    legalName: 'ZOOM MARSHAL ARTS W.L.L',
    activity: 'Registered company',
    note: 'Licensed Zoom company, including youth-related activity. Not published as a service page on zoombahrain.co.',
    verticalCodes: ['SPT'],
  ),
  CommercialRegistration(
    number: '68542-05',
    legalName: 'ZOOM SOLUTIONS W.L.L.',
    activity: 'Logistics and Warehousing',
    verticalCodes: ['LOG', 'WHS'],
  ),
];

/// Events and education are group history. The site does not place them
/// under a commercial registration.
const historicalVerticalCodes = ['EVN', 'EDT'];

List<Vertical> verticalsForRegistration(
  CommercialRegistration registration,
  List<Vertical> source,
) {
  final byCode = {for (final vertical in source) vertical.code: vertical};
  return [
    for (final code in registration.verticalCodes)
      if (byCode[code] != null) byCode[code]!,
  ];
}

List<Vertical> historicalVerticals(List<Vertical> source) {
  final byCode = {for (final vertical in source) vertical.code: vertical};
  return [
    for (final code in historicalVerticalCodes)
      if (byCode[code] != null) byCode[code]!,
  ];
}

List<Vertical> unplacedVerticals(List<Vertical> source) {
  final placed = {
    for (final registration in licensedRegistrations)
      ...registration.verticalCodes,
    ...historicalVerticalCodes,
    'ZGC',
  };
  return [
    for (final vertical in source)
      if (!placed.contains(vertical.code)) vertical,
  ];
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
    logoAsset: 'assets/logos/logo-zoom-group-of-companies.svg',
  );
}
