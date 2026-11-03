import 'package:flutter/material.dart';

import 'date_fields.dart';
import 'ledger_api.dart';
import 'ledger_page.dart';

class AccountingSetupScreen extends StatefulWidget {
  const AccountingSetupScreen({
    required this.api,
    required this.token,
    required this.companyId,
    required this.companyName,
    required this.role,
    this.embedded = false,
    this.onSignedOut,
    super.key,
  });

  final LedgerApi api;
  final String token;
  final String companyId;
  final String companyName;
  final String role;
  final bool embedded;
  final VoidCallback? onSignedOut;

  @override
  State<AccountingSetupScreen> createState() => _AccountingSetupScreenState();
}

class _AccountingSetupScreenState extends State<AccountingSetupScreen> {
  final _name = TextEditingController();
  final _starts = TextEditingController();
  final _ends = TextEditingController();
  AccountingSettings? _settings;
  List<FiscalPeriod> _periods = const [];
  bool _busy = false;
  String? _error;

  bool get _canManage => widget.role == 'company_administrator';

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _name.dispose();
    _starts.dispose();
    _ends.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (_busy) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final settings = await widget.api.settings(
        widget.token,
        widget.companyId,
      );
      final periods = settings.configured
          ? await widget.api.periods(widget.token, widget.companyId)
          : const <FiscalPeriod>[];
      if (!mounted) {
        return;
      }
      setState(() {
        _settings = settings;
        _periods = periods;
        _busy = false;
      });
    } on LedgerException catch (error) {
      _fail(error);
    }
  }

  Future<void> _configure() async {
    if (_busy) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.api.configureBhd(widget.token, widget.companyId);
      if (!mounted) {
        return;
      }
      setState(() => _busy = false);
      await _load();
    } on LedgerException catch (error) {
      _fail(error);
    }
  }

  Future<void> _createPeriod() async {
    if (_busy) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.api.createPeriod(
        widget.token,
        widget.companyId,
        name: _name.text.trim(),
        startsOn: _starts.text.trim(),
        endsOn: _ends.text.trim(),
      );
      _name.clear();
      _starts.clear();
      _ends.clear();
      if (!mounted) {
        return;
      }
      setState(() => _busy = false);
      await _load();
    } on LedgerException catch (error) {
      _fail(error);
    }
  }

  Future<void> _close(FiscalPeriod period) async {
    if (_busy) {
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Close period'),
        content: Text(
          'Close ${period.name}? Posted journals in this period stay unchanged.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Close period'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.api.closePeriod(widget.token, widget.companyId, period.id);
      if (!mounted) {
        return;
      }
      setState(() => _busy = false);
      await _load();
    } on LedgerException catch (error) {
      _fail(error);
    }
  }

  void _fail(LedgerException error) {
    if (!mounted) {
      return;
    }
    if (error.statusCode == 401) {
      (widget.onSignedOut ?? () => Navigator.pop(context, 'signed-out'))();
      return;
    }
    setState(() {
      _busy = false;
      _error = error.message;
    });
  }

  @override
  Widget build(BuildContext context) {
    final settings = _settings;
    return LedgerPage(
      title: 'Business year',
      embedded: widget.embedded,
      children: [
        const Text(
          'Amounts are in Bahraini dinar, with three decimal places. Sales cannot be saved until a year is open.',
        ),
        LedgerErrorText(_error),
        const SizedBox(height: 16),
        if (settings == null)
          const Text('Loading setup...')
        else if (!settings.configured) ...[
          const Text('Accounting is not configured for this company.'),
          if (_canManage) ...[
            const SizedBox(height: 12),
            FilledButton(
              onPressed: _busy ? null : _configure,
              style: ledgerButtonStyle(),
              child: const Text('Configure BHD'),
            ),
          ],
        ] else ...[
          Text(
            'Currency ${settings.currencyCode}, ${settings.decimalPlaces} decimal places.',
          ),
          const SizedBox(height: 16),
          for (final period in _periods)
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text('${period.name} (${period.state})'),
              subtitle: Text('${period.startsOn} to ${period.endsOn}'),
              trailing: _canManage && period.state == 'open'
                  ? TextButton(
                      onPressed: _busy ? null : () => _close(period),
                      child: const Text('Close'),
                    )
                  : null,
            ),
          if (_canManage) ...[
            const SizedBox(height: 8),
            TextField(
              controller: _name,
              enabled: !_busy,
              decoration: const InputDecoration(labelText: 'Period name'),
            ),
            AccountingDateField(
              controller: _starts,
              label: 'Starts on',
              enabled: !_busy,
            ),
            AccountingDateField(
              controller: _ends,
              label: 'Ends on',
              enabled: !_busy,
            ),
            const SizedBox(height: 12),
            FilledButton(
              onPressed: _busy ? null : _createPeriod,
              style: ledgerButtonStyle(),
              child: const Text('Add open period'),
            ),
          ],
        ],
        if (!widget.embedded)
          TextButton(
            onPressed: _busy ? null : () => Navigator.pop(context),
            child: const Text('Back'),
          ),
      ],
    );
  }
}
