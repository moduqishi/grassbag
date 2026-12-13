import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'support/loopback_http.dart';

void main() {
  test('test HTTP guard pins loopback and rejects remote destinations before DNS', () {
    expect(HttpOverrides.current, isA<LoopbackHttpOverrides>());
    for (final address in ['localhost', '127.0.0.1', '[::1]']) {
      expect(LoopbackHttpOverrides.destination(Uri.parse('http://$address/')).isLoopback, isTrue);
    }
    // Test only the resolver. Do not contact, or attempt to resolve, any host.
    for (final address in ['example.invalid', 'localhost.example.invalid', '192.0.2.20', '[2001:db8::1]']) {
      expect(
        () => LoopbackHttpOverrides.destination(Uri.parse('https://$address/')),
        throwsA(isA<SocketException>()),
      );
    }
  });

  test('fixture guard supports a real loopback server', () async {
    expect(HttpOverrides.current, isA<LoopbackHttpOverrides>());
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      req.response.write('fixture only');
      await req.response.close();
    });
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final req = await client.getUrl(Uri.parse('http://localhost:${server.port}/'));
    final res = await req.close();
    expect(res.statusCode, 200);
    await res.drain<void>();
  });
}
