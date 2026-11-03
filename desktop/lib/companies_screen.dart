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
                for (var index = 0; index < tradingVerticals.length; index += 1)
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
                              tradingVerticals[index].code,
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
                          tradingVerticals[index].name,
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
                              tradingVerticals[index].logoAsset,
                              fit: BoxFit.contain,
                              alignment: Alignment.centerLeft,
                            ),
                          ),
                        ),
                      ),
                      _Cell(
                        child: Text(
                          tradingVerticals[index].description,
                          style: const TextStyle(
                            color: Color(0xFF3E4C53),
                            height: 1.35,
                          ),
                        ),
                      ),
                      _Cell(
                        child: Text(
                          tradingVerticals[index].website.replaceFirst(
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
