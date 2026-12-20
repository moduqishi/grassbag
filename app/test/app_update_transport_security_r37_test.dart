import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/services/app_update_transport_io.dart';

import 'support/loopback_http.dart';

void main() {
  group('R37-A3 restricted IP & NAT64 redirect blocking', () {
    final publicHttps = Uri.parse(
      'https://api.github.com/repos/moduqishi/grassbag/releases/latest',
    );
    final publicHttp = Uri.parse('http://mirror.example.org/releases/latest.json');

    test('blocks RFC 1918, CGNAT/Alibaba IMDS, IPv6 ULA/AWS IMDS, Multicast, Reserved, and NAT64',
        () {
      const blockedTargets = [
        // RFC 1918
        'https://10.0.0.1/latest.json',
        'https://10.255.255.254/latest.json',
        'https://172.16.0.1/latest.json',
        'https://172.31.255.254/latest.json',
        'https://192.168.0.1/latest.json',
        'https://192.168.255.254/latest.json',
        // Legacy IPv4 encodings for RFC 1918
        'https://10.1/latest.json',
        'https://0x0a000001/latest.json',
        'https://012.0.0.1/latest.json',
        'https://3232235777/latest.json',
        // CGNAT & Alibaba Cloud metadata (100.64.0.0/10)
        'https://100.64.0.1/latest.json',
        'https://100.100.100.200/latest/meta-data/',
        'https://100.127.255.254/latest.json',
        'https://0x646464c8/latest/meta-data/',
        // IPv6 ULA & AWS IPv6 IMDS (fc00::/7)
        'https://[fc00::1]/latest.json',
        'https://[fd00::1]/latest.json',
        'https://[fd00:ec2::254]/latest/meta-data/',
        'https://[fdff:ffff::1]/latest.json',
        // Multicast (224.0.0.0/4, ff00::/8)
        'https://224.0.0.1/latest.json',
        'https://239.255.255.250/latest.json',
        'https://[ff02::1]/latest.json',
        'https://[ff00::1]/latest.json',
        // Reserved & special-purpose ranges
        'https://192.0.0.1/latest.json',
        'https://192.0.2.1/latest.json',
        'https://198.18.0.1/latest.json',
        'https://198.19.255.254/latest.json',
        'https://198.51.100.1/latest.json',
        'https://203.0.113.1/latest.json',
        'https://240.0.0.1/latest.json',
        'https://255.255.255.255/latest.json',
        'https://[2001:db8::1]/latest.json',
        'https://[100::1]/latest.json',
        'https://[fec0::1]/latest.json',
        // IPv4-mapped / IPv4-compatible / IPv4-translated IPv6
        'https://[::ffff:10.0.0.1]/latest.json',
        'https://[::ffff:100.100.100.200]/latest/meta-data/',
        'https://[::ffff:192.168.1.1]/latest.json',
        'https://[::10.0.0.1]/latest.json',
        'https://[::ffff:0:10.0.0.1]/latest.json',
        // NAT64 well-known prefix (64:ff9b::/96)
        'https://[64:ff9b::10.0.0.1]/latest.json',
        'https://[64:ff9b::172.16.0.1]/latest.json',
        'https://[64:ff9b::192.168.1.1]/latest.json',
        'https://[64:ff9b::100.100.100.200]/latest/meta-data/',
        'https://[64:ff9b::224.0.0.1]/latest.json',
        'https://[64:ff9b::240.0.0.1]/latest.json',
        // NAT64 local-use prefix (64:ff9b:1::/96)
        'https://[64:ff9b:1::10.0.0.1]/latest.json',
        'https://[64:ff9b:1::192.168.1.1]/latest.json',
        'https://[64:ff9b:1::100.100.100.200]/latest/meta-data/',
      ];

      for (final target in blockedTargets) {
        expect(
          () => resolveSafeAppUpdateRedirectUri(publicHttps, target),
          throwsA(
            isA<HttpException>().having(
              (e) => e.message,
              'message',
              contains('内网或受限保留地址'),
            ),
          ),
          reason: 'Public HTTPS source must block restricted target $target',
        );
        final httpTarget = target.replaceFirst('https://', 'http://');
        expect(
          () => resolveSafeAppUpdateRedirectUri(publicHttp, httpTarget),
          throwsA(
            isA<HttpException>().having(
              (e) => e.message,
              'message',
              contains('内网或受限保留地址'),
            ),
          ),
          reason: 'Public HTTP source must block restricted target $httpTarget',
        );
      }
    });

    test('blocks NAT64-wrapped link-local/metadata and loopback/unspecified targets', () {
      const nat64Metadata = [
        'https://[64:ff9b::169.254.169.254]/latest/meta-data/',
        'https://[64:ff9b:1::169.254.169.254]/latest/meta-data/',
      ];
      for (final target in nat64Metadata) {
        expect(
          () => resolveSafeAppUpdateRedirectUri(publicHttps, target),
          throwsA(
            isA<HttpException>().having(
              (e) => e.message,
              'message',
              contains('链路本地或云元数据'),
            ),
          ),
          reason: 'NAT64 metadata target must be blocked: $target',
        );
      }

      const nat64LoopbackOrUnspec = [
        'https://[64:ff9b::127.0.0.1]/admin',
        'https://[64:ff9b:1::127.0.0.1]/admin',
        'https://[64:ff9b::0.0.0.0]/admin',
        'https://[64:ff9b:1::0.0.0.0]/admin',
      ];
      for (final target in nat64LoopbackOrUnspec) {
        expect(
          () => resolveSafeAppUpdateRedirectUri(publicHttps, target),
          throwsA(
            isA<HttpException>().having(
              (e) => e.message,
              'message',
              contains('回环或未指定'),
            ),
          ),
          reason: 'NAT64 loopback/unspecified target must be blocked: $target',
        );
      }
    });

    test('allows legitimate public IPv4, IPv6, NAT64-public, and boundary-adjacent public IPs', () {
      const allowedTargets = [
        'https://1.1.1.1/latest.json',
        'https://140.82.112.4/latest.json',
        'https://100.63.255.254/latest.json',
        'https://100.128.0.1/latest.json',
        'https://172.15.255.254/latest.json',
        'https://172.32.0.1/latest.json',
        'https://[2606:4700:4700::1111]/latest.json',
        'https://[64:ff9b::8.8.8.8]/latest.json',
      ];
      for (final target in allowedTargets) {
        expect(
          resolveSafeAppUpdateRedirectUri(publicHttps, target),
          Uri.parse(target),
          reason: 'Public target should remain allowed: $target',
        );
      }
    });

    test('fails closed on malformed IPv6 literals', () {
      const malformed = [
        '2001:db8:::1',
        '[::gggg]',
        '[fe80::1::2]',
        '[::1',
        '::1]',
        'not:a:valid:ipv6:literal',
        '',
      ];
      for (final raw in malformed) {
        expect(
          isRestrictedAppUpdateTargetIp(raw),
          isTrue,
          reason: 'Malformed IPv6 literal must fail closed: "$raw"',
        );
        expect(
          isRestrictedAppUpdateTargetIp(raw, allowLoopback: true),
          isTrue,
          reason: 'Malformed IPv6 literal must fail closed even with allowLoopback: "$raw"',
        );
      }
    });
  });

  group('R37-A3 DNS Rebinding guard (_assertSafeResolvedHost)', () {
    test('rejects domain resolving to any restricted IPv4/IPv6/NAT64/ULA/CGNAT address', () async {
      final restrictedAddresses = [
        InternetAddress('10.0.0.1'),
        InternetAddress('172.16.5.4'),
        InternetAddress('192.168.1.1'),
        InternetAddress('100.100.100.200'),
        InternetAddress('169.254.169.254'),
        InternetAddress('127.0.0.1'),
        InternetAddress('0.0.0.0'),
        InternetAddress('224.0.0.1'),
        InternetAddress('240.0.0.1'),
        InternetAddress('::1'),
        InternetAddress('::'),
        InternetAddress('fe80::1'),
        InternetAddress('fd00:ec2::254'),
        InternetAddress('ff02::1'),
        InternetAddress('::ffff:10.0.0.1'),
        InternetAddress('64:ff9b::169.254.169.254'),
        InternetAddress('64:ff9b:1::10.0.0.1'),
      ];

      final targetUri = Uri.parse('https://rebind.example.test/release.json');
      for (final addr in restrictedAddresses) {
        await expectLater(
          assertSafeAppUpdateResolvedHost(
            targetUri,
            allowLoopback: false,
            hostLookup: (_) async => [addr],
          ),
          throwsA(
            isA<HttpException>().having(
              (e) => e.message,
              'message',
              contains('受限地址'),
            ),
          ),
          reason: 'Must reject domain resolving to ${addr.address}',
        );
      }
    });

    test('rejects mixed DNS response if any single IP is restricted', () async {
      final targetUri = Uri.parse('https://dual-answer.example.test/release.json');
      await expectLater(
        assertSafeAppUpdateResolvedHost(
          targetUri,
          allowLoopback: false,
          hostLookup: (_) async => [
            InternetAddress('93.184.216.34'),
            InternetAddress('10.0.0.1'),
          ],
        ),
        throwsA(
          isA<HttpException>().having(
            (e) => e.message,
            'message',
            contains('10.0.0.1'),
          ),
        ),
      );
    });

    test('rejects empty DNS answer and SocketException', () async {
      final targetUri = Uri.parse('https://empty.example.test/release.json');
      await expectLater(
        assertSafeAppUpdateResolvedHost(
          targetUri,
          allowLoopback: false,
          hostLookup: (_) async => const [],
        ),
        throwsA(
          isA<HttpException>().having((e) => e.message, 'message', contains('未解析到有效地址')),
        ),
      );

      await expectLater(
        assertSafeAppUpdateResolvedHost(
          targetUri,
          allowLoopback: false,
          hostLookup: (_) async => throw const SocketException('NXDOMAIN'),
        ),
        throwsA(
          isA<HttpException>().having((e) => e.message, 'message', contains('域名解析失败')),
        ),
      );
    });

    test('allows public DNS answers and preserves loopback unit-test compatibility', () async {
      var lookupCalls = 0;
      await assertSafeAppUpdateResolvedHost(
        Uri.parse('https://releases.example.org/latest.json'),
        allowLoopback: false,
        hostLookup: (_) async {
          lookupCalls++;
          return [
            InternetAddress('140.82.112.4'),
            InternetAddress('2606:4700:4700::1111'),
          ];
        },
      );
      expect(lookupCalls, 1);

      // Loopback literal & localhost skip DNS lookup when allowLoopback is true.
      await assertSafeAppUpdateResolvedHost(
        Uri.parse('http://127.0.0.1:8080/latest.json'),
        allowLoopback: true,
        hostLookup: (_) async => throw StateError('Should not call DNS for literal loopback'),
      );
      await assertSafeAppUpdateResolvedHost(
        Uri.parse('http://localhost:8080/latest.json'),
        allowLoopback: true,
        hostLookup: (_) async => throw StateError('Should not call DNS for allowed localhost'),
      );
    });
  });

  group('R37-A3 end-to-end transport DNS Rebinding & redirect enforcement', () {
    test('fetchAppUpdateJson, probeAppUpdateMirror, and downloadAppUpdateApk block DNS Rebinding',
        () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));

        final tempDir = await Directory.systemTemp.createTemp('grassbag_r37_a3_');
        addTearDown(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });

        server.listen((req) async {
          switch (req.uri.path) {
            case '/redirect-rebind':
              req.response.statusCode = HttpStatus.found;
              req.response.headers.set(
                HttpHeaders.locationHeader,
                'http://rebind.evil.test:${server.port}/secret',
              );
              await req.response.close();
            case '/redirect-rfc1918':
              req.response.statusCode = HttpStatus.found;
              req.response.headers.set(
                HttpHeaders.locationHeader,
                'http://10.0.0.1/internal',
              );
              await req.response.close();
            case '/redirect-cgnat':
              req.response.statusCode = HttpStatus.found;
              req.response.headers.set(
                HttpHeaders.locationHeader,
                'http://100.100.100.200/latest/meta-data/',
              );
              await req.response.close();
            case '/redirect-ula':
              req.response.statusCode = HttpStatus.found;
              req.response.headers.set(
                HttpHeaders.locationHeader,
                'http://[fd00:ec2::254]/latest/meta-data/',
              );
              await req.response.close();
            case '/ok.apk':
              req.response.bufferOutput = false;
              req.response.statusCode = HttpStatus.ok;
              req.response.headers.contentType = ContentType(
                'application',
                'vnd.android.package-archive',
              );
              final bytes = Uint8List(2048);
              bytes[0] = 0x50;
              bytes[1] = 0x4B;
              bytes[2] = 0x03;
              bytes[3] = 0x04;
              req.response.add(bytes);
              await req.response.close();
            default:
              req.response.statusCode = HttpStatus.notFound;
              await req.response.close();
          }
        });

        final base = 'http://${server.address.address}:${server.port}';
        Future<List<InternetAddress>> rebindToLoopback(String host) async => [
              InternetAddress('127.0.0.1'),
            ];
        Future<List<InternetAddress>> rebindToAlibabaImds(String host) async => [
              InternetAddress('100.100.100.200'),
            ];

        // 1. fetchAppUpdateJson: direct DNS Rebinding & redirect-hop DNS Rebinding
        await expectLater(
          fetchAppUpdateJson(
            Uri.parse('https://rebind.evil.test/latest.json'),
            hostLookup: rebindToAlibabaImds,
          ),
          throwsA(
            isA<HttpException>().having((e) => e.message, 'message', contains('受限地址')),
          ),
        );
        await expectLater(
          fetchAppUpdateJson(
            Uri.parse('$base/redirect-rebind'),
            hostLookup: rebindToLoopback,
          ),
          throwsA(
            isA<HttpException>().having((e) => e.message, 'message', contains('受限地址')),
          ),
        );
        for (final path in ['/redirect-rfc1918', '/redirect-cgnat', '/redirect-ula']) {
          await expectLater(
            fetchAppUpdateJson(Uri.parse('$base$path')),
            throwsA(
              isA<HttpException>().having(
                (e) => e.message,
                'message',
                contains('内网或受限保留地址'),
              ),
            ),
            reason: 'fetchAppUpdateJson must block $path',
          );
        }

        // 2. probeAppUpdateMirror: direct & redirect-hop DNS Rebinding + restricted redirects
        final probeDirectRebind = await probeAppUpdateMirror(
          Uri.parse('https://rebind.evil.test/app.apk'),
          label: 'DNS Rebinding 探测测试',
          hostLookup: rebindToAlibabaImds,
        );
        expect(probeDirectRebind.ok, isFalse);
        expect(probeDirectRebind.error, contains('受限地址'));

        final probeHopRebind = await probeAppUpdateMirror(
          Uri.parse('$base/redirect-rebind'),
          label: '重定向跳 DNS Rebinding 探测测试',
          hostLookup: rebindToLoopback,
        );
        expect(probeHopRebind.ok, isFalse);
        expect(probeHopRebind.error, contains('受限地址'));

        final probeCgnat = await probeAppUpdateMirror(
          Uri.parse('$base/redirect-cgnat'),
          label: 'CGNAT 重定向探测测试',
        );
        expect(probeCgnat.ok, isFalse);
        expect(probeCgnat.error, contains('内网或受限保留地址'));

        // 3. downloadAppUpdateApk: direct & redirect-hop DNS Rebinding + valid loopback download
        final blockedApkPath = '${tempDir.path}/blocked.apk';
        await expectLater(
          downloadAppUpdateApk(
            Uri.parse('https://rebind.evil.test/app.apk'),
            blockedApkPath,
            hostLookup: rebindToAlibabaImds,
          ),
          throwsA(
            isA<HttpException>().having((e) => e.message, 'message', contains('受限地址')),
          ),
        );
        expect(await File('$blockedApkPath.part').exists(), isFalse);

        await expectLater(
          downloadAppUpdateApk(
            Uri.parse('$base/redirect-rebind'),
            blockedApkPath,
            hostLookup: rebindToLoopback,
          ),
          throwsA(
            isA<HttpException>().having((e) => e.message, 'message', contains('受限地址')),
          ),
        );
        expect(await File('$blockedApkPath.part').exists(), isFalse);

        // Local 127.0.0.1 download remains compatible for unit tests.
        final okApkPath = '${tempDir.path}/ok.apk';
        final downloaded = await downloadAppUpdateApk(
          Uri.parse('$base/ok.apk'),
          okApkPath,
        );
        expect(downloaded, okApkPath);
        expect(await File(okApkPath).length(), 2048);
      }, LoopbackHttpOverrides());
    });
  });
}
