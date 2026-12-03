import 'package:flutter/services.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import 'local_files_types.dart';
import 'money.dart';
import 'report_excel.dart';

/// Detail sections of the internal report, in the order the server sends them.
const internalReportSections = [
  ('income', 'Income'),
  ('expenses', 'Operating expenses'),
  ('capital', 'Capital purchases'),
  ('cash', 'Cash'),
  ('outstanding', 'Outstanding'),
];

/// A whole calendar month reads `2026-03`; any other custom range reads
/// `2026-03-01_to_2026-03-15`; the full project reads `Full_to_2026-03-31`.
String projectReportPeriodTag(Map<String, dynamic> period) {
  final from = '${period['from'] ?? ''}';
  final to = '${period['to'] ?? ''}';
  if (period['basis'] != 'custom' || from.isEmpty) {
    return 'Full_to_$to';
  }
  final start = DateTime.tryParse(from);
  final end = DateTime.tryParse(to);
  if (start != null &&
      end != null &&
      start.day == 1 &&
      start.year == end.year &&
      start.month == end.month &&
      end.add(const Duration(days: 1)).month != end.month) {
    return from.substring(0, 7);
  }
  return '${from}_to_$to';
}

String _filePart(Object? value) => '${value ?? ''}'
    .trim()
    .replaceAll(RegExp(r'\s+'), '_')
    .replaceAll(RegExp(r'[<>:"/\\|?*]'), '-');

String _companyPart(Map<String, dynamic> report) {
  final named = _filePart(_map(report['company'])['name']);
  if (named.isNotEmpty) {
    return named;
  }
  return _filePart(_map(report['issuer'])['legal_name']);
}

String internalReportFilename(Map<String, dynamic> report, String extension) {
  final project = _map(report['project']);
  return sanitizeDownloadName(
    '${_companyPart(report)}_Project_${_filePart(project['code'])}_'
    'Internal_Financial_Report_'
    '${projectReportPeriodTag(_map(report['period']))}.$extension',
  );
}

String completeReportFilename(Map<String, dynamic> report) {
  final project = _map(report['project']);
  return sanitizeDownloadName(
    '${_companyPart(report)}_Project_${_filePart(project['code'])}_'
    'Complete_Report_${projectReportPeriodTag(_map(report['period']))}.pdf',
  );
}

String portfolioFilename(Map<String, dynamic> report, String extension) {
  return sanitizeDownloadName(
    '${_companyPart(report)}_Portfolio_All_Projects_Summary_'
    '${projectReportPeriodTag(_map(report['period']))}.$extension',
  );
}

String clientStatementFilename(Map<String, dynamic> statement) {
  final project = _map(statement['project']);
  final client = _map(statement['client']);
  return sanitizeDownloadName(
    '${_companyPart(statement)}_Project_${_filePart(project['code'])}_'
    'Client_Statement_${_filePart(client['name'])}_'
    '${projectReportPeriodTag(_map(statement['period']))}.pdf',
  );
}

/// Which books the report covers, as the server describes them.
String reportScopeText(Map<String, dynamic> report) {
  final scope = report['scope'];
  if (scope is Map) {
    return _text(scope['note'], empty: _text(scope['kind']));
  }
  return _text(scope);
}

/// The summary lines shared by the screen, the PDF and the workbook.
List<(String, String)> internalSummaryLines(Map<String, dynamic> report) {
  final summary = _map(report['summary']);
  final margin = '${summary['margin'] ?? '—'}';
  return [
    ('Posted income', _money(summary['posted_income'])),
    ('Operating expenses', _money(summary['operating_expenses'])),
    ('Operating profit', _money(summary['operating_profit'])),
    ('Margin %', margin),
    (
      'Capital purchases (not in operating profit)',
      _money(summary['capital_purchases']),
    ),
    ('Cash received in period', _money(summary['cash_received'])),
    ('Cash paid in period', _money(summary['cash_paid'])),
    ('Net cash in period', _money(summary['net_cash'])),
    if (summary['start_balances_as_of'] != null) ...[
      (
        'Receivables brought forward (${summary['start_balances_as_of']})',
        _money(summary['receivables_at_start']),
      ),
      (
        'Payables brought forward (${summary['start_balances_as_of']})',
        _money(summary['payables_at_start']),
      ),
    ],
    (
      'Receivables outstanding (${summary['outstanding_as_of']})',
      _money(summary['receivables_outstanding']),
    ),
    (
      'Payables outstanding (${summary['outstanding_as_of']})',
      _money(summary['payables_outstanding']),
    ),
  ];
}

/// Column headings of a detail section; the amount is always last.
List<String> internalSectionHeaders(String section) => switch (section) {
  'cash' => const [
    'Date',
    'Document',
    'Type',
    'Direction',
    'Customer / supplier',
    'Amount (BHD)',
  ],
  'outstanding' => const [
    'Document date',
    'Document',
    'Type',
    'Owed',
    'Customer / supplier',
    'Open amount (BHD)',
  ],
  _ => const [
    'Date',
    'Document',
    'Type',
    'Description',
    'Customer / supplier',
    'Category',
    'Amount (BHD)',
  ],
};

List<List<String>> internalSectionRows(String section, Object? rows) {
  return [
    for (final row in _maps(rows))
      switch (section) {
        'cash' => [
          _text(row['accounting_date']),
          _text(row['document_number']),
          documentKindLabel(_text(row['document_kind'])),
          row['direction'] == 'paid' ? 'Paid' : 'Received',
          _text(row['party_name']),
          _money(row['amount']),
        ],
        'outstanding' => [
          _text(row['accounting_date']),
          _text(row['document_number']),
          documentKindLabel(_text(row['document_kind'])),
          row['side'] == 'supplier' ? 'Payable' : 'Receivable',
          _text(row['party_name']),
          _money(row['amount']),
        ],
        _ => [
          _text(row['accounting_date']),
          _text(row['document_number']),
          documentKindLabel(_text(row['document_kind'])),
          _text(row['description']),
          _text(row['party_name']),
          _text(row['category']),
          _money(row['amount']),
        ],
      },
  ];
}

/// What each detail section adds up to, as the server reported it.
String internalSectionTotal(String section, Map<String, dynamic> report) {
  final summary = _map(report['summary']);
  return switch (section) {
    'income' => 'Total posted income: ${_money(summary['posted_income'])}',
    'expenses' =>
      'Total operating expenses: ${_money(summary['operating_expenses'])}',
    'capital' =>
      'Total capital purchases: ${_money(summary['capital_purchases'])}',
    'cash' =>
      'Received: ${_money(summary['cash_received'])}  Paid: ${_money(summary['cash_paid'])}',
    _ =>
      'Receivables: ${_money(summary['receivables_outstanding'])}  Payables: ${_money(summary['payables_outstanding'])}',
  };
}

String documentKindLabel(String kind) => switch (kind) {
  'sales_invoice' => 'Invoice',
  'customer_credit' => 'Credit note',
  'customer_charge' => 'Additional charge',
  'supplier_bill' => 'Supplier bill',
  'direct_expense' => 'Expense',
  'supplier_credit' => 'Supplier credit',
  'supplier_charge' => 'Supplier charge',
  'customer_receipt' => 'Receipt',
  'customer_refund' => 'Refund',
  'supplier_payment' => 'Supplier payment',
  '' => '',
  _ => kind[0].toUpperCase() + kind.substring(1).replaceAll('_', ' '),
};

List<String> _reportDetails(Map<String, dynamic> report) {
  final company = _map(report['company']);
  final project = _map(report['project']);
  final period = _map(report['period']);
  return [
    '${company['name'] ?? ''} · Project ${project['code'] ?? ''} ${project['name'] ?? ''}'
        .trim(),
    'Period: ${period['label'] ?? ''} · ${reportScopeText(report)} · Amounts in BHD',
  ];
}

/// Summary sheet first, then one filterable sheet per detail section.
Uint8List buildInternalReportXlsx(Map<String, dynamic> report) {
  final sections = _map(report['sections']);
  final summary = internalSummaryLines(report);
  final categories = _maps(report['expense_categories']);
  return buildWorkbook([
    ExcelSheet(
      name: 'Summary',
      title: 'Internal Project Financial Report',
      details: [
        ..._reportDetails(report),
        'Internal use only. Not for clients.',
      ],
      headers: const ['Item', 'Amount (BHD)'],
      rows: [
        for (final (label, amount) in summary) [label, amount],
        const ['', ''],
        const ['Operating expenses by category', ''],
        for (final row in categories)
          [
            _text(row['category'], empty: 'Uncategorised'),
            _money(row['amount']),
          ],
        const ['', ''],
        ['Basis: ${report['basis'] ?? ''}', ''],
        ['${report['project_note'] ?? ''}', ''],
      ],
      boldRows: {2, summary.length + 1},
      amountFrom: 1,
      widths: const [64, 18],
    ),
    for (final (section, title) in internalReportSections)
      ExcelSheet(
        name: title,
        title: title,
        details: [
          ..._reportDetails(report),
          '${internalSectionTotal(section, report)} · ${_map(sections[section])['total_rows'] ?? 0} lines',
        ],
        headers: internalSectionHeaders(section),
        rows: internalSectionRows(section, _map(sections[section])['rows']),
        amountFrom: internalSectionHeaders(section).length - 1,
      ),
  ]);
}

final _navy = PdfColor.fromHex('#0E4F6B');
final _pale = PdfColor.fromHex('#F3F6F8');
final _rule = PdfColor.fromHex('#D5DEE3');

/// Summary on the first page; each detail section after it with headings that
/// repeat on every page.
Future<Uint8List> buildInternalReportPdf(
  Map<String, dynamic> report, {
  Uint8List? logoPng,
}) async {
  final company = _map(report['company']);
  final project = _map(report['project']);
  final period = _map(report['period']);
  final sections = _map(report['sections']);
  final categories = _maps(report['expense_categories']);
  final document = pw.Document(
    title: 'Internal Project Financial Report ${project['code'] ?? ''}',
  );
  document.addPage(
    pw.MultiPage(
      pageFormat: PdfPageFormat.a4,
      margin: const pw.EdgeInsets.fromLTRB(32, 24, 32, 20),
      footer: (context) => pw.Row(
        children: [
          pw.Text(
            'Internal use only · ${project['code'] ?? ''} · ${period['label'] ?? ''}',
            style: const pw.TextStyle(fontSize: 7),
          ),
          pw.Spacer(),
          pw.Text(
            'Page ${context.pageNumber} of ${context.pagesCount}',
            style: const pw.TextStyle(fontSize: 7),
          ),
        ],
      ),
      build: (context) => [
        pw.Row(
          crossAxisAlignment: pw.CrossAxisAlignment.center,
          children: [
            pw.Expanded(
              child: pw.Column(
                crossAxisAlignment: pw.CrossAxisAlignment.start,
                children: [
                  _banner('INTERNAL PROJECT FINANCIAL REPORT'),
                  pw.SizedBox(height: 4),
                  pw.Text(
                    'Internal use only. Not for clients.',
                    style: pw.TextStyle(fontSize: 8, color: _navy),
                  ),
                ],
              ),
            ),
            if (logoPng != null) ...[
              pw.SizedBox(width: 16),
              pw.SizedBox(
                width: 150,
                height: 30,
                child: pw.Image(
                  pw.MemoryImage(logoPng),
                  fit: pw.BoxFit.contain,
                ),
              ),
            ],
          ],
        ),
        pw.SizedBox(height: 10),
        _labelTable([
          ['Company', _text(company['name'], empty: '-')],
          ['Project', '${project['code'] ?? ''} · ${project['name'] ?? ''}'],
          ['Period', _text(period['label'])],
          ['Scope', reportScopeText(report)],
          ['Currency', 'BHD'],
        ]),
        pw.SizedBox(height: 10),
        _heading('Summary'),
        _amountTable(
          [
            // The built-in PDF font has no em dash.
            for (final (label, amount) in internalSummaryLines(report))
              (label, amount == '—' ? '-' : amount),
          ],
          strong: {2},
        ),
        pw.SizedBox(height: 10),
        _heading('Operating expenses by category'),
        _amountTable(
          [
            for (final row in categories)
              (
                _text(row['category'], empty: 'Uncategorised'),
                _money(row['amount']),
              ),
            (
              'Total operating expenses',
              _money(_map(report['summary'])['operating_expenses']),
            ),
          ],
          strong: {categories.length},
        ),
        pw.SizedBox(height: 8),
        pw.Text(
          '${report['basis'] ?? ''}',
          style: const pw.TextStyle(fontSize: 7),
        ),
        pw.SizedBox(height: 3),
        pw.Text(
          '${report['project_note'] ?? ''}',
          style: const pw.TextStyle(fontSize: 7),
        ),
        for (final (section, title) in internalReportSections) ...[
          if (section == 'income') pw.NewPage(),
          pw.SizedBox(height: 10),
          _heading(
            '$title · ${_map(sections[section])['total_rows'] ?? 0} lines · '
            '${internalSectionTotal(section, report)}',
          ),
          _detailTable(
            internalSectionHeaders(section),
            internalSectionRows(section, _map(sections[section])['rows']),
          ),
        ],
      ],
    ),
  );
  return document.save();
}

const portfolioColumns = [
  'Code',
  'Project',
  'Status',
  'Posted income',
  'Operating expenses',
  'Operating profit',
  'Margin %',
  'Capital purchases',
  'Cash received',
  'Cash paid',
  'Receivables',
  'Payables',
  'Review',
];

List<String> portfolioCells(Map<String, dynamic> row) => [
  _text(row['code']),
  _text(row['name']),
  _text(row['status'], empty: _text(row['stage'])),
  _money(row['posted_income']),
  _money(row['operating_expenses']),
  _money(row['operating_profit']),
  _text(row['margin'], empty: '—'),
  _money(row['capital_purchases']),
  _money(row['cash_received']),
  _money(row['cash_paid']),
  _money(row['receivables_outstanding']),
  _money(row['payables_outstanding']),
  row['allocation_flag'] == true ? 'Review' : '',
];

List<String> portfolioTotalCells(Map<String, dynamic> totals) => [
  'Total',
  '${totals['project_count'] ?? 0} projects',
  '',
  _money(totals['posted_income']),
  _money(totals['operating_expenses']),
  _money(totals['operating_profit']),
  _text(totals['margin'], empty: '—'),
  _money(totals['capital_purchases']),
  _money(totals['cash_received']),
  _money(totals['cash_paid']),
  _money(totals['receivables_outstanding']),
  _money(totals['payables_outstanding']),
  '',
];

Uint8List buildPortfolioXlsx(Map<String, dynamic> report) {
  final projects = _maps(report['projects']);
  final totals = _map(report['totals']);
  final rows = [
    for (final row in projects) portfolioCells(row),
    portfolioTotalCells(totals),
  ];
  return buildWorkbook([
    ExcelSheet(
      name: 'Projects',
      title: 'All Projects Summary',
      details: [
        '${_map(report['company'])['name'] ?? ''} · All projects',
        'Period: ${_map(report['period'])['label'] ?? ''} · ${reportScopeText(report)} · Amounts in BHD',
        'The total covers every matching project, including rows on other pages. Margin is total operating profit divided by total posted income.',
        'Internal use only. Not for clients.',
      ],
      headers: portfolioColumns,
      rows: rows,
      boldRows: {rows.length - 1},
      amountFrom: 3,
      widths: const [14, 28, 16, 16, 18, 18, 12, 18, 16, 14, 16, 14, 12],
    ),
  ]);
}

Future<Uint8List> buildPortfolioPdf(
  Map<String, dynamic> report, {
  Uint8List? logoPng,
}) async {
  final period = _map(report['period']);
  final projects = _maps(report['projects']);
  final totals = _map(report['totals']);
  final rows = [
    for (final row in projects) _pdfMoney(portfolioCells(row)),
    _pdfMoney(portfolioTotalCells(totals)),
  ];
  final document = pw.Document(title: 'All Projects Summary');
  document.addPage(
    pw.MultiPage(
      pageFormat: PdfPageFormat.a4.landscape,
      margin: const pw.EdgeInsets.fromLTRB(24, 20, 24, 18),
      header: (context) => context.pageNumber == 1
          ? pw.SizedBox()
          : pw.Padding(
              padding: const pw.EdgeInsets.only(bottom: 6),
              child: pw.Text(
                'All Projects Summary · ${period['label'] ?? ''} · continued',
                style: pw.TextStyle(fontSize: 8, color: _navy),
              ),
            ),
      footer: (context) => pw.Row(
        children: [
          pw.Text(
            'Internal use only · ${period['label'] ?? ''}',
            style: const pw.TextStyle(fontSize: 7),
          ),
          pw.Spacer(),
          pw.Text(
            'Page ${context.pageNumber} of ${context.pagesCount}',
            style: const pw.TextStyle(fontSize: 7),
          ),
        ],
      ),
      build: (context) => [
        _reportMasthead('ALL PROJECTS SUMMARY', 'Internal use only. Not for clients.', logoPng),
        pw.SizedBox(height: 8),
        _labelTable([
          ['Company', _text(_map(report['company'])['name'], empty: '-')],
          ['Period', _text(period['label'])],
          ['Scope', reportScopeText(report)],
          ['Projects', '${totals['project_count'] ?? projects.length}'],
          ['Currency', 'BHD'],
        ]),
        pw.SizedBox(height: 8),
        _heading('One row per project · total of every matching project'),
        _detailTable(
          portfolioColumns,
          rows,
          amountColumns: portfolioColumns.length - 3,
        ),
        pw.SizedBox(height: 6),
        pw.Text(
          'Margin is total operating profit divided by total posted income. A dash means income is zero. Company rounding remainders stay outside these project totals.',
          style: const pw.TextStyle(fontSize: 7),
        ),
      ],
    ),
  );
  return document.save();
}

List<List<String>> completeHistoryRows(Map<String, dynamic> report) {
  final sections = _map(report['sections']);
  final rows = <({String date, String reference, List<String> cells})>[];
  void add(String section, String kind) {
    for (final row in _maps(_map(sections[section])['rows'])) {
      final date = _text(row['accounting_date']);
      final reference = _text(row['document_number']);
      final movement = section == 'cash'
          ? (row['direction'] == 'paid' ? 'Cash paid' : 'Cash received')
          : kind;
      rows.add((
        date: date,
        reference: reference,
        cells: [
          date,
          reference,
          movement,
          documentKindLabel(_text(row['document_kind'])),
          _text(row['party_name']),
          _text(row['description'], empty: _text(row['category'])),
          _money(row['amount']),
        ],
      ));
    }
  }

  add('income', 'Income');
  add('expenses', 'Operating expense');
  add('capital', 'Capital purchase');
  add('cash', 'Cash');
  rows.sort((left, right) {
    final byDate = left.date.compareTo(right.date);
    if (byDate != 0) {
      return byDate;
    }
    return left.reference.compareTo(right.reference);
  });
  return [for (final row in rows) row.cells];
}

Future<Uint8List> buildCompleteReportPdf(
  Map<String, dynamic> report, {
  Uint8List? logoPng,
}) async {
  final company = _map(report['company']);
  final project = _map(report['project']);
  final profile = _map(report['profile']);
  final period = _map(report['period']);
  final clients = _maps(report['clients']);
  final categories = _maps(report['expense_categories']);
  final summary = _map(report['summary']);
  final documents = _maps(_map(report['documents'])['rows']);
  final history = _maps(report['status_history']);
  final clientNames = [
    for (final client in clients) _text(client['name']),
  ].where((name) => name.isNotEmpty).join(', ');
  final document = pw.Document(
    title: 'Complete Project Report ${project['code'] ?? ''}',
  );
  document.addPage(
    pw.MultiPage(
      pageFormat: PdfPageFormat.a4,
      margin: const pw.EdgeInsets.fromLTRB(32, 24, 32, 20),
      footer: (context) => pw.Row(
        children: [
          pw.Text(
            'Internal · ${project['code'] ?? ''} · ${period['label'] ?? ''}',
            style: const pw.TextStyle(fontSize: 7),
          ),
          pw.Spacer(),
          pw.Text(
            'Page ${context.pageNumber} of ${context.pagesCount}',
            style: const pw.TextStyle(fontSize: 7),
          ),
        ],
      ),
      build: (context) => [
        _reportMasthead(
          'COMPLETE PROJECT REPORT',
          'Internal use only. Not a client statement.',
          logoPng,
        ),
        pw.SizedBox(height: 8),
        _labelTable([
          ['Company', _text(company['name'], empty: '-')],
          ['Project', '${project['code'] ?? ''} · ${project['name'] ?? ''}'],
          ['Status', _text(profile['status'], empty: '-')],
          ['Client', clientNames.isEmpty ? _text(profile['customer_name'], empty: '-') : clientNames],
          ['Recorded', _recorded(profile)],
          ['Period', _text(period['label'])],
          ['Scope', reportScopeText(report)],
          ['Currency', 'BHD'],
        ]),
        pw.SizedBox(height: 8),
        _heading('Financial summary'),
        _amountTable(
          [
            for (final (label, amount) in internalSummaryLines(report))
              (label, amount == '—' ? '-' : amount),
          ],
          strong: {2},
        ),
        if (report['allocation_flag'] == true) ...[
          pw.SizedBox(height: 6),
          pw.Text(
            'An allocation on this project needs internal review. The figures still follow the posted project rules.',
            style: const pw.TextStyle(fontSize: 8),
          ),
        ],
        pw.NewPage(),
        _heading('Income and expenses by category'),
        _amountTable(
          [
            ('Posted income', _money(summary['posted_income'])),
            for (final row in categories)
              (
                _text(row['category'], empty: 'Uncategorised'),
                _money(row['amount']),
              ),
            ('Total operating expenses', _money(summary['operating_expenses'])),
            ('Operating profit', _money(summary['operating_profit'])),
            ('Margin %', '${summary['margin'] ?? '—'}' == '—' ? '-' : '${summary['margin']}'),
            (
              'Capital purchases (not in operating profit)',
              _money(summary['capital_purchases']),
            ),
          ],
          strong: {categories.length + 2},
        ),
        pw.NewPage(),
        _heading('Transaction history'),
        pw.Text(
          'Each amount is this project\'s share on the accounting date. Receipts and payments are cash, not a second income or expense. Reversals keep their own date and sign.',
          style: const pw.TextStyle(fontSize: 7),
        ),
        pw.SizedBox(height: 4),
        _detailTable(
          const [
            'Date',
            'Reference',
            'Movement',
            'Document',
            'Party',
            'Description',
            'Amount (BHD)',
          ],
          completeHistoryRows(report),
        ),
        pw.NewPage(),
        _heading('Outstanding at ${summary['outstanding_as_of'] ?? period['to'] ?? ''}'),
        _detailTable(
          internalSectionHeaders('outstanding'),
          internalSectionRows(
            'outstanding',
            _map(_map(report['sections'])['outstanding'])['rows'],
          ),
        ),
        pw.NewPage(),
        _heading('Linked documents you are allowed to see'),
        _detailTable(
          const ['Date', 'Reference', 'Type', 'State', 'Party', 'Currency'],
          [
            for (final row in documents)
              [
                _text(row['document_date']),
                _text(row['document_number']),
                documentKindLabel(_text(row['document_kind'])),
                _text(row['state']),
                _text(row['party_name']),
                _currency(row),
              ],
          ],
          amountColumns: 0,
        ),
        pw.SizedBox(height: 10),
        _heading('Milestones and status history'),
        pw.Text(
          '${report['milestones_note'] ?? ''}',
          style: const pw.TextStyle(fontSize: 7),
        ),
        pw.SizedBox(height: 4),
        _detailTable(
          const ['Date', 'Event', 'Record'],
          [
            for (final row in history)
              [
                _text(row['happened_on']),
                _text(row['event_type']).replaceAll('_', ' '),
                _text(row['detail']),
              ],
          ],
          amountColumns: 0,
        ),
      ],
    ),
  );
  return document.save();
}

pw.Widget _reportMasthead(String title, String note, Uint8List? logoPng) {
  return pw.Row(
    crossAxisAlignment: pw.CrossAxisAlignment.center,
    children: [
      pw.Expanded(
        child: pw.Column(
          crossAxisAlignment: pw.CrossAxisAlignment.start,
          children: [
            _banner(title),
            pw.SizedBox(height: 4),
            pw.Text(note, style: pw.TextStyle(fontSize: 8, color: _navy)),
          ],
        ),
      ),
      if (logoPng != null) ...[
        pw.SizedBox(width: 16),
        pw.SizedBox(
          width: 150,
          height: 30,
          child: pw.Image(pw.MemoryImage(logoPng), fit: pw.BoxFit.contain),
        ),
      ],
    ],
  );
}

List<String> _pdfMoney(List<String> cells) => [
  for (final cell in cells) cell == '—' ? '-' : cell,
];

String _recorded(Map<String, dynamic> profile) {
  final start = _text(profile['start_date'], empty: 'not set');
  final end = _text(profile['end_date'], empty: 'not set');
  final created = _text(profile['created_on'], empty: 'not recorded');
  return 'Created $created · planned $start to $end';
}

String _currency(Map<String, dynamic> row) {
  final code = _text(row['currency_code'], empty: 'BHD');
  final foreign = _text(row['foreign_total']);
  if (code == 'BHD' || foreign.isEmpty) {
    return 'BHD';
  }
  return '$code $foreign';
}

/// The client statement: issuer branding, this project's movements for this
/// client only, and the closing amount due or credit balance.
Future<Uint8List> buildClientStatementPdf(
  Map<String, dynamic> statement, {
  Uint8List? logoPng,
}) async {
  final letterhead = (await rootBundle.load('assets/templates/letterhead.png'))
      .buffer
      .asUint8List();
  final footer = (await rootBundle.load('assets/templates/footer.png')).buffer
      .asUint8List();
  final issuer = _text(_map(statement['issuer'])['legal_name']);
  final client = _text(_map(statement['client'])['name'], empty: '-');
  final project = _map(statement['project']);
  final period = _map(statement['period']);
  final lines = _maps(statement['lines']);
  final currencies = [
    for (final code in (statement['other_currencies'] as List? ?? const []))
      '$code',
  ];
  final document = pw.Document(title: 'Client Project Statement');
  document.addPage(
    pw.MultiPage(
      pageFormat: PdfPageFormat.a4,
      margin: const pw.EdgeInsets.fromLTRB(32, 18, 32, 14),
      footer: (context) => pw.Column(
        children: [
          pw.Text(
            'Page ${context.pageNumber} of ${context.pagesCount}',
            style: const pw.TextStyle(fontSize: 8),
            textAlign: pw.TextAlign.right,
          ),
          pw.SizedBox(height: 4),
          pw.Image(pw.MemoryImage(footer), height: 36, fit: pw.BoxFit.fitWidth),
        ],
      ),
      build: (context) => [
        pw.SizedBox(
          height: 62,
          child: pw.Row(
            children: [
              pw.Expanded(
                flex: 3,
                child: pw.Align(
                  alignment: pw.Alignment.centerLeft,
                  child: pw.Image(
                    pw.MemoryImage(letterhead),
                    height: 58,
                    fit: pw.BoxFit.contain,
                  ),
                ),
              ),
              pw.Expanded(
                flex: 2,
                child: pw.Align(
                  alignment: pw.Alignment.centerRight,
                  child: logoPng == null
                      ? pw.SizedBox(height: 32)
                      : pw.Image(
                          pw.MemoryImage(logoPng),
                          height: 32,
                          fit: pw.BoxFit.contain,
                        ),
                ),
              ),
            ],
          ),
        ),
        pw.SizedBox(height: 6),
        pw.Text(
          issuer,
          style: pw.TextStyle(
            fontSize: 11,
            fontWeight: pw.FontWeight.bold,
            color: _navy,
          ),
        ),
        pw.SizedBox(height: 8),
        pw.Row(
          crossAxisAlignment: pw.CrossAxisAlignment.start,
          children: [
            _banner('CLIENT PROJECT STATEMENT'),
            pw.Spacer(),
            pw.Container(
              width: 220,
              color: _pale,
              padding: const pw.EdgeInsets.all(8),
              child: pw.Column(
                crossAxisAlignment: pw.CrossAxisAlignment.start,
                children: [
                  _meta('Period:', _text(period['label'])),
                  _meta(
                    '${statement['closing_label'] ?? 'Closing'}:',
                    'BHD ${_money(statement['closing_amount'])}',
                  ),
                ],
              ),
            ),
          ],
        ),
        pw.SizedBox(height: 10),
        _labelTable([
          ['Client', client],
          ['Project', '${project['code'] ?? ''} · ${project['name'] ?? ''}'],
          ['Period', _text(period['label'])],
          ['Currency', 'BHD'],
          ['Opening balance', _money(statement['opening_balance'])],
        ]),
        pw.SizedBox(height: 10),
        _detailTable(
          const [
            'Date',
            'Reference',
            'Description',
            'Charge',
            'Credit / payment',
            'Balance',
          ],
          [
            for (final line in lines)
              [
                _text(line['date']),
                _text(line['reference']),
                line['original_currency'] == null
                    ? _text(line['description'])
                    : '${_text(line['description'])} (original ${line['original_currency']} ${line['original_amount']})',
                _text(line['charge']),
                _text(line['credit']),
                _money(line['balance']),
              ],
          ],
          amountColumns: 3,
          empty: 'No movements in this period.',
        ),
        pw.SizedBox(height: 8),
        pw.Align(
          alignment: pw.Alignment.centerRight,
          child: pw.SizedBox(
            width: 250,
            child: _amountTable(
              [
                ('Opening balance', _money(statement['opening_balance'])),
                ('Charges', _money(statement['total_charges'])),
                ('Credits and payments', _money(statement['total_credits'])),
                (
                  _text(statement['closing_label'], empty: 'Closing balance'),
                  'BHD ${_money(statement['closing_amount'])}',
                ),
              ],
              strong: {3},
              filled: true,
            ),
          ),
        ),
        pw.SizedBox(height: 12),
        if (currencies.isNotEmpty)
          pw.Text(
            'Some documents were issued in ${currencies.join(', ')}. Each shows its original amount; balances use the posted BHD value.',
            style: pw.TextStyle(color: _navy, fontSize: 8),
          ),
        for (final note in (statement['footnotes'] as List? ?? const []))
          pw.Text('$note', style: pw.TextStyle(color: _navy, fontSize: 8)),
      ],
    ),
  );
  return document.save();
}

pw.Widget _banner(String text) => pw.Container(
  color: _navy,
  padding: const pw.EdgeInsets.symmetric(horizontal: 18, vertical: 10),
  child: pw.Text(
    text,
    style: pw.TextStyle(
      color: PdfColors.white,
      fontSize: 14,
      fontWeight: pw.FontWeight.bold,
    ),
  ),
);

pw.Widget _heading(String text) => pw.Padding(
  padding: const pw.EdgeInsets.only(bottom: 4),
  child: pw.Text(
    text,
    style: pw.TextStyle(
      color: _navy,
      fontSize: 10,
      fontWeight: pw.FontWeight.bold,
    ),
  ),
);

pw.Widget _meta(String label, String value) => pw.Padding(
  padding: const pw.EdgeInsets.only(bottom: 2),
  child: pw.Row(
    crossAxisAlignment: pw.CrossAxisAlignment.start,
    children: [
      pw.SizedBox(
        width: 110,
        child: pw.Text(
          label,
          style: pw.TextStyle(fontSize: 8, fontWeight: pw.FontWeight.bold),
        ),
      ),
      pw.Expanded(
        child: pw.Text(value, style: const pw.TextStyle(fontSize: 8)),
      ),
    ],
  ),
);

pw.Widget _labelTable(List<List<String>> rows) => pw.Table(
  border: pw.TableBorder.all(color: _rule, width: 0.4),
  columnWidths: const {0: pw.FixedColumnWidth(110), 1: pw.FlexColumnWidth()},
  children: [
    for (final row in rows)
      pw.TableRow(
        children: [
          pw.Container(
            color: _navy,
            padding: const pw.EdgeInsets.all(4),
            child: pw.Text(
              row[0],
              style: pw.TextStyle(
                color: PdfColors.white,
                fontSize: 8,
                fontWeight: pw.FontWeight.bold,
              ),
            ),
          ),
          pw.Padding(
            padding: const pw.EdgeInsets.all(4),
            child: pw.Text(row[1], style: const pw.TextStyle(fontSize: 8)),
          ),
        ],
      ),
  ],
);

pw.Widget _amountTable(
  List<(String, String)> rows, {
  Set<int> strong = const {},
  bool filled = false,
}) => pw.Table(
  border: pw.TableBorder.all(color: _rule, width: 0.4),
  columnWidths: const {0: pw.FlexColumnWidth(), 1: pw.FixedColumnWidth(96)},
  children: [
    for (var index = 0; index < rows.length; index += 1)
      pw.TableRow(
        decoration: filled && strong.contains(index)
            ? pw.BoxDecoration(color: _navy)
            : null,
        children: [
          for (final (column, text) in [
            (0, rows[index].$1),
            (1, rows[index].$2),
          ])
            pw.Padding(
              padding: const pw.EdgeInsets.all(4),
              child: pw.Align(
                alignment: column == 1
                    ? pw.Alignment.centerRight
                    : pw.Alignment.centerLeft,
                child: pw.Text(
                  text,
                  style: pw.TextStyle(
                    fontSize: 8,
                    color: filled && strong.contains(index)
                        ? PdfColors.white
                        : PdfColors.black,
                    fontWeight: strong.contains(index)
                        ? pw.FontWeight.bold
                        : pw.FontWeight.normal,
                  ),
                ),
              ),
            ),
        ],
      ),
  ],
);

pw.Widget _detailTable(
  List<String> headers,
  List<List<String>> rows, {
  int? amountColumns,
  String empty = 'No lines in this period.',
}) {
  final amountFrom = headers.length - (amountColumns ?? 1);
  return pw.Table(
    border: pw.TableBorder.all(color: _navy, width: 0.5),
    columnWidths: {
      for (var column = 0; column < headers.length; column += 1)
        column: column >= amountFrom
            ? const pw.FixedColumnWidth(62)
            : column <= 1
            ? pw.FixedColumnWidth(column == 0 ? 50 : 122)
            : const pw.FlexColumnWidth(),
    },
    children: [
      pw.TableRow(
        repeat: true,
        decoration: pw.BoxDecoration(color: _navy),
        children: [
          for (var column = 0; column < headers.length; column += 1)
            _cell(headers[column], header: true, amount: column >= amountFrom),
        ],
      ),
      if (rows.isEmpty)
        pw.TableRow(
          children: [
            for (var column = 0; column < headers.length; column += 1)
              _cell(column == 2 ? empty : ''),
          ],
        )
      else
        for (var index = 0; index < rows.length; index += 1)
          pw.TableRow(
            decoration: index.isOdd ? pw.BoxDecoration(color: _pale) : null,
            children: [
              for (var column = 0; column < headers.length; column += 1)
                _cell(rows[index][column], amount: column >= amountFrom),
            ],
          ),
    ],
  );
}

pw.Widget _cell(String text, {bool header = false, bool amount = false}) =>
    pw.Padding(
      padding: const pw.EdgeInsets.symmetric(horizontal: 3, vertical: 3),
      child: pw.Align(
        alignment: amount ? pw.Alignment.centerRight : pw.Alignment.centerLeft,
        child: pw.Text(
          amount ? groupAmount(text) : text,
          textAlign: amount ? pw.TextAlign.right : pw.TextAlign.left,
          style: pw.TextStyle(
            color: header ? PdfColors.white : PdfColors.black,
            fontSize: 7.5,
            fontWeight: header ? pw.FontWeight.bold : pw.FontWeight.normal,
          ),
        ),
      ),
    );

Map<String, dynamic> _map(Object? value) => value is Map<String, dynamic>
    ? value
    : value is Map
    ? Map<String, dynamic>.from(value)
    : const {};

List<Map<String, dynamic>> _maps(Object? value) => [
  if (value is List)
    for (final row in value)
      if (row is Map) _map(row),
];

String _text(Object? value, {String empty = ''}) {
  final text = '${value ?? ''}'.trim();
  return text.isEmpty ? empty : text;
}

String _money(Object? value) => groupAmount(_text(value, empty: '0.000'));
