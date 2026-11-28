import 'package:flutter/material.dart';

import 'date_fields.dart';
import 'ledger_api.dart';
import 'ui/zoom_list_view.dart';
import 'zoom_design.dart';

/// The posted journal behind a document, read only. Documents never edit
/// their journal: corrections and reversals are separate documents.
class JournalItemsView extends StatefulWidget {
  const JournalItemsView({
    required this.ledger,
    required this.token,
    required this.companyId,
    required this.journalIds,
    super.key,
  });

  final LedgerApi ledger;
  final String token;
  final String companyId;

  /// The posting journal first, then any reversal.
  final List<String> journalIds;

  @override
  State<JournalItemsView> createState() => _JournalItemsViewState();
}

class _JournalItemsViewState extends State<JournalItemsView> {
  List<JournalEntry> _journals = const [];
  var _loading = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (widget.journalIds.isEmpty) {
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final journals = <JournalEntry>[
        for (final id in widget.journalIds)
          await widget.ledger.journal(widget.token, widget.companyId, id),
      ];
      if (!mounted) {
        return;
      }
      setState(() {
        _journals = journals;
        _loading = false;
      });
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _loading = false;
        _error = error.message;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.journalIds.isEmpty) {
      return const Text(
        'Nothing is posted yet. Journal items appear when the document is issued or posted.',
        key: Key('journal-items-none'),
        style: ZoomType.muted,
      );
    }
    if (_journals.isEmpty) {
      return ZoomListView<JournalLine>(
        columns: const [],
        rows: const [],
        loading: _loading,
        error: _error,
        onRetry: _load,
      );
    }
    return Column(
      key: const Key('journal-items'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final journal in _journals) ...[
          Text(
            [
              journal.postedNumber == null
                  ? 'Draft journal'
                  : 'Journal ${journal.postedNumber}',
              if (dateFromApi(journal.accountingDate ?? '') != null)
                dateToDisplay(dateFromApi(journal.accountingDate!)!),
              if (journal.reversalOfJournalId != null) 'reversal',
              if (journal.reversedByJournalId != null) 'reversed',
            ].join(' · '),
            style: ZoomType.sectionTitle,
          ),
          const SizedBox(height: 6),
          ZoomListView<JournalLine>(
            columns: [
              ZoomColumn(
                id: 'account',
                label: 'Account',
                text: (line) => '${line.accountCode} ${line.accountName}',
                width: 220,
                flex: 2,
              ),
              ZoomColumn(
                id: 'label',
                label: 'Label',
                text: (line) => line.description,
                width: 200,
                flex: 2,
              ),
              ZoomColumn(
                id: 'debit',
                label: 'Debit',
                text: (line) => line.debit,
                numeric: true,
                width: 110,
              ),
              ZoomColumn(
                id: 'credit',
                label: 'Credit',
                text: (line) => line.credit,
                numeric: true,
                width: 110,
              ),
            ],
            rows: journal.lines,
            totals: {
              'debit': journal.debitTotal,
              'credit': journal.creditTotal,
            },
          ),
          const SizedBox(height: 12),
        ],
      ],
    );
  }
}
