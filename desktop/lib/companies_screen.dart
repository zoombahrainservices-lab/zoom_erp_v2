import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

import 'connection_screen.dart';
import 'verticals.dart';

class CompaniesScreen extends StatelessWidget {
  const CompaniesScreen({super.key});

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
        const SizedBox(height: 6),
        const Text(
          'Company matrix. Three-letter codes for mapping across the ERP.',
        ),
        const SizedBox(height: 16),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 920),
            child: Table(
              columnWidths: const {
                0: FixedColumnWidth(72),
                1: FixedColumnWidth(220),
                2: FixedColumnWidth(180),
                3: FlexColumnWidth(2),
                4: FlexColumnWidth(2),
              },
              defaultVerticalAlignment: TableCellVerticalAlignment.middle,
              children: [
                const TableRow(
                  decoration: BoxDecoration(
                    border: Border(
                      bottom: BorderSide(color: Color(0xFFD0D7DC)),
                    ),
                  ),
                  children: [
                    _Head('Code'),
                    _Head('Name'),
                    _Head('Logo'),
                    _Head('Short description'),
                    _Head('Main content webpage'),
                  ],
                ),
                for (final company in tradingVerticals)
                  TableRow(
                    decoration: const BoxDecoration(
                      border: Border(
                        bottom: BorderSide(color: Color(0xFFE4EAEE)),
                      ),
                    ),
                    children: [
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 10),
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 4,
                            ),
                            decoration: BoxDecoration(
                              color: const Color(0xFFE7F4FA),
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Text(
                              company.code,
                              style: const TextStyle(
                                color: zoomDarkBlue,
                                fontWeight: FontWeight.w700,
                                letterSpacing: 0.4,
                              ),
                            ),
                          ),
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.only(right: 12),
                        child: Text(
                          company.name,
                          style: const TextStyle(fontWeight: FontWeight.w600),
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: SvgPicture.asset(
                            company.logoAsset,
                            height: 28,
                            fit: BoxFit.contain,
                            alignment: Alignment.centerLeft,
                          ),
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.only(right: 16),
                        child: Text(company.description),
                      ),
                      Text(
                        company.website.replaceFirst(RegExp(r'^https?://'), ''),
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
      padding: const EdgeInsets.only(bottom: 8, right: 12),
      child: Text(
        label,
        style: const TextStyle(
          fontWeight: FontWeight.w700,
          color: zoomDarkBlue,
        ),
      ),
    );
  }
}
