import 'dart:js_interop';

import 'package:web/web.dart';

final _listeners = <void Function(String label, String value)>[];
var _installed = false;

/// The staff date box is a semantics input. A value typed into that box has
/// to be read from the element, because the editing session may not have
/// forwarded it into the field controller yet.
void bindDateDom(void Function(String label, String value) listener) {
  _listeners.add(listener);
  if (_installed) {
    return;
  }
  _installed = true;
  document.addEventListener('input', _fromEvent.toJS);
  document.addEventListener('change', _fromEvent.toJS);
  document.addEventListener('focusout', _fromEvent.toJS);
  document.addEventListener('pointerdown', _commitActive.toJS, true.toJS);
}

void unbindDateDom(void Function(String label, String value) listener) {
  _listeners.remove(listener);
}

void _fromEvent(Event event) {
  final target = event.target;
  if (target == null || !target.isA<HTMLInputElement>()) {
    return;
  }
  _emit(target as HTMLInputElement);
}

void _commitActive(Event event) {
  final active = document.activeElement;
  if (active == null || !active.isA<HTMLInputElement>()) {
    return;
  }
  _emit(active as HTMLInputElement);
}

void _emit(HTMLInputElement input) {
  final label = input.getAttribute('aria-label') ?? '';
  if (label.isEmpty) {
    return;
  }
  final value = input.value;
  for (final listener in List<void Function(String, String)>.of(_listeners)) {
    listener(label, value);
  }
}
