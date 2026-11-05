import 'package:flutter/material.dart';

import 'connection_screen.dart';

const fieldErrorColor = Color(0xFFB42318);

class FieldErrorText extends StatelessWidget {
  const FieldErrorText(this.message, {super.key});

  final String? message;

  @override
  Widget build(BuildContext context) {
    final message = this.message;
    if (message == null || message.isEmpty) {
      return const SizedBox.shrink();
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Semantics(
        container: true,
        liveRegion: true,
        label: message,
        child: Text(
          message,
          style: const TextStyle(
            color: fieldErrorColor,
            fontSize: 13,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }
}

class LabeledField extends StatelessWidget {
  const LabeledField({
    required this.fieldKey,
    required this.error,
    required this.child,
    super.key,
  });

  final GlobalKey fieldKey;
  final String? error;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return KeyedSubtree(
      key: fieldKey,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          FieldErrorText(error),
          child,
        ],
      ),
    );
  }
}

InputDecoration labeledDecoration(
  String label, {
  String? error,
  String? helper,
  String? hint,
}) {
  final invalid = error != null && error.isNotEmpty;
  final border = OutlineInputBorder(
    borderSide: BorderSide(
      color: invalid ? fieldErrorColor : const Color(0xFFD0D7DC),
      width: invalid ? 1.5 : 1,
    ),
  );
  return InputDecoration(
    labelText: label,
    helperText: helper,
    helperMaxLines: 3,
    hintText: hint,
    isDense: true,
    filled: true,
    fillColor: Colors.white,
    contentPadding: const EdgeInsets.fromLTRB(12, 16, 12, 12),
    border: border,
    enabledBorder: border,
    focusedBorder: OutlineInputBorder(
      borderSide: BorderSide(
        color: invalid ? fieldErrorColor : zoomLightBlue,
        width: 1.5,
      ),
    ),
  );
}

Future<void> revealField(GlobalKey key, FocusNode? node) async {
  final context = key.currentContext;
  if (context != null) {
    await Scrollable.ensureVisible(
      context,
      alignment: 0.2,
      duration: const Duration(milliseconds: 200),
    );
  }
  node?.requestFocus();
}
