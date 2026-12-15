import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:gbridge_client/gbridge_client.dart';
import 'package:test/test.dart';

void main() {
  group('QR pairing payload parsing', () {
    test('parses grassbag://pair deep link with encoded URL, token, and host name', () {
      const qr =
          'grassbag://pair?url=http%3A%2F%2F192.168.31.42%3A3081&token=gb_tok_987654321&name=Studio-Mac';
      final parsed = parseRemoteHostInput(qr);
      expect(parsed, isNotNull);
      expect(parsed!.address, 'http://192.168.31.42:3081');
      expect(parsed.token, 'gb_tok_987654321');
      expect(parsed.suggestedName, 'Studio-Mac');
    });

    test('parses http:// URL with ?token= and &name= and strips /gbridge/ui', () {
      const qr = 'http://100.64.2.9:3081/gbridge/ui?token=ts_tok_123456&name=Office-PC';
      final parsed = parseRemoteHostInput(qr);
      expect(parsed, isNotNull);
      expect(parsed!.address, 'http://100.64.2.9:3081');
      expect(parsed.token, 'ts_tok_123456');
      expect(parsed.suggestedName, 'Office-PC');
    });

    test('parses JSON QR payload', () {
      const qr = '{"url":"http://192.168.1.99:3081","token":"json_tok_abc","name":"DevBox"}';
      final parsed = parseRemoteHostInput(qr);
      expect(parsed, isNotNull);
      expect(parsed!.address, 'http://192.168.1.99:3081');
      expect(parsed.token, 'json_tok_abc');
      expect(parsed.suggestedName, 'DevBox');
    });

    test('v53 strictQr rejects unrelated barcodes, bare words, and consumer URLs while accepting valid pairing payloads', () {
      expect(parseRemoteHostInput('hello', strictQr: true), isNull);
      expect(parseRemoteHostInput('6901234567890', strictQr: true), isNull);
      expect(parseRemoteHostInput('https://example.com/promo?utm_source=qr', strictQr: true), isNull);
      expect(parseRemoteHostInput('wxp://f2f0abcdef1234567890', strictQr: true), isNull);

      final deepLink = parseRemoteHostInput(
        'grassbag://pair?url=http%3A%2F%2F192.168.1.8%3A3080&token=tok_strict_1',
        strictQr: true,
      );
      expect(deepLink?.address, 'http://192.168.1.8:3080');
      expect(deepLink?.token, 'tok_strict_1');

      final lanUrl = parseRemoteHostInput(
        'http://192.168.1.8:3080/?token=tok_lan_2',
        strictQr: true,
      );
      expect(lanUrl?.address, 'http://192.168.1.8:3080');
      expect(lanUrl?.token, 'tok_lan_2');

      final httpsTokenUrl = parseRemoteHostInput(
        'https://my-host.example.com/?token=tok_https_3',
        strictQr: true,
      );
      expect(httpsTokenUrl?.address, 'https://my-host.example.com');
      expect(httpsTokenUrl?.token, 'tok_https_3');

      final jsonPayload = parseRemoteHostInput(
        '{"url":"http://10.0.0.5:3080","token":"tok_json_4","name":"Lab"}',
        strictQr: true,
      );
      expect(jsonPayload?.address, 'http://10.0.0.5:3080');
      expect(jsonPayload?.token, 'tok_json_4');
    });
  });

  group('installHelperBundleDetailed mirror fallback & ChangeResult handling', () {
    test('automatically falls back from mirror 1 -> mirror 2 and returns capabilities', () async {
      final attemptedSpecs = <String>[];
      var installed = false;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        final path = req.uri.path;
        if (path == '/api/pluginManager/installBundle') {
          final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map<String, dynamic>;
          final args = (body['payload'] as Map)['args'] as Map;
          final spec = args['spec'].toString();
          attemptedSpecs.add(spec);
          if (attemptedSpecs.length == 1) {
            req.response
              ..statusCode = 200
              ..headers.contentType = ContentType.json
              ..write(jsonEncode({
                'result': {
                  'ok': true,
                  'value': {
                    'application': 'failed',
                    'error': {'message': 'mirror 1 fetch 502'},
                  },
                },
              }));
            await req.response.close();
            return;
          }
          installed = true;
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({
              'result': {
                'ok': true,
                'value': {'application': 'applied'},
              },
            }));
          await req.response.close();
          return;
        }
        if (path == '/gbridge/v1/capabilities' && installed) {
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({
              'v': 1,
              'bridgeVersion': '0.2.0',
              'dshVersion': '0.2.2-rc.5',
              'bootId': 'boot-mirror-ok',
              'host': {'name': 'PC', 'platform': 'darwin', 'arch': 'arm64'},
              'transport': {'wsPath': '/gbridge/v1/stream'},
              'domains': {'chat': {'ok': true}},
              'endpointsCount': 40,
            }));
          await req.response.close();
          return;
        }
        req.response.statusCode = 404;
        await req.response.close();
      });

      final client = GbridgeClient(
        HostEndpoint.http(baseUri: Uri.parse('http://127.0.0.1:${server.port}')),
        autoReconnect: false,
      );
      addTearDown(client.dispose);

      final result = await client.bootstrap.installHelperBundleDetailed(
        packageSpec: 'dsh-gbridge',
        pollInterval: const Duration(milliseconds: 50),
      );
      expect(attemptedSpecs.length, 2);
      expect(attemptedSpecs[0], kOfficialGbridgeInstallSpecs[0]);
      expect(attemptedSpecs[1], kOfficialGbridgeInstallSpecs[1]);
      expect(result.restartRequired, isFalse);
      expect(result.capabilities?.bridgeVersion, '0.2.0');
    });

    test('fails fast on pnpm-missing without spinning into timeout', () async {
      var calls = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        calls++;
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'result': {
              'ok': true,
              'value': {
                'application': 'failed',
                'packageResult': {'kind': 'pnpm-missing'},
              },
            },
          }));
        await req.response.close();
      });

      final client = GbridgeClient(
        HostEndpoint.http(baseUri: Uri.parse('http://127.0.0.1:${server.port}')),
        autoReconnect: false,
      );
      addTearDown(client.dispose);

      await expectLater(
        client.bootstrap.installHelperBundleDetailed(packageSpec: 'dsh-gbridge'),
        throwsA(isA<GbridgeException>().having((e) => e.code, 'code', 'plugin/pnpm_missing')),
      );
      expect(calls, 1);
    });

    test('returns restartRequired immediately when DSH reports application=restart-required', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'result': {
              'ok': true,
              'value': {'application': 'restart-required'},
            },
          }));
        await req.response.close();
      });

      final client = GbridgeClient(
        HostEndpoint.http(baseUri: Uri.parse('http://127.0.0.1:${server.port}')),
        autoReconnect: false,
      );
      addTearDown(client.dispose);

      final res = await client.bootstrap.installHelperBundleDetailed(
        packageSpec: kOfficialGbridgeDirectUrl,
      );
      expect(res.restartRequired, isTrue);
      expect(res.capabilities, isNull);
    });
  });

  group('Transient HTTP 503 gbridge/reloading automatic retry', () {
    test('retries HTTP 503 gbridge/reloading and resolves once Cordis finishes reload', () async {
      var attempts = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        if (req.uri.path == '/gbridge/v1/capabilities') {
          attempts++;
          if (attempts <= 2) {
            req.response
              ..statusCode = 503
              ..headers.contentType = ContentType.json
              ..write(jsonEncode({
                'error': {
                  'code': 'gbridge/reloading',
                  'message': 'Cordis profile reload in progress',
                },
              }));
            await req.response.close();
            return;
          }
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({
              'v': 1,
              'bridgeVersion': '0.2.0',
              'dshVersion': '0.2.2-rc.5',
              'bootId': 'boot-after-reload',
              'host': {'name': 'AndroidLocal', 'platform': 'linux', 'arch': 'arm64'},
              'transport': {'wsPath': '/gbridge/v1/stream'},
              'domains': {'chat': {'ok': true}, 'models': {'ok': true}},
              'endpointsCount': 40,
            }));
          await req.response.close();
          return;
        }
        req.response.statusCode = 404;
        await req.response.close();
      });

      final client = GbridgeClient(
        HostEndpoint.http(baseUri: Uri.parse('http://127.0.0.1:${server.port}')),
        autoReconnect: false,
      );
      addTearDown(client.dispose);

      final caps = await client.getCapabilities();
      expect(attempts, 3);
      expect(caps.bootId, 'boot-after-reload');
      expect(caps.bridgeVersion, '0.2.0');
    });
  });

  group('P1.4 & B-1: Helper SHA-256 verification and direct-mode capability honesty', () {
    test('sha256HexBytes, parseSha256SumsForFile, and sha256HexToSri compute valid digests', () {
      final bytes = Uint8List.fromList(utf8.encode('grassbag-dsh-gbridge-tarball'));
      final hex = sha256HexBytes(bytes);
      expect(hex.length, 64);
      final sums = '$hex  dsh-gbridge.tgz\n0000000000000000000000000000000000000000000000000000000000000000  other.apk\n';
      expect(parseSha256SumsForFile(sums, targetFileName: 'dsh-gbridge.tgz'), hex);
      expect(sha256HexToSri(hex).startsWith('sha256-'), isTrue);
    });

    test('rejects tampered mirror tarball on SHA-256 mismatch and fails over to matching mirror', () async {
      final goodBytes = Uint8List.fromList(utf8.encode('verified-dsh-gbridge-payload-v0.2.0'));
      final badBytes = Uint8List.fromList(utf8.encode('tampered-mirror-payload'));
      final expectedSha = sha256HexBytes(goodBytes);
      final installedSpecs = <String>[];
      final installArgs = <Map<String, dynamic>>[];
      var installed = false;

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        if (req.uri.path == '/api/pluginManager/installBundle') {
          final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map<String, dynamic>;
          final args = Map<String, dynamic>.from((body['payload'] as Map)['args'] as Map);
          installedSpecs.add(args['spec'].toString());
          installArgs.add(args);
          installed = true;
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({
              'result': {'ok': true, 'value': {'application': 'applied'}},
            }));
          await req.response.close();
          return;
        }
        if (req.uri.path == '/gbridge/v1/capabilities' && installed) {
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({
              'v': 1,
              'bridgeVersion': '0.2.0',
              'dshVersion': '0.2.2-rc.5',
              'bootId': 'boot-sha-verified',
              'host': {'name': 'PC', 'platform': 'darwin', 'arch': 'arm64'},
              'transport': {'wsPath': '/gbridge/v1/stream'},
              'domains': {'chat': {'ok': true}},
              'endpointsCount': 40,
            }));
          await req.response.close();
          return;
        }
        req.response.statusCode = 404;
        await req.response.close();
      });

      final client = GbridgeClient(
        HostEndpoint.http(baseUri: Uri.parse('http://127.0.0.1:${server.port}')),
        autoReconnect: false,
      );
      addTearDown(client.dispose);

      var fetchAttempt = 0;
      final res = await client.bootstrap.installHelperBundleDetailed(
        packageSpec: 'dsh-gbridge',
        expectedSha256: expectedSha,
        pollInterval: const Duration(milliseconds: 50),
        fetchRemoteBytes: (uri) async {
          fetchAttempt++;
          return fetchAttempt == 1 ? badBytes : goodBytes;
        },
      );
      expect(fetchAttempt, 2);
      expect(installedSpecs, [kOfficialGbridgeInstallSpecs[1]]);
      final opts = Map<String, dynamic>.from(installArgs.single['options'] as Map);
      expect(opts['enabled'], isTrue);
      expect(opts.containsKey('expectedSha256'), isFalse);
      expect(opts.containsKey('integrity'), isFalse);
      expect(res.capabilities?.bootId, 'boot-sha-verified');
    });

    test('a released App continues to install its pinned helper after latest moves', () async {
      final publishedWithApp = Uint8List.fromList(utf8.encode('dsh-gbridge from GrassBag v1.3.0'));
      final newerRelease = Uint8List.fromList(utf8.encode('dsh-gbridge from GrassBag v1.3.2'));
      final requested = <Uri>[];
      final submitted = <String>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        if (req.uri.path != '/api/pluginManager/installBundle') {
          req.response.statusCode = 404;
          await req.response.close();
          return;
        }
        final request = jsonDecode(await utf8.decoder.bind(req).join()) as Map<String, dynamic>;
        final args = (request['payload'] as Map)['args'] as Map;
        submitted.add(args['spec'] as String);
        req.response
          ..headers.contentType = ContentType.json
          ..write('{"result":{"ok":true,"value":{"application":"restart-required"}}}');
        await req.response.close();
      });
      final client = GbridgeClient(
        HostEndpoint.http(baseUri: Uri.parse('http://127.0.0.1:' + server.port.toString())),
        autoReconnect: false,
      );
      addTearDown(client.dispose);
      final pinnedSha = sha256HexBytes(publishedWithApp);
      Future<Uint8List> fetch(Uri uri) async {
        requested.add(uri);
        if (uri.path.endsWith('/releases/download/v1.3.0/dsh-gbridge.tgz') &&
            uri.host != 'gh-proxy.com') {
          return publishedWithApp;
        }
        return newerRelease;
      }

      // Old resolver: the digest check correctly refuses to install another
      // release, but every choice resolves the same moving /latest URL.
      await expectLater(
        client.bootstrap.installHelperBundleDetailed(
          expectedSha256: pinnedSha,
          fetchRemoteBytes: fetch,
        ),
        throwsA(isA<GbridgeException>().having((error) => error.code, 'code', 'bootstrap/checksum_mismatch')),
      );
      expect(requested.map((uri) => uri.toString()), kOfficialGbridgeInstallSpecs);
      expect(submitted, isEmpty);
      requested.clear();

      final result = await client.bootstrap.installHelperBundleDetailed(
        expectedSha256: pinnedSha,
        officialReleaseTag: 'v1.3.0',
        fetchRemoteBytes: fetch,
      );
      final pinnedSpecs = [
        for (final spec in kOfficialGbridgeInstallSpecs)
          spec.replaceFirst('/releases/latest/download/', '/releases/download/v1.3.0/'),
      ];
      expect(requested.map((uri) => uri.toString()), pinnedSpecs.take(2));
      expect(submitted, [pinnedSpecs[1]]);
      expect(result.installedSpec, pinnedSpecs[1]);
      expect(result.restartRequired, isTrue);
      requested.clear();
      submitted.clear();

      // The user's "GitHub direct" choice remains the first line.
      await client.bootstrap.installHelperBundleDetailed(
        packageSpec: kOfficialGbridgeDirectUrl,
        expectedSha256: pinnedSha,
        officialReleaseTag: 'v1.3.0',
        fetchRemoteBytes: fetch,
      );
      expect(requested.map((uri) => uri.toString()), [pinnedSpecs.last]);
      expect(submitted, [pinnedSpecs.last]);
      requested.clear();
      submitted.clear();

      // Another valid tag is not enough: all lines still need the exact digest;
      // do not retry the moving URL when that tag has no matching bytes.
      await expectLater(
        client.bootstrap.installHelperBundleDetailed(
          expectedSha256: pinnedSha,
          officialReleaseTag: 'v1.3.2',
          fetchRemoteBytes: fetch,
        ),
        throwsA(isA<GbridgeException>().having((error) => error.code, 'code', 'bootstrap/checksum_mismatch')),
      );
      expect(requested, hasLength(3));
      expect(
        requested.map((uri) => uri.path),
        everyElement(endsWith('/releases/download/v1.3.2/dsh-gbridge.tgz')),
      );
      expect(submitted, isEmpty);

      requested.clear();
      for (final options in [
        (tag: 'runtime-arm64-r3', sha: pinnedSha, fetch: fetch),
        (tag: 'v1.3.0', sha: '', fetch: fetch),
        (tag: 'v1.3.0', sha: pinnedSha, fetch: null),
      ]) {
        await expectLater(
          client.bootstrap.installHelperBundleDetailed(
            officialReleaseTag: options.tag,
            expectedSha256: options.sha,
            fetchRemoteBytes: options.fetch,
          ),
          throwsA(isA<GbridgeException>().having((error) => error.code, 'code', 'bootstrap/invalid_release_pin')),
        );
      }
      expect(requested, isEmpty);
      expect(submitted, isEmpty);

      // Preserve an explicitly selected user package URL as-is. It still must
      // pass the same digest when a caller supplies one.
      const custom = 'https://fixture.example.invalid/releases/latest/download/owned.tgz';
      await client.bootstrap.installHelperBundleDetailed(
        packageSpec: custom,
        officialReleaseTag: 'v1.3.0',
        expectedSha256: pinnedSha,
        fetchRemoteBytes: (uri) async {
          requested.add(uri);
          return publishedWithApp;
        },
      );
      expect(requested.map((uri) => uri.toString()), [custom]);
      expect(submitted, [custom]);
    });

    test('VanillaDshAdapter reports honest direct-mode capabilities and degrades 404 domains', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        req.response
          ..statusCode = 404
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({'error': {'message': 'not found'}}));
        await req.response.close();
      });

      final client = GbridgeClient(
        HostEndpoint.http(baseUri: Uri.parse('http://127.0.0.1:${server.port}')),
        autoReconnect: false,
      );
      addTearDown(client.dispose);

      final initialCaps = client.enableVanillaDirectMode(dshVersion: '0.2.2-rc.5', hostName: 'DirectBox');
      expect(initialCaps.hasDomain('sdui'), isFalse);
      expect(initialCaps.domains['sdui']?.reason, 'direct_mode');
      expect(initialCaps.hasFeature('chat', 'export_markdown'), isTrue);
      expect(initialCaps.hasFeature('chat', 'attachments'), isFalse);
      expect(initialCaps.hasFeature('files', 'upload'), isFalse);

      // Calling an unsupported scheduler endpoint records `schedule` as unavailable
      final schedRes = await client.listSchedules();
      expect(schedRes['schedules'], isEmpty);
      final updatedCaps = await client.getCapabilities();
      expect(updatedCaps.hasDomain('schedule'), isFalse);
      expect(updatedCaps.domains['schedule']?.reason, 'endpoint_unsupported');
    });

    test('parseRemoteHostInput extracts short-lived pairCode (?p=) and strips it from stored address', () {
      final fromScheme = parseRemoteHostInput(
        'grassbag://pair?url=http%3A%2F%2F192.168.1.42%3A3085&token=tok123&name=StudioMac&p=deadbeef1234',
        strictQr: true,
      );
      expect(fromScheme, isNotNull);
      expect(fromScheme!.address, 'http://192.168.1.42:3085');
      expect(fromScheme.token, 'tok123');
      expect(fromScheme.suggestedName, 'StudioMac');
      expect(fromScheme.pairCode, 'deadbeef1234');

      final fromHttp = parseRemoteHostInput(
        'http://192.168.1.42:3085/?token=tok123&name=StudioMac&p=cafe9988',
        strictQr: true,
      );
      expect(fromHttp, isNotNull);
      expect(fromHttp!.address, 'http://192.168.1.42:3085');
      expect(fromHttp.pairCode, 'cafe9988');
    });

    test('parseRemoteHostInput normalizes ws:// and wss:// URLs and accepts single-label LAN/Tailscale hostnames', () {
      final fromWs = parseRemoteHostInput('ws://192.168.1.50:3085/gbridge/v1/stream?token=wstok');
      expect(fromWs, isNotNull);
      expect(fromWs!.address, 'http://192.168.1.50:3085');
      expect(fromWs.token, 'wstok');

      final fromWss = parseRemoteHostInput('wss://dsh.mybox.ts.net/ws?token=tlstok');
      expect(fromWss, isNotNull);
      expect(fromWss!.address, 'https://dsh.mybox.ts.net');
      expect(fromWss.token, 'tlstok');

      final singleLabelPort = parseRemoteHostInput('macbook:3085');
      expect(singleLabelPort, isNotNull);
      expect(singleLabelPort!.address, 'http://macbook:3085');

      final singleLabelScheme = parseRemoteHostInput('http://devbox');
      expect(singleLabelScheme, isNotNull);
      expect(singleLabelScheme!.address, 'http://devbox:3080');
      expect(singleLabelScheme.wasAutoPorted, isTrue);
    });
  });
}
