import 'package:flutter/material.dart';

import 'date_fields.dart';
import 'ledger_api.dart';
import 'ledger_page.dart';
import 'shell/zoom_nav.dart';
import 'ui/zoom_control_panel.dart';
import 'ui/zoom_list_view.dart';
import 'zoom_design.dart';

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
  var _adding = false;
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
          ZoomQuietButton(
            label: 'Cancel',
            onPressed: () => Navigator.pop(context, false),
          ),
          ZoomPrimaryButton(
            label: 'Close period',
            onPressed: () => Navigator.pop(context, true),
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
    final configured = settings?.configured ?? false;
    return LedgerPage(
      title: 'Business year',
      embedded: widget.embedded,
      children: [
        ZoomControlPanel(
          crumbs: ZoomNav.maybeOf(context)?.crumbs() ?? const [],
          primaryLabel: !_canManage || settings == null
              ? null
              : !configured
              ? 'Configure BHD'
              : _adding
              ? null
              : 'Add period',
          primaryKey: const Key('period-add'),
          onPrimary: _busy
              ? null
              : !configured
              ? _configure
              : () => setState(() => _adding = true),
          onRefresh: _busy ? null : _load,
          refreshing: _busy,
        ),
        const SizedBox(height: ZoomSpace.chip),
        const Text(
          'Amounts are in Bahraini dinar, with three decimal places. Sales cannot be saved until a year is open.',
          style: ZoomType.muted,
        ),
        LedgerErrorText(_error),
        const SizedBox(height: ZoomSpace.button),
        if (settings == null)
          const LinearProgressIndicator(minHeight: 2)
        else if (!configured)
          const ZoomNotice(
            'Accounting is not configured for this company.',
            tone: ZoomTone.warning,
          )
        else ...[
          Text(
            'Currency ${settings.currencyCode}, ${settings.decimalPlaces} decimal places.',
            style: ZoomType.muted,
          ),
          const SizedBox(height: ZoomSpace.button),
          ZoomListView<FiscalPeriod>(
            key: const Key('periods-list'),
            columns: [
              ZoomColumn(
                id: 'name',
                label: 'Period',
                text: (period) => period.name,
                width: 180,
                flex: 2,
              ),
              ZoomColumn(
                id: 'state',
                label: 'State',
                text: (period) => zoomStateLabel(period.state),
                build: (period) => ZoomStatusTag.state(period.state),
                width: 110,
              ),
              ZoomColumn(
                id: 'starts',
                label: 'Starts',
                text: (period) => period.startsOn,
                width: 120,
              ),
              ZoomColumn(
                id: 'ends',
                label: 'Ends',
                text: (period) => period.endsOn,
                width: 120,
              ),
              if (_canManage)
                ZoomColumn(
                  id: 'action',
                  label: '',
                  text: (period) => '',
                  width: 90,
                  build: (period) => period.state == 'open'
                      ? ZoomQuietButton(
                          label: 'Close',
                          onPressed: _busy ? null : () => _close(period),
                        )
                      : const SizedBox.shrink(),
                ),
            ],
            rows: _periods,
            rowKey: (period) => period.id,
            loading: _busy && _periods.isEmpty,
            empty: 'No year is open yet.',
          ),
          if (_adding) ...[
            const SizedBox(height: ZoomSpace.section),
            ZoomFormCard(
              title: 'New period',
              children: [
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
                ZoomButtonRow(
                  expand: true,
                  children: [
                    ZoomQuietButton(
                      label: 'Close',
                      onPressed: _busy
                          ? null
                          : () => setState(() => _adding = false),
                    ),
                    ZoomPrimaryButton(
                      label: 'Add open period',
                      onPressed: _busy ? null : _createPeriod,
                    ),
                  ],
                ),
              ],
            ),
          ],
        ],
        if (!widget.embedded)
          ZoomQuietButton(
            label: 'Back',
            onPressed: _busy ? null : () => Navigator.pop(context),
          ),
      ],
    );
  }
}
