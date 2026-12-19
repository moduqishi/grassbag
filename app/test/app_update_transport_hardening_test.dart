import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/services/app_update_transport_io.dart';

import 'support/loopback_http.dart';

void main() {
  group('resolveSafeAppUpdateRedirectUri hardening', () {
    final publicHttps = Uri.parse('https://api.github.com/repos/moduqishi/grassbag/releases/latest');
    final publicHttp = Uri.parse('http://mirror.example.org/releases/latest.json');
    final loopbackHttp = Uri.parse('http://127.0.0.1:8080/releases/latest.json');

    test('rejects control characters (CR/LF/NUL/TAB/DEL) in Location', () {
      const badLocations = [
        'https://mirror.example.org/ok\r\nX-Injected: 1',
        'https://mirror.example.org/ok\n',
        'https://mirror.example.org/ok\r',
        'https://mirror.example.org/ok\x00.json',
        'https://mirror.example.org/\tpath',
        'https://mirror.example.org/ok\x7f',
      ];
      for (final loc in badLocations) {
        expect(
          () => resolveSafeAppUpdateRedirectUri(publicHttps, loc),
          throwsA(
            isA<HttpException>().having(
              (e) => e.message,
              'message',
              contains('控制字符'),
            ),
          ),
          reason: 'Should reject control character in $loc',
        );
      }
    });

    test('rejects authority/path backslash confusion in Location', () {
      const badLocations = [
        r'https://evil.example.org\@api.github.com/latest.json',
        r'https:\\evil.example.org/latest.json',
        r'\\evil.example.org/latest.json',
        r'/\evil.example.org/latest.json',
        r'\/evil.example.org/latest.json',
        r'https://api.github.com\evil.example.org/latest.json',
      ];
      for (final loc in badLocations) {
        expect(
          () => resolveSafeAppUpdateRedirectUri(publicHttps, loc),
          throwsA(
            isA<HttpException>().having(
              (e) => e.message,
              'message',
              contains('反斜杠'),
            ),
          ),
          reason: 'Should reject backslash confusion in $loc',
        );
      }
    });

    test('rejects credentialed redirect targets (userInfo) without leaking secrets', () {
      const badLocations = [
        'https://user:supersecret@mirror.example.org/latest.json',
        'https://token@mirror.example.org/latest.json',
        '//admin:supersecret@mirror.example.org/latest.json',
      ];
      for (final loc in badLocations) {
        expect(
          () => resolveSafeAppUpdateRedirectUri(publicHttps, loc),
          throwsA(
            isA<HttpException>()
                .having((e) => e.message, 'message', contains('用户凭据'))
                .having((e) => e.toString(), 'toString', isNot(contains('supersecret'))),
          ),
          reason: 'Should reject credentialed target $loc',
        );
      }
    });

    test('always blocks link-local and cloud metadata addresses from both public and loopback sources',
        () {
      const metadataTargets = [
        'https://169.254.169.254/latest/meta-data/',
        'https://169.254.0.1/meta',
        'https://[fe80::1]/meta',
        'https://[febf::1234]/meta',
        'https://[fe80::1%25eth0]/meta',
        'https://[::ffff:169.254.169.254]/latest/meta-data/',
        'https://[::ffff:a9fe:a9fe]/latest/meta-data/',
        'https://metadata.google.internal/computeMetadata/v1/',
        'https://metadata.goog/computeMetadata/v1/',
        'https://2852039166/latest/meta-data/',
        'https://0xa9fea9fe/latest/meta-data/',
      ];
      for (final target in metadataTargets) {
        expect(
          () => resolveSafeAppUpdateRedirectUri(publicHttps, target),
          throwsA(
            isA<HttpException>().having((e) => e.message, 'message', contains('链路本地或云元数据')),
          ),
          reason: 'Public source must block metadata target $target',
        );
        final httpTarget = target.replaceFirst('https://', 'http://');
        expect(
          () => resolveSafeAppUpdateRedirectUri(loopbackHttp, httpTarget),
          throwsA(
            isA<HttpException>().having((e) => e.message, 'message', contains('链路本地或云元数据')),
          ),
          reason: 'Loopback source must also block metadata target $httpTarget',
        );
      }
    });

    test('blocks public-to-loopback and unspecified SSRF redirects', () {
      const ssrfTargets = [
        'https://127.0.0.1/admin',
        'https://127.255.0.1/admin',
        'https://localhost/admin',
        'https://localhost./admin',
        'https://api.localhost/admin',
        'https://[::1]/admin',
        'https://0.0.0.0/admin',
        'https://0.1.2.3/admin',
        'https://[::]/admin',
        'https://[::ffff:127.0.0.1]/admin',
        'https://[::ffff:7f00:1]/admin',
        'https://[::ffff:0.0.0.0]/admin',
        'https://127.1/admin',
        'https://2130706433/admin',
        'https://0x7f000001/admin',
        'https://0177.0.0.1/admin',
      ];
      for (final target in ssrfTargets) {
        expect(
          () => resolveSafeAppUpdateRedirectUri(publicHttps, target),
          throwsA(
            isA<HttpException>().having((e) => e.message, 'message', contains('回环或未指定')),
          ),
          reason: 'Public HTTPS source must block $target',
        );
        final httpTarget = target.replaceFirst('https://', 'http://');
        expect(
          () => resolveSafeAppUpdateRedirectUri(publicHttp, httpTarget),
          throwsA(
            isA<HttpException>().having((e) => e.message, 'message', contains('回环或未指定')),
          ),
          reason: 'Public HTTP source must block $httpTarget',
        );
      }
    });

    test('preserves loopback-to-loopback redirects for local unit tests and public-to-public redirects',
        () {
      expect(
        resolveSafeAppUpdateRedirectUri(loopbackHttp, '/next/hop'),
        Uri.parse('http://127.0.0.1:8080/next/hop'),
      );
      expect(
        resolveSafeAppUpdateRedirectUri(loopbackHttp, 'http://localhost:8080/next'),
        Uri.parse('http://localhost:8080/next'),
      );
      expect(
        resolveSafeAppUpdateRedirectUri(loopbackHttp, 'http://[::1]:8080/next'),
        Uri.parse('http://[::1]:8080/next'),
      );
      expect(
        resolveSafeAppUpdateRedirectUri(
          publicHttps,
          'https://objects.githubusercontent.com/grassbag.apk',
        ),
        Uri.parse('https://objects.githubusercontent.com/grassbag.apk'),
      );
    });
  });

  group('Real HttpServer transport hardening', () {
    test('fetchAppUpdateJson formats small maxBytes limits in KB/B instead of 0 MB', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));

        server.listen((req) async {
          req.response.bufferOutput = false;
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.contentType = ContentType.json;
          if (req.uri.path == '/over-64k') {
            req.response.add(Uint8List.fromList(List<int>.filled(70 * 1024, 0x61)));
          } else if (req.uri.path == '/over-4k') {
            req.response.add(Uint8List.fromList(List<int>.filled(5 * 1024, 0x61)));
          } else if (req.uri.path == '/over-512b') {
            req.response.add(Uint8List.fromList(List<int>.filled(1024, 0x61)));
          } else if (req.uri.path == '/over-1m') {
            req.response.add(Uint8List.fromList(List<int>.filled(1024 * 1024 + 128, 0x61)));
          }
          await req.response.close();
        });

        final base = 'http://${server.address.address}:${server.port}';

        await expectLater(
          fetchAppUpdateJson(Uri.parse('$base/over-64k'), maxBytes: 65536),
          throwsA(
            isA<HttpException>()
                .having((e) => e.message, 'message', contains('64 KB'))
                .having((e) => e.message, 'message', isNot(contains('0 MB'))),
          ),
        );

        await expectLater(
          fetchAppUpdateJson(Uri.parse('$base/over-4k'), maxBytes: 4096),
          throwsA(
            isA<HttpException>()
                .having((e) => e.message, 'message', contains('4 KB'))
                .having((e) => e.message, 'message', isNot(contains('0 MB'))),
          ),
        );

        await expectLater(
          fetchAppUpdateJson(Uri.parse('$base/over-512b'), maxBytes: 512),
          throwsA(
            isA<HttpException>()
                .having((e) => e.message, 'message', contains('512 B'))
                .having((e) => e.message, 'message', isNot(contains('0 MB'))),
          ),
        );

        await expectLater(
          fetchAppUpdateJson(Uri.parse('$base/over-1m'), maxBytes: 1024 * 1024),
          throwsA(
            isA<HttpException>().having((e) => e.message, 'message', contains('1 MB')),
          ),
        );
      }, LoopbackHttpOverrides());
    });

    test('fetchAppUpdateJson and probeAppUpdateMirror enforce redirect hardening over real HTTP',
        () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));

        var forbiddenTargetHit = false;
        server.listen((req) async {
          switch (req.uri.path) {
            case '/redirect-metadata':
              req.response.statusCode = HttpStatus.found;
              req.response.headers.set(
                HttpHeaders.locationHeader,
                'http://169.254.169.254/latest/meta-data/',
              );
              await req.response.close();
            case '/redirect-creds':
              req.response.statusCode = HttpStatus.found;
              req.response.headers.set(
                HttpHeaders.locationHeader,
                'http://user:pass@${server.address.address}:${server.port}/forbidden',
              );
              await req.response.close();
            case '/redirect-backslash':
              req.response.statusCode = HttpStatus.found;
              req.response.headers.set(
                HttpHeaders.locationHeader,
                r'/\evil.example.org/latest.json',
              );
              await req.response.close();
            case '/redirect-loopback-ok':
              req.response.statusCode = HttpStatus.found;
              req.response.headers.set(HttpHeaders.locationHeader, '/final-ok');
              await req.response.close();
            case '/final-ok':
              req.response.bufferOutput = false;
          req.response.statusCode = HttpStatus.ok;
              req.response.headers.contentType = ContentType.json;
              req.response.write('{"ok":true}');
              await req.response.close();
            case '/forbidden':
              forbiddenTargetHit = true;
              req.response.bufferOutput = false;
          req.response.statusCode = HttpStatus.ok;
              await req.response.close();
            default:
              req.response.statusCode = HttpStatus.notFound;
              await req.response.close();
          }
        });

        final base = 'http://${server.address.address}:${server.port}';

        final okResp = await fetchAppUpdateJson(Uri.parse('$base/redirect-loopback-ok'));
        expect(okResp.statusCode, 200);

        await expectLater(
          fetchAppUpdateJson(Uri.parse('$base/redirect-metadata')),
          throwsA(
            isA<HttpException>().having((e) => e.message, 'message', contains('链路本地或云元数据')),
          ),
        );
        await expectLater(
          fetchAppUpdateJson(Uri.parse('$base/redirect-creds')),
          throwsA(
            isA<HttpException>().having((e) => e.message, 'message', contains('用户凭据')),
          ),
        );
        await expectLater(
          fetchAppUpdateJson(Uri.parse('$base/redirect-backslash')),
          throwsA(
            isA<HttpException>().having((e) => e.message, 'message', contains('反斜杠')),
          ),
        );

        final probeMetadata = await probeAppUpdateMirror(
          Uri.parse('$base/redirect-metadata'),
          label: '元数据重定向测试',
        );
        expect(probeMetadata.ok, isFalse);
        expect(probeMetadata.error, contains('链路本地或云元数据'));

        final probeCreds = await probeAppUpdateMirror(
          Uri.parse('$base/redirect-creds'),
          label: '凭据重定向测试',
        );
        expect(probeCreds.ok, isFalse);
        expect(probeCreds.error, contains('用户凭据'));

        expect(forbiddenTargetHit, isFalse);
      }, LoopbackHttpOverrides());
    });

    test('probeAppUpdateMirror remainingBudget throws TimeoutException when deadline is exhausted across redirects',
        () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));

        var hopsServed = 0;
        server.listen((req) async {
          hopsServed++;
          // Delay each hop so total time exceeds the caller's timeout across redirects.
          await Future<void>.delayed(const Duration(milliseconds: 120));
          try {
            req.response.statusCode = HttpStatus.found;
            req.response.headers.set(HttpHeaders.locationHeader, '/hop/$hopsServed');
            await req.response.close();
          } catch (_) {}
        });

        final base = 'http://${server.address.address}:${server.port}';
        final sw = Stopwatch()..start();
        final result = await probeAppUpdateMirror(
          Uri.parse('$base/hop/0'),
          label: '重定向超时测试',
          timeout: const Duration(milliseconds: 220),
        );
        sw.stop();

        expect(result.ok, isFalse);
        expect(result.error, '超时');
        // Previously, clamping remainingBudget to 150ms per hop could let 8 hops run >1200ms.
        expect(sw.elapsedMilliseconds, lessThan(700));
        expect(hopsServed, lessThanOrEqualTo(3));
      }, LoopbackHttpOverrides());
    });

    test('probeAppUpdateMirror streamWaitBudget strictly respects caller total timeout', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));

        final activeCompleters = <Completer<void>>[];
        addTearDown(() {
          for (final c in activeCompleters) {
            if (!c.isCompleted) c.complete();
          }
        });

        server.listen((req) async {
          final hold = Completer<void>();
          activeCompleters.add(hold);
          req.response.bufferOutput = false;
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.contentType =
              ContentType('application', 'vnd.android.package-archive');
          if (req.uri.path == '/stall-body') {
            // Flush headers immediately, then hold the body open far longer than timeout.
            await req.response.flush();
            await hold.future.timeout(const Duration(seconds: 5), onTimeout: () {});
          } else if (req.uri.path == '/drip-valid-apk') {
            // Send 2 KiB valid APK header immediately, then hang the rest of the stream.
            final chunk = Uint8List(2048);
            chunk[0] = 0x50;
            chunk[1] = 0x4B;
            chunk[2] = 0x03;
            chunk[3] = 0x04;
            req.response.add(chunk);
            await req.response.flush();
            await hold.future.timeout(const Duration(seconds: 5), onTimeout: () {});
          }
          try {
            await req.response.close();
          } catch (_) {}
        });

        final base = 'http://${server.address.address}:${server.port}';

        // Case 1: headers arrive immediately, body stalls.
        // timeout (300ms) << maxStreamDuration + 400ms (2900ms).
        final swStall = Stopwatch()..start();
        final stallRes = await probeAppUpdateMirror(
          Uri.parse('$base/stall-body'),
          label: '流挂起超时测试',
          timeout: const Duration(milliseconds: 300),
          maxStreamDuration: const Duration(milliseconds: 2500),
        );
        swStall.stop();
        expect(stallRes.ok, isFalse);
        expect(swStall.elapsedMilliseconds, lessThan(1000));

        // Case 2: 2 KiB valid APK arrives, then stream stalls.
        // Must conclude at caller's timeout (~300ms), NOT wait maxStreamDuration + 400ms (2900ms).
        final swDrip = Stopwatch()..start();
        final dripRes = await probeAppUpdateMirror(
          Uri.parse('$base/drip-valid-apk'),
          label: '慢速采样总超时测试',
          timeout: const Duration(milliseconds: 300),
          maxSampleBytes: 256 * 1024,
          maxStreamDuration: const Duration(milliseconds: 2500),
        );
        swDrip.stop();
        expect(
          dripRes.ok,
          isTrue,
          reason: 'error=${dripRes.error}, sampled=${dripRes.bytesSampled}, elapsed=${swDrip.elapsedMilliseconds}ms',
        );
        expect(dripRes.bytesSampled, 2048);
        expect(swDrip.elapsedMilliseconds, lessThan(1000));
      }, LoopbackHttpOverrides());
    });
  });
}
