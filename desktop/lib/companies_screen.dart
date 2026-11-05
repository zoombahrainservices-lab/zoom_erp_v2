import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

import 'connection_screen.dart';
import 'ledger_api.dart';
import 'verticals.dart';

class CompaniesScreen extends StatefulWidget {
  const CompaniesScreen({
    super.key,
    this.verticals,
    this.api,
    this.token,
    this.companyId,
  });

  final List<Vertical>? verticals;
  final LedgerApi? api;
  final String? token;
  final String? companyId;

  @override
  State<CompaniesScreen> createState() => _CompaniesScreenState();
}

class _CompaniesScreenState extends State<CompaniesScreen> {
  Future<List<Vertical>>? _loaded;

  @override
  void initState() {
    super.initState();
    final api = widget.api;
    final token = widget.token;
    final companyId = widget.companyId;
    if (widget.verticals == null && api != null && token != null && companyId != null) {
      _loaded = _readRegistry(api, token, companyId);
    }
  }

  Future<List<Vertical>> _readRegistry(
    LedgerApi api,
    String token,
    String companyId,
  ) async {
    final rows = await api.referenceCodes(token, companyId);
    return [
      for (final row in rows)
        () {
          final code = '${row['code']}';
          final presented = presentationForCode(code);
          final name = row['name'];
          return Vertical(
            id: presented.id,
            code: code,
            name: name is String && name.isNotEmpty ? name : presented.name,
            description: presented.description,
            website: presented.website,
            logoAsset: presented.logoAsset,
          );
        }(),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final supplied = widget.verticals;
    if (supplied != null) {
      return _CompaniesMatrix(verticals: supplied);
    }
    return FutureBuilder<List<Vertical>>(
      future: _loaded,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return const Text(
            'The reference registry could not be loaded.',
            style: TextStyle(color: Color(0xFF8C3A3A)),
          );
        }
        if (!snapshot.hasData) {
          return const Text('Loading reference codes.');
        }
        return _CompaniesMatrix(verticals: snapshot.data!);
      },
    );
  }
}

class _CompaniesMatrix extends StatelessWidget {
  const _CompaniesMatrix({required this.verticals});

  final List<Vertical> verticals;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text(
          'Companies',
          style: TextStyle(
            color: zoomDarkBlue,
            fontSize: 26,
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(height: 4),
        const Text(
          'Company matrix. Three-letter codes for mapping across the ERP.',
          style: TextStyle(color: Color(0xFF5C6B73)),
        ),
        const SizedBox(height: 16),
        DecoratedBox(
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: const Color(0xFFD5DEE3)),
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: Table(
              columnWidths: const {
                0: FixedColumnWidth(76),
                1: FixedColumnWidth(210),
                2: FixedColumnWidth(196),
                3: FlexColumnWidth(3),
                4: FlexColumnWidth(2),
              },
              defaultVerticalAlignment: TableCellVerticalAlignment.middle,
              children: [
                const TableRow(
                  decoration: BoxDecoration(color: Color(0xFFF4F8FA)),
                  children: [
                    _Head('Code'),
                    _Head('Name'),
                    _Head('Logo'),
                    _Head('Short description'),
                    _Head('Main content webpage'),
                  ],
                ),
                for (var index = 0; index < verticals.length; index += 1)
                  TableRow(
                    decoration: BoxDecoration(
                      color: index.isOdd
                          ? const Color(0xFFF8FBFC)
                          : Colors.white,
                      border: const Border(
                        top: BorderSide(color: Color(0xFFE4EAEE)),
                      ),
                    ),
                    children: [
                      _Cell(
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 3,
                            ),
                            decoration: BoxDecoration(
                              color: const Color(0xFFE7F4FA),
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(
                              verticals[index].code,
                              style: const TextStyle(
                                color: zoomDarkBlue,
                                fontWeight: FontWeight.w700,
                                fontSize: 12,
                                letterSpacing: 0.3,
                              ),
                            ),
                          ),
                        ),
                      ),
                      _Cell(
                        child: Text(
                          verticals[index].name,
                          style: const TextStyle(
                            fontWeight: FontWeight.w600,
                            height: 1.3,
                          ),
                        ),
                      ),
                      _Cell(
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: SizedBox(
                            width: 168,
                            height: 32,
                            child: SvgPicture.asset(
                              verticals[index].logoAsset,
                              fit: BoxFit.contain,
                              alignment: Alignment.centerLeft,
                            ),
                          ),
                        ),
                      ),
                      _Cell(
                        child: Text(
                          verticals[index].description,
                          style: const TextStyle(
                            color: Color(0xFF3E4C53),
                            height: 1.35,
                          ),
                        ),
                      ),
                      _Cell(
                        child: Text(
                          verticals[index].website.replaceFirst(
                            RegExp(r'^https?://'),
                            '',
                          ),
                          style: const TextStyle(
                            color: zoomLightBlue,
                            height: 1.35,
                          ),
                        ),
                      ),
                    ],
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _Head extends StatelessWidget {
  const _Head(this.label);

  final String label;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
      child: Text(
        label,
        style: const TextStyle(
          fontWeight: FontWeight.w700,
          fontSize: 13,
          color: zoomDarkBlue,
        ),
      ),
    );
  }
}

class _Cell extends StatelessWidget {
  const _Cell({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
      child: child,
    );
  }
}
