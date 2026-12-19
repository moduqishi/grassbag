import 'dart:convert';

import 'package:gbridge_client/gbridge_client.dart';
import 'package:test/test.dart';

void main() {
  group('parseRemoteHostInput recursion depth hardening', () {
    test('allows 1-level and 2-level nested pairing payloads', () {
      const target = 'http://192.168.1.42:3081/?token=tok_inner';

      final oneLayerPair = parseRemoteHostInput(
        'grassbag://pair?url=${Uri.encodeComponent(target)}&name=Box1',
      );
      expect(oneLayerPair, isNotNull);
      expect(oneLayerPair!.address, 'http://192.168.1.42:3081');
      expect(oneLayerPair.token, 'tok_inner');
      expect(oneLayerPair.suggestedName, 'Box1');

      final oneLayerJson = parseRemoteHostInput(
        jsonEncode({'url': target, 'name': 'BoxJson'}),
      );
      expect(oneLayerJson, isNotNull);
      expect(oneLayerJson!.address, 'http://192.168.1.42:3081');
      expect(oneLayerJson.token, 'tok_inner');
      expect(oneLayerJson.suggestedName, 'BoxJson');

      // 2-level nesting: grassbag://pair -> JSON -> http://...
      final twoLayerMixed = parseRemoteHostInput(
        'grassbag://pair?url=${Uri.encodeComponent(jsonEncode({'url': target}))}&name=Box2',
      );
      expect(twoLayerMixed, isNotNull);
      expect(twoLayerMixed!.address, 'http://192.168.1.42:3081');
      expect(twoLayerMixed.token, 'tok_inner');
      expect(twoLayerMixed.suggestedName, 'Box2');
    });

    test('rejects 3-level nested pairing payloads without falling back to regex extraction', () {
      const target = 'http://192.168.1.42:3081/?token=tok_deep';

      // 3-level grassbag://pair
      var pairPayload = target;
      for (var i = 0; i < 3; i++) {
        pairPayload = 'grassbag://pair?url=${Uri.encodeComponent(pairPayload)}';
      }
      expect(parseRemoteHostInput(pairPayload), isNull);

      // 3-level JSON string nesting
      var jsonPayload = target;
      for (var i = 0; i < 3; i++) {
        jsonPayload = jsonEncode({'url': jsonPayload});
      }
      expect(parseRemoteHostInput(jsonPayload), isNull);

      // 3-level mixed nesting (pair -> json -> pair -> url)
      final level1 = 'grassbag://pair?url=${Uri.encodeComponent(target)}';
      final level2 = jsonEncode({'url': level1});
      final level3 = 'grassbag://pair?url=${Uri.encodeComponent(level2)}';
      expect(parseRemoteHostInput(level3), isNull);
    });

    test('returns null without StackOverflowError on deeply nested payloads', () {
      // Unencoded grassbag://pair nesting grows linearly and would trigger
      // StackOverflowError without an explicit recursion depth cap.
      final deepPair =
          '${'grassbag://pair?url=' * 500}http://192.168.1.8:3080/?token=overflow';
      expect(parseRemoteHostInput(deepPair), isNull);

      var deepJson = 'http://192.168.1.8:3080/?token=overflow';
      for (var i = 0; i < 10; i++) {
        deepJson = jsonEncode({'url': deepJson});
      }
      expect(parseRemoteHostInput(deepJson), isNull);
    });
  });

  group('isLoopbackHost hardening', () {
    test('detects localhost, FQDN trailing dots, 127.0.0.0/8, 0.0.0.0/8, IPv6 & IPv4-mapped IPv6', () {
      const loopbackHosts = [
        'localhost',
        'LOCALHOST',
        'localhost.',
        'sub.localhost',
        'a.b.localhost.',
        '127.0.0.1',
        '127.0.0.0',
        '127.1.2.3',
        '127.255.255.254',
        '127.0.0.1.',
        '0.0.0.0',
        '0.1.2.3',
        '0.255.255.255',
        '::1',
        '[::1]',
        '::1%lo0',
        '[::1%25lo0]',
        '0:0::1',
        '0:0:0:0:0:0:0:1',
        '0000:0000:0000:0000:0000:0000:0000:0001',
        '::',
        '[::]',
        '0::0',
        '0:0:0:0:0:0:0:0',
        '[::%eth0]',
        '::ffff:127.0.0.1',
        '[::ffff:127.0.0.1]',
        '[::ffff:127.0.0.1%25lo0]',
        '::ffff:127.255.0.1',
        '::ffff:7f00:1',
        '[::ffff:7f00:0001]',
        '0:0:0:0:0:ffff:7f00:1',
        '0000:0000:0000:0000:0000:ffff:7f00:0001',
        '::ffff:0.0.0.0',
        '::ffff:0:0',
        '::ffff:0.1.2.3',
      ];

      for (final host in loopbackHosts) {
        expect(isLoopbackHost(host), isTrue, reason: 'Expected loopback: $host');
      }
    });

    test('does not misclassify non-loopback domains, malformed IPv4, or non-loopback IPv6', () {
      const nonLoopbackHosts = [
        '',
        '   ',
        '[]',
        '%lo0',
        '.localhost',
        'notlocalhost',
        'localhost.example.com',
        '127.example.com',
        '127.0.0.1.example.com',
        '127.0.0.256',
        '127.0.0',
        '0.example.com',
        '192.168.1.1',
        '10.0.0.1',
        '100.64.0.1',
        '8.8.8.8',
        '::2',
        'fe80::1',
        'fd7a:115c:a1e0::1',
        '2001:db8::1',
        '::ffff:192.168.1.1',
        '::ffff:c0a8:101',
        '::ffff:10.0.0.1',
      ];

      for (final host in nonLoopbackHosts) {
        expect(isLoopbackHost(host), isFalse, reason: 'Expected non-loopback: $host');
      }
    });
  });

  group('strictQr userInfo spoofing protection', () {
    test('rejects URLs containing userInfo in strictQr mode (direct, pair link, and JSON)', () {
      expect(
        parseRemoteHostInput(
          'https://192.168.1.1@evil.example.com:3080/?token=tok_spoof',
          strictQr: true,
        ),
        isNull,
      );
      expect(
        parseRemoteHostInput(
          'http://admin:secret@192.168.1.8:3080/?token=tok_spoof',
          strictQr: true,
        ),
        isNull,
      );
      expect(
        parseRemoteHostInput(
          'grassbag://pair?url=${Uri.encodeComponent('http://admin:secret@192.168.1.8:3080')}&token=tok_spoof',
          strictQr: true,
        ),
        isNull,
      );
      expect(
        parseRemoteHostInput(
          jsonEncode({'url': 'http://admin:secret@192.168.1.8:3080', 'token': 'tok_spoof'}),
          strictQr: true,
        ),
        isNull,
      );
    });

    test('still accepts valid strictQr payloads without userInfo and manual userInfo when strictQr is false', () {
      final strictOk = parseRemoteHostInput(
        'grassbag://pair?url=${Uri.encodeComponent('http://192.168.1.8:3080')}&token=tok_ok',
        strictQr: true,
      );
      expect(strictOk, isNotNull);
      expect(strictOk!.address, 'http://192.168.1.8:3080');
      expect(strictOk.token, 'tok_ok');

      final manualWithAuth = parseRemoteHostInput('admin:secret@10.0.0.12:3081');
      expect(manualWithAuth, isNotNull);
      expect(manualWithAuth!.address, 'http://admin:secret@10.0.0.12:3081');
    });
  });

  group('isSelfDeviceUri host normalization', () {
    test('normalizes localHostUri.host and uri.host consistently across FQDN dots, IPv6, zone IDs, and IPv4-mapped IPv6', () {
      expect(
        isSelfDeviceUri(
          Uri.parse('http://mybox.local.:3080'),
          const {},
          isAndroidNative: false,
          localHostUri: Uri.parse('http://mybox.local:3080'),
        ),
        isTrue,
      );
      expect(
        isSelfDeviceUri(
          Uri.parse('http://mybox.local:3080'),
          const {},
          isAndroidNative: false,
          localHostUri: Uri.parse('http://mybox.local.:3080'),
        ),
        isTrue,
      );
      expect(
        isSelfDeviceUri(
          Uri.parse('http://[fd7a::1%25en0]:3080'),
          const {},
          isAndroidNative: false,
          localHostUri: Uri.parse('http://[fd7a:0000:0000:0000:0000:0000:0000:0001]:3080'),
        ),
        isTrue,
      );
      expect(
        isSelfDeviceUri(
          Uri.parse('http://[::ffff:c0a8:0132]:3080'),
          const {},
          isAndroidNative: false,
          localHostUri: Uri.parse('http://192.168.1.50:3080'),
        ),
        isTrue,
      );
      expect(
        isSelfDeviceUri(
          Uri.parse('http://192.168.1.50:3080'),
          const {},
          isAndroidNative: false,
          localHostUri: Uri.parse('http://[::ffff:192.168.1.50]:3080'),
        ),
        isTrue,
      );
      expect(
        isSelfDeviceUri(
          Uri.parse('http://[::ffff:7f00:1]:3080'),
          const {},
          isAndroidNative: false,
          localHostUri: Uri.parse('http://localhost.:3080'),
        ),
        isTrue,
      );
      expect(
        isSelfDeviceUri(
          Uri.parse('http://[0:0::1]:3080'),
          const {},
          isAndroidNative: false,
          localHostUri: Uri.parse('http://127.0.0.1:3080'),
        ),
        isTrue,
      );
    });

    test('matches normalized deviceIps and avoids false positives on different ports or 127.example.com', () {
      expect(
        isSelfDeviceUri(
          Uri.parse('http://[::ffff:c0a8:0132]:3080'),
          const {'192.168.1.50'},
          isAndroidNative: true,
        ),
        isTrue,
      );
      expect(
        isSelfDeviceUri(
          Uri.parse('http://[fd7a:0000::1%25wlan0]:3080'),
          const {'[fd7a::1]'},
          isAndroidNative: true,
        ),
        isTrue,
      );
      expect(
        isSelfDeviceUri(
          Uri.parse('http://127.example.com:3080'),
          const {},
          isAndroidNative: true,
        ),
        isFalse,
      );
      expect(
        isSelfDeviceUri(
          Uri.parse('http://127.example.com:3080'),
          const {},
          isAndroidNative: false,
          localHostUri: Uri.parse('http://127.0.0.1:3080'),
        ),
        isFalse,
      );
      expect(
        isSelfDeviceUri(
          Uri.parse('http://[::ffff:7f00:1]:3081'),
          const {},
          isAndroidNative: false,
          localHostUri: Uri.parse('http://localhost.:3080'),
        ),
        isFalse,
      );
    });
  });
}
