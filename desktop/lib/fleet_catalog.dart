/// Companies and models commonly sold in Bahrain, plus the insurers named
/// on the General Directorate of Traffic registration-renewal page.
/// A name that is not in the list can still be typed on the form.
const addChoice = '__add__';

const vehicleModels = <String, List<String>>{
  'Audi': ['A3', 'A4', 'A6', 'A8', 'Q3', 'Q5', 'Q7', 'Q8'],
  'BMW': ['3 Series', '5 Series', '7 Series', 'X3', 'X5', 'X6', 'X7'],
  'BYD': ['Atto 3', 'Dolphin', 'Han', 'Seal', 'Song Plus'],
  'Changan': ['Alsvin', 'CS35', 'CS75', 'Eado', 'UNI-K'],
  'Chevrolet': ['Captiva', 'Groove', 'Malibu', 'Silverado', 'Suburban', 'Tahoe', 'Traverse'],
  'Dodge': ['Challenger', 'Charger', 'Durango', 'RAM'],
  'Ford': ['Everest', 'Expedition', 'Explorer', 'F-150', 'Mustang', 'Ranger', 'Territory'],
  'Geely': ['Azkarra', 'Coolray', 'Emgrand', 'Preface'],
  'GMC': ['Acadia', 'Sierra', 'Yukon'],
  'Haval': ['H6', 'H9', 'Jolion'],
  'Honda': ['Accord', 'City', 'Civic', 'CR-V', 'HR-V', 'Odyssey', 'Pilot'],
  'Hyundai': ['Accent', 'Creta', 'Elantra', 'H-1', 'Palisade', 'Santa Fe', 'Sonata', 'Staria', 'Tucson'],
  'Infiniti': ['Q50', 'QX60', 'QX80'],
  'Isuzu': ['D-Max', 'F-Series', 'N-Series'],
  'Jeep': ['Cherokee', 'Gladiator', 'Grand Cherokee', 'Wrangler'],
  'Jetour': ['Dashing', 'T2', 'X70'],
  'Kia': ['Carnival', 'Cerato', 'K5', 'Pegas', 'Picanto', 'Rio', 'Seltos', 'Sorento', 'Sportage'],
  'Land Rover': ['Defender', 'Discovery', 'Range Rover', 'Range Rover Evoque', 'Range Rover Sport'],
  'Lexus': ['ES', 'GX', 'LS', 'LX', 'NX', 'RX'],
  'Mazda': ['BT-50', 'CX-30', 'CX-5', 'CX-9', 'Mazda3', 'Mazda6'],
  'Mercedes-Benz': ['A-Class', 'C-Class', 'E-Class', 'G-Class', 'GLE', 'GLS', 'S-Class', 'Sprinter', 'Vito'],
  'MG': ['MG5', 'MG HS', 'MG One', 'MG RX5', 'MG ZS'],
  'Mitsubishi': ['ASX', 'Attrage', 'Canter', 'L200', 'Lancer', 'Outlander', 'Pajero'],
  'Nissan': ['Altima', 'Kicks', 'Magnite', 'Navara', 'Pathfinder', 'Patrol', 'Sentra', 'Sunny', 'Urvan', 'X-Trail'],
  'Peugeot': ['208', '301', '3008', '5008', 'Landtrek'],
  'Renault': ['Duster', 'Koleos', 'Megane', 'Symbol'],
  'Skoda': ['Kodiaq', 'Octavia', 'Superb'],
  'Subaru': ['Forester', 'Outback', 'XV'],
  'Suzuki': ['Baleno', 'Ciaz', 'Dzire', 'Ertiga', 'Jimny', 'Swift', 'Vitara'],
  'Tesla': ['Model 3', 'Model S', 'Model X', 'Model Y'],
  'Toyota': ['Camry', 'Coaster', 'Corolla', 'Fortuner', 'Hiace', 'Hilux', 'Land Cruiser', 'Prado', 'RAV4', 'Rush', 'Yaris'],
  'Volkswagen': ['Golf', 'Passat', 'Teramont', 'Tiguan', 'Touareg'],
  'Volvo': ['S90', 'XC60', 'XC90'],
};

const computerModels = <String, List<String>>{
  'Acer': ['Aspire', 'Nitro', 'TravelMate'],
  'Apple': ['MacBook Air', 'MacBook Pro', 'iMac'],
  'Asus': ['ExpertBook', 'VivoBook', 'ZenBook'],
  'Dell': ['Latitude', 'OptiPlex', 'Precision', 'XPS'],
  'HP': ['EliteBook', 'ProBook', 'ProDesk', 'ZBook'],
  'Lenovo': ['IdeaPad', 'ThinkCentre', 'ThinkPad'],
  'Microsoft': ['Surface Laptop', 'Surface Pro'],
  'Samsung': ['Galaxy Book'],
};

const equipmentModels = <String, List<String>>{
  'Bosch': ['Professional drill', 'Grinder'],
  'Caterpillar': ['Excavator', 'Loader', 'Generator'],
  'Generac': ['Generator'],
  'Hilti': ['Drill', 'Breaker'],
  'JCB': ['Backhoe', 'Telehandler'],
  'Komatsu': ['Excavator', 'Forklift'],
  'Makita': ['Drill', 'Saw'],
};

const bahrainInsurers = <String>[
  'Al Ahlia Insurance',
  'Arabia Insurance',
  'AXA Insurance',
  'Bahrain Kuwait Insurance',
  'Bahrain National Insurance',
  'Gulf Union Insurance',
  'Medgulf Takaful',
  'New India Assurance',
  'Royal & Sun Alliance',
  'Saudi Arabian Insurance',
  'Saudi National Insurance',
  'Solidarity General Takaful',
  'T\'azur',
  'Takaful International',
];

List<String> catalogNames(Map<String, List<String>> catalog) {
  final names = catalog.keys.toList();
  names.sort();
  return names;
}

List<String> modelsFor(Map<String, List<String>> catalog, String? make) {
  if (make == null || make == addChoice) {
    return const [];
  }
  return catalog[make] ?? const [];
}
