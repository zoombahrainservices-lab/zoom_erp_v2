import 'package:flutter_test/flutter_test.dart';
import 'package:zoom_accounting/api_base.dart';

void main() {
  test('Windows keeps the local API when no address is configured', () {
    expect(
      resolveApiBase(configured: '', web: false, mobile: false),
      Uri.parse('http://127.0.0.1:8080'),
    );
  });

  test('an explicit address is used on every client', () {
    expect(
      resolveApiBase(
        configured: 'http://127.0.0.1:8082',
        web: true,
        page: Uri.parse('http://127.0.0.1:7357/'),
      ),
      Uri.parse('http://127.0.0.1:8082'),
    );
  });

  test('a phone does not assume its own localhost is the company server', () {
    expect(resolveApiBase(configured: '', web: false, mobile: true), Uri());
    expect(
      resolveApiBase(
        configured: 'https://zoomfarzi.tail66623b.ts.net',
        web: false,
        mobile: true,
      ),
      Uri.parse('https://zoomfarzi.tail66623b.ts.net'),
    );
  });

  test('a packaged file page does not assume localhost is the server', () {
    expect(
      resolveApiBase(
        configured: '',
        web: true,
        page: Uri.parse('file:///C:/Program%20Files/Zoom/index.html'),
      ),
      Uri(),
    );
  });

  test(
    'a browser build uses the page origin when no address is configured',
    () {
      expect(
        resolveApiBase(
          configured: '',
          web: true,
          page: Uri.parse('https://books.example/reports'),
        ),
        Uri.parse('https://books.example'),
      );
    },
  );
}
