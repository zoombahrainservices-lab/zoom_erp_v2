import 'package:flutter_test/flutter_test.dart';
import 'package:zoom_accounting/client_shell.dart';

void main() {
  test('remote clients must use https and localhost is explicit', () {
    expect(validateServerAddress('https://books.example'), isNull);
    expect(validateServerAddress('http://127.0.0.1:8080'), isNull);
    expect(validateServerAddress('http://192.168.1.20:8090'), isNotNull);
    expect(validateServerAddress('http://127.0.0.1:5432'), isNotNull);
    expect(
      validateServerAddress('https://user:secret@books.example'),
      isNotNull,
    );
    expect(validateServerAddress(''), isNotNull);
    expect(
      validateServerAddress('http://127.0.0.1:8080', allowLoopback: false),
      isNotNull,
    );
    expect(
      validateServerAddress(
        'https://zoomfarzi.tail66623b.ts.net',
        allowLoopback: false,
      ),
      isNull,
    );
  });
}
