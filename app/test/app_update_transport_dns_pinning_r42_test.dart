import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/services/app_update_transport_io.dart';

import 'support/loopback_http.dart';

Uint8List _validApkBytes([int length = 2048]) {
  final bytes = Uint8List(length);
  bytes[0] = 0x50;
  bytes[1] = 0x4B;
  bytes[2] = 0x03;
  bytes[3] = 0x04;
  return bytes;
}

void main() {
  group('R42-A1 reserved IPv4 & IPv6 range completion', () {
    final publicHttps = Uri.parse(
      'https://api.github.com/repos/moduqishi/grassbag/releases/latest',
    );

    test('blocks 192.88.99.0/24 (6to4 relay anycast) and embedded IPv6 forms', () async {
      const blockedLiterals = [
        '192.88.99.0',
        '192.88.99.1',
        '192.88.99.255',
        '0xc0586301',
        '::ffff:192.88.99.1',
        '64:ff9b::192.88.99.1',
        '64:ff9b:1::192.88.99.254',
      ];
      for (final raw in blockedLiterals) {
        expect(
          isRestrictedAppUpdateTargetIp(raw),
          isTrue,
          reason: 'Must classify $raw as restricted',
        );
        final host = raw.contains(':') ? '[$raw]' : raw;
        expect(
          () => resolveSafeAppUpdateRedirectUri(publicHttps, 'https://$host/latest.json'),
          throwsA(
            isA<HttpException>().having((e) => e.message, 'message', contains('内网或受限保留地址')),
          ),
          reason: 'Redirect to $raw must be blocked',
        );
      }

      // DNS resolution returning 192.88.99.1 must also be rejected.
      await expectLater(
        assertSafeAppUpdateResolvedHost(
          Uri.parse('https://relay.example.test/latest.json'),
          allowLoopback: false,
          hostLookup: (_) async => [InternetAddress('192.88.99.1')],
        ),
        throwsA(
          isA<HttpException>().having((e) => e.message, 'message', contains('受限地址')),
        ),
      );

      // Boundary-adjacent public IPv4 addresses remain allowed.
      expect(isRestrictedAppUpdateTargetIp('192.88.98.255'), isFalse);
      expect(isRestrictedAppUpdateTargetIp('192.88.100.0'), isFalse);
    });

    test('blocks 6to4, Teredo, Benchmarking, and ORCHID/ORCHIDv2 IPv6 ranges', () async {
      const blockedIpv6 = [
        // 6to4 (2002::/16)
        '2002::',
        '2002:7f00:0001::1',
        '2002:0a00:0001::1',
        '2002:ffff:ffff:ffff:ffff:ffff:ffff:ffff',
        // Teredo (2001:0000::/32)
        '2001::',
        '2001:0:4136:e378:8000:63bf:3fff:fdd2',
        '2001:0:ffff:ffff:ffff:ffff:ffff:ffff',
        // Benchmarking (2001:2::/48)
        '2001:2::',
        '2001:2:0:ffff:ffff:ffff:ffff:ffff',
        // ORCHID (2001:10::/28) & ORCHIDv2 (2001:20::/28)
        '2001:10::',
        '2001:1f:ffff:ffff:ffff:ffff:ffff:ffff',
        '2001:20::',
        '2001:2f:ffff:ffff:ffff:ffff:ffff:ffff',
      ];

      for (final raw in blockedIpv6) {
        expect(
          isRestrictedAppUpdateTargetIp(raw),
          isTrue,
          reason: 'Must classify IPv6 $raw as restricted',
        );
        expect(
          () => resolveSafeAppUpdateRedirectUri(publicHttps, 'https://[$raw]/latest.json'),
          throwsA(
            isA<HttpException>().having((e) => e.message, 'message', contains('内网或受限保留地址')),
          ),
          reason: 'Redirect to [$raw] must be blocked',
        );
        await expectLater(
          assertSafeAppUpdateResolvedHost(
            Uri.parse('https://ipv6-reserved.example.test/latest.json'),
            allowLoopback: false,
            hostLookup: (_) async => [InternetAddress(raw)],
          ),
          throwsA(
            isA<HttpException>().having((e) => e.message, 'message', contains('受限地址')),
          ),
          reason: 'DNS resolving to $raw must be blocked',
        );
      }

      // Boundary-adjacent legitimate public IPv6 addresses remain allowed.
      const allowedIpv6 = [
        '2001:1::1',
        '2001:2:1::1',
        '2001:3::1',
        '2001:f::1',
        '2001:30::1',
        '2001:4860:4860::8888',
        '2003::1',
      ];
      for (final raw in allowedIpv6) {
        expect(
          isRestrictedAppUpdateTargetIp(raw),
          isFalse,
          reason: 'Boundary-adjacent public IPv6 $raw must stay allowed',
        );
      }
    });
  });

  group('R42-A1 DNS pinning & connectionFactory TOCTOU guard', () {
    test('assertSafeAppUpdateResolvedHost returns validated unmodifiable addresses', () async {
      final resolved = await assertSafeAppUpdateResolvedHost(
        Uri.parse('https://releases.example.org/latest.json'),
        allowLoopback: false,
        hostLookup: (_) async => [
          InternetAddress('93.184.216.34'),
          InternetAddress('2606:4700:4700::1111'),
        ],
      );
      expect(resolved.map((a) => a.address).toList(), ['93.184.216.34', '2606:4700:4700::1111']);
      expect(() => resolved.add(InternetAddress('1.1.1.1')), throwsUnsupportedError);

      final literal = await assertSafeAppUpdateResolvedHost(
        Uri.parse('https://140.82.112.4/latest.json'),
        allowLoopback: false,
        hostLookup: (_) async => throw StateError('Literal IP must not call DNS'),
      );
      expect(literal.map((a) => a.address).toList(), ['140.82.112.4']);

      final local = await assertSafeAppUpdateResolvedHost(
        Uri.parse('http://localhost:8080/latest.json'),
        allowLoopback: true,
        hostLookup: (_) async => throw StateError('Allowed localhost must not call DNS'),
      );
      expect(local, contains(InternetAddress.loopbackIPv4));
    });

    test('createAppUpdatePinnedConnectionFactory pins direct IP, preserves HTTPS SNI, fails closed on unpinned hosts, and handles proxy/fallback/TLS errors',
        () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close());
      server.listen((sock) {
        sock.destroy();
      });

      final pinnedHosts = <String, List<InternetAddress>>{
        'api.github.com': [InternetAddress('93.184.216.34')],
      };

      // 1. HTTPS direct connect pins to resolved IP and preserves original uri.host as TLS SNI.
      final dialed = <(InternetAddress, int)>[];
      final tlsHosts = <String>[];
      final factory = createAppUpdatePinnedConnectionFactory(
        pinnedHosts: pinnedHosts,
        socketConnector: (addr, port) async {
          dialed.add((addr, port));
          return Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
        },
        tlsUpgrader: (socket, {required String host}) async {
          tlsHosts.add(host);
          return socket;
        },
      );

      final httpsTask = await factory(
        Uri.parse('https://API.GitHub.com/repos/moduqishi/grassbag/releases/latest'),
        null,
        null,
      );
      final httpsSocket = await httpsTask.socket;
      httpsSocket.destroy();
      expect(dialed, [(InternetAddress('93.184.216.34'), 443)]);
      expect(tlsHosts, ['api.github.com']);

      // 2. Unpinned host fails closed with SocketException.
      await expectLater(
        factory(Uri.parse('https://unpinned.example.test/latest.json'), null, null),
        throwsA(
          isA<SocketException>().having((e) => e.message, 'message', contains('未通过 DNS 校验固定')),
        ),
      );

      // 3. Proxy pass-through delegates to proxySocketConnector.
      final proxyCalls = <(String, int)>[];
      final proxyFactory = createAppUpdatePinnedConnectionFactory(
        pinnedHosts: const {},
        proxySocketConnector: (host, port) async {
          proxyCalls.add((host, port));
          return Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
        },
      );
      final proxyTask = await proxyFactory(
        Uri.parse('https://api.github.com/latest.json'),
        'proxy.corp.test',
        8080,
      );
      final proxySocket = await proxyTask.socket;
      proxySocket.destroy();
      expect(proxyCalls, [('proxy.corp.test', 8080)]);

      // 4. Multi-IP fallback on TCP connect error.
      final fallbackDialed = <InternetAddress>[];
      final fallbackFactory = createAppUpdatePinnedConnectionFactory(
        pinnedHosts: {
          'multi.example.test': [
            InternetAddress('93.184.216.34'),
            InternetAddress('198.51.101.42'),
          ],
        },
        socketConnector: (addr, port) async {
          fallbackDialed.add(addr);
          if (addr.address == '93.184.216.34') {
            throw const SocketException('simulated first IP unreachable');
          }
          return Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
        },
      );
      final fallbackTask = await fallbackFactory(
        Uri.parse('http://multi.example.test:8080/ok'),
        null,
        null,
      );
      final fallbackSocket = await fallbackTask.socket;
      fallbackSocket.destroy();
      expect(
        fallbackDialed.map((a) => a.address).toList(),
        ['93.184.216.34', '198.51.101.42'],
      );

      // 5. TLS HandshakeException fails immediately without falling back to second IP.
      final tlsFailDialed = <InternetAddress>[];
      final tlsFailFactory = createAppUpdatePinnedConnectionFactory(
        pinnedHosts: {
          'tlsfail.example.test': [
            InternetAddress('93.184.216.34'),
            InternetAddress('198.51.101.42'),
          ],
        },
        socketConnector: (addr, port) async {
          tlsFailDialed.add(addr);
          return Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
        },
        tlsUpgrader: (socket, {required String host}) async {
          throw const HandshakeException('simulated certificate mismatch');
        },
      );
      final tlsFailTask = await tlsFailFactory(
        Uri.parse('https://tlsfail.example.test/latest.json'),
        null,
        null,
      );
      await expectLater(tlsFailTask.socket, throwsA(isA<HandshakeException>()));
      expect(tlsFailDialed.map((a) => a.address).toList(), ['93.184.216.34']);
    });

    test('fetchAppUpdateJson, probeAppUpdateMirror, and downloadAppUpdateApk pin IPs per hop and update pins across redirects',
        () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));

        final tempDir = await Directory.systemTemp.createTemp('grassbag_r42_pin_');
        addTearDown(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });

        server.listen((req) async {
          switch (req.uri.path) {
            case '/hop1-json':
              req.response.statusCode = HttpStatus.found;
              req.response.headers.set(
                HttpHeaders.locationHeader,
                'http://cdn-hop2.example.test:${server.port}/hop2-json',
              );
              await req.response.close();
            case '/hop2-json':
              req.response.bufferOutput = false;
              req.response.statusCode = HttpStatus.ok;
              req.response.headers.contentType = ContentType.json;
              req.response.write('{"pinned":true}');
              await req.response.close();
            case '/hop1-apk':
              req.response.statusCode = HttpStatus.found;
              req.response.headers.set(
                HttpHeaders.locationHeader,
                'http://cdn-hop2.example.test:${server.port}/hop2-apk',
              );
              await req.response.close();
            case '/hop2-apk':
              req.response.bufferOutput = false;
              req.response.statusCode = HttpStatus.ok;
              req.response.headers.contentType = ContentType(
                'application',
                'vnd.android.package-archive',
              );
              req.response.add(_validApkBytes(2048));
              await req.response.close();
            case '/hop1-rebind-6to4':
              req.response.statusCode = HttpStatus.found;
              req.response.headers.set(
                HttpHeaders.locationHeader,
                'http://rebind-6to4.example.test:${server.port}/secret',
              );
              await req.response.close();
            default:
              req.response.statusCode = HttpStatus.notFound;
              await req.response.close();
          }
        });

        Future<List<InternetAddress>> fakeLookup(String host) async {
          switch (host) {
            case 'origin-hop1.example.test':
              return [InternetAddress('93.184.216.34')];
            case 'cdn-hop2.example.test':
              return [InternetAddress('198.51.101.42')];
            case 'rebind-6to4.example.test':
              return [InternetAddress('2002:7f00:0001::1')];
            default:
              throw SocketException('Unexpected host lookup: $host');
          }
        }

        // 1. fetchAppUpdateJson pins hop 1 IP and re-pins hop 2 IP across redirect.
        final jsonDialed = <String>[];
        final jsonResp = await fetchAppUpdateJson(
          Uri.parse('http://origin-hop1.example.test:${server.port}/hop1-json'),
          hostLookup: fakeLookup,
          socketConnector: (addr, port) {
            jsonDialed.add(addr.address);
            return Socket.startConnect(InternetAddress.loopbackIPv4, port);
          },
        );
        expect(jsonResp.statusCode, 200);
        expect(jsonResp.body, '{"pinned":true}');
        expect(jsonDialed, ['93.184.216.34', '198.51.101.42']);

        // 2. probeAppUpdateMirror pins hop 1 IP and re-pins hop 2 IP across redirect.
        final probeDialed = <String>[];
        final probeRes = await probeAppUpdateMirror(
          Uri.parse('http://origin-hop1.example.test:${server.port}/hop1-apk'),
          label: 'R42 DNS 固定探测',
          hostLookup: fakeLookup,
          socketConnector: (addr, port) {
            probeDialed.add(addr.address);
            return Socket.startConnect(InternetAddress.loopbackIPv4, port);
          },
        );
        expect(probeRes.ok, isTrue, reason: 'error=${probeRes.error}');
        expect(probeDialed, ['93.184.216.34', '198.51.101.42']);

        // 3. downloadAppUpdateApk pins hop 1 IP and re-pins hop 2 IP across redirect.
        final dlDialed = <String>[];
        final dlPath = '${tempDir.path}/pinned.apk';
        final saved = await downloadAppUpdateApk(
          Uri.parse('http://origin-hop1.example.test:${server.port}/hop1-apk'),
          dlPath,
          hostLookup: fakeLookup,
          socketConnector: (addr, port) {
            dlDialed.add(addr.address);
            return Socket.startConnect(InternetAddress.loopbackIPv4, port);
          },
        );
        expect(saved, dlPath);
        expect(await File(dlPath).length(), 2048);
        expect(dlDialed, ['93.184.216.34', '198.51.101.42']);

        // 4. Redirect to host rebinding to 6to4 (2002::/16) is blocked BEFORE hop 2 socket connect.
        final blockedDialed = <String>[];
        await expectLater(
          fetchAppUpdateJson(
            Uri.parse('http://origin-hop1.example.test:${server.port}/hop1-rebind-6to4'),
            hostLookup: fakeLookup,
            socketConnector: (addr, port) {
              blockedDialed.add(addr.address);
              return Socket.startConnect(InternetAddress.loopbackIPv4, port);
            },
          ),
          throwsA(
            isA<HttpException>().having((e) => e.message, 'message', contains('受限地址')),
          ),
        );
        expect(blockedDialed, ['93.184.216.34']);
      }, LoopbackHttpOverrides());
    });
  });

  group('R42-A1 downloadAppUpdateApk random temp file & symlink boundary', () {
    test('uses unpredictable random .part temp file and ignores pre-planted predictable .part symlink',
        () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));

        server.listen((req) async {
          req.response.bufferOutput = false;
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.contentType =
              ContentType('application', 'vnd.android.package-archive');
          req.response.add(_validApkBytes(4096));
          await req.response.close();
        });

        final tempDir = await Directory.systemTemp.createTemp('grassbag_r42_part_');
        addTearDown(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });

        final sentinel = File('${tempDir.path}/sentinel.txt')..writeAsStringSync('UNTOUCHED');
        final destPath = '${tempDir.path}/grassbag-v1.apk';
        // Plant a symlink at the old predictable `<dest>.part` path.
        final predictablePartLink = Link('$destPath.part')..createSync(sentinel.path);

        final observedTempNames = <String>{};
        final url = Uri.parse('http://${server.address.address}:${server.port}/app.apk');

        for (var round = 0; round < 2; round++) {
          await downloadAppUpdateApk(
            url,
            destPath,
            onProgress: (received, total) {
              for (final entity in tempDir.listSync(followLinks: false)) {
                final name = entity.uri.pathSegments.last;
                if (name.startsWith('grassbag-v1.apk.') &&
                    name != 'grassbag-v1.apk.part' &&
                    name.endsWith('.part')) {
                  observedTempNames.add(name);
                }
              }
            },
          );
        }

        // Two downloads must produce two distinct random hex temp filenames.
        expect(observedTempNames.length, 2);
        for (final name in observedTempNames) {
          expect(RegExp(r'^grassbag-v1\.apk\.[0-9a-f]{16}\.part$').hasMatch(name), isTrue);
        }
        // Predictable `.part` symlink was never followed or deleted, and sentinel is untouched.
        expect(
          FileSystemEntity.typeSync(predictablePartLink.path, followLinks: false),
          FileSystemEntityType.link,
        );
        expect(sentinel.readAsStringSync(), 'UNTOUCHED');
        expect(await File(destPath).length(), 4096);
      }, LoopbackHttpOverrides());
    });

    test('blocks symlinked destinationPath (valid or dangling) and symlinked parent directory',
        () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));

        var serverHits = 0;
        server.listen((req) async {
          serverHits++;
          req.response.statusCode = HttpStatus.ok;
          req.response.add(_validApkBytes(2048));
          await req.response.close();
        });

        final tempDir = await Directory.systemTemp.createTemp('grassbag_r42_symlink_');
        addTearDown(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });

        final url = Uri.parse('http://${server.address.address}:${server.port}/app.apk');

        // 1. Destination path is a symlink to an existing sentinel file.
        final sentinel = File('${tempDir.path}/victim.txt')..writeAsStringSync('SECRET');
        final destLink = Link('${tempDir.path}/target.apk')..createSync(sentinel.path);
        await expectLater(
          downloadAppUpdateApk(url, destLink.path),
          throwsA(
            isA<FileSystemException>().having((e) => e.message, 'message', contains('符号链接')),
          ),
        );
        expect(sentinel.readAsStringSync(), 'SECRET');

        // 2. Destination path is a dangling symlink.
        final danglingLink = Link('${tempDir.path}/dangling.apk')
          ..createSync('${tempDir.path}/nonexistent_target');
        await expectLater(
          downloadAppUpdateApk(url, danglingLink.path),
          throwsA(
            isA<FileSystemException>().having((e) => e.message, 'message', contains('符号链接')),
          ),
        );

        // 3. Parent directory itself is a symlink.
        final realSubDir = Directory('${tempDir.path}/real_dir')..createSync();
        final linkDir = Link('${tempDir.path}/link_dir')..createSync(realSubDir.path);
        await expectLater(
          downloadAppUpdateApk(url, '${linkDir.path}/app.apk'),
          throwsA(
            isA<FileSystemException>().having((e) => e.message, 'message', contains('符号链接')),
          ),
        );

        // Fail-fast before issuing any HTTP request.
        expect(serverHits, 0);
      }, LoopbackHttpOverrides());
    });

    test('blocks mid-download symlink swap at destinationPath and at active partFile before rename',
        () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));

        server.listen((req) async {
          req.response.bufferOutput = false;
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.contentType =
              ContentType('application', 'vnd.android.package-archive');
          req.response.add(_validApkBytes(2048));
          await req.response.close();
        });

        final tempDir = await Directory.systemTemp.createTemp('grassbag_r42_race_');
        addTearDown(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });

        final url = Uri.parse('http://${server.address.address}:${server.port}/app.apk');

        // Case A: attacker plants a symlink at destinationPath while download is in progress.
        final sentinelA = File('${tempDir.path}/sentinel_a.txt')..writeAsStringSync('SAFE_A');
        final destA = '${tempDir.path}/race_dest.apk';
        var plantedA = false;
        await expectLater(
          downloadAppUpdateApk(
            url,
            destA,
            onProgress: (received, total) {
              if (!plantedA && received > 0) {
                plantedA = true;
                Link(destA).createSync(sentinelA.path);
              }
            },
          ),
          throwsA(
            isA<FileSystemException>().having((e) => e.message, 'message', contains('符号链接')),
          ),
        );
        expect(sentinelA.readAsStringSync(), 'SAFE_A');
        expect(
          FileSystemEntity.typeSync(destA, followLinks: false),
          FileSystemEntityType.link,
        );

        // Case B: attacker replaces active random temp part file with a symlink mid-download.
        final sentinelB = File('${tempDir.path}/sentinel_b.txt')..writeAsStringSync('SAFE_B');
        final destB = '${tempDir.path}/race_part.apk';
        var swappedB = false;
        await expectLater(
          downloadAppUpdateApk(
            url,
            destB,
            onProgress: (received, total) {
              if (!swappedB && received > 0) {
                for (final entity in tempDir.listSync(followLinks: false)) {
                  final name = entity.uri.pathSegments.last;
                  if (name.startsWith('race_part.apk.') && name.endsWith('.part')) {
                    swappedB = true;
                    entity.deleteSync();
                    Link(entity.path).createSync(sentinelB.path);
                    break;
                  }
                }
              }
            },
          ),
          throwsA(
            isA<FileSystemException>().having((e) => e.message, 'message', contains('符号链接')),
          ),
        );
        expect(sentinelB.readAsStringSync(), 'SAFE_B');
        expect(FileSystemEntity.typeSync(destB, followLinks: false), FileSystemEntityType.notFound);
      }, LoopbackHttpOverrides());
    });
  });
}
