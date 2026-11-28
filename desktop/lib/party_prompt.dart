import 'package:flutter/material.dart';

import 'connection_screen.dart';
import 'ledger_api.dart';
import 'party_form.dart';
import 'zoom_design.dart';

const newPartyValue = '__new_party__';

String addPartyLabel(String label) => 'Add new ${label.toLowerCase()}';

DropdownMenuItem<String> newPartyMenuItem(String label) {
  return DropdownMenuItem(
    value: newPartyValue,
    child: Row(
      children: [
        const Icon(Icons.add, size: 18, color: zoomLightBlue),
        const SizedBox(width: 8),
        Text(
          addPartyLabel(label),
          style: const TextStyle(
            color: zoomLightBlue,
            fontWeight: FontWeight.w600,
          ),
        ),
      ],
    ),
  );
}

Widget partyField({
  required Widget field,
  required bool canAdd,
  required String label,
  required VoidCallback? onAdd,
}) {
  if (!canAdd) {
    return field;
  }
  return Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      field,
      Align(
        alignment: Alignment.centerLeft,
        child: TextButton.icon(
          key: Key('add-party-${label.toLowerCase()}'),
          onPressed: onAdd,
          icon: const Icon(Icons.add, size: 18),
          label: Text(addPartyLabel(label)),
        ),
      ),
    ],
  );
}

Future<Map<String, dynamic>?> showNewPartyDialog(
  BuildContext context, {
  required String title,
  required bool customer,
  required bool supplier,
  String companyCode = 'ZGC',
  required Future<Map<String, dynamic>> Function(Map<String, Object> party)
  create,
  Future<Map<String, dynamic>> Function(
    Map<String, dynamic> existing,
    Map<String, Object> requested,
  )?
  adoptExisting,
}) {
  return showDialog<Map<String, dynamic>>(
    context: context,
    builder: (context) => _NewPartyDialog(
      title: title,
      customer: customer,
      supplier: supplier,
      companyCode: companyCode,
      create: create,
      adoptExisting: adoptExisting,
    ),
  );
}

class _NewPartyDialog extends StatefulWidget {
  const _NewPartyDialog({
    required this.title,
    required this.customer,
    required this.supplier,
    required this.companyCode,
    required this.create,
    this.adoptExisting,
  });

  final String title;
  final bool customer;
  final bool supplier;
  final String companyCode;
  final Future<Map<String, dynamic>> Function(Map<String, Object> party) create;
  final Future<Map<String, dynamic>> Function(
    Map<String, dynamic> existing,
    Map<String, Object> requested,
  )?
  adoptExisting;

  @override
  State<_NewPartyDialog> createState() => _NewPartyDialogState();
}

class _NewPartyDialogState extends State<_NewPartyDialog> {
  final _editor = GlobalKey<PartyEditorState>();
  var _busy = false;

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: (MediaQuery.sizeOf(context).width - 48)
              .clamp(280, 520)
              .toDouble(),
          maxHeight: (MediaQuery.sizeOf(context).height * 0.7)
              .clamp(240, 640)
              .toDouble(),
        ),
        child: SingleChildScrollView(
          child: PartyEditor(
            key: _editor,
            showCompany: true,
            companyCode: widget.companyCode,
            customer: widget.customer,
            supplier: widget.supplier,
            lockCustomer: widget.customer,
            lockSupplier: widget.supplier,
            showButtons: false,
            adoptExisting: widget.adoptExisting,
            save: (party) async {
              setState(() => _busy = true);
              try {
                final created = await widget.create(party);
                if (created['id'] is! String) {
                  throw const LedgerException(
                    'The party was saved but could not be selected.',
                  );
                }
                return created;
              } finally {
                if (mounted) {
                  setState(() => _busy = false);
                }
              }
            },
            onCancel: () => Navigator.pop(context),
            onSaved: (created) => Navigator.pop(context, created),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _busy ? null : () => _editor.currentState?.submit(),
          style: zoomPrimaryButtonStyle(),
          child: const Text('Save'),
        ),
      ],
    );
  }
}
