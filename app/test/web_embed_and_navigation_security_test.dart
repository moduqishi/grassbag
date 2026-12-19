import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/ui/web/deepseek_signin_page.dart'
    show isAllowedAuthWebViewUrl;
import 'package:grassbag/ui/web/web_embed_io.dart';

void main() {
  group('fetchRemoteBytes SSRF, redirect, size & timeout hardening', () {
    late HttpServer server;
    late List<String> receivedPaths;

    setUp(() async {
      receivedPaths = <String>[];
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((HttpRequest req) async {
        receivedPaths.add(req.uri.path);
        switch (req.uri.path) {
          case '/secret':
            req.response
              ..statusCode = HttpStatus.ok
              ..write('TOP_SECRET');
            await req.response.close();
          case '/ok':
            final payload = utf8.encode('hello-public-image');
            req.response
              ..statusCode = HttpStatus.ok
              ..contentLength = payload.length
              ..add(payload);
            await req.response.close();
          case '/redirect-to-loopback':
            req.response
              ..statusCode = HttpStatus.found
              ..headers.set(
                HttpHeaders.locationHeader,
                'http://127.0.0.1:${server.port}/secret',
              );
            await req.response.close();
          case '/redirect-to-ok':
            req.response
              ..statusCode = HttpStatus.found
              ..headers.set(HttpHeaders.locationHeader, '/ok');
            await req.response.close();
          case '/redirect-loop':
            req.response
              ..statusCode = HttpStatus.found
              ..headers.set(HttpHeaders.locationHeader, '/redirect-loop');
            await req.response.close();
          case '/too-large':
            req.response.statusCode = HttpStatus.ok;
            // Stream chunked response without Content-Length exceeding maxBytes.
            for (var i = 0; i < 8; i++) {
              req.response.add(Uint8List(64));
              await req.response.flush();
            }
            await req.response.close();
          case '/slow-trickle':
            req.response.statusCode = HttpStatus.ok;
            try {
              for (var i = 0; i < 20; i++) {
                req.response.add(const <int>[65, 66, 67, 68]);
                await req.response.flush();
                await Future<void>.delayed(const Duration(milliseconds: 50));
              }
              await req.response.close();
            } catch (_) {
              // Client closed connection when total timeout elapsed.
            }
          default:
            req.response.statusCode = HttpStatus.notFound;
            await req.response.close();
        }
      });
    });

    tearDown(() async {
      await server.close(force: true);
    });

    HttpClient Function() fakePublicClientFactory() {
      return () {
        final client = HttpClient();
        client.connectionFactory = (Uri uri, String? proxyHost, int? proxyPort) {
          if (uri.host == 'public.example') {
            return Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
          }
          return Socket.startConnect(uri.host, uri.port);
        };
        return client;
      };
    }

    Future<List<InternetAddress>> fakePublicDns(String host) async {
      if (host == 'public.example') {
        return <InternetAddress>[InternetAddress('93.184.216.34')];
      }
      return InternetAddress.lookup(host);
    }

    test('blocks direct http://127.0.0.1 request without connecting', () async {
      final result = await fetchRemoteBytes(
        'http://127.0.0.1:${server.port}/secret',
      );
      expect(result, isNull);
      expect(receivedPaths, isEmpty);
    });

    test('blocks loopback, link-local, metadata, userInfo, and bad schemes', () async {
      final blockedUrls = <String>[
        'http://localhost:${server.port}/secret',
        'http://sub.localhost:${server.port}/secret',
        'http://[::1]:${server.port}/secret',
        'http://0.0.0.0:${server.port}/secret',
        'http://169.254.169.254/latest/meta-data/',
        'http://[fe80::1]/secret',
        'http://metadata.google.internal/computeMetadata/v1/',
        'https://user:pass@public.example/image.png',
        'https:///no-host.png',
        'file:///etc/passwd',
        'ftp://public.example/image.png',
      ];
      for (final url in blockedUrls) {
        final res = await fetchRemoteBytes(
          url,
          dnsLookup: fakePublicDns,
          httpClientFactory: fakePublicClientFactory(),
        );
        expect(res, isNull, reason: 'Expected $url to be blocked');
      }
      expect(receivedPaths, isEmpty);
    });

    test('blocks DNS fail-closed and disallowed resolved IPs', () async {
      expect(
        await fetchRemoteBytes(
          'http://rebind.example/secret',
          dnsLookup: (_) async => <InternetAddress>[InternetAddress('127.0.0.1')],
          httpClientFactory: fakePublicClientFactory(),
        ),
        isNull,
      );
      expect(
        await fetchRemoteBytes(
          'http://mapped.example/secret',
          dnsLookup: (_) async => <InternetAddress>[
            InternetAddress('::ffff:127.0.0.1'),
          ],
          httpClientFactory: fakePublicClientFactory(),
        ),
        isNull,
      );
      expect(
        await fetchRemoteBytes(
          'http://meta.example/secret',
          dnsLookup: (_) async => <InternetAddress>[
            InternetAddress('169.254.169.254'),
          ],
          httpClientFactory: fakePublicClientFactory(),
        ),
        isNull,
      );
      expect(
        await fetchRemoteBytes(
          'http://nxdomain.example/secret',
          dnsLookup: (_) async => throw const SocketException('NXDOMAIN'),
          httpClientFactory: fakePublicClientFactory(),
        ),
        isNull,
      );
      expect(
        await fetchRemoteBytes(
          'http://empty-dns.example/secret',
          dnsLookup: (_) async => const <InternetAddress>[],
          httpClientFactory: fakePublicClientFactory(),
        ),
        isNull,
      );
    });

    test('blocks 302 redirect to 127.0.0.1 without hitting loopback target', () async {
      final result = await fetchRemoteBytes(
        'http://public.example:${server.port}/redirect-to-loopback',
        dnsLookup: fakePublicDns,
        httpClientFactory: fakePublicClientFactory(),
      );
      expect(result, isNull);
      expect(receivedPaths, equals(<String>['/redirect-to-loopback']));
      expect(receivedPaths, isNot(contains('/secret')));
    });

    test('blocks redirect chains exceeding 5 hops', () async {
      final result = await fetchRemoteBytes(
        'http://public.example:${server.port}/redirect-loop',
        dnsLookup: fakePublicDns,
        httpClientFactory: fakePublicClientFactory(),
      );
      expect(result, isNull);
      // Initial request + 5 followed redirects = 6 requests max.
      expect(receivedPaths.length, equals(6));
    });

    test('allows normal public fetch and safe 302 redirect', () async {
      final direct = await fetchRemoteBytes(
        'http://public.example:${server.port}/ok',
        dnsLookup: fakePublicDns,
        httpClientFactory: fakePublicClientFactory(),
      );
      expect(direct, isNotNull);
      expect(utf8.decode(direct!), equals('hello-public-image'));

      final redirected = await fetchRemoteBytes(
        'http://public.example:${server.port}/redirect-to-ok',
        dnsLookup: fakePublicDns,
        httpClientFactory: fakePublicClientFactory(),
      );
      expect(redirected, isNotNull);
      expect(utf8.decode(redirected!), equals('hello-public-image'));
    });

    test('returns null when response exceeds maxBytes', () async {
      final result = await fetchRemoteBytes(
        'http://public.example:${server.port}/too-large',
        maxBytes: 128,
        dnsLookup: fakePublicDns,
        httpClientFactory: fakePublicClientFactory(),
      );
      expect(result, isNull);
    });

    test('enforces unified total timeout budget on slow trickle stream', () async {
      final sw = Stopwatch()..start();
      final result = await fetchRemoteBytes(
        'http://public.example:${server.port}/slow-trickle',
        timeout: const Duration(milliseconds: 220),
        dnsLookup: fakePublicDns,
        httpClientFactory: fakePublicClientFactory(),
      );
      sw.stop();
      expect(result, isNull);
      // Must abort well before the 20 * 50ms = 1000ms full trickle finishes.
      expect(sw.elapsedMilliseconds, lessThan(800));
    });

    test('isDisallowedRemoteIp classifies public vs restricted IPs', () {
      expect(isDisallowedRemoteIp(InternetAddress('127.0.0.1')), isTrue);
      expect(isDisallowedRemoteIp(InternetAddress('127.255.255.254')), isTrue);
      expect(isDisallowedRemoteIp(InternetAddress('0.0.0.0')), isTrue);
      expect(isDisallowedRemoteIp(InternetAddress('169.254.169.254')), isTrue);
      expect(isDisallowedRemoteIp(InternetAddress('::1')), isTrue);
      expect(isDisallowedRemoteIp(InternetAddress('::')), isTrue);
      expect(isDisallowedRemoteIp(InternetAddress('fe80::1')), isTrue);
      expect(isDisallowedRemoteIp(InternetAddress('::ffff:127.0.0.1')), isTrue);
      expect(isDisallowedRemoteIp(InternetAddress('::ffff:169.254.169.254')), isTrue);
      expect(isDisallowedRemoteIp(InternetAddress('93.184.216.34')), isFalse);
      expect(isDisallowedRemoteIp(InternetAddress('1.1.1.1')), isFalse);
      expect(isDisallowedRemoteIp(InternetAddress('2606:4700:4700::1111')), isFalse);
    });
  });

  group('sanitizeDownloadFilename', () {
    test('rejects dot segments, empty names, and separator-only names', () {
      expect(sanitizeDownloadFilename('.'), equals('grassbag-file'));
      expect(sanitizeDownloadFilename('..'), equals('grassbag-file'));
      expect(sanitizeDownloadFilename('  ..  '), equals('grassbag-file'));
      expect(sanitizeDownloadFilename('../'), equals('grassbag-file'));
      expect(sanitizeDownloadFilename('../..'), equals('grassbag-file'));
      expect(sanitizeDownloadFilename('///'), equals('grassbag-file'));
      expect(sanitizeDownloadFilename(''), equals('grassbag-file'));
      expect(sanitizeDownloadFilename('   '), equals('grassbag-file'));
    });

    test('strips NUL and ASCII control characters', () {
      expect(sanitizeDownloadFilename('\x00'), equals('grassbag-file'));
      expect(sanitizeDownloadFilename('..\x00'), equals('grassbag-file'));
      expect(sanitizeDownloadFilename('\x00\x01\x1F\x7F'), equals('grassbag-file'));
      expect(sanitizeDownloadFilename('photo\x00.png'), equals('photo.png'));
      expect(sanitizeDownloadFilename('a\rb\nc\x7Fd.txt'), equals('abcd.txt'));
    });

    test('neutralizes path separators and keeps normal filenames intact', () {
      final traversal = sanitizeDownloadFilename('../../etc/passwd');
      expect(traversal.contains('/'), isFalse);
      expect(traversal.contains(r'\'), isFalse);
      expect(traversal, isNot(equals('..')));
      expect(traversal, isNot(equals('.')));

      expect(
        sanitizeDownloadFilename(r'dir/sub\image.png'),
        equals('dir_sub_image.png'),
      );
      expect(
        sanitizeDownloadFilename('report 2026.pdf'),
        equals('report 2026.pdf'),
      );
      expect(
        sanitizeDownloadFilename('截图.png'),
        equals('截图.png'),
      );
    });
  });

  group('isAllowedAuthWebViewUrl', () {
    test('allows http, https, and about:blank', () {
      expect(isAllowedAuthWebViewUrl('https://chat.deepseek.com/sign_in'), isTrue);
      expect(isAllowedAuthWebViewUrl('http://127.0.0.1:3080/callback?code=abc'), isTrue);
      expect(isAllowedAuthWebViewUrl('http://localhost:3080/'), isTrue);
      expect(isAllowedAuthWebViewUrl('about:blank'), isTrue);
      expect(isAllowedAuthWebViewUrl('ABOUT:BLANK'), isTrue);
      expect(isAllowedAuthWebViewUrl('  https://example.com/auth  '), isTrue);
    });

    test('blocks dangerous schemes and malformed URLs', () {
      const blocked = <String>[
        '',
        '   ',
        'file:///etc/passwd',
        'content://com.android.providers/secret',
        'javascript:alert(1)',
        'JAVASCRIPT:void(0)',
        'data:text/html,<script>alert(1)</script>',
        'intent://scan/#Intent;scheme=zxing;end',
        'tel:+1234567890',
        'mailto:user@example.com',
        'sms:12345',
        'blob:https://example.com/uuid',
        'about:srcdoc',
        'http://',
        'https:///no-host',
        'http:relative',
      ];
      for (final url in blocked) {
        expect(
          isAllowedAuthWebViewUrl(url),
          isFalse,
          reason: 'Expected $url to be blocked',
        );
      }
    });
  });
}
