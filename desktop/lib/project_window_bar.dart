import 'package:flutter/material.dart';

import 'date_fields.dart';
import 'field_error.dart';
import 'jobs_api.dart';
import 'zoom_design.dart';

const _bases = {'Lifetime': 'lifetime', 'As of': 'as_of', 'Period': 'period'};

/// Chooses the dates project figures cover: Lifetime, As of one date, or a
/// Period. Show sends the chosen window once its dates are valid.
class ProjectWindowBar extends StatefulWidget {
  const ProjectWindowBar({
    required this.initial,
    required this.onShow,
    required this.keyPrefix,
    this.busy = false,
    super.key,
  });

  final ProjectWindow initial;
  final ValueChanged<ProjectWindow> onShow;
  final String keyPrefix;
  final bool busy;

  @override
  State<ProjectWindowBar> createState() => _ProjectWindowBarState();
}

class _ProjectWindowBarState extends State<ProjectWindowBar> {
  late String _basis = widget.initial.basis;
  late final _from = TextEditingController(text: widget.initial.from ?? '');
  late final _to = TextEditingController(
    text: widget.initial.to ?? dateToApi(DateTime.now()),
  );
  String? _error;

  @override
  void dispose() {
    _from.dispose();
    _to.dispose();
    super.dispose();
  }

  void _show() {
    final error = switch (_basis) {
      'lifetime' => null,
      'as_of' => validateReportRange('', _to.text, asOf: true),
      _ => validateReportRange(_from.text, _to.text),
    };
    setState(() => _error = error);
    if (error != null) {
      return;
    }
    widget.onShow(switch (_basis) {
      'lifetime' => const ProjectWindow.lifetime(),
      'as_of' => ProjectWindow.asOf(_to.text.trim()),
      _ => ProjectWindow.period(_from.text.trim(), _to.text.trim()),
    });
  }

  @override
  Widget build(BuildContext context) {
    final label = _bases.entries.firstWhere((entry) => entry.value == _basis);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 12,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.end,
          children: [
            ZoomChoiceBar(
              key: Key('${widget.keyPrefix}-basis'),
              options: _bases.keys.toList(),
              selected: label.key,
              onSelected: widget.busy
                  ? null
                  : (option) => setState(() {
                      _basis = _bases[option]!;
                      _error = null;
                    }),
            ),
            if (_basis == 'period')
              SizedBox(
                width: 180,
                child: AccountingDateField(controller: _from, label: 'From'),
              ),
            if (_basis != 'lifetime')
              SizedBox(
                width: 180,
                child: AccountingDateField(
                  controller: _to,
                  label: _basis == 'period' ? 'To' : 'As of',
                ),
              ),
            ZoomOutlineButton(
              key: Key('${widget.keyPrefix}-apply'),
              label: 'Show',
              onPressed: widget.busy ? null : _show,
            ),
          ],
        ),
        FieldErrorText(_error),
      ],
    );
  }
}
