import 'package:flutter/material.dart';

import 'company_details.dart';
import 'connection_screen.dart';
import 'document_images.dart';
import 'document_marks_panel.dart';
import 'ledger_api.dart';
import 'sales_api.dart';
import 'shell/zoom_nav.dart';
import 'verticals.dart';
import 'zoom_design.dart';

class CompaniesScreen extends StatefulWidget {
  const CompaniesScreen({
    super.key,
    this.verticals,
    this.api,
    this.sales,
    this.token,
    this.companyId,
    this.role = '',
  });

  final List<Vertical>? verticals;
  final LedgerApi? api;
  final SalesApi? sales;
  final String? token;
  final String? companyId;
  final String role;

  @override
  State<CompaniesScreen> createState() => _CompaniesScreenState();
}

class _CompaniesScreenState extends State<CompaniesScreen> {
  Future<List<Vertical>>? _loaded;
  String _logoAsset = officialGroupLogoAsset;

  @override
  void initState() {
    super.initState();
    final api = widget.api;
    final token = widget.token;
    final companyId = widget.companyId;
    if (widget.verticals == null &&
        api != null &&
        token != null &&
        companyId != null) {
      _loaded = _readRegistry(api, token, companyId);
      _readLogo(api, token, companyId);
    }
  }

  Future<void> _readLogo(LedgerApi api, String token, String companyId) async {
    try {
      final appearance = await api.documentAppearance(token, companyId);
      if (!mounted) {
        return;
      }
      setState(() => _logoAsset = appearanceLogoAsset(appearance));
    } on LedgerException {
      // The official group logo stays in place until a company logo can be read.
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

  bool get _showDetails =>
      widget.sales != null && widget.token != null && widget.companyId != null;

  Widget _withDetails(Widget matrix) {
    if (!_showDetails) {
      return matrix;
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        CompanyDetailsSection(
          sales: widget.sales,
          token: widget.token!,
          companyId: widget.companyId!,
          canEdit: widget.role == 'company_administrator',
        ),
        const SizedBox(height: ZoomSpace.section),
        matrix,
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final supplied = widget.verticals;
    if (supplied != null) {
      return _withDetails(
        _CompaniesMatrix(verticals: supplied, logoAsset: _logoAsset),
      );
    }
    return FutureBuilder<List<Vertical>>(
      future: _loaded,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return _withDetails(
            const Text(
              'The reference registry could not be loaded.',
              style: TextStyle(color: Color(0xFF8C3A3A)),
            ),
          );
        }
        if (!snapshot.hasData) {
          return _withDetails(const Text('Loading reference codes.'));
        }
        return _withDetails(
          _CompaniesMatrix(verticals: snapshot.data!, logoAsset: _logoAsset),
        );
      },
    );
  }
}

class _CompaniesMatrix extends StatelessWidget {
  const _CompaniesMatrix({required this.verticals, required this.logoAsset});

  final List<Vertical> verticals;
  final String logoAsset;

  @override
  Widget build(BuildContext context) {
    final history = historicalVerticals(verticals);
    final other = unplacedVerticals(verticals);
    final inShell = ZoomNav.maybeOf(context) != null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!inShell) ...[
          const Text('Companies', style: ZoomType.pageTitle),
          const SizedBox(height: 4),
        ],
        const Text(
          'Commercial registrations of Zoom Group of Companies, with the verticals under each one.',
          style: ZoomType.muted,
        ),
        const SizedBox(height: ZoomSpace.section),
        _GroupCard(logoAsset: logoAsset),
        for (final registration in licensedRegistrations) ...[
          const SizedBox(height: ZoomSpace.section),
          _RegistrationCard(
            registration: registration,
            verticals: verticalsForRegistration(registration, verticals),
            logoAsset: logoAsset,
          ),
        ],
        if (history.isNotEmpty) ...[
          const SizedBox(height: ZoomSpace.section),
          _VerticalSection(
            title: 'Group history',
            detail: 'Events and education are part of the Group’s history. zoombahrain.co does not place them under a commercial registration.',
            verticals: history,
            logoAsset: logoAsset,
          ),
        ],
        if (other.isNotEmpty) ...[
          const SizedBox(height: ZoomSpace.section),
          _VerticalSection(
            title: 'Other verticals',
            detail: 'These codes are not placed under a published commercial registration.',
            verticals: other,
            logoAsset: logoAsset,
          ),
        ],
      ],
    );
  }
}

class _GroupCard extends StatelessWidget {
  const _GroupCard({required this.logoAsset});

  final String logoAsset;

  @override
  Widget build(BuildContext context) {
    final group = groupHeadquarters;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: ZoomColors.surface,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: ZoomColors.line),
      ),
      child: Padding(
        padding: const EdgeInsets.all(ZoomSpace.page),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(group.name, style: ZoomType.sectionTitle),
            const SizedBox(height: 8),
            SvgLogo(asset: logoAsset),
            const SizedBox(height: 6),
            Text(group.founded, style: ZoomType.body),
            Text(group.management, style: ZoomType.body),
            const SizedBox(height: ZoomSpace.field),
            Text(group.address, style: ZoomType.body),
            const SizedBox(height: 4),
            Text(group.phones.join('  ·  '), style: ZoomType.body),
            Text(group.email, style: ZoomType.body),
            Text(group.hours, style: ZoomType.muted),
            const SizedBox(height: 4),
            Text(
              group.website.replaceFirst(RegExp(r'^https?://'), ''),
              style: const TextStyle(color: zoomLightBlue, fontSize: 14),
            ),
          ],
        ),
      ),
    );
  }
}

class _RegistrationCard extends StatelessWidget {
  const _RegistrationCard({
    required this.registration,
    required this.verticals,
    required this.logoAsset,
  });

  final CommercialRegistration registration;
  final List<Vertical> verticals;
  final String logoAsset;

  @override
  Widget build(BuildContext context) {
    return _VerticalSection(
      title: registration.legalName,
      eyebrow: 'C.R. ${registration.number}',
      detail: registration.note.isEmpty
          ? registration.activity
          : '${registration.activity}. ${registration.note}',
      verticals: verticals,
      logoAsset: logoAsset,
      emptyLabel: 'No vertical in the current reference list sits under this registration.',
    );
  }
}

class _VerticalSection extends StatelessWidget {
  const _VerticalSection({
    required this.title,
    required this.detail,
    required this.verticals,
    required this.logoAsset,
    this.eyebrow = '',
    this.emptyLabel = '',
  });

  final String title;
  final String detail;
  final List<Vertical> verticals;
  final String logoAsset;
  final String eyebrow;
  final String emptyLabel;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: ZoomColors.surface,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: ZoomColors.line),
      ),
      child: Padding(
        padding: const EdgeInsets.all(ZoomSpace.page),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (eyebrow.isNotEmpty) ...[
              Text(
                eyebrow,
                key: Key('cr-${eyebrow.replaceFirst('C.R. ', '')}'),
                style: const TextStyle(
                  color: zoomLightBlue,
                  fontWeight: FontWeight.w700,
                  fontSize: 13,
                  letterSpacing: 0.4,
                ),
              ),
              const SizedBox(height: 4),
            ],
            Text(title, style: ZoomType.sectionTitle),
            const SizedBox(height: 4),
            Text(detail, style: ZoomType.muted),
            const SizedBox(height: ZoomSpace.field),
            if (verticals.isEmpty)
              Text(emptyLabel, style: ZoomType.body)
            else
              _VerticalTable(verticals: verticals, logoAsset: logoAsset),
          ],
        ),
      ),
    );
  }
}

class _VerticalTable extends StatelessWidget {
  const _VerticalTable({required this.verticals, required this.logoAsset});

  final List<Vertical> verticals;
  final String logoAsset;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: Table(
        border: TableBorder.all(color: ZoomColors.line),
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
            decoration: BoxDecoration(color: ZoomColors.heading),
            children: [
              _Head('Code'),
              _Head('Vertical'),
              _Head('Logo'),
              _Head('Short description'),
              _Head('Webpage'),
            ],
          ),
          for (var index = 0; index < verticals.length; index += 1)
            TableRow(
              decoration: BoxDecoration(
                color: index.isOdd ? ZoomColors.card : ZoomColors.surface,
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
                      child: SvgLogo(asset: logoAsset, height: 32),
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
                    style: const TextStyle(color: zoomLightBlue, height: 1.35),
                  ),
                ),
              ],
            ),
        ],
      ),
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
      child: Text(label, style: ZoomType.tableHeader),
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
