import 'package:flutter/material.dart';

import 'connection_screen.dart';
import 'date_fields.dart';
import 'ledger_api.dart';
import 'ledger_page.dart';

class BooksScreen extends StatefulWidget {
  const BooksScreen({
    required this.api,
    required this.token,
    required this.companyId,
    required this.companyName,
    this.onSignedOut,
    super.key,
  });

  final LedgerApi api;
  final String token;
  final String companyId;
  final String companyName;
  final VoidCallback? onSignedOut;

  @override
  State<BooksScreen> createState() => _BooksScreenState();
}

class _BooksScreenState extends State<BooksScreen> {
  final _from = TextEditingController();
  final _to = TextEditingController();
  var _report = 'Day book';
  Map<String, dynamic>? _result;
  var _busy = false;
  String? _error;

  @override
  void dispose() {
    _from.dispose();
    _to.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (_busy) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _result = null;
    });
    final from = _from.text.trim();
    final to = _to.text.trim();
    final path = switch (_report) {
      'General ledger' =>
        'reports/general-ledger?from=${Uri.encodeQueryComponent(from)}&to=${Uri.encodeQueryComponent(to)}',
      'Trial balance' =>
        'reports/trial-balance?to=${Uri.encodeQueryComponent(to)}',
      _ =>
        'reports/day-book?from=${Uri.encodeQueryComponent(from)}&to=${Uri.encodeQueryComponent(to)}',
    };
    try {
      final result = await widget.api.report(
        widget.token,
        widget.companyId,
        path,
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _result = result;
        _busy = false;
      });
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      if (error.statusCode == 401) {
        (widget.onSignedOut ?? () => Navigator.pop(context, 'signed-out'))();
        return;
      }
      setState(() {
        _result = null;
        _busy = false;
        _error = error.message;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final result = _result;
    return LedgerPage(
      title: 'Reports',
      embedded: true,
      children: [
        const Text('These lists include only saved sales and adjustments.'),
        const SizedBox(height: 12),
        ZoomChoiceBar(
          options: const ['Day book', 'General ledger', 'Trial balance'],
          selected: _report,
          onSelected: _busy
              ? null
              : (value) {
                  setState(() {
                    _report = value;
                    _result = null;
                    _error = null;
                  });
                },
        ),
        const SizedBox(height: 16),
        if (_report == 'Trial balance')
          Align(
            alignment: Alignment.centerLeft,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 280),
              child: AccountingDateField(
                controller: _to,
                label: 'As of',
                enabled: !_busy,
              ),
            ),
          )
        else
          AccountingDateRange(from: _from, to: _to, enabled: !_busy),
        const SizedBox(height: 12),
        Align(
          alignment: Alignment.centerLeft,
          child: FilledButton(
            key: const Key('books-run'),
            onPressed: _busy ? null : _load,
            style: FilledButton.styleFrom(
              backgroundColor: zoomLightBlue,
              foregroundColor: Colors.white,
              disabledBackgroundColor: zoomLightBlue.withValues(alpha: 0.55),
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              minimumSize: const Size(0, 40),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(6),
              ),
            ),
            child: const Text('Run report'),
          ),
        ),
        if (_busy) const Text('Loading report...'),
        if (_error != null) ...[
          LedgerErrorText(_error),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              key: const Key('books-retry'),
              onPressed: _busy ? null : _load,
              child: const Text('Retry'),
            ),
          ),
        ],
        if (result != null) ...[
          const SizedBox(height: 12),
          Text(result['basis'] as String? ?? ''),
          const SizedBox(height: 12),
          _table(result),
        ],
      ],
    );
  }

  Widget _table(Map<String, dynamic> result) {
    if (_report == 'Trial balance') {
      final rows = result['accounts'] as List<dynamic>? ?? const [];
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const _AmountHeader(['Account', 'Name', 'Debit', 'Credit']),
          if (rows.isEmpty)
            const Text(
              'No posted balances on this date.',
              key: Key('books-empty'),
            ),
          for (final row in rows)
            _AmountHeader([
              '${row['code']}',
              '${row['name']}',
              '${row['debit']}',
              '${row['credit']}',
            ]),
          _AmountHeader([
            '',
            'Totals',
            '${result['debit_total']}',
            '${result['credit_total']}',
          ], key: const Key('books-totals')),
        ],
      );
    }
    if (_report == 'General ledger') {
      final accounts = result['accounts'] as List<dynamic>? ?? const [];
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const _AmountHeader([
            'Account',
            'Opening',
            'Debit',
            'Credit',
            'Closing',
          ]),
          if (accounts.isEmpty)
            const Text(
              'No posted movement for this range.',
              key: Key('books-empty'),
            ),
          for (final account in accounts) ...[
            _AmountHeader([
              '${account['code']} ${account['name']}',
              '${account['opening']}',
              '${account['movement_debit']}',
              '${account['movement_credit']}',
              '${account['closing']}',
            ]),
            for (final line in account['lines'] as List<dynamic>? ?? const [])
              _AmountHeader([
                '${line['accounting_date']} ${line['posted_number']} ${line['description']}',
                '',
                '${line['debit']}',
                '${line['credit']}',
                '',
              ]),
          ],
          _AmountHeader([
            'Totals',
            '${result['opening_total']}',
            '${result['movement_debit_total']}',
            '${result['movement_credit_total']}',
            '${result['closing_total']}',
          ], key: const Key('books-totals')),
        ],
      );
    }
    final journals = result['journals'] as List<dynamic>? ?? const [];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _AmountHeader(['Date', 'Account', 'Debit', 'Credit']),
        if (journals.isEmpty)
          const Text(
            'No posted journals in this range.',
            key: Key('books-empty'),
          ),
        for (final journal in journals) ...[
          Text(
            '${journal['accounting_date']}  ${journal['posted_number']}  ${journal['description']}',
          ),
          for (final line in journal['lines'] as List<dynamic>? ?? const [])
            _AmountHeader([
              '',
              '${line['account_code']} ${line['account_name']}',
              '${line['debit']}',
              '${line['credit']}',
            ]),
        ],
        _AmountHeader([
          'Totals',
          '',
          '${result['debit_total']}',
          '${result['credit_total']}',
        ], key: const Key('books-totals')),
      ],
    );
  }
}

class _AmountHeader extends StatelessWidget {
  const _AmountHeader(this.cells, {super.key});

  final List<String> cells;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          for (var index = 0; index < cells.length; index++)
            Expanded(
              flex: index == 0 || index == 1 ? 3 : 2,
              child: Text(
                cells[index],
                textAlign: index < 2 ? TextAlign.left : TextAlign.right,
              ),
            ),
        ],
      ),
    );
  }
}
