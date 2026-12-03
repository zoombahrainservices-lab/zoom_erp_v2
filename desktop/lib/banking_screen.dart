import 'dart:convert';

import 'package:flutter/material.dart';

import 'amount_input.dart';
import 'money.dart';
import 'attachments_panel.dart';
import 'file_drop.dart';
import 'banking_api.dart';
import 'date_fields.dart';
import 'field_error.dart';
import 'ledger_api.dart';
import 'local_files.dart';
import 'operation_recovery.dart';
import 'sales_api.dart';
import 'shell/zoom_nav.dart';
import 'zoom_design.dart';

const bankingAreas = [
  'Accounts',
  'Transactions',
  'Transfers',
  'Statement import',
  'Reconciliation',
  'Cheques',
  'Reports',
];

class BankingScreen extends StatefulWidget {
  const BankingScreen({
    required this.ledger,
    required this.token,
    required this.companyId,
    this.setupOnly = false,
    this.onOpenSource,
    this.sales,
    this.canWrite = false,
    this.canManage = false,
    this.username = '',
    this.serverIdentity = '',
    this.initialArea = 'Accounts',
    super.key,
  });

  /// One of [bankingAreas]. The shell opens each area from its own menu entry.
  final String initialArea;

  final LedgerApi ledger;
  final String token;
  final String companyId;
  final bool setupOnly;
  final void Function(String sourceKind)? onOpenSource;
  final SalesApi? sales;
  final bool canWrite;
  final bool canManage;
  final String username;
  final String serverIdentity;

  @override
  State<BankingScreen> createState() => _BankingScreenState();
}

class _MoneyAccount {
  const _MoneyAccount({
    required this.ledgerId,
    required this.label,
    this.bankId,
  });

  final String? bankId;
  final String ledgerId;
  final String label;
}

class _BankingScreenState extends State<BankingScreen> {
  late final BankingApi _api;
  final _fields = <String, GlobalKey>{};
  final _focus = <String, FocusNode>{};
  final _keys = <String, String>{};
  final _operations = OperationStore();
  var _area = 'Accounts';
  var _entry = 'internal_transfer';
  var _statementAction = 'match_transfer';
  String? _lastTransferId;
  var _confirmTransfer = false;
  var _busy = false;
  var _loaded = false;
  String? _status;
  String? _technical;
  final _errors = <String, String>{};
  List<Map<String, dynamic>> _accounts = const [];
  List<_MoneyAccount> _money = const [];
  List<Map<String, dynamic>> _transfers = const [];
  List<Map<String, dynamic>> _book = const [];
  List<Map<String, dynamic>> _statement = const [];
  List<Map<String, dynamic>> _cheques = const [];
  Map<String, dynamic>? _session;
  String? _bankId;
  String? _editingId;
  bool _complete = true;
  var _createLedger = false;
  var _knownCodes = <String>[];

  final _display = TextEditingController();
  final _ledgerCode = TextEditingController();
  final _ledgerName = TextEditingController();
  final _bankName = TextEditingController();
  final _holder = TextEditingController();
  final _number = TextEditingController();
  final _iban = TextEditingController();
  final _notes = TextEditingController();
  final _amount = TextEditingController();
  final _reference = TextEditingController();
  final _date = TextEditingController();
  final _clearDate = TextEditingController();
  final _from = TextEditingController();
  final _to = TextEditingController();
  final _opening = TextEditingController();
  final _closing = TextEditingController();
  final _matchAmount = TextEditingController();
  final _chequeNumber = TextEditingController();
  final _reason = TextEditingController();
  String? _ledgerId;
  String? _source;
  String? _destination;
  String _mode = 'same_day';
  String? _statementId;
  String? _journalLineId;
  String _dateFormat = 'DMY';
  String _amountMode = 'signed';
  String _debitMeaning = 'money_out';
  String? _csvName;
  String? _csvText;
  List<String> _headers = const [];
  String? _colDate;
  String? _colValue;
  String? _colDescription;
  String? _colReference;
  String? _colAmount;
  String? _colDebit;
  String? _colCredit;
  String? _colBalance;
  List<Map<String, dynamic>> _preview = const [];
  String? _chequeDirection = 'incoming';

  @override
  void initState() {
    super.initState();
    _api = BankingApi(
      client: widget.ledger.client,
      baseUri: widget.ledger.baseUri,
      scope: widget.ledger.scope,
    );
    final today = dateToApi(DateTime.now());
    _date.text = today;
    _from.text = today;
    _to.text = today;
    _area = widget.initialArea;
    _restoreKeys();
    _load().then((_) => _loadArea(_area)).catchError((Object error) {
      if (mounted) {
        setState(() => _technical = error.toString());
      }
    });
  }

  Future<void> _loadArea(String area) async {
    if (area == 'Transfers') {
      await _refreshTransfers();
    }
    if (area == 'Cheques') {
      await _loadCheques();
    }
    if (area == 'Statement import' || area == 'Reconciliation') {
      await _loadStatement();
    }
  }

  RecoveryScope get _scope {
    return RecoveryScope(
      server: widget.serverIdentity.isEmpty
          ? widget.ledger.baseUri.origin
          : widget.serverIdentity,
      username: widget.username,
    );
  }

  Future<void> _restoreKeys() async {
    _operations.use(_scope);
    await _operations.load();
    if (!mounted) {
      return;
    }
    for (final record in _operations.pending(widget.companyId)) {
      final key = record.key;
      if (key != null) {
        _keys[record.action] = key;
      }
    }
  }

  @override
  void dispose() {
    for (final controller in [
      _display,
      _ledgerCode,
      _ledgerName,
      _bankName,
      _holder,
      _number,
      _iban,
      _notes,
      _amount,
      _reference,
      _date,
      _clearDate,
      _from,
      _to,
      _opening,
      _closing,
      _matchAmount,
      _chequeNumber,
      _reason,
    ]) {
      controller.dispose();
    }
    for (final node in _focus.values) {
      node.dispose();
    }
    super.dispose();
  }

  GlobalKey _key(String field) => _fields.putIfAbsent(field, GlobalKey.new);

  FocusNode _node(String field) => _focus.putIfAbsent(field, FocusNode.new);

  String _command(String action) {
    return _keys.putIfAbsent(action, () {
      final key = newOperationKey();
      final attempt = OperationAttempt(
        companyId: widget.companyId,
        action: action,
        key: key,
        fingerprint: operationFingerprint(action),
        uncertain: true,
      );
      _operations.use(_scope);
      _operations.save(attempt);
      return key;
    });
  }

  void _done(String action) {
    _keys.remove(action);
    _operations.use(_scope);
    _operations.clear(widget.companyId, action);
  }

  Future<void> _load() async {
    setState(() {
      _busy = true;
      _technical = null;
    });
    try {
      final page = await _api.getJson(
        widget.token,
        'companies/${widget.companyId}/bank-accounts',
      );
      final accounts = _rows(page['accounts']);
      final eligible = await _api.getJson(
        widget.token,
        'companies/${widget.companyId}/banking/eligible-accounts',
      );
      final money = <_MoneyAccount>[
        for (final account in accounts)
          _MoneyAccount(
            bankId: account['id'] as String,
            ledgerId: account['ledger_account_id'] as String,
            label:
                '${account['display_name']} · ${account['ledger_code']} ${account['ledger_name']}',
          ),
      ];
      final linked = money.map((item) => item.ledgerId).toSet();
      final codes = <String>[
        for (final account in accounts) '${account['ledger_code']}',
      ];
      for (final account in _rows(eligible['accounts'])) {
        final id = account['id'] as String;
        codes.add('${account['code']}');
        if (!linked.contains(id)) {
          money.add(
            _MoneyAccount(
              ledgerId: id,
              label: '${account['code']} ${account['name']}',
            ),
          );
        }
      }
      try {
        final chart = await widget.ledger.accounts(
          widget.token,
          widget.companyId,
        );
        codes.addAll(chart.map((account) => account.code));
      } on LedgerException {
        // The bank form can still suggest a code from the accounts it already loaded.
      }
      if (!mounted) {
        return;
      }
      final spare = money.where((item) => item.bankId == null);
      setState(() {
        _accounts = accounts;
        _money = money;
        _knownCodes = codes;
        _complete = page['complete'] != false;
        _bankId ??= accounts.isEmpty ? null : accounts.first['id'] as String;
        if (_editingId == null && _ledgerId == null && spare.isEmpty) {
          _createLedger = true;
          if (_ledgerCode.text.isEmpty) {
            _ledgerCode.text = _suggestBankCode();
          }
        }
        _loaded = true;
        _busy = false;
      });
    } on LedgerException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _loaded = true;
        _technical = error.message;
      });
    }
  }

  List<Map<String, dynamic>> _rows(Object? value) {
    if (value is! List) {
      return const [];
    }
    return [
      for (final row in value)
        if (row is Map) Map<String, dynamic>.from(row),
    ];
  }

  Future<void> _fail(LedgerException error) async {
    final field = error.field;
    setState(() {
      _busy = false;
      _confirmTransfer = error.code == 'transfer_candidate';
      if (field == null || error.statusCode == 503 || error.uncertain) {
        _technical = error.message;
      } else {
        _technical = null;
        _errors[field] = error.message;
      }
    });
    if (field != null && !error.uncertain) {
      await revealField(_key(field), _node(field));
    }
  }

  Future<void> _saveAccount() async {
    final errors = <String, String>{};
    if (_display.text.trim().isEmpty) {
      errors['display_name'] = 'Enter the name shown in lists.';
    }
    if (_bankName.text.trim().isEmpty) {
      errors['bank_name'] = 'Enter the bank name.';
    }
    if (_holder.text.trim().isEmpty) {
      errors['account_holder'] = 'Enter the account holder.';
    }
    if (_number.text.trim().isEmpty) {
      errors['account_number'] = 'Enter the account number.';
    }
    if (_createLedger) {
      if (_ledgerCode.text.trim().isEmpty) {
        errors['ledger_code'] =
            'Enter a new account code. Each bank needs its own asset account.';
      }
    } else if (_ledgerId == null) {
      errors['ledger_account_id'] = 'Choose the general-ledger account.';
    }
    if (errors.isNotEmpty) {
      setState(
        () => _errors
          ..clear()
          ..addAll(errors),
      );
      await revealField(_key(errors.keys.first), _node(errors.keys.first));
      return;
    }
    setState(() {
      _busy = true;
      _errors.clear();
      _technical = null;
    });
    try {
      var ledgerId = _ledgerId;
      if (_createLedger) {
        final created = await widget.ledger.createAccount(
          widget.token,
          widget.companyId,
          code: _ledgerCode.text.trim(),
          name: _ledgerName.text.trim().isEmpty
              ? _display.text.trim()
              : _ledgerName.text.trim(),
          accountType: 'asset',
          reportingCategory: 'asset',
        );
        ledgerId = created.id;
        _ledgerId = created.id;
        _createLedger = false;
      }
      await _api.postJson(
        widget.token,
        'companies/${widget.companyId}/bank-accounts',
        {
          'id': _editingId,
          'display_name': _display.text.trim(),
          'bank_name': _bankName.text.trim(),
          'account_holder': _holder.text.trim(),
          'account_number': _number.text.trim(),
          'iban': _iban.text.trim().isEmpty ? null : _iban.text.trim(),
          'ledger_account_id': ledgerId,
          'notes': _notes.text.trim().isEmpty ? null : _notes.text.trim(),
        },
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _status = 'Bank account saved. No opening balance was posted.';
        _editingId = null;
        _ledgerId = null;
        _createLedger = false;
        _ledgerCode.clear();
        _ledgerName.clear();
      });
      await _load();
    } on LedgerException catch (error) {
      final field = switch (error.code) {
        'account_code' => 'ledger_code',
        'account_name' => 'ledger_name',
        _ => error.field,
      };
      if (_ledgerId != null) {
        await _load();
      }
      await _fail(
        LedgerException(
          error.message,
          statusCode: error.statusCode,
          uncertain: error.uncertain,
          code: error.code,
          field: field,
        ),
      );
    }
  }

  String _suggestBankCode() {
    final used = _knownCodes.map(int.tryParse).whereType<int>().toSet();
    var candidate = 1010;
    while (used.contains(candidate) && candidate < 9000) {
      candidate += 10;
    }
    return '$candidate';
  }

  bool get _hasSpareLedger => _money.any((item) => item.bankId == null);

  Future<void> _deactivate(String id) async {
    setState(() => _busy = true);
    try {
      await _api.postEmpty(
        widget.token,
        'companies/${widget.companyId}/bank-accounts/$id/deactivate',
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _status = 'The account is inactive. Its history remains.';
      });
      await _load();
    } on LedgerException catch (error) {
      await _fail(error);
    }
  }

  _MoneyAccount? _moneyByKey(String? key) {
    for (final item in _money) {
      if ('${item.bankId ?? ''}|${item.ledgerId}' == key) {
        return item;
      }
    }
    return null;
  }

  Future<void> _saveTransfer({
    required bool draft,
    bool confirmNew = true,
  }) async {
    final source = _moneyByKey(_source);
    final destination = _moneyByKey(_destination);
    final errors = <String, String>{};
    if (source == null) {
      errors['source_bank_account_id'] = 'Choose the source account.';
    }
    if (destination == null) {
      errors['destination_bank_account_id'] = 'Choose the destination account.';
    }
    if (source != null &&
        destination != null &&
        source.ledgerId == destination.ledgerId) {
      errors['destination_bank_account_id'] =
          'Source and destination must be different accounts.';
    }
    try {
      plainAmount(_amount.text);
      if (_amount.text.trim().isEmpty) {
        errors['amount'] = 'Enter the transfer amount.';
      } else {
        parseBhd(_amount.text);
      }
    } on MoneyException catch (error) {
      errors['amount'] = error.message == amountGroupingMessage
          ? error.message
          : 'Enter the transfer amount.';
    }
    if (_date.text.trim().isEmpty) {
      errors['accounting_date'] = 'Choose the accounting date.';
    }
    if (errors.isNotEmpty) {
      setState(
        () => _errors
          ..clear()
          ..addAll(errors),
      );
      await revealField(_key(errors.keys.first), _node(errors.keys.first));
      return;
    }
    final action = draft ? 'save_transfer_draft' : 'post_transfer';
    setState(() {
      _busy = true;
      _errors.clear();
      _technical = null;
    });
    final body = {
      'idempotency_key': _command(action),
      'mode': _mode,
      'source_bank_account_id': source!.bankId,
      'destination_bank_account_id': destination!.bankId,
      'source_ledger_account_id': source.ledgerId,
      'destination_ledger_account_id': destination.ledgerId,
      'amount': plainAmount(_amount.text),
      'accounting_date': _date.text.trim(),
      'reference': _reference.text.trim(),
      'notes': _notes.text.trim(),
      'confirm_new': confirmNew,
    };
    try {
      final saved = await _api.postJson(
        widget.token,
        'companies/${widget.companyId}/bank-transfers${draft ? '/draft' : ''}',
        body,
      );
      _lastTransferId = saved['id'] as String?;
      _confirmTransfer = false;
      _done(action);
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _status = draft
            ? 'Draft saved. No document number was used and nothing was posted.'
            : 'Transfer posted once. It appears in both account registers.';
      });
      await _refreshTransfers();
    } on LedgerException catch (error) {
      if (!error.uncertain) {
        _done(action);
      }
      await _fail(error);
    }
  }

  Future<void> _refreshTransfers() async {
    final page = await _api.getJson(
      widget.token,
      'companies/${widget.companyId}/bank-transfers',
    );
    if (!mounted) {
      return;
    }
    setState(() => _transfers = _rows(page['transfers']));
  }

  Future<void> _clear(String id) async {
    if (_clearDate.text.trim().isEmpty) {
      setState(() {
        _errors['clearance_date'] =
            'Choose a clearance date after the transfer date.';
      });
      await revealField(_key('clearance_date'), _node('clearance_date'));
      return;
    }
    setState(() => _busy = true);
    try {
      await _api.postJson(
        widget.token,
        'companies/${widget.companyId}/bank-transfers/$id/clear',
        {
          'idempotency_key': _command('clear-$id'),
          'clearance_date': _clearDate.text.trim(),
        },
      );
      _done('clear-$id');
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _status = 'The destination side cleared on the later date.';
      });
      await _refreshTransfers();
    } on LedgerException catch (error) {
      await _fail(error);
    }
  }

  Future<void> _reverse(String id) async {
    if (_reason.text.trim().isEmpty || _date.text.trim().isEmpty) {
      setState(() {
        _errors['reason'] = 'Enter the reversal date and a reason.';
      });
      await revealField(_key('reason'), _node('reason'));
      return;
    }
    setState(() => _busy = true);
    try {
      await _api.postJson(
        widget.token,
        'companies/${widget.companyId}/bank-transfers/$id/reverse',
        {
          'idempotency_key': _command('reverse-$id'),
          'reversal_date': _date.text.trim(),
          'reason': _reason.text.trim(),
        },
      );
      _done('reverse-$id');
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _status =
            'The transfer was reversed. The original posting is unchanged.';
      });
      await _refreshTransfers();
    } on LedgerException catch (error) {
      await _fail(error);
    }
  }

  Future<void> _loadBook() async {
    final bank = _bankId;
    if (bank == null) {
      return;
    }
    setState(() => _busy = true);
    try {
      final page = await _api.getJson(
        widget.token,
        'companies/${widget.companyId}/bank-accounts/$bank/book?from=${_from.text}&to=${_to.text}',
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _book = _rows(page['lines']);
        _complete = page['scope'] is Map && page['scope']['complete'] != false;
        _busy = false;
        _technical = _complete ? null : 'This is a filtered bank view, not a complete company reconciliation.';
      });
    } on LedgerException catch (error) {
      await _fail(error);
    }
  }

  Future<void> _pickCsv() async {
    try {
      final file = await pickCsv();
      if (file == null || !mounted) {
        return;
      }
      _useCsv(file);
    } on LocalFileException catch (error) {
      if (mounted) {
        setState(() => _technical = error.message);
      }
    }
  }

  void _useCsv(PickedLocalFile file) {
    try {
      final text = utf8.decode(file.bytes);
      final header = text
          .split(RegExp(r'\r?\n'))
          .firstWhere((line) => line.trim().isNotEmpty, orElse: () => '');
      final headers = [
        for (final cell in header.split(',')) cell.trim().replaceAll('"', ''),
      ].where((cell) => cell.isNotEmpty).toList();
      setState(() {
        _csvName = file.name;
        _csvText = text;
        _headers = headers;
        _colDate = headers.isEmpty ? null : headers.first;
        _colDescription = headers.length > 1 ? headers[1] : null;
        _preview = const [];
        _status =
            'File selected. Map the columns, then preview. Nothing is posted.';
      });
    } on FormatException {
      setState(() => _technical = 'This file is not a CSV statement.');
    }
  }

  Map<String, dynamic> _importBody() {
    return {
      'bank_account_id': _bankId,
      'file_name': _csvName,
      'csv': _csvText,
      'date_format': _dateFormat,
      'amount_mode': _amountMode,
      'debit_meaning': _debitMeaning,
      'columns': {
        'booking_date': _colDate,
        'value_date': _colValue,
        'description': _colDescription,
        'bank_reference': _colReference,
        'amount': _colAmount,
        'debit': _colDebit,
        'credit': _colCredit,
        'balance': _colBalance,
      },
    };
  }

  Future<void> _previewImport() async {
    if (_bankId == null ||
        _csvText == null ||
        _colDate == null ||
        _colDescription == null) {
      setState(() {
        _errors['column_mapping'] =
            'Choose the bank, booking date, and description columns.';
      });
      return;
    }
    setState(() {
      _busy = true;
      _errors.clear();
    });
    try {
      final page = await _api.postJson(
        widget.token,
        'companies/${widget.companyId}/bank-statements/preview',
        _importBody(),
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _preview = _rows(page['rows']);
        _busy = false;
        _status = page['duplicate_file'] == true
            ? 'This file was already imported for this bank. Importing it again will be rejected.'
            : 'Preview only. Accept the import when the rows look right.';
      });
    } on LedgerException catch (error) {
      await _fail(error);
    }
  }

  Future<void> _import() async {
    setState(() => _busy = true);
    try {
      final page = await _api.postJson(
        widget.token,
        'companies/${widget.companyId}/bank-statements',
        {
          ..._importBody(),
          'idempotency_key': _command('import-${_csvName ?? 'file'}'),
        },
      );
      _done('import-${_csvName ?? 'file'}');
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _preview = _rows(page['rows']);
        _status =
            'Imported ${page['accepted']} accepted, ${page['rejected']} rejected, ${page['suspected']} suspected. No journal was created.';
      });
    } on LedgerException catch (error) {
      await _fail(error);
    }
  }

  Future<void> _review(String id, String decision) async {
    if (_notes.text.trim().length < 8) {
      setState(() {
        _errors['notes'] = 'Enter a review note of at least 8 characters.';
      });
      await revealField(_key('notes'), _node('notes'));
      return;
    }
    setState(() => _busy = true);
    try {
      await _api.postJson(
        widget.token,
        'companies/${widget.companyId}/bank-statement-lines/$id/review',
        {'decision': decision, 'note': _notes.text.trim()},
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _status = 'The duplicate decision was recorded.';
      });
      await _loadStatement();
    } on LedgerException catch (error) {
      await _fail(error);
    }
  }

  Future<void> _loadStatement() async {
    final bank = _bankId;
    if (bank == null) {
      return;
    }
    final page = await _api.getJson(
      widget.token,
      'companies/${widget.companyId}/bank-accounts/$bank/statement-lines',
    );
    if (!mounted) {
      return;
    }
    setState(() => _statement = _rows(page['lines']));
  }

  Future<void> _saveSession() async {
    if (_bankId == null || _opening.text.isEmpty || _closing.text.isEmpty) {
      setState(() {
        _errors['opening_balance'] =
            'Enter the statement opening and closing balances.';
      });
      await revealField(_key('opening_balance'), _node('opening_balance'));
      return;
    }
    setState(() => _busy = true);
    try {
      final page = await _api.postJson(
        widget.token,
        'companies/${widget.companyId}/bank-reconciliations',
        {
          'bank_account_id': _bankId,
          'period_start': _from.text,
          'period_end': _to.text,
          'opening_balance': plainAmount(_opening.text),
          'closing_balance': plainAmount(_closing.text),
        },
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _session = page;
        _busy = false;
        _status = 'Session prepared. The opening balance is a baseline and was not posted.';
      });
      await _loadBook();
      await _loadStatement();
    } on LedgerException catch (error) {
      await _fail(error);
    }
  }

  Future<void> _match() async {
    final session = _session?['id'];
    if (session is! String || _statementId == null || _journalLineId == null) {
      setState(
        () =>
            _technical = 'Choose one statement line and one posted book line.',
      );
      return;
    }
    setState(() => _busy = true);
    try {
      await _api.postJson(
        widget.token,
        'companies/${widget.companyId}/bank-reconciliations/$session/matches',
        {
          'links': [
            {
              'statement_line_id': _statementId,
              'journal_line_id': _journalLineId,
              'amount': plainAmount(_matchAmount.text),
            },
          ],
        },
      );
      final fresh = await _api.getJson(
        widget.token,
        'companies/${widget.companyId}/bank-reconciliations/$session',
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _session = fresh;
        _busy = false;
        _status = 'Match recorded. No new journal was created.';
      });
    } on LedgerException catch (error) {
      await _fail(error);
    }
  }

  Future<void> _adjust(String kind) async {
    final bank = _bankId;
    if (bank == null) {
      return;
    }
    final action = kind == 'charge' ? 'post_bank_charge' : 'post_bank_interest';
    setState(() => _busy = true);
    try {
      await _api.postJson(
        widget.token,
        'companies/${widget.companyId}/bank-${kind == 'charge' ? 'charges' : 'interest'}',
        {
          'idempotency_key': _command(action),
          'bank_account_id': bank,
          'amount': plainAmount(_amount.text),
          'accounting_date': _date.text.trim(),
          'notes': _notes.text.trim(),
        },
      );
      _done(action);
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _status = kind == 'charge'
            ? 'Bank charge posted once to the mapped expense account.'
            : 'Bank interest posted once to the mapped income account.';
      });
      await _loadBook();
    } on LedgerException catch (error) {
      await _fail(error);
    }
  }

  Future<void> _finalize() async {
    final session = _session?['id'];
    if (session is! String) {
      return;
    }
    setState(() => _busy = true);
    try {
      final page = await _api.postJson(
        widget.token,
        'companies/${widget.companyId}/bank-reconciliations/$session/finalize',
        {'idempotency_key': _command('finalize-$session')},
      );
      _done('finalize-$session');
      if (!mounted) {
        return;
      }
      setState(() {
        _session = page;
        _busy = false;
        _status = 'Reconciliation finalized. The previous figures are stored.';
      });
    } on LedgerException catch (error) {
      await _fail(error);
    }
  }

  Future<void> _reopen() async {
    final session = _session?['id'];
    if (session is! String || _reason.text.trim().isEmpty) {
      setState(
        () => _errors['reason'] =
            'Enter why this finalized reconciliation is being reopened.',
      );
      return;
    }
    setState(() => _busy = true);
    try {
      final page = await _api.postJson(
        widget.token,
        'companies/${widget.companyId}/bank-reconciliations/$session/reopen',
        {
          'idempotency_key': _command('reopen-$session'),
          'reason': _reason.text.trim(),
        },
      );
      _done('reopen-$session');
      if (!mounted) {
        return;
      }
      setState(() {
        _session = page;
        _busy = false;
        _status = 'Reopened. The finalized snapshot is still kept.';
      });
    } on LedgerException catch (error) {
      await _fail(error);
    }
  }

  Future<void> _saveCheque() async {
    if (_chequeNumber.text.trim().isEmpty || _amount.text.trim().isEmpty) {
      setState(
        () => _errors['cheque_number'] = 'Enter the cheque number and amount.',
      );
      await revealField(_key('cheque_number'), _node('cheque_number'));
      return;
    }
    setState(() => _busy = true);
    try {
      await _api.postJson(
        widget.token,
        'companies/${widget.companyId}/cheques',
        {
          'idempotency_key': _command('cheque-${_chequeNumber.text.trim()}'),
          'direction': _chequeDirection,
          'cheque_number': _chequeNumber.text.trim(),
          'bank_account_id': _bankId,
          'amount': plainAmount(_amount.text),
          'issue_date': _date.text.trim().isEmpty ? null : _date.text.trim(),
          'due_date': _to.text.trim().isEmpty ? null : _to.text.trim(),
          'notes': _notes.text.trim(),
        },
      );
      _done('cheque-${_chequeNumber.text.trim()}');
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _status = 'Cheque recorded. It does not post a journal and does not mark an invoice paid.';
      });
      await _loadCheques();
    } on LedgerException catch (error) {
      await _fail(error);
    }
  }

  Future<void> _loadCheques() async {
    final page = await _api.getJson(
      widget.token,
      'companies/${widget.companyId}/cheques',
    );
    if (!mounted) {
      return;
    }
    setState(() => _cheques = _rows(page['cheques']));
  }

  Future<void> _chequeStatus(String id, String status) async {
    setState(() => _busy = true);
    try {
      await _api.postJson(
        widget.token,
        'companies/${widget.companyId}/cheques/$id/status',
        {
          'status': status,
          'clearance_date': _clearDate.text.trim().isEmpty
              ? null
              : _clearDate.text.trim(),
          'reason': _reason.text.trim().length >= 8
              ? _reason.text.trim()
              : 'Status recorded in the cheque register.',
        },
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _status = 'Cheque status recorded. The ledger was not changed.';
      });
      await _loadCheques();
    } on LedgerException catch (error) {
      await _fail(error);
    }
  }

  Future<void> _export(String report, String format) async {
    final bank = _bankId == null ? '' : '&bank_account_id=$_bankId';
    setState(() => _busy = true);
    try {
      final bytes = await _api.download(
        widget.token,
        'companies/${widget.companyId}/banking/reports/$report?format=$format&from=${_from.text}&to=${_to.text}$bank',
      );
      final saved = await saveToDownloads('banking-$report.$format', bytes);
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _status = saved;
      });
    } on LedgerException catch (error) {
      await _fail(error);
    }
  }

  @override
  Widget build(BuildContext context) {
    final inShell = ZoomNav.maybeOf(context) != null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!inShell) ...[
          Text(
            widget.setupOnly ? 'Bank setup' : 'Banking',
            style: ZoomType.pageTitle,
          ),
          const SizedBox(height: ZoomSpace.chip),
        ],
        Text(
          _complete
              ? 'Book balance comes from the ledger. Statement balance comes from a finalized reconciliation.'
              : 'This filtered view is not a complete company reconciliation.',
          style: ZoomType.muted,
        ),
        const SizedBox(height: ZoomSpace.section),
        if (_technical != null)
          Padding(
            padding: const EdgeInsets.only(bottom: ZoomSpace.field),
            child: Text(
              _technical!,
              key: const Key('banking-technical'),
              style: ZoomType.body,
            ),
          ),
        if (_status != null)
          Padding(
            padding: const EdgeInsets.only(bottom: ZoomSpace.field),
            child: Text(
              _status!,
              key: const Key('banking-status'),
              style: ZoomType.muted,
            ),
          ),
        if (!_loaded)
          const Text('Loading bank accounts…')
        else if (widget.setupOnly || _area == 'Accounts')
          _accountsPane()
        else if (_accounts.isEmpty)
          _empty()
        else
          _areaPane(),
      ],
    );
  }

  Widget _empty() {
    return ZoomFormCard(
      title: 'No bank account yet',
      children: [
        const Text(
          'Add a bank account before importing a statement or posting a transfer.',
        ),
        const SizedBox(height: ZoomSpace.field),
        ZoomPrimaryButton(
          label: 'Add a bank account',
          onPressed: _busy ? null : () => setState(() => _area = 'Accounts'),
        ),
      ],
    );
  }

  Widget _accountsPane() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_accounts.isEmpty)
          const Padding(
            padding: EdgeInsets.only(bottom: ZoomSpace.field),
            child: Text(
              'No bank register is mapped. Existing cash and bank ledger accounts are unchanged.',
              key: Key('banking-empty'),
            ),
          ),
        for (final account in _accounts) _accountCard(account),
        const SizedBox(height: ZoomSpace.section),
        ZoomFormCard(
          title: _editingId == null
              ? 'Map a bank account'
              : 'Update bank account',
          note: 'Mapping does not create an opening journal.',
          children: [
            _text('display_name', 'Display name', _display),
            _text('bank_name', 'Bank name', _bankName),
            _text('account_holder', 'Account holder', _holder),
            _text('account_number', 'Account number', _number),
            _text('iban', 'IBAN, optional', _iban),
            Text(
              'Each bank has its own balance account. Two banks cannot share one, and receivables cannot be a bank.',
              style: ZoomType.muted,
            ),
            const SizedBox(height: ZoomSpace.field),
            if (_hasSpareLedger || _editingId != null)
              _labeledChoice(
                'Ledger account',
                _createLedger ? 'new' : 'existing',
                const [
                  ('existing', 'Use an existing asset account'),
                  ('new', 'Create an asset account for this bank'),
                ],
                (value) {
                  _createLedger = value == 'new';
                  _errors.remove('ledger_account_id');
                  _errors.remove('ledger_code');
                  _errors.remove('ledger_name');
                  if (_createLedger && _ledgerCode.text.isEmpty) {
                    _ledgerCode.text = _suggestBankCode();
                  }
                  if (_createLedger && _ledgerName.text.isEmpty) {
                    _ledgerName.text = _display.text.trim();
                  }
                },
              ),
            if (_createLedger) ...[
              Text(
                'Saving adds account ${_ledgerCode.text.isEmpty ? _suggestBankCode() : _ledgerCode.text} for this bank. No opening balance is posted.',
                style: ZoomType.muted,
              ),
              const SizedBox(height: ZoomSpace.field),
              _text('ledger_code', 'Ledger account code', _ledgerCode),
              _text('ledger_name', 'Ledger account name', _ledgerName),
            ] else
              LabeledField(
                fieldKey: _key('ledger_account_id'),
                error: _errors['ledger_account_id'],
                child: DropdownButtonFormField<String>(
                  key: ValueKey('ledger-$_ledgerId'),
                  initialValue: _money.any((item) => item.ledgerId == _ledgerId)
                      ? _ledgerId
                      : null,
                  isExpanded: true,
                  decoration: labeledDecoration('General ledger account'),
                  items: [
                    for (final item in _money.where(
                      (item) =>
                          item.bankId == null ||
                          item.bankId == _editingId ||
                          item.ledgerId == _ledgerId,
                    ))
                      DropdownMenuItem(
                        value: item.ledgerId,
                        child: Text(item.label),
                      ),
                  ],
                  onChanged: _busy
                      ? null
                      : (value) => setState(() => _ledgerId = value),
                ),
              ),
            const SizedBox(height: ZoomSpace.field),
            _text('notes', 'Notes', _notes),
            ZoomButtonRow(
              children: [
                ZoomPrimaryButton(
                  label: _busy ? 'Saving…' : 'Save bank account',
                  onPressed: _busy ? null : _saveAccount,
                ),
              ],
            ),
          ],
        ),
      ],
    );
  }

  Widget _accountCard(Map<String, dynamic> account) {
    return Padding(
      padding: const EdgeInsets.only(bottom: ZoomSpace.field),
      child: ZoomRecordCard(
        title: account['display_name'] as String? ?? 'Bank',
        detail:
            '${account['bank_name']} · ${account['account_number_masked']} · ${account['active'] == true ? 'Active' : 'Inactive'}',
        children: [
          Text(
            'Book balance as of today: ${account['book_balance']}',
            style: ZoomType.body,
          ),
          Text(
            'Latest reconciled statement balance: ${account['latest_reconciled_statement_balance'] ?? 'No finalized statement'}',
            style: ZoomType.body,
          ),
          Text(
            'Unmatched statement lines: ${account['unmatched_statement_count']} totaling ${account['unmatched_statement_amount']}',
            style: ZoomType.body,
          ),
          Text(
            'Outstanding deposits ${account['outstanding_deposits']} · outstanding payments ${account['outstanding_payments']}',
            style: ZoomType.body,
          ),
          const SizedBox(height: ZoomSpace.chip),
          Text(account['labels'] as String? ?? '', style: ZoomType.muted),
          const SizedBox(height: ZoomSpace.field),
          ZoomButtonRow(
            children: [
              ZoomOutlineButton(
                label: 'Use in forms',
                onPressed: () =>
                    setState(() => _bankId = account['id'] as String),
              ),
              ZoomOutlineButton(
                label: 'Edit',
                onPressed: _busy ? null : () => _edit(account['id'] as String),
              ),
              if (account['active'] == true)
                ZoomDangerButton(
                  label: 'Deactivate',
                  onPressed: _busy
                      ? null
                      : () => _deactivate(account['id'] as String),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Future<void> _edit(String id) async {
    setState(() => _busy = true);
    try {
      final account = await _api.getJson(
        widget.token,
        'companies/${widget.companyId}/bank-accounts/$id',
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _editingId = id;
        _createLedger = false;
        _display.text = account['display_name'] as String? ?? '';
        _bankName.text = account['bank_name'] as String? ?? '';
        _holder.text = account['account_holder'] as String? ?? '';
        _number.text = account['account_number'] as String? ?? '';
        _iban.text = account['iban'] as String? ?? '';
        _notes.text = account['notes'] as String? ?? '';
        _ledgerId = account['ledger_account_id'] as String?;
      });
    } on LedgerException catch (error) {
      await _fail(error);
    }
  }

  Widget _areaPane() {
    return switch (_area) {
      'Transactions' => _transactions(),
      'Transfers' => _transfersPane(),
      'Statement import' => _importPane(),
      'Reconciliation' => _reconcilePane(),
      'Cheques' => _chequesPane(),
      'Reports' => _reportsPane(),
      _ => _accountsPane(),
    };
  }

  Widget _bankPicker() {
    return DropdownButtonFormField<String>(
      key: ValueKey('bank-$_bankId'),
      initialValue: _accounts.any((account) => account['id'] == _bankId)
          ? _bankId
          : null,
      isExpanded: true,
      decoration: labeledDecoration('Bank account'),
      items: [
        for (final account in _accounts)
          DropdownMenuItem(
            value: account['id'] as String,
            child: Text(
              '${account['display_name']} · ${account['account_number_masked']}',
            ),
          ),
      ],
      onChanged: _busy ? null : (value) => setState(() => _bankId = value),
    );
  }

  Widget _transactions() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text('Add transaction', style: ZoomType.sectionTitle),
        const SizedBox(height: ZoomSpace.field),
        _labeledChoice(
          'Transaction category',
          _entry,
          const [
            ('internal_transfer', 'Internal transfer'),
            ('customer_receipt', 'Customer receipt'),
            ('supplier_payment', 'Supplier payment'),
            ('customer_refund', 'Customer refund'),
            ('supplier_refund', 'Supplier refund'),
            ('bank_charge', 'Expense / bank charge'),
          ],
          (value) {
            _entry = value;
            _errors.clear();
            _confirmTransfer = false;
          },
        ),
        Text(_entryNote(_entry), style: ZoomType.muted),
        const SizedBox(height: ZoomSpace.field),
        if (_entry == 'internal_transfer')
          _transferForm()
        else if (_entry == 'bank_charge') ...[
          _bankPicker(),
          const SizedBox(height: ZoomSpace.field),
          _text('amount', 'Bank charge amount', _amount, money: true),
          AccountingDateField(controller: _date, label: 'Accounting date'),
          const SizedBox(height: ZoomSpace.field),
          _text('notes', 'Notes', _notes),
          ZoomPrimaryButton(
            label: 'Post bank charge',
            onPressed: _busy ? null : () => _adjust('charge'),
          ),
        ] else
          ZoomOutlineButton(
            label: _entryButton(_entry),
            onPressed: _busy ? null : () => widget.onOpenSource?.call(_entry),
          ),
        const SizedBox(height: ZoomSpace.section),
        _bankPicker(),
        const SizedBox(height: ZoomSpace.field),
        AccountingDateField(controller: _from, label: 'From'),
        const SizedBox(height: ZoomSpace.field),
        AccountingDateField(controller: _to, label: 'To'),
        const SizedBox(height: ZoomSpace.field),
        ZoomPrimaryButton(
          label: 'Show bank book',
          onPressed: _busy ? null : _loadBook,
        ),
        const SizedBox(height: ZoomSpace.section),
        ZoomTable(
          headers: const [
            'Date',
            'Classification',
            'Description',
            'Debit',
            'Credit',
            'Open',
          ],
          amountFrom: 3,
          empty: 'No posted bank entries in these dates.',
          rows: [
            for (final line in _book)
              [
                '${line['accounting_date']}',
                '${line['movement_label'] ?? line['source_kind'] ?? ''}',
                '${line['description']}',
                '${line['debit']}',
                '${line['credit']}',
                '${line['open_amount']}',
              ],
          ],
        ),
        for (final line in _book)
          if (line['source_kind'] != null)
            Align(
              alignment: Alignment.centerLeft,
              child: ZoomQuietButton(
                label:
                    'Open ${line['movement_label'] ?? line['source_kind']} ${line['source_number'] ?? ''}',
                onPressed: () {
                  if (line['source_kind'] == 'bank_transfer') {
                    setState(() => _area = 'Transfers');
                    _refreshTransfers();
                    return;
                  }
                  widget.onOpenSource?.call('${line['source_kind']}');
                },
              ),
            ),
      ],
    );
  }

  String _entryNote(String entry) {
    return switch (entry) {
      'internal_transfer' => 'This moves company money between its own cash and bank accounts. It does not record a customer, a supplier, or an invoice allocation.',
      'customer_receipt' => 'A customer receipt is recorded on Sale. It is not an internal transfer.',
      'supplier_payment' => 'A supplier payment is recorded on Purchase. It is not an internal transfer.',
      'customer_refund' => 'A customer refund uses the existing refund workflow. It is not an internal transfer.',
      'supplier_refund' => 'A supplier refund uses the existing refund workflow. It is not an internal transfer.',
      'bank_charge' => 'A bank charge posts to the mapped bank-charge expense. It is separate from a transfer principal.',
      _ => '',
    };
  }

  String _statementActionNote(String action) {
    return switch (action) {
      'match_transfer' => 'Match this statement line to an existing internal transfer. Matching does not post another journal. A withdrawal and the later deposit are two sides of one transfer.',
      'create_transfer' => 'Create one transfer only when it has not been recorded. The same amount on another date is not enough to merge two movements.',
      'bank_charge' => 'Use Post bank charge. The fee stays separate from any transfer principal.',
      'bank_interest' =>
        'Use Post bank interest. Interest is income, not a transfer.',
      _ => 'Use the existing receipt or payment workflow. This statement line does not become an internal transfer by itself.',
    };
  }

  void _fillFromStatement() {
    Map<String, dynamic>? line;
    for (final row in _statement) {
      if (row['id'] == _statementId) {
        line = row;
      }
    }
    if (line == null) {
      setState(() => _errors['statement_line'] = 'Choose a statement line.');
      return;
    }
    final signed = '${line['signed_amount']}';
    final outgoing = signed.startsWith('-');
    _amount.text = groupAmount(outgoing ? signed.substring(1) : signed);
    _date.text = '${line['booking_date']}';
    _MoneyAccount? current;
    for (final account in _money) {
      if (account.bankId == _bankId) {
        current = account;
      }
    }
    if (current != null) {
      final key = '${current.bankId ?? ''}|${current.ledgerId}';
      if (outgoing) {
        _source = key;
      } else {
        _destination = key;
      }
    }
    setState(() => _errors.remove('statement_line'));
  }

  Future<void> _feeForTransfer() async {
    var number = _lastTransferId ?? '';
    for (final row in _transfers) {
      if (row['id'] == _lastTransferId && row['business_reference'] != null) {
        number = '${row['business_reference']}';
      }
    }
    _notes.text = 'Fee for $number. The transfer principal is unchanged.';
    await _adjust('charge');
  }

  String _entryButton(String entry) {
    return switch (entry) {
      'customer_receipt' => 'Open customer receipts',
      'supplier_payment' => 'Open supplier payments',
      'customer_refund' => 'Open customer refunds',
      'supplier_refund' => 'Open supplier refunds',
      _ => 'Open the existing workflow',
    };
  }

  Widget _transferForm() {
    return ZoomFormCard(
      title: 'Internal transfer',
      note: 'Same company only. The destination is debited and the source is credited. A fee is a separate bank charge and does not change this principal.',
      children: [
        _moneyMenu('source_bank_account_id', 'Source account', _source, (
          value,
        ) {
          _source = value;
        }),
        const SizedBox(height: ZoomSpace.field),
        _moneyMenu(
          'destination_bank_account_id',
          'Destination account',
          _destination,
          (value) => _destination = value,
        ),
        const SizedBox(height: ZoomSpace.field),
        DropdownButtonFormField<String>(
          key: ValueKey('mode-$_mode'),
          initialValue: _mode,
          decoration: labeledDecoration('Transfer timing'),
          items: const [
            DropdownMenuItem(
              value: 'same_day',
              child: Text('Same date — destination debited, source credited'),
            ),
            DropdownMenuItem(
              value: 'in_transit',
              child: Text('Clears later — uses the transfer clearing account'),
            ),
          ],
          onChanged: _busy
              ? null
              : (value) => setState(() => _mode = value ?? 'same_day'),
        ),
        const SizedBox(height: ZoomSpace.field),
        LabeledField(
          fieldKey: _key('accounting_date'),
          error: _errors['accounting_date'],
          child: AccountingDateField(
            controller: _date,
            label: 'Accounting date',
            focusNode: _node('accounting_date'),
          ),
        ),
        const SizedBox(height: ZoomSpace.field),
        _text('amount', 'Amount', _amount, money: true),
        _text('reference', 'Related transfer reference (optional)', _reference),
        _text('notes', 'Notes', _notes),
        ZoomButtonRow(
          children: [
            ZoomOutlineButton(
              label: 'Save draft',
              onPressed: _busy ? null : () => _saveTransfer(draft: true),
            ),
            ZoomPrimaryButton(
              label: 'Post transfer',
              onPressed: _busy ? null : () => _saveTransfer(draft: false),
            ),
            if (_confirmTransfer)
              ZoomOutlineButton(
                label: 'Post as a separate transfer',
                onPressed: _busy
                    ? null
                    : () => _saveTransfer(draft: false, confirmNew: true),
              ),
            if (_lastTransferId != null)
              ZoomOutlineButton(
                label: 'Post amount as a linked fee',
                onPressed: _busy ? null : _feeForTransfer,
              ),
          ],
        ),
        if (widget.sales != null && _lastTransferId != null) ...[
          const SizedBox(height: ZoomSpace.field),
          const Text(
            'Attach a file to this transfer. The file does not post another movement.',
            style: ZoomType.muted,
          ),
          AttachmentsPanel(
            sales: widget.sales!,
            token: widget.token,
            companyId: widget.companyId,
            sourceKind: 'bank-transfers',
            sourceId: _lastTransferId!,
            canWrite: widget.canWrite,
            canManage: widget.canManage,
          ),
        ],
      ],
    );
  }

  Widget _transfersPane() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _transferForm(),
        const SizedBox(height: ZoomSpace.section),
        ZoomTable(
          headers: const [
            'Date',
            'Number',
            'Document',
            'Settlement',
            'Source',
            'Destination',
            'Amount',
            'Source match',
            'Destination match',
          ],
          amountFrom: 6,
          empty: 'No transfers yet. Each transfer is listed once.',
          rows: [
            for (final row in _transfers)
              [
                '${row['accounting_date']}',
                '${row['business_reference'] ?? 'Draft'}',
                '${row['state']}',
                '${row['settlement'] ?? row['mode']}',
                '${row['source_name'] ?? ''}',
                '${row['destination_name'] ?? ''}',
                '${row['amount']}',
                '${row['source_match'] ?? ''}',
                '${row['destination_match'] ?? ''}',
              ],
          ],
        ),
        for (final row in _transfers)
          if (row['state'] == 'in_transit' ||
              row['state'] == 'posted' ||
              row['state'] == 'cleared' ||
              row['state'] == 'draft')
            Padding(
              padding: const EdgeInsets.only(top: ZoomSpace.field),
              child: ZoomButtonRow(
                children: [
                  if (row['state'] == 'in_transit') ...[
                    SizedBox(
                      width: MediaQuery.sizeOf(context).width < 760
                          ? MediaQuery.sizeOf(context).width - 48
                          : 220,
                      child: LabeledField(
                        fieldKey: _key('clearance_date'),
                        error: _errors['clearance_date'],
                        child: AccountingDateField(
                          controller: _clearDate,
                          label: 'Clearance date',
                          focusNode: _node('clearance_date'),
                        ),
                      ),
                    ),
                    ZoomPrimaryButton(
                      label: 'Clear destination',
                      onPressed: _busy
                          ? null
                          : () => _clear(row['id'] as String),
                    ),
                  ],
                  ZoomDangerButton(
                    label: 'Delete',
                    onPressed: _busy
                        ? null
                        : () => _reverse(row['id'] as String),
                  ),
                ],
              ),
            ),
        _text('reason', 'Reversal reason', _reason),
      ],
    );
  }

  Widget _importPane() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _bankPicker(),
        const SizedBox(height: ZoomSpace.field),
        ZoomFileDrop(
          enabled: !_busy,
          detail: 'CSV statement',
          extensions: const ['csv', 'txt'],
          onRejected: (message) => setState(() => _technical = message),
          onFiles: (files) => _useCsv(files.first),
          child: ZoomOutlineButton(
            label: _csvName == null
                ? 'Choose CSV statement'
                : 'Chosen $_csvName',
            onPressed: _busy ? null : _pickCsv,
          ),
        ),
        const SizedBox(height: ZoomSpace.field),
        _choice('Date format', _dateFormat, const ['DMY', 'MDY', 'YMD'], (
          value,
        ) {
          _dateFormat = value;
        }),
        _choice(
          'Amount columns',
          _amountMode,
          const ['signed', 'debit_credit'],
          (value) {
            _amountMode = value;
          },
        ),
        _choice(
          'A debit column means',
          _debitMeaning,
          const ['money_out', 'money_in'],
          (value) {
            _debitMeaning = value;
          },
        ),
        if (_errors['column_mapping'] != null)
          FieldErrorText(_errors['column_mapping']),
        if (_headers.isEmpty)
          const Text('Choose a CSV file to map its columns.')
        else ...[
          _headerMenu('Booking date', _colDate, (value) => _colDate = value),
          _headerMenu(
            'Description',
            _colDescription,
            (value) => _colDescription = value,
          ),
          _headerMenu('Value date', _colValue, (value) => _colValue = value),
          _headerMenu(
            'Bank reference',
            _colReference,
            (value) => _colReference = value,
          ),
          if (_amountMode == 'signed')
            _headerMenu(
              'Signed amount',
              _colAmount,
              (value) => _colAmount = value,
            )
          else ...[
            _headerMenu('Debit', _colDebit, (value) => _colDebit = value),
            _headerMenu('Credit', _colCredit, (value) => _colCredit = value),
          ],
          _headerMenu(
            'Running balance',
            _colBalance,
            (value) => _colBalance = value,
          ),
        ],
        ZoomButtonRow(
          children: [
            ZoomOutlineButton(
              label: 'Preview',
              onPressed: _busy ? null : _previewImport,
            ),
            ZoomPrimaryButton(
              label: 'Import statement rows',
              onPressed: _busy ? null : _import,
            ),
          ],
        ),
        const SizedBox(height: ZoomSpace.section),
        ZoomTable(
          headers: const ['Row', 'Date', 'Description', 'Amount', 'Result'],
          amountFrom: 3,
          empty:
              'Preview a file to see accepted, rejected, and suspected rows.',
          rows: [
            for (final row in _preview)
              [
                '${row['row_number']}',
                '${row['booking_date'] ?? row['raw_booking_date']}',
                '${row['description']}',
                '${row['signed_amount'] ?? ''}',
                row['reject_reason']?.toString() ?? 'ready',
              ],
          ],
        ),
        _text('notes', 'Duplicate review note', _notes),
        for (final row in _statement)
          if (row['duplicate_status'] == 'suspected')
            ZoomButtonRow(
              children: [
                Text('Suspected ${row['description']} ${row['signed_amount']}'),
                ZoomOutlineButton(
                  label: 'Keep',
                  onPressed: _busy
                      ? null
                      : () => _review(row['id'] as String, 'accept'),
                ),
                ZoomDangerButton(
                  label: 'Reject duplicate',
                  onPressed: _busy
                      ? null
                      : () => _review(row['id'] as String, 'reject'),
                ),
              ],
            ),
      ],
    );
  }

  Widget _reconcilePane() {
    final session = _session;
    final suggestions = _suggestions();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _bankPicker(),
        const SizedBox(height: ZoomSpace.field),
        AccountingDateField(
          controller: _from,
          label: 'Statement period starts',
        ),
        const SizedBox(height: ZoomSpace.field),
        AccountingDateField(controller: _to, label: 'Statement period ends'),
        const SizedBox(height: ZoomSpace.field),
        LabeledField(
          fieldKey: _key('opening_balance'),
          error: _errors['opening_balance'],
          child: TextField(
            controller: _opening,
            focusNode: _node('opening_balance'),
            inputFormatters: amountInputFormatters,
            decoration: labeledDecoration('Opening statement balance'),
          ),
        ),
        const SizedBox(height: ZoomSpace.field),
        TextField(
          controller: _closing,
          inputFormatters: amountInputFormatters,
          decoration: labeledDecoration('Closing statement balance'),
        ),
        const SizedBox(height: ZoomSpace.field),
        ZoomPrimaryButton(
          label: 'Prepare reconciliation',
          onPressed: _busy ? null : _saveSession,
        ),
        if (session != null) ...[
          const SizedBox(height: ZoomSpace.section),
          Text(
            'Book ${session['book_balance']} · statement closing ${session['closing_balance']} · difference ${session['difference']}',
            style: ZoomType.sectionTitle,
          ),
          Text(
            'Outstanding deposits ${session['outstanding_deposits']} · outstanding payments ${session['outstanding_payments']}',
            style: ZoomType.body,
          ),
          Text(session['note'] as String? ?? '', style: ZoomType.muted),
          const SizedBox(height: ZoomSpace.field),
          const Text(
            'Suggestions need confirmation. Matching does not post another journal.',
          ),
          for (final hint in suggestions)
            ZoomQuietButton(label: hint, onPressed: null),
          if (_statement.where((line) => line['status'] == 'accepted').isEmpty)
            const Text('No accepted statement lines for this bank yet.')
          else
            DropdownButtonFormField<String>(
              key: ValueKey('statement-$_statementId'),
              initialValue: _statement.any((line) => line['id'] == _statementId)
                  ? _statementId
                  : null,
              isExpanded: true,
              decoration: labeledDecoration('Statement line'),
              items: [
                for (final line in _statement.where(
                  (line) => line['status'] == 'accepted',
                ))
                  DropdownMenuItem(
                    value: line['id'] as String,
                    child: Text(
                      '${line['booking_date']} ${line['description']} ${line['signed_amount']}',
                    ),
                  ),
              ],
              onChanged: (value) => setState(() => _statementId = value),
            ),
          const SizedBox(height: ZoomSpace.field),
          if (_book.isEmpty)
            const Text('Show the bank book to choose a posted line.')
          else
            DropdownButtonFormField<String>(
              key: ValueKey('book-$_journalLineId'),
              initialValue:
                  _book.any((line) => line['journal_line_id'] == _journalLineId)
                  ? _journalLineId
                  : null,
              isExpanded: true,
              decoration: labeledDecoration('Posted book line'),
              items: [
                for (final line in _book)
                  DropdownMenuItem(
                    value: line['journal_line_id'] as String,
                    child: Text(
                      '${line['accounting_date']} ${line['description']} open ${line['open_amount']}',
                    ),
                  ),
              ],
              onChanged: (value) => setState(() => _journalLineId = value),
            ),
          const SizedBox(height: ZoomSpace.field),
          _labeledChoice(
            'Statement line action',
            _statementAction,
            const [
              ('match_transfer', 'Match existing internal transfer'),
              ('create_transfer', 'Create internal transfer'),
              ('customer_receipt', 'Record customer receipt'),
              ('supplier_payment', 'Record supplier payment'),
              ('bank_charge', 'Record bank charge'),
              ('bank_interest', 'Record bank interest income'),
            ],
            (value) {
              _statementAction = value;
            },
          ),
          Text(_statementActionNote(_statementAction), style: ZoomType.muted),
          const SizedBox(height: ZoomSpace.field),
          if (_statementAction == 'create_transfer') ...[
            _moneyMenu('source_bank_account_id', 'Source account', _source, (
              value,
            ) {
              _source = value;
            }),
            const SizedBox(height: ZoomSpace.field),
            _moneyMenu(
              'destination_bank_account_id',
              'Destination account',
              _destination,
              (value) => _destination = value,
            ),
            const SizedBox(height: ZoomSpace.field),
            ZoomOutlineButton(
              label: 'Fill source or destination from this line',
              onPressed: _busy ? null : _fillFromStatement,
            ),
            const SizedBox(height: ZoomSpace.field),
            ZoomPrimaryButton(
              label: 'Create transfer if none matches',
              onPressed: _busy
                  ? null
                  : () => _saveTransfer(draft: false, confirmNew: false),
            ),
            if (_confirmTransfer)
              ZoomOutlineButton(
                label: 'Post as a separate transfer',
                onPressed: _busy
                    ? null
                    : () => _saveTransfer(draft: false, confirmNew: true),
              ),
          ],
          if (_statementAction == 'customer_receipt' ||
              _statementAction == 'supplier_payment')
            ZoomOutlineButton(
              label: _entryButton(_statementAction),
              onPressed: _busy
                  ? null
                  : () => widget.onOpenSource?.call(_statementAction),
            ),
          const SizedBox(height: ZoomSpace.field),
          TextField(
            controller: _matchAmount,
            inputFormatters: amountInputFormatters,
            decoration: labeledDecoration('Amount to match'),
          ),
          const SizedBox(height: ZoomSpace.field),
          ZoomButtonRow(
            children: [
              ZoomPrimaryButton(
                label: 'Confirm match',
                onPressed: _busy ? null : _match,
              ),
              ZoomOutlineButton(
                label: 'Post bank charge',
                onPressed: _busy ? null : () => _adjust('charge'),
              ),
              ZoomOutlineButton(
                label: 'Post bank interest',
                onPressed: _busy ? null : () => _adjust('interest'),
              ),
              ZoomPrimaryButton(
                label: 'Finalize',
                onPressed: _busy ? null : _finalize,
              ),
            ],
          ),
          _text('amount', 'Charge or interest amount', _amount, money: true),
          _text('reason', 'Reopen reason', _reason),
          ZoomDangerButton(
            label: 'Reopen finalized session',
            onPressed: _busy ? null : _reopen,
          ),
        ],
      ],
    );
  }

  List<String> _suggestions() {
    final hints = <String>[];
    for (final line in _statement.where(
      (line) => line['status'] == 'accepted',
    )) {
      for (final book in _book) {
        final amount = '${line['signed_amount']}';
        final open = '${book['open_amount']}';
        if (amount.isNotEmpty &&
            (open == amount || open == amount.replaceFirst('-', ''))) {
          hints.add(
            'Possible match ${line['description']} $amount with ${book['description']} on ${book['accounting_date']}',
          );
        }
      }
    }
    return hints.take(5).toList();
  }

  Widget _chequesPane() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text(
          'Cheque accounting is not approved. This register stores the cheque and its status. It does not pay an invoice and does not post a journal.',
          key: Key('cheque-policy'),
        ),
        const SizedBox(height: ZoomSpace.field),
        _bankPicker(),
        const SizedBox(height: ZoomSpace.field),
        LabeledField(
          fieldKey: _key('cheque_number'),
          error: _errors['cheque_number'],
          child: TextField(
            controller: _chequeNumber,
            focusNode: _node('cheque_number'),
            decoration: labeledDecoration('Cheque number'),
          ),
        ),
        const SizedBox(height: ZoomSpace.field),
        DropdownButtonFormField<String>(
          key: ValueKey('direction-$_chequeDirection'),
          initialValue: _chequeDirection,
          decoration: labeledDecoration('Direction'),
          items: const [
            DropdownMenuItem(
              value: 'incoming',
              child: Text('Incoming, from a customer'),
            ),
            DropdownMenuItem(
              value: 'outgoing',
              child: Text('Outgoing, to a supplier'),
            ),
          ],
          onChanged: (value) => setState(() => _chequeDirection = value),
        ),
        const SizedBox(height: ZoomSpace.field),
        _text('amount', 'Amount', _amount, money: true),
        AccountingDateField(controller: _date, label: 'Issue date'),
        const SizedBox(height: ZoomSpace.field),
        AccountingDateField(controller: _to, label: 'Due date'),
        const SizedBox(height: ZoomSpace.field),
        ZoomPrimaryButton(
          label: 'Save cheque',
          onPressed: _busy ? null : _saveCheque,
        ),
        const SizedBox(height: ZoomSpace.section),
        ZoomTable(
          headers: const ['Number', 'Direction', 'Amount', 'Status'],
          amountFrom: 2,
          empty: 'No cheques recorded.',
          rows: [
            for (final row in _cheques)
              [
                '${row['cheque_number']}',
                '${row['direction']}',
                '${row['amount']}',
                '${row['status']}',
              ],
          ],
        ),
        for (final row in _cheques)
          ZoomButtonRow(
            children: [
              for (final status in [
                'deposited',
                'cleared',
                'bounced',
                'cancelled',
                'stopped',
              ])
                ZoomOutlineButton(
                  label: status,
                  onPressed: _busy
                      ? null
                      : () => _chequeStatus(row['id'] as String, status),
                ),
            ],
          ),
      ],
    );
  }

  Widget _reportsPane() {
    const reports = [
      'bank-book',
      'cash-book',
      'transfers',
      'transfers-in-transit',
      'unmatched',
      'outstanding',
      'cheques',
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _bankPicker(),
        const SizedBox(height: ZoomSpace.field),
        AccountingDateField(controller: _from, label: 'From'),
        const SizedBox(height: ZoomSpace.field),
        AccountingDateField(controller: _to, label: 'To'),
        const SizedBox(height: ZoomSpace.section),
        for (final report in reports)
          Padding(
            padding: const EdgeInsets.only(bottom: ZoomSpace.field),
            child: ZoomButtonRow(
              children: [
                Text(report, style: ZoomType.body),
                ZoomOutlineButton(
                  label: 'CSV',
                  onPressed: _busy ? null : () => _export(report, 'csv'),
                ),
                ZoomOutlineButton(
                  label: 'PDF',
                  onPressed: _busy ? null : () => _export(report, 'pdf'),
                ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _text(
    String field,
    String label,
    TextEditingController controller, {
    bool money = false,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: ZoomSpace.field),
      child: LabeledField(
        fieldKey: _key(field),
        error: _errors[field],
        child: TextField(
          controller: controller,
          focusNode: _node(field),
          inputFormatters: money ? amountInputFormatters : null,
          decoration: labeledDecoration(label),
        ),
      ),
    );
  }

  Widget _moneyMenu(
    String field,
    String label,
    String? value,
    void Function(String? value) assign,
  ) {
    return LabeledField(
      fieldKey: _key(field),
      error: _errors[field],
      child: DropdownButtonFormField<String>(
        key: ValueKey('$field-$value'),
        initialValue:
            _money.any(
              (item) => '${item.bankId ?? ''}|${item.ledgerId}' == value,
            )
            ? value
            : null,
        isExpanded: true,
        decoration: labeledDecoration(label),
        items: [
          for (final item in _money)
            DropdownMenuItem(
              value: '${item.bankId ?? ''}|${item.ledgerId}',
              child: Text(item.label),
            ),
        ],
        onChanged: _busy
            ? null
            : (selected) => setState(() => assign(selected)),
      ),
    );
  }

  Widget _labeledChoice(
    String label,
    String value,
    List<(String, String)> options,
    void Function(String value) assign,
  ) {
    return Padding(
      padding: const EdgeInsets.only(bottom: ZoomSpace.field),
      child: DropdownButtonFormField<String>(
        key: ValueKey('$label-$value'),
        initialValue: options.any((option) => option.$1 == value)
            ? value
            : null,
        isExpanded: true,
        decoration: labeledDecoration(label),
        items: [
          for (final option in options)
            DropdownMenuItem(value: option.$1, child: Text(option.$2)),
        ],
        onChanged: _busy
            ? null
            : (selected) {
                if (selected != null) {
                  setState(() => assign(selected));
                }
              },
      ),
    );
  }

  Widget _choice(
    String label,
    String value,
    List<String> options,
    void Function(String value) assign,
  ) {
    return Padding(
      padding: const EdgeInsets.only(bottom: ZoomSpace.field),
      child: DropdownButtonFormField<String>(
        key: ValueKey('$label-$value'),
        initialValue: value,
        decoration: labeledDecoration(label),
        items: [
          for (final option in options)
            DropdownMenuItem(value: option, child: Text(option)),
        ],
        onChanged: (selected) {
          if (selected != null) {
            setState(() => assign(selected));
          }
        },
      ),
    );
  }

  Widget _headerMenu(
    String label,
    String? value,
    void Function(String? value) assign,
  ) {
    return Padding(
      padding: const EdgeInsets.only(bottom: ZoomSpace.field),
      child: DropdownButtonFormField<String>(
        key: ValueKey('$label-$value-${_headers.join('|')}'),
        initialValue: _headers.contains(value) ? value : null,
        isExpanded: true,
        decoration: labeledDecoration(label),
        items: [
          for (final header in _headers)
            DropdownMenuItem(value: header, child: Text(header)),
        ],
        onChanged: (selected) => setState(() => assign(selected)),
      ),
    );
  }
}
