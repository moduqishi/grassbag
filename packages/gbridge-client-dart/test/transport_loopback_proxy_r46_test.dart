import 'dart:io';

import 'package:gbridge_client/gbridge_client.dart' show HostEndpoint;
import 'package:gbridge_client/src/transport_io.dart';
import 'package:test/test.dart';

class _SpyHttpClient implements HttpClient {
  _SpyHttpClient(this._inner);

  final HttpClient _inner;
  String Function(Uri url)? capturedFindProxy;
  int findProxySetCount = 0;

  @override
  Duration get idleTimeout => _inner.idleTimeout;

  @override
  set idleTimeout(Duration value) => _inner.idleTimeout = value;

  @override
  Duration? get connectionTimeout => _inner.connectionTimeout;

  @override
  set connectionTimeout(Duration? value) => _inner.connectionTimeout = value;

  @override
  int? get maxConnectionsPerHost => _inner.maxConnectionsPerHost;

  @override
  set maxConnectionsPerHost(int? value) => _inner.maxConnectionsPerHost = value;

  @override
  set badCertificateCallback(
    bool Function(X509Certificate cert, String host, int port)? callback,
  ) =>
      _inner.badCertificateCallback = callback;

  @override
  set connectionFactory(
    Future<ConnectionTask<Socket>> Function(
      Uri url,
      String? proxyHost,
      int? proxyPort,
    )? f,
  ) =>
      _inner.connectionFactory = f;

  @override
  set findProxy(String Function(Uri url)? f) {
    findProxySetCount++;
    capturedFindProxy = f;
    _inner.findProxy = f;
  }

  @override
  void close({bool force = false}) => _inner.close(force: force);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  group('GbridgeHttpTransport.isLoopbackHost full-form loopback recognition', () {
    test('recognizes loopback hostnames with case and trailing dot variants', () {
      const loopbackHosts = <String>[
        'localhost',
        'LOCALHOST',
        'localhost.',
        'LOCALHOST..',
        '  LocalHost.  ',
        'app.localhost',
        'sub.app.LOCALHOST.',
        'ip6-localhost',
        'IP6-LOCALHOST',
        'ip6-localhost.',
        'ip6-loopback',
        'IP6-LOOPBACK',
        'ip6-loopback.',
      ];

      for (final host in loopbackHosts) {
        expect(
          GbridgeHttpTransport.isLoopbackHost(host),
          isTrue,
          reason: 'Expected loopback hostname "$host" to be recognized',
        );
      }
    });

    test('recognizes IPv4 127.0.0.0/8, 0.0.0.0/8, and legacy shorthand/octal/hex/integer forms', () {
      const loopbackIpv4Hosts = <String>[
        '127.0.0.1',
        '127.0.0.1.',
        '127.42.1.9',
        '127.255.255.254',
        '0.0.0.0',
        '0.0.0.0.',
        '0.1.2.3',
        '0.255.255.255',
        // Shorthand 2-part and 3-part
        '127.1',
        '127.0.1',
        '0.0',
        '0.1',
        '0.0.1',
        // Single integer
        '2130706433', // 127.0.0.1
        '2147483646', // 127.255.255.254
        '0', // 0.0.0.0
        '1', // 0.0.0.1 (0.0.0.0/8)
        '16777215', // 0.255.255.255 (0.0.0.0/8)
        // Hexadecimal
        '0x7f000001',
        '0X7F000001',
        '0x7f.0.0.1',
        '0x7f.1',
        '0x7f.0x0.0x0.0x1',
        '0x0',
        '0x00000000',
        '0x00.0x01.0x02.0x03',
        // Octal
        '0177.0.0.1',
        '0177.00.00.01',
        '0177.1',
        '017700000001',
        '00.0.0.0',
        '00.01.02.03',
      ];

      for (final host in loopbackIpv4Hosts) {
        expect(
          GbridgeHttpTransport.isLoopbackHost(host),
          isTrue,
          reason: 'Expected IPv4 loopback/unspecified host "$host" to be recognized',
        );
      }
    });

    test('recognizes IPv6 ::1, ::, zone IDs, and IPv4-embedded transition prefixes', () {
      const loopbackIpv6Hosts = <String>[
        '::1',
        '[::1]',
        '0:0:0:0:0:0:0:1',
        '::1%lo0',
        '[::1%lo0]',
        '::1%25lo0',
        '::',
        '[::]',
        '0:0:0:0:0:0:0:0',
        // IPv4-mapped (::ffff:0:0/96)
        '::ffff:127.0.0.1',
        '[::ffff:127.0.0.1]',
        '::FFFF:127.2.3.4',
        '::ffff:7f00:1',
        '::ffff:0.0.0.0',
        '::ffff:0.1.2.3',
        '::ffff:0:0',
        // IPv4-translated (::ffff:0:0:0/96)
        '::ffff:0:127.0.0.1',
        '[::ffff:0:127.0.0.1]',
        '::ffff:0:7f00:1',
        '::ffff:0:0.0.0.0',
        '::ffff:0:0.2.3.4',
        // IPv4-compatible (::/96)
        '::127.0.0.1',
        '[::127.0.0.1]',
        '::7f00:1',
        '::0.0.0.2',
        '::0.1.2.3',
        // NAT64 well-known (64:ff9b::/96)
        '64:ff9b::127.0.0.1',
        '[64:ff9b::127.0.0.1]',
        '64:FF9B::7F00:1',
        '64:ff9b::0.0.0.0',
        '64:ff9b::0.1.2.3',
        // NAT64 local-use (64:ff9b:1::/48)
        '64:ff9b:1::127.0.0.1',
        '[64:ff9b:1::127.0.0.1]',
        '64:ff9b:1:abcd:ef01::127.0.0.1',
        '64:ff9b:1::7f00:1',
        '64:ff9b:1::0.0.0.0',
        '64:ff9b:1:1234::0.1.2.3',
      ];

      for (final host in loopbackIpv6Hosts) {
        expect(
          GbridgeHttpTransport.isLoopbackHost(host),
          isTrue,
          reason: 'Expected IPv6 loopback/embedded host "$host" to be recognized',
        );
      }
    });

    test('does not misclassify public, LAN, or malformed hosts as loopback', () {
      const nonLoopbackHosts = <String>[
        '',
        '   ',
        '.',
        '.localhost',
        '..localhost',
        'notlocalhost',
        'evil-localhost.com',
        'localhost.example.com',
        'localhost%lo0',
        'myip6-localhost',
        'ip6-localhost.example.com',
        'ip6-loopback.example.com',
        'example.com',
        'api.github.com',
        '1.1.1.1',
        '8.8.8.8',
        '10.0.0.1',
        '172.16.0.1',
        '192.168.1.100',
        '169.254.169.254',
        '128.0.0.1',
        '16777216', // 1.0.0.0
        '0x08080808', // 8.8.8.8
        '0178.0.0.1', // invalid octal digit
        '256.0.0.1',
        '4294967296', // > 0xFFFFFFFF
        '[127.0.0.1]', // brackets not valid for IPv4
        '[::1', // unmatched bracket
        '::1]', // unmatched bracket
        '2001:db8::1',
        '2606:4700:4700::1111',
        'fe80::1',
        'fd00::1',
        '::ffff:8.8.8.8',
        '::ffff:192.168.1.1',
        '::ffff:0:8.8.8.8',
        '::ffff:0:10.0.0.1',
        '::8.8.8.8',
        '::192.168.1.1',
        '64:ff9b::8.8.8.8',
        '64:ff9b::192.168.1.1',
        '64:ff9b:1::8.8.8.8',
        '64:ff9b:1:abcd::192.168.1.1',
        '64:ff9b:2::127.0.0.1', // outside 64:ff9b::/96 and 64:ff9b:1::/48
      ];

      for (final host in nonLoopbackHosts) {
        expect(
          GbridgeHttpTransport.isLoopbackHost(host),
          isFalse,
          reason: 'Expected non-loopback/malformed host "$host" to return false',
        );
      }
    });
  });

  group('GbridgeHttpTransport HttpClient proxy boundary', () {
    test('forces DIRECT proxy for all loopback forms and Unix Domain Sockets', () {
      final loopbackEndpoints = <HostEndpoint>[
        const HostEndpoint.unix(socketPath: '/tmp/gbridge-test.sock', token: 'tok-uds'),
        HostEndpoint.http(baseUri: Uri.parse('http://localhost:8080')),
        HostEndpoint.http(baseUri: Uri.parse('http://LOCALHOST.:8080')),
        HostEndpoint.http(baseUri: Uri.parse('http://dev.localhost:8080')),
        HostEndpoint.http(baseUri: Uri.parse('http://ip6-localhost:8080')),
        HostEndpoint.http(baseUri: Uri.parse('http://ip6-loopback.:8080')),
        HostEndpoint.http(baseUri: Uri.parse('http://127.0.0.1:8080')),
        HostEndpoint.http(baseUri: Uri.parse('http://127.1:8080')),
        HostEndpoint.http(baseUri: Uri.parse('http://0x7f000001:8080')),
        HostEndpoint.http(baseUri: Uri.parse('http://2130706433:8080')),
        HostEndpoint.http(baseUri: Uri.parse('http://0177.0.0.1:8080')),
        HostEndpoint.http(baseUri: Uri.parse('http://0.0.0.0:8080')),
        HostEndpoint.http(baseUri: Uri.parse('http://0.1.2.3:8080')),
        HostEndpoint.http(baseUri: Uri.parse('http://0:8080')),
        HostEndpoint.http(baseUri: Uri.parse('http://[::1]:8080')),
        HostEndpoint.http(baseUri: Uri.parse('http://[::]:8080')),
        HostEndpoint.http(baseUri: Uri.parse('http://[::ffff:127.0.0.1]:8080')),
        HostEndpoint.http(baseUri: Uri.parse('http://[::ffff:0.0.0.0]:8080')),
        HostEndpoint.http(baseUri: Uri.parse('http://[::ffff:0:127.0.0.1]:8080')),
        HostEndpoint.http(baseUri: Uri.parse('http://[::127.0.0.1]:8080')),
        HostEndpoint.http(baseUri: Uri.parse('http://[64:ff9b::127.0.0.1]:8080')),
        HostEndpoint.http(baseUri: Uri.parse('http://[64:ff9b:1::127.0.0.1]:8080')),
        HostEndpoint.http(baseUri: Uri.parse('http://[64:ff9b:1:abcd::0.0.0.0]:8080')),
      ];

      for (final endpoint in loopbackEndpoints) {
        final spy = _SpyHttpClient(HttpClient());
        late GbridgeHttpTransport transport;
        HttpOverrides.runZoned(
          () {
            transport = GbridgeHttpTransport(endpoint);
          },
          createHttpClient: (_) => spy,
        );
        addTearDown(() => transport.close(force: true));

        final label = endpoint.isUnixSocket ? 'unix:${endpoint.unixSocketPath}' : endpoint.baseUri.toString();
        expect(
          spy.findProxySetCount,
          1,
          reason: 'Expected DIRECT findProxy override for $label',
        );
        expect(
          spy.capturedFindProxy,
          isNotNull,
          reason: 'Expected non-null findProxy callback for $label',
        );
        expect(
          spy.capturedFindProxy!(endpoint.resolveHttpUri('/gbridge/v1/ping')),
          'DIRECT',
          reason: 'Expected DIRECT proxy policy for $label',
        );
      }
    });

    test('preserves default proxy behavior for public and LAN hosts', () {
      final remoteEndpoints = <HostEndpoint>[
        HostEndpoint.http(baseUri: Uri.parse('https://dsh.example.com:8443')),
        HostEndpoint.http(baseUri: Uri.parse('http://192.168.1.50:8080')),
        HostEndpoint.http(baseUri: Uri.parse('http://10.0.0.12:8080')),
        HostEndpoint.http(baseUri: Uri.parse('http://[::ffff:192.168.1.50]:8080')),
        HostEndpoint.http(baseUri: Uri.parse('http://[64:ff9b::8.8.8.8]:8080')),
        HostEndpoint.http(baseUri: Uri.parse('http://[64:ff9b:1::192.168.1.50]:8080')),
        HostEndpoint.http(baseUri: Uri.parse('http://[2001:db8::1]:8080')),
      ];

      for (final endpoint in remoteEndpoints) {
        final spy = _SpyHttpClient(HttpClient());
        late GbridgeHttpTransport transport;
        HttpOverrides.runZoned(
          () {
            transport = GbridgeHttpTransport(endpoint);
          },
          createHttpClient: (_) => spy,
        );
        addTearDown(() => transport.close(force: true));

        expect(
          spy.findProxySetCount,
          0,
          reason: 'Expected no DIRECT findProxy override for remote host ${endpoint.baseUri}',
        );
        expect(spy.capturedFindProxy, isNull);
      }
    });
  });
}
