import 'dart:js_interop';

@JS('print')
external void _browserPrint();

bool get canPrintAccountingPage => true;

Future<void> printAccountingPage() async {
  _browserPrint();
}
