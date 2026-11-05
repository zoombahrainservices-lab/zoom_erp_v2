import 'package:flutter/material.dart';

import 'date_fields.dart';
import 'field_error.dart';
import 'ledger_page.dart';
import 'zoom_design.dart';

/// Live sample of the controls every screen should use.
class DesignScreen extends StatefulWidget {
  const DesignScreen({super.key});

  @override
  State<DesignScreen> createState() => _DesignScreenState();
}

class _DesignScreenState extends State<DesignScreen> {
  var _area = 'Bills';

  @override
  Widget build(BuildContext context) {
    return LedgerPage(
      title: 'Design',
      embedded: true,
      children: [
        const Text(
          'Build new screens from these controls. Keep the gaps, button roles, and table below. Do not add a one-off padding, colour, or button height.',
          style: ZoomType.body,
        ),
        const SizedBox(height: ZoomSpace.section),
        const ZoomSection(
          title: 'Spacing',
          note: 'These are the only gaps. Fields stack inside a card. Buttons sit in a row.',
          child: ZoomTable(
            headers: ['Use', 'Gap'],
            rows: [
              ['Choice chips', '8'],
              ['Buttons in a row', '12'],
              ['Fields in a card', '16'],
              ['Sections on a page', '16'],
              ['Page padding', '24'],
              ['Button height', '40, toolbar 44'],
              ['Table row', '40'],
              ['Corner radius', '8, chips 6'],
            ],
          ),
        ),
        const SizedBox(height: ZoomSpace.section),
        ZoomSection(
          title: 'Buttons',
          note: 'One light-blue primary per form row. Outline is the other action. Cancel is quiet. Delete is danger text. Filters use the shorter dark toolbar button.',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ZoomButtonRow(
                expand: true,
                children: [
                  ZoomOutlineButton(label: 'Save draft', onPressed: () {}),
                  ZoomPrimaryButton(label: 'Post', onPressed: () {}),
                ],
              ),
              const SizedBox(height: ZoomSpace.button),
              ZoomButtonRow(
                children: [
                  ZoomToolbarButton(label: 'Run report', onPressed: () {}),
                  ZoomOutlineButton(label: 'Download Excel', onPressed: () {}),
                  ZoomQuietButton(label: 'Cancel', onPressed: () {}),
                  ZoomDangerButton(label: 'Delete', onPressed: () {}),
                  const ZoomPrimaryButton(label: 'Post', onPressed: null),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: ZoomSpace.section),
        ZoomSection(
          title: 'Choices',
          note: 'Use ZoomChoiceBar for the areas of a page. Selected is light blue. The rest are white with a grey border. Gap is 8.',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ZoomChoiceBar(
                key: const Key('design-choices'),
                options: const ['Bills', 'Expenses', 'Payments'],
                selected: _area,
                onSelected: (value) => setState(() => _area = value),
              ),
              const SizedBox(height: ZoomSpace.chip),
              Text('Showing $_area', style: ZoomType.muted),
            ],
          ),
        ),
        const SizedBox(height: ZoomSpace.section),
        ZoomSection(
          title: 'Form',
          note: 'A form sits on the grey card. Fields are 16 apart. The error is 13, semibold, and sits above the field.',
          child: ZoomFormCard(
            title: 'New bill',
            note: 'Enter the supplier, what you bought, and the price.',
            children: [
              TextField(
                decoration: labeledDecoration(
                  'Supplier invoice reference',
                  helper: 'From the supplier’s document.',
                ),
              ),
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const FieldErrorText('Choose a supplier.'),
                  TextField(
                    decoration: labeledDecoration(
                      'Supplier',
                      error: 'Choose a supplier.',
                    ),
                  ),
                ],
              ),
              ZoomButtonRow(
                expand: true,
                children: [
                  ZoomOutlineButton(label: 'Save draft', onPressed: () {}),
                  ZoomPrimaryButton(label: 'Post', onPressed: () {}),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: ZoomSpace.section),
        ZoomSection(
          title: 'Record',
          note: 'A saved document is a white card. The title is the number. The muted line is the state and amount.',
          child: ZoomRecordCard(
            title: 'BILL-00012  Harbour Supplies',
            detail: 'posted   125.000   open 0.000',
            children: [
              ZoomButtonRow(
                children: [ZoomQuietButton(label: 'Open', onPressed: () {})],
              ),
            ],
          ),
        ),
        const SizedBox(height: ZoomSpace.section),
        const ZoomSection(
          title: 'Table',
          note: 'Header row is pale blue-grey, labels are dark blue and bold, rows are 40 tall, and the grid border is the same grey as cards. Amounts align right.',
          child: ZoomTable(
            headers: const ['Date', 'Number', 'Description', 'Debit', 'Credit'],
            amountFrom: 3,
            rows: const [
              ['01/11/2026', 'BILL-00012', 'Paper', '25.000', ''],
              ['02/11/2026', 'PAY-0004', 'Bank', '', '25.000'],
            ],
          ),
        ),
        const SizedBox(height: ZoomSpace.section),
        const ZoomSection(
          title: 'Messages',
          note: 'A page error uses the ledger error. An empty table says what is missing in the body style.',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              LedgerErrorText('Could not load bills.'),
              const SizedBox(height: ZoomSpace.chip),
              const ZoomTable(
                headers: ['Date', 'Number'],
                rows: [],
                empty: 'No bills in this period.',
              ),
            ],
          ),
        ),
      ],
    );
  }
}
