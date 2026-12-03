import 'package:flutter/material.dart';

import 'date_fields.dart';
import 'jobs_api.dart';
import 'ledger_api.dart';
import 'money.dart';
import 'sales_api.dart';
import 'shell/zoom_nav.dart';
import 'zoom_design.dart';

/// True when this activity is configured as a rental place. The name is not used.
bool isRentalActivity(Map<String, dynamic>? activity) {
  if (activity == null || activity['archived'] == true) {
    return false;
  }
  if (activity['rental_category_id'] != null) {
    return true;
  }
  final code = '${activity['code'] ?? ''}';
  return code == 'OFFICE_RENT' || code == 'WAREHOUSE_RENT';
}

Map<String, dynamic>? activityById(
  List<Map<String, dynamic>> activities,
  String? id,
) {
  if (id == null || id.isEmpty) {
    return null;
  }
  for (final row in activities) {
    if ('${row['id']}' == id) {
      return row;
    }
  }
  return null;
}

String rentalMonth(String value) {
  final parsed = dateFromApi(value.trim());
  if (parsed == null) {
    return '';
  }
  return dateToApi(DateTime(parsed.year, parsed.month, 1));
}

class RentalShareDraft {
  RentalShareDraft({
    this.propertyId,
    String period = '',
    this.role = 'landlord_rent',
    String amount = '',
  }) {
    this.period.text = period;
    this.amount.text = amount;
  }

  String? propertyId;
  final TextEditingController period = TextEditingController();
  String role;
  final TextEditingController amount = TextEditingController();

  void dispose() {
    period.dispose();
    amount.dispose();
  }
}

/// Month and split rows for one bill or expense. The form Save action reads it.
class RentalCostState {
  final TextEditingController month = TextEditingController();
  var monthTouched = false;
  var split = false;
  var singleRole = 'landlord_rent';
  String? savedPropertyId;
  var rows = <RentalShareDraft>[];
  String? boundSourceId;
  var hydrated = false;
  Map<String, dynamic>? summary;

  void dispose() {
    month.dispose();
    for (final row in rows) {
      row.dispose();
    }
  }

  /// A new document keeps the month the staff member already typed. Opening
  /// a different document starts again.
  void attach(String? sourceId) {
    if (sourceId == boundSourceId) {
      return;
    }
    final firstSave = boundSourceId == null && sourceId != null;
    boundSourceId = sourceId;
    if (firstSave) {
      return;
    }
    hydrated = false;
    summary = null;
    split = false;
    monthTouched = false;
    singleRole = 'landlord_rent';
    savedPropertyId = null;
    month.clear();
    for (final row in rows) {
      row.dispose();
    }
    rows = [];
  }

  void ensureDefaultMonth(String documentDate) {
    if (monthTouched || month.text.trim().isNotEmpty) {
      return;
    }
    final start = rentalMonth(documentDate);
    if (start.isNotEmpty) {
      month.text = start;
    }
  }

  void hydrate(Map<String, dynamic> loaded) {
    if (hydrated) {
      return;
    }
    summary = loaded;
    final shares = JobsApi.rows(loaded['shares']);
    if (shares.length > 1 && rows.isEmpty) {
      split = true;
      rows = [
        for (final share in shares)
          RentalShareDraft(
            propertyId: '${share['property_id'] ?? ''}',
            period: '${share['period'] ?? ''}',
            role: '${share['role'] ?? 'landlord_rent'}',
            amount: '${share['amount'] ?? ''}',
          ),
      ];
    } else if (shares.length == 1) {
      singleRole = '${shares.first['role'] ?? 'landlord_rent'}';
      savedPropertyId = '${shares.first['property_id'] ?? ''}';
      if (!monthTouched && month.text.trim().isEmpty) {
        month.text = '${shares.first['period'] ?? ''}';
      }
    }
    hydrated = true;
  }
}

class RentalSavePlan {
  const RentalSavePlan({required this.shares, this.error});

  final List<Map<String, Object?>> shares;
  final String? error;
}

const rentalShareTotalMessage =
    'The shares must add up to the bill or expense amount, in BHD to three decimal places.';

/// One activity uses the cost the server already calculated. A split uses the
/// amounts staff entered, and those amounts must match that cost.
RentalSavePlan planRentalSave({
  required bool rental,
  required bool split,
  required String month,
  required String documentDate,
  required String? activityId,
  required String sourceAmount,
  required String singleRole,
  required List<RentalShareDraft> rows,
}) {
  if (!rental) {
    return const RentalSavePlan(shares: []);
  }
  BigInt eligible;
  try {
    eligible = parseBhd(sourceAmount);
  } on MoneyException {
    return const RentalSavePlan(
      shares: [],
      error: 'The cost amount on this record could not be read.',
    );
  }
  if (eligible <= BigInt.zero) {
    return const RentalSavePlan(
      shares: [],
      error: 'This cost has no amount to assign.',
    );
  }
  if (!split) {
    final period = rentalMonth(month.trim().isEmpty ? documentDate : month);
    if (period.isEmpty || (activityId ?? '').isEmpty) {
      return const RentalSavePlan(
        shares: [],
        error: 'Enter the rental month, such as 2026-12-01.',
      );
    }
    final role = singleRole == 'other' ? 'other' : 'landlord_rent';
    return RentalSavePlan(
      shares: [
        {
          'property_activity_id': activityId,
          'period': period,
          'role': role,
          'amount': formatBhd(eligible),
        },
      ],
    );
  }
  final shares = <Map<String, Object?>>[];
  var sum = BigInt.zero;
  for (final row in rows) {
    final propertyId = row.propertyId ?? '';
    final period = rentalMonth(row.period.text);
    if (propertyId.isEmpty || period.isEmpty || row.amount.text.trim().isEmpty) {
      return const RentalSavePlan(
        shares: [],
        error: 'Each split needs an activity, a rental month, and an amount.',
      );
    }
    final BigInt amount;
    try {
      amount = parseBhd(row.amount.text);
    } on MoneyException catch (error) {
      return RentalSavePlan(shares: const [], error: error.message);
    }
    if (amount <= BigInt.zero) {
      return const RentalSavePlan(
        shares: [],
        error: 'Enter each share in BHD with up to 3 decimals, such as 500.000.',
      );
    }
    sum = addBhd(sum, amount);
    shares.add({
      'property_activity_id': propertyId,
      'period': period,
      'role': row.role == 'other' ? 'other' : 'landlord_rent',
      'amount': formatBhd(amount),
    });
  }
  if (shares.isEmpty) {
    return const RentalSavePlan(
      shares: [],
      error: 'Add the activities and months this cost covers.',
    );
  }
  if (sum != eligible) {
    return RentalSavePlan(
      shares: const [],
      error:
          'The shares must add up to BHD ${formatBhd(eligible)}. $rentalShareTotalMessage',
    );
  }
  return RentalSavePlan(shares: shares);
}

/// Saves the rental assignment for a document that was just saved. Replacing
/// the active shares keeps one assignment. Released shares stay in history.
Future<String?> saveRentalCost({
  required SalesApi sales,
  required String token,
  required String companyId,
  required String sourceKind,
  required String sourceId,
  required String? activityId,
  required List<Map<String, dynamic>> activities,
  required String documentDate,
  required RentalCostState state,
}) async {
  state.attach(sourceId);
  try {
    final current = await sales.get(
      token,
      'companies/$companyId/rental-summary?source_kind=$sourceKind&source_id=$sourceId',
    );
    if (!state.hydrated) {
      state.hydrate(current);
    }
    final rental = isRentalActivity(activityById(activities, activityId));
    final existing = JobsApi.rows(current['shares']);
    if (!rental && existing.isEmpty && !state.split) {
      state.split = false;
      return null;
    }
    final plan = planRentalSave(
      rental: rental,
      split: rental && state.split,
      month: state.month.text,
      documentDate: documentDate,
      activityId: activityId,
      sourceAmount: '${current['source_amount'] ?? ''}',
      singleRole: activityId == state.savedPropertyId
          ? state.singleRole
          : 'landlord_rent',
      rows: state.rows,
    );
    if (plan.error != null) {
      return plan.error;
    }
    if (!rental) {
      state.split = false;
    }
    if (plan.shares.isEmpty && existing.isEmpty) {
      return null;
    }
    final saved = await sales.command(
      token,
      companyId,
      'rental-shares',
      {
        'source_kind': sourceKind,
        'source_id': sourceId,
        'shares': plan.shares,
      },
    );
    state.summary = saved;
    state.hydrated = true;
    return null;
  } on LedgerException catch (error) {
    return error.message;
  }
}

class RentalCostFields extends StatefulWidget {
  const RentalCostFields({
    required this.state,
    required this.sales,
    required this.token,
    required this.companyId,
    required this.sourceKind,
    required this.activities,
    required this.activityId,
    required this.documentDate,
    this.sourceId,
    this.canWrite = false,
    this.enabled = true,
    this.onChanged,
    super.key,
  });

  final RentalCostState state;
  final SalesApi sales;
  final String token;
  final String companyId;
  final String sourceKind;
  final List<Map<String, dynamic>> activities;
  final String? activityId;
  final String documentDate;
  final String? sourceId;
  final bool canWrite;
  final bool enabled;
  final VoidCallback? onChanged;

  @override
  State<RentalCostFields> createState() => _RentalCostFieldsState();
}

class _RentalCostFieldsState extends State<RentalCostFields> {
  var _loading = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _applyDefault();
    _load();
  }

  @override
  void didUpdateWidget(RentalCostFields oldWidget) {
    super.didUpdateWidget(oldWidget);
    _applyDefault();
    if (oldWidget.sourceId != widget.sourceId) {
      _load();
    }
  }

  void _applyDefault() {
    final activity = activityById(widget.activities, widget.activityId);
    if (!isRentalActivity(activity) || widget.state.split) {
      return;
    }
    widget.state.ensureDefaultMonth(widget.documentDate);
  }

  Future<void> _load() async {
    final sourceId = widget.sourceId;
    if (sourceId == null || sourceId.isEmpty) {
      return;
    }
    widget.state.attach(sourceId);
    if (widget.state.hydrated && widget.state.boundSourceId == sourceId) {
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final summary = await widget.sales.get(
        widget.token,
        'companies/${widget.companyId}/rental-summary?source_kind=${widget.sourceKind}&source_id=$sourceId',
      );
      if (!mounted) {
        return;
      }
      setState(() {
        widget.state.hydrate(summary);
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

  void _changed() {
    widget.onChanged?.call();
    setState(() {});
  }

  void _open(Map<String, dynamic> share) {
    final period = '${share['period'] ?? ''}';
    final property = '${share['property_id'] ?? widget.activityId ?? ''}';
    ZoomNav.maybeOf(context)?.open(
      'business-results',
      ZoomOpenArgs(
        filters: {
          'property_id': property,
          'rental_period': period,
          'as_of': '${widget.state.summary?['as_of'] ?? ''}',
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final activity = activityById(widget.activities, widget.activityId);
    final rental = isRentalActivity(activity);
    final shares = JobsApi.rows(widget.state.summary?['shares']);
    if (!rental) {
      return const SizedBox.shrink();
    }
    final state = widget.state;
    final editable = widget.enabled && widget.canWrite;
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        key: const Key('rental-summary'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_loading) const LinearProgressIndicator(),
          if (_error != null)
            Text(_error!, style: const TextStyle(color: ZoomColors.danger)),
          if (!state.split) ...[
            TextFormField(
              key: const Key('rental-month'),
              controller: state.month,
              enabled: editable,
              decoration: const InputDecoration(
                labelText: 'Rental month',
                helperText: '2026-12-01',
                isDense: true,
              ),
              onChanged: (_) {
                state.monthTouched = true;
                _changed();
              },
            ),
            const SizedBox(height: 4),
            Text(
              'This cost is assigned to the selected activity for this rental month.',
              style: ZoomType.muted,
            ),
          ],
          if (state.split)
            for (var index = 0; index < state.rows.length; index += 1)
              _splitRow(index, editable),
          if (editable)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                key: const Key('rental-split'),
                onPressed: () {
                  state.split = true;
                  if (state.rows.isEmpty) {
                    state.rows.add(
                      RentalShareDraft(
                        propertyId: widget.activityId,
                        period: rentalMonth(
                          state.month.text.trim().isEmpty
                              ? widget.documentDate
                              : state.month.text,
                        ),
                      ),
                    );
                  }
                  _changed();
                },
                child: Text(state.split ? 'Add another activity or month' : 'Split cost'),
              ),
            ),
          if ('${widget.state.summary?['source_state'] ?? ''}' == 'draft')
            const Text(
              'This draft is not in the rental result until it is posted.',
            ),
          if (shares.length == 1)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                key: const Key('rental-view-result'),
                onPressed: () => _open(shares.first),
                child: const Text('View rental result'),
              ),
            ),
          if (shares.length > 1)
            for (final share in shares)
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(
                  '${share['property_name'] ?? ''} · ${share['period_label'] ?? ''} · BHD ${share['amount'] ?? ''}',
                ),
                trailing: TextButton(
                  onPressed: () => _open(share),
                  child: const Text('View rental result'),
                ),
              ),
        ],
      ),
    );
  }

  Widget _splitRow(int index, bool editable) {
    final row = widget.state.rows[index];
    final rentalActivities = [
      for (final activity in widget.activities)
        if (isRentalActivity(activity)) activity,
    ];
    final known = rentalActivities.any((activity) => activity['id'] == row.propertyId);
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          DropdownButtonFormField<String>(
            key: ValueKey('rental-split-activity-$index-${row.propertyId}'),
            initialValue: known ? row.propertyId : null,
            isExpanded: true,
            decoration: const InputDecoration(
              labelText: 'Activity',
              isDense: true,
            ),
            items: [
              for (final activity in rentalActivities)
                DropdownMenuItem(
                  value: '${activity['id']}',
                  child: Text('${activity['name'] ?? ''}'),
                ),
            ],
            onChanged: editable
                ? (value) {
                    row.propertyId = value;
                    _changed();
                  }
                : null,
          ),
          TextFormField(
            key: ValueKey('rental-split-month-$index'),
            controller: row.period,
            enabled: editable,
            decoration: const InputDecoration(
              labelText: 'Rental month',
              isDense: true,
            ),
          ),
          TextFormField(
            key: ValueKey('rental-split-amount-$index'),
            controller: row.amount,
            enabled: editable,
            decoration: const InputDecoration(
              labelText: 'Amount',
              helperText: 'BHD, such as 500.000',
              isDense: true,
            ),
          ),
        ],
      ),
    );
  }
}
