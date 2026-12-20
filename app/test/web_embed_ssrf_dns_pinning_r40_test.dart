import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/ui/web/web_embed_io.dart';

void main() {
  group('R40-A1 isDisallowedRemoteIp extended CIDR & tunneling coverage', () {
    test('blocks RFC1918, CGNAT, benchmarking, and TEST-NET IPv4 ranges', () {
      const blockedIpv4 = <String>[
        // RFC 1918
        '10.0.0.0',
        '10.0.0.1',
        '10.255.255.255',
        '172.16.0.0',
        '172.16.0.1',
        '172.31.255.255',
        '192.168.0.0',
        '192.168.1.1',
        '192.168.255.255',
        // CGNAT 100.64.0.0/10
        '100.64.0.0',
        '100.64.0.1',
        '100.100.100.200',
        '100.127.255.255',
        // Benchmarking 198.18.0.0/15
        '198.18.0.0',
        '198.18.0.1',
        '198.19.255.255',
        // IETF / TEST-NETs / Multicast / Reserved
        '192.0.0.1',
        '192.0.2.1',
        '198.51.100.1',
        '203.0.113.1',
        '224.0.0.1',
        '240.0.0.1',
        '255.255.255.255',
      ];
      for (final ip in blockedIpv4) {
        expect(
          isDisallowedRemoteIp(InternetAddress(ip)),
          isTrue,
          reason: 'Expected IPv4 $ip to be disallowed',
        );
      }

      const allowedIpv4 = <String>[
        '1.1.1.1',
        '8.8.8.8',
        '93.184.216.34',
        '100.63.255.255',
        '100.128.0.0',
        '172.15.255.255',
        '172.32.0.0',
        '198.17.255.255',
        '198.20.0.0',
      ];
      for (final ip in allowedIpv4) {
        expect(
          isDisallowedRemoteIp(InternetAddress(ip)),
          isFalse,
          reason: 'Expected public IPv4 $ip to be allowed',
        );
      }
    });

    test('blocks IPv6 ULA, NAT64, 6to4, Teredo, documentation, and embedded private IPv4', () {
      const blockedIpv6 = <String>[
        // ULA fc00::/7
        'fc00::1',
        'fd00::1',
        'fd00:ec2::254',
        'fdff:ffff::1',
        // NAT64 64:ff9b::/96 & 64:ff9b:1::/48
        '64:ff9b::10.0.0.1',
        '64:ff9b::127.0.0.1',
        '64:ff9b::93.184.216.34',
        '64:ff9b:1::1',
        '64:ff9b:1::93.184.216.34',
        // 6to4 2002::/16
        '2002:0a00:0001::1',
        '2002:c0a8:0101::1',
        '2002:5db8:d822::1',
        // Teredo 2001:0000::/32
        '2001::1',
        '2001:0:4136:e378:8000:63bf:3fff:fdd2',
        // Discard-Only & Documentation & Site-Local & Multicast
        '100::1',
        '2001:db8::1',
        'fec0::1',
        'ff02::1',
        // IPv4-mapped / IPv4-compatible / IPv4-translated private & CGNAT
        '::ffff:10.0.0.1',
        '::ffff:172.16.0.1',
        '::ffff:192.168.1.1',
        '::ffff:100.64.0.1',
        '::ffff:198.18.0.1',
        '::ffff:0:10.0.0.1',
        '::10.0.0.1',
      ];
      for (final ip in blockedIpv6) {
        expect(
          isDisallowedRemoteIp(InternetAddress(ip)),
          isTrue,
          reason: 'Expected IPv6 $ip to be disallowed',
        );
      }

      const allowedIpv6 = <String>[
        '2606:4700:4700::1111',
        '2001:4860:4860::8888',
        '::ffff:93.184.216.34',
      ];
      for (final ip in allowedIpv6) {
        expect(
          isDisallowedRemoteIp(InternetAddress(ip)),
          isFalse,
          reason: 'Expected public IPv6 $ip to be allowed',
        );
      }
    });
  });

  group('R40-A1 fetchRemoteBytes DNS pinning & HTTPS downgrade defense', () {
    late HttpServer server;
    late List<String> receivedPaths;

    setUp(() async {
      receivedPaths = <String>[];
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((HttpRequest req) async {
        receivedPaths.add(req.uri.path);
        switch (req.uri.path) {
          case '/ok':
            final payload = utf8.encode('pinned-ok');
            req.response
              ..statusCode = HttpStatus.ok
              ..contentLength = payload.length
              ..add(payload);
            await req.response.close();
          case '/hop-to-b':
            req.response
              ..statusCode = HttpStatus.found
              ..headers.set(
                HttpHeaders.locationHeader,
                'http://b.example:${server.port}/ok',
              );
            await req.response.close();
          case '/hop-to-private':
            req.response
              ..statusCode = HttpStatus.found
              ..headers.set(
                HttpHeaders.locationHeader,
                'http://10.0.0.1:${server.port}/secret',
              );
            await req.response.close();
          case '/downgrade-to-http':
            req.response
              ..statusCode = HttpStatus.found
              ..headers.set(
                HttpHeaders.locationHeader,
                'http://public.example:${server.port}/ok',
              );
            await req.response.close();
          case '/bad-location-backslash':
            req.response
              ..statusCode = HttpStatus.found
              ..headers.set(
                HttpHeaders.locationHeader,
                r'http://public.example\evil.example/ok',
              );
            await req.response.close();
          default:
            req.response.statusCode = HttpStatus.notFound;
            await req.response.close();
        }
      });
    });

    tearDown(() async {
      await server.close(force: true);
    });

    test('pins validated IP via connectionFactory and defeats DNS rebinding TOCTOU', () async {
      var dnsCalls = 0;
      final connectedAddresses = <InternetAddress>[];

      final bytes = await fetchRemoteBytes(
        'http://rebind-safe.example:${server.port}/ok',
        dnsLookup: (String host) async {
          dnsCalls++;
          // First lookup returns public IP; a naive second lookup would return loopback.
          if (dnsCalls == 1) {
            return <InternetAddress>[InternetAddress('93.184.216.34')];
          }
          return <InternetAddress>[InternetAddress('127.0.0.1')];
        },
        socketConnector: (InternetAddress address, int port) {
          connectedAddresses.add(address);
          // Route the pinned public IP to our local test server.
          return Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
        },
      );

      expect(bytes, isNotNull);
      expect(utf8.decode(bytes!), equals('pinned-ok'));
      expect(dnsCalls, equals(1));
      expect(connectedAddresses.map((a) => a.address), equals(<String>['93.184.216.34']));
    });

    test('pins freshly validated IP on each redirect hop', () async {
      final connectedAddresses = <InternetAddress>[];

      final bytes = await fetchRemoteBytes(
        'http://a.example:${server.port}/hop-to-b',
        dnsLookup: (String host) async {
          if (host == 'a.example') {
            return <InternetAddress>[InternetAddress('93.184.216.34')];
          }
          if (host == 'b.example') {
            return <InternetAddress>[InternetAddress('1.1.1.1')];
          }
          return const <InternetAddress>[];
        },
        socketConnector: (InternetAddress address, int port) {
          connectedAddresses.add(address);
          return Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
        },
      );

      expect(bytes, isNotNull);
      expect(utf8.decode(bytes!), equals('pinned-ok'));
      expect(
        connectedAddresses.map((a) => a.address),
        equals(<String>['93.184.216.34', '1.1.1.1']),
      );
    });

    test('blocks https -> http downgrade redirect while preserving TLS SNI host', () async {
      final tlsHosts = <String>[];

      final bytes = await fetchRemoteBytes(
        'https://public.example:${server.port}/downgrade-to-http',
        dnsLookup: (_) async => <InternetAddress>[InternetAddress('93.184.216.34')],
        socketConnector: (InternetAddress address, int port) {
          return Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
        },
        tlsUpgrader: (Socket socket, {required String host}) async {
          tlsHosts.add(host);
          // Passthrough raw socket to local HTTP server for deterministic scheme testing.
          return socket;
        },
      );

      expect(bytes, isNull);
      expect(tlsHosts, equals(<String>['public.example']));
      expect(receivedPaths, equals(<String>['/downgrade-to-http']));
      expect(receivedPaths, isNot(contains('/ok')));
    });

    test('blocks private RFC1918/CGNAT/legacy IPv4 literals and unsafe redirect locations', () async {
      final blockedUrls = <String>[
        'http://10.0.0.1:${server.port}/ok',
        'http://172.16.0.1:${server.port}/ok',
        'http://192.168.1.1:${server.port}/ok',
        'http://100.64.0.1:${server.port}/ok',
        'http://198.18.0.1:${server.port}/ok',
        'http://[fc00::1]:${server.port}/ok',
        'http://[64:ff9b::10.0.0.1]:${server.port}/ok',
        'http://[2002:0a00:0001::1]:${server.port}/ok',
        'http://[2001::1]:${server.port}/ok',
        'http://0177.0.0.1:${server.port}/ok',
        'http://0x0a000001:${server.port}/ok',
        'http://10.1:${server.port}/ok',
        'http://printer.local:${server.port}/ok',
        'http://ip6-localhost:${server.port}/ok',
      ];
      for (final url in blockedUrls) {
        final result = await fetchRemoteBytes(
          url,
          dnsLookup: (_) async => <InternetAddress>[InternetAddress('93.184.216.34')],
          socketConnector: (InternetAddress address, int port) {
            return Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
          },
        );
        expect(result, isNull, reason: 'Expected $url to be blocked');
      }
      expect(receivedPaths, isEmpty);

      // Redirect to RFC1918 IP is blocked before hitting hop 2.
      final privateRedirect = await fetchRemoteBytes(
        'http://a.example:${server.port}/hop-to-private',
        dnsLookup: (_) async => <InternetAddress>[InternetAddress('93.184.216.34')],
        socketConnector: (InternetAddress address, int port) {
          return Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
        },
      );
      expect(privateRedirect, isNull);
      expect(receivedPaths, equals(<String>['/hop-to-private']));

      // Redirect with backslash authority confusion is blocked.
      final backslashRedirect = await fetchRemoteBytes(
        'http://a.example:${server.port}/bad-location-backslash',
        dnsLookup: (_) async => <InternetAddress>[InternetAddress('93.184.216.34')],
        socketConnector: (InternetAddress address, int port) {
          return Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
        },
      );
      expect(backslashRedirect, isNull);
    });
  });

  group('R40-A1 saveDownloadBytesToDirectory symlink & overwrite hardening', () {
    late Directory tempRoot;

    setUp(() {
      tempRoot = Directory.systemTemp.createTempSync('grassbag_r40_dl_');
    });

    tearDown(() {
      if (tempRoot.existsSync()) {
        tempRoot.deleteSync(recursive: true);
      }
    });

    test('rejects symlinked downloads directory fail-closed', () {
      final realOutsideDir = Directory('${tempRoot.path}${Platform.pathSeparator}outside')
        ..createSync();
      final linkDownloads = Link('${tempRoot.path}${Platform.pathSeparator}Downloads')
        ..createSync(realOutsideDir.path);

      final ok = saveDownloadBytesToDirectory(
        downloadsDir: Directory(linkDownloads.path),
        filename: 'payload.txt',
        bytes: Uint8List.fromList(utf8.encode('hello')),
      );

      expect(ok, isFalse);
      expect(realOutsideDir.listSync(), isEmpty);
    });

    test('rejects live and dangling symlink at initial target path fail-closed', () {
      final downloadsDir = Directory('${tempRoot.path}${Platform.pathSeparator}Downloads')
        ..createSync();
      final outsideVictim = File('${tempRoot.path}${Platform.pathSeparator}victim.txt')
        ..writeAsStringSync('ORIGINAL_SECRET');
      final liveLink = Link('${downloadsDir.path}${Platform.pathSeparator}report.txt')
        ..createSync(outsideVictim.path);

      final okLive = saveDownloadBytesToDirectory(
        downloadsDir: downloadsDir,
        filename: 'report.txt',
        bytes: Uint8List.fromList(utf8.encode('OVERWRITTEN')),
      );
      expect(okLive, isFalse);
      expect(outsideVictim.readAsStringSync(), equals('ORIGINAL_SECRET'));
      expect(FileSystemEntity.isLinkSync(liveLink.path), isTrue);

      // Dangling symlink pointing to non-existent file outside downloadsDir
      final danglingTargetPath = '${tempRoot.path}${Platform.pathSeparator}dangling_created.txt';
      Link('${downloadsDir.path}${Platform.pathSeparator}dangling.txt')
          .createSync(danglingTargetPath);

      final okDangling = saveDownloadBytesToDirectory(
        downloadsDir: downloadsDir,
        filename: 'dangling.txt',
        bytes: Uint8List.fromList(utf8.encode('ESCAPED')),
      );
      expect(okDangling, isFalse);
      expect(File(danglingTargetPath).existsSync(), isFalse);
    });

    test('skips symlinked numbered duplicate candidate and writes safe sibling', () {
      final downloadsDir = Directory('${tempRoot.path}${Platform.pathSeparator}Downloads')
        ..createSync();
      final outsideVictim = File('${tempRoot.path}${Platform.pathSeparator}victim2.txt')
        ..writeAsStringSync('KEEP_ME');
      File('${downloadsDir.path}${Platform.pathSeparator}note.txt')
          .writeAsStringSync('FIRST');
      Link('${downloadsDir.path}${Platform.pathSeparator}note (1).txt')
          .createSync(outsideVictim.path);

      final ok = saveDownloadBytesToDirectory(
        downloadsDir: downloadsDir,
        filename: 'note.txt',
        bytes: Uint8List.fromList(utf8.encode('SECOND')),
      );

      expect(ok, isTrue);
      expect(outsideVictim.readAsStringSync(), equals('KEEP_ME'));
      expect(
        File('${downloadsDir.path}${Platform.pathSeparator}note (2).txt').readAsStringSync(),
        equals('SECOND'),
      );
    });

    test('never overwrites existing files when 99 duplicate sequence numbers are exhausted', () {
      final downloadsDir = Directory('${tempRoot.path}${Platform.pathSeparator}Downloads')
        ..createSync();
      final sep = Platform.pathSeparator;
      final baseFile = File('${downloadsDir.path}${sep}archive.txt')
        ..writeAsStringSync('BASE_ORIGINAL');
      for (var i = 1; i <= 99; i++) {
        File('${downloadsDir.path}${sep}archive ($i).txt')
            .writeAsStringSync('COPY_$i');
      }

      final ok = saveDownloadBytesToDirectory(
        downloadsDir: downloadsDir,
        filename: 'archive.txt',
        bytes: Uint8List.fromList(utf8.encode('NEW_CONTENT_101')),
      );

      expect(ok, isTrue);
      expect(baseFile.readAsStringSync(), equals('BASE_ORIGINAL'));
      for (var i = 1; i <= 99; i++) {
        expect(
          File('${downloadsDir.path}${sep}archive ($i).txt').readAsStringSync(),
          equals('COPY_$i'),
        );
      }

      final files = downloadsDir.listSync().whereType<File>().toList();
      expect(files.length, equals(101));
      final fallbackFile = files.firstWhere(
        (f) => f.readAsStringSync() == 'NEW_CONTENT_101',
      );
      final fallbackName = fallbackFile.uri.pathSegments.last;
      expect(
        RegExp(r'^archive-\d+-[0-9a-f]{8}\.txt$').hasMatch(fallbackName),
        isTrue,
        reason: 'Unexpected fallback filename: $fallbackName',
      );
    });
  });
}
