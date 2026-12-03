import 'package:flutter/material.dart';

import 'amount_input.dart';
import 'date_fields.dart';
import 'money.dart';
import 'zoom_design.dart';

/// Transaction currency. BHD is the accounting currency and needs no rate.
class CurrencyDraft {
  String code = 'BHD';
  final rate = TextEditingController();
  final vatRate = TextEditingController();
  final rateDate = TextEditingController();
  final source = TextEditingController();
  final note = TextEditingController();
  final supplyDate = TextEditingController();
  final taxPoint = TextEditingController();
  final settlementRate = TextEditingController();
  final settlementDate = TextEditingController();
  final settlementSource = TextEditingController();
  final settlementNote = TextEditingController();

  void dispose() {
    for (final controller in [
      rate,
      vatRate,
      rateDate,
      source,
      note,
      supplyDate,
      taxPoint,
      settlementRate,
      settlementDate,
      settlementSource,
      settlementNote,
    ]) {
      controller.dispose();
    }
  }

  void load(Object? raw) {
    if (raw is! Map) {
      code = 'BHD';
      return;
    }
    code = '${raw['code'] ?? 'BHD'}'.trim().toUpperCase();
    if (code.isEmpty) {
      code = 'BHD';
    }
    rate.text = groupAmount('${raw['accounting_rate'] ?? ''}');
    vatRate.text = groupAmount('${raw['vat_rate'] ?? ''}');
    rateDate.text = '${raw['rate_date'] ?? ''}';
    source.text = '${raw['rate_source'] ?? ''}';
    note.text = '${raw['rate_note'] ?? ''}';
    supplyDate.text = '${raw['supply_date'] ?? ''}';
    taxPoint.text = '${raw['tax_point_date'] ?? ''}';
  }

  Map<String, Object?> fields({bool includeSettlement = false}) {
    if (code == 'BHD') {
      return {'currency_code': 'BHD'};
    }
    return {
      'currency_code': code,
      'accounting_rate': plainAmount(rate.text),
      'vat_rate': plainAmount(vatRate.text),
      'rate_date': rateDate.text.trim(),
      'rate_source': source.text.trim(),
      'rate_note': note.text.trim(),
      'supply_date': supplyDate.text.trim(),
      'tax_point_date': taxPoint.text.trim(),
      if (includeSettlement) 'settlement_rate': plainAmount(settlementRate.text),
      if (includeSettlement) 'settlement_rate_date': settlementDate.text.trim(),
      if (includeSettlement) 'settlement_rate_source': settlementSource.text.trim(),
      if (includeSettlement) 'settlement_rate_note': settlementNote.text.trim(),
    };
  }
}

class CurrencyFields extends StatelessWidget {
  const CurrencyFields({
    super.key,
    required this.draft,
    required this.onChanged,
    this.enabled = true,
    this.includeSettlement = false,
    this.compact = false,
    this.ratesOnly = false,
  });

  final CurrencyDraft draft;
  final VoidCallback onChanged;
  final bool enabled;
  final bool includeSettlement;

  /// A short code menu, without the rate fields.
  final bool compact;

  /// Rate fields only, for a foreign currency chosen in a [compact] menu.
  final bool ratesOnly;

  @override
  Widget build(BuildContext context) {
    final foreign = draft.code != 'BHD';
    if (ratesOnly) {
      if (!foreign) {
        return const SizedBox.shrink();
      }
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SizedBox(height: 8),
          ..._rateFields(),
        ],
      );
    }
    final menu = _menu();
    if (compact || !foreign) {
      return menu;
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        menu,
        const SizedBox(height: 8),
        ..._rateFields(),
      ],
    );
  }

  Widget _menu() {
    final selected = _currencyChoices.contains(draft.code) ? draft.code : 'BHD';
    return DropdownButtonFormField<String>(
      key: ValueKey('currency-$selected'),
      initialValue: selected,
      isExpanded: true,
      isDense: true,
      decoration: const InputDecoration(labelText: 'Currency'),
      style: ZoomType.body,
      items: [
        for (final code in _currencyChoices)
          DropdownMenuItem(value: code, child: Text(code)),
      ],
      onChanged: enabled
          ? (value) {
              if (value == null || value == draft.code) {
                return;
              }
              draft.code = value;
              onChanged();
            }
          : null,
    );
  }

  List<String> get _currencyChoices {
    final code = draft.code.trim().toUpperCase();
    if (code.isEmpty || ordinaryCurrencies.contains(code)) {
      return ordinaryCurrencies;
    }
    return [code, ...ordinaryCurrencies];
  }

  List<Widget> _rateFields() {
    return [
          TextField(
            controller: draft.rate,
            inputFormatters: amountInputFormatters,
            enabled: enabled,
            decoration: InputDecoration(labelText: '1 ${draft.code} = … BHD'),
            onChanged: (_) => onChanged(),
          ),
          TextField(
            controller: draft.vatRate,
            inputFormatters: amountInputFormatters,
            enabled: enabled,
            decoration: const InputDecoration(
              labelText: 'VAT rate in BHD per 1 unit (blank uses the accounting rate)',
            ),
            onChanged: (_) => onChanged(),
          ),
          AccountingDateField(
            controller: draft.rateDate,
            label: 'Rate date',
            enabled: enabled,
          ),
          TextField(
            controller: draft.source,
            enabled: enabled,
            decoration: const InputDecoration(labelText: 'Rate source'),
            onChanged: (_) => onChanged(),
          ),
          TextField(
            controller: draft.note,
            enabled: enabled,
            decoration: const InputDecoration(labelText: 'What this rate covers'),
            onChanged: (_) => onChanged(),
          ),
          AccountingDateField(
            controller: draft.supplyDate,
            label: 'Date of supply',
            enabled: enabled,
          ),
          AccountingDateField(
            controller: draft.taxPoint,
            label: 'VAT tax point (blank uses the earlier of supply and document date)',
            enabled: enabled,
          ),
          if (includeSettlement) ...[
            TextField(
              controller: draft.settlementRate,
              inputFormatters: amountInputFormatters,
              enabled: enabled,
              decoration: const InputDecoration(
                labelText: 'Settlement rate in BHD per 1 unit',
                helperText:
                    'Cash uses this rate. The expense stays at the accounting rate.',
              ),
              onChanged: (_) => onChanged(),
            ),
            AccountingDateField(
              controller: draft.settlementDate,
              label: 'Settlement rate date',
              enabled: enabled,
            ),
            TextField(
              controller: draft.settlementSource,
              enabled: enabled,
              decoration: const InputDecoration(labelText: 'Settlement rate source'),
              onChanged: (_) => onChanged(),
            ),
            TextField(
              controller: draft.settlementNote,
              enabled: enabled,
              decoration: const InputDecoration(
                labelText: 'What the settlement rate covers',
              ),
              onChanged: (_) => onChanged(),
            ),
          ],
    ];
  }
}

const ordinaryCurrencies = [
  'BHD',
  'USD',
  'EUR',
  'GBP',
  'SAR',
  'AED',
  'KWD',
  'QAR',
  'OMR',
  'JPY',
  'CNY',
  'INR',
  'CHF',
  'CAD',
  'AUD',
];
