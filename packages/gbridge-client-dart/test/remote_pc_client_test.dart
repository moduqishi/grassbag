import 'dart:convert';
import 'dart:io';

import 'package:gbridge_client/gbridge_client.dart';
import 'package:test/test.dart';

void main() {
  group('Remote PC Client Transport & Vanilla Adapter Regression Tests', () {
    test('clearPairCode prevents 401 pairing_code_expired on later cookie renewals & setOnCookieUpdated persists cookies',
        () async {
      final seenPairCodes = <String?>[];
      final persistedCookies = <String>[];
      var cookieRound = 0;

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        if (req.uri.path == '/') {
          final p = req.uri.queryParameters['p'];
          seenPairCodes.add(p);
          // Simulate rotated QR pairCode on 2nd renewal: rejects if old `p` is still sent!
          if (cookieRound > 0 && p != null && p.isNotEmpty) {
            req.response.statusCode = HttpStatus.unauthorized;
            req.response.headers.set('x-gbridge-error', 'gbridge/pairing_code_expired');
            req.response.write('expired pair code');
            await req.response.close();
            return;
          }
          cookieRound++;
          req.response.statusCode = HttpStatus.seeOther;
          req.response.headers.add(
            HttpHeaders.setCookieHeader,
            'gbridge-lan-auth-${server.port}=cookie-v$cookieRound; Path=/; HttpOnly',
          );
          req.response.headers.set(HttpHeaders.locationHeader, '/');
          await req.response.close();
          return;
        }
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
      });

      final client = GbridgeClient(
        HostEndpoint.http(
          baseUri: Uri.parse('http://127.0.0.1:${server.port}'),
          token: 'tok-123',
          pairCode: 'ONE_TIME_QR_999',
        ),
      );
      addTearDown(client.dispose);

      // 1. Initial pairing sends `?p=ONE_TIME_QR_999`
      final ok1 = await client.exchangeAuthToken();
      expect(ok1, isTrue);
      expect(seenPairCodes.first, 'ONE_TIME_QR_999');

      // 2. Host saved -> clear one-time pairCode & bind cookie callback!
      client.transport.clearPairCode();
      client.transport.setOnCookieUpdated(persistedCookies.add);

      // 3. Subsequent renewal after QR rotated succeeds without sending stale `p=`!
      final ok2 = await client.exchangeAuthToken();
      expect(ok2, isTrue);
      expect(seenPairCodes.last, isNull);
      expect(persistedCookies.single, contains('cookie-v2'));
    });

    test('proxyPreviewHttp preserves raw Vite query flags (?import) and avoids double-encoding %20', () async {
      String? capturedRawUri;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        capturedRawUri = req.uri.toString();
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.set(HttpHeaders.contentTypeHeader, 'application/javascript');
        req.response.write('export default "/logo.svg";');
        await req.response.close();
      });

      final client = GbridgeClient(
        HostEndpoint.http(
          baseUri: Uri.parse('http://127.0.0.1:${server.port}'),
          token: 'tok-preview',
        ),
      );
      addTearDown(client.dispose);

      final res = await client.proxyPreviewHttp(
        5173,
        '/assets/my%20logo.svg',
        rawQuery: 'import',
      );
      expect(res.statusCode, 200);
      expect(capturedRawUri, '/gbridge/v1/preview/5173/assets/my%20logo.svg?import');
    });

    test('VanillaDshAdapter completeAccountSignInCallback handles 302 OAuth callback and capabilities/models wrap Map safely',
        () async {
      var callbackHit = false;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        if (req.uri.path == '/oauth/callback') {
          callbackHit = req.uri.queryParameters['code'] == 'ds-auth-ok';
          req.response.statusCode = HttpStatus.found;
          req.response.headers.set(HttpHeaders.locationHeader, '/');
          await req.response.close();
          return;
        }
        if (req.uri.path == '/api/account/getState' ||
            req.uri.path == '/api/account/getProfile' ||
            req.uri.path == '/api/account/getBalance') {
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode({
            'type': 'server-response',
            'result': {
              'ok': true,
              'value': req.uri.path.endsWith('getState')
                  ? {'status': callbackHit ? 'signed-in' : 'signed-out'}
                  : {'ok': true},
            },
          }));
          await req.response.close();
          return;
        }
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
      });

      final client = GbridgeClient(
        HostEndpoint.http(
          baseUri: Uri.parse('http://127.0.0.1:${server.port}'),
          token: 'vanilla-tok',
        ),
      )..enableVanillaDirectMode(dshVersion: '0.2.2-rc.5');
      addTearDown(client.dispose);

      final done = await client.completeAccountSignInCallback(
        'http://127.0.0.1:${server.port}/oauth/callback?code=ds-auth-ok&state=xyz',
      );
      expect(callbackHit, isTrue);
      expect(done['ok'], isTrue);
      expect(((done['account'] as Map)['state'] as Map)['status'], 'signed-in');
    });

    test('VanillaDshAdapter completeAccountSignInCallback accepts whitelisted loopback & same-origin OAuth callback paths',
        () async {
      final visitedPaths = <String>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        if (req.uri.path == '/api/account/getState' ||
            req.uri.path == '/api/account/getProfile' ||
            req.uri.path == '/api/account/getBalance') {
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode({
            'type': 'server-response',
            'result': {
              'ok': true,
              'value': req.uri.path.endsWith('getState')
                  ? {'status': 'signed-in'}
                  : {'ok': true},
            },
          }));
          await req.response.close();
          return;
        }
        visitedPaths.add(req.uri.toString());
        req.response.statusCode = HttpStatus.found;
        req.response.headers.set(HttpHeaders.locationHeader, '/');
        await req.response.close();
      });

      final client = GbridgeClient(
        HostEndpoint.http(
          baseUri: Uri.parse('http://127.0.0.1:${server.port}'),
          token: 'vanilla-tok',
        ),
      )..enableVanillaDirectMode(dshVersion: '0.2.2-rc.5');
      addTearDown(client.dispose);

      final validUrls = [
        'http://127.0.0.1:${server.port}/callback?code=123',
        'http://LOCALHOST:${server.port}/callback/deepseek?code=456',
        'http://[::1]:${server.port}/api/oauth/callback?code=789',
        'http://127.0.0.1:${server.port}/auth/done?code=1',
        'http://127.0.0.1:${server.port}/api/auth/done?code=2',
        'http://127.0.0.1:${server.port}/api/account/done?code=3',
      ];

      for (final url in validUrls) {
        final res = await client.completeAccountSignInCallback(url);
        expect(res['ok'], isTrue, reason: 'Expected $url to succeed');
      }

      expect(visitedPaths, [
        '/callback?code=123',
        '/callback/deepseek?code=456',
        '/api/oauth/callback?code=789',
        '/auth/done?code=1',
        '/api/auth/done?code=2',
        '/api/account/done?code=3',
      ]);

      // Verify same-origin non-loopback host matching (case-insensitive & IPv6 brackets)
      // passes host validation and reaches path whitelist check (403), while foreign hosts fail with 400.
      final lanClient = GbridgeClient(
        HostEndpoint.http(
          baseUri: Uri.parse('https://MY-WORKSTATION.local:8443'),
          token: 'vanilla-tok',
        ),
      )..enableVanillaDirectMode(dshVersion: '0.2.2-rc.5');
      addTearDown(lanClient.dispose);

      await expectLater(
        lanClient.completeAccountSignInCallback('https://my-workstation.local:8443/api/files'),
        throwsA(
          isA<GbridgeException>()
              .having((e) => e.status, 'status', 403)
              .having((e) => e.code, 'code', 'gbridge/callback_path_forbidden'),
        ),
      );
      await expectLater(
        lanClient.completeAccountSignInCallback('https://other-host.local:8443/callback?code=1'),
        throwsA(
          isA<GbridgeException>()
              .having((e) => e.status, 'status', 400)
              .having((e) => e.code, 'code', 'gbridge/validation_error'),
        ),
      );

      final ipv6Client = GbridgeClient(
        HostEndpoint.http(
          baseUri: Uri.parse('http://[FD00::1]:8080'),
          token: 'vanilla-tok',
        ),
      )..enableVanillaDirectMode(dshVersion: '0.2.2-rc.5');
      addTearDown(ipv6Client.dispose);

      await expectLater(
        ipv6Client.completeAccountSignInCallback('http://[fd00::1]:8080/api/files'),
        throwsA(
          isA<GbridgeException>()
              .having((e) => e.status, 'status', 403)
              .having((e) => e.code, 'code', 'gbridge/callback_path_forbidden'),
        ),
      );
      await expectLater(
        ipv6Client.completeAccountSignInCallback('http://[fd00::2]:8080/callback?code=1'),
        throwsA(
          isA<GbridgeException>()
              .having((e) => e.status, 'status', 400)
              .having((e) => e.code, 'code', 'gbridge/validation_error'),
        ),
      );
    });

    test('VanillaDshAdapter completeAccountSignInCallback rejects traversal, non-whitelisted paths, userinfo, control chars, foreign hosts, and invalid encoding',
        () async {
      var requestCount = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        requestCount++;
        req.response.statusCode = HttpStatus.ok;
        await req.response.close();
      });

      final client = GbridgeClient(
        HostEndpoint.http(
          baseUri: Uri.parse('http://127.0.0.1:${server.port}'),
          token: 'vanilla-tok',
        ),
      )..enableVanillaDirectMode(dshVersion: '0.2.2-rc.5');
      addTearDown(client.dispose);

      final forbiddenPathCases = <String>[
        'http://127.0.0.1:${server.port}/api/files',
        'http://127.0.0.1:${server.port}/',
        'http://127.0.0.1:${server.port}/callback_evil?code=1',
        'http://127.0.0.1:${server.port}/oauth',
        'http://127.0.0.1:${server.port}/oauth/%2e%2e/api/files',
        'http://127.0.0.1:${server.port}/callback/%2E%2E/secret',
        'http://127.0.0.1:${server.port}/oauth/a%5cb',
        'http://127.0.0.1:${server.port}/oauth/a\\b',
        'http://127.0.0.1:${server.port}/oauth//callback',
        'http://127.0.0.1:${server.port}/callback/%2fhidden',
        'http://127.0.0.1:${server.port}//callback',
        'http://127.0.0.1:${server.port}/callback/%00evil',
        'http://127.0.0.1:${server.port}/callback/../api/files',
      ];

      for (final url in forbiddenPathCases) {
        await expectLater(
          client.completeAccountSignInCallback(url),
          throwsA(
            isA<GbridgeException>()
                .having((e) => e.status, 'status', 403)
                .having((e) => e.code, 'code', 'gbridge/callback_path_forbidden'),
          ),
          reason: 'Expected 403 callback_path_forbidden for $url',
        );
      }

      final validationErrorCases = <String>[
        '',
        '   ',
        'file:///callback?code=1',
        'javascript:alert(1)',
        'http://user:pass@127.0.0.1:${server.port}/callback?code=1',
        'http://127.0.0.1:${server.port}/callback?code=1\r\nX-Injected: 1',
        'http://127.0.0.1:${server.port}/callback\u0000?code=1',
        'http://127.0.0.1:${server.port}/callback?code=1\x7F',
        'https://evil.example.com/callback?code=1',
        'http://192.168.1.99:${server.port}/callback?code=1',
        'http://127.0.0.1:${server.port}/oauth/%ZZ',
        'http://127.0.0.1:${server.port}/oauth/%FF',
      ];

      for (final url in validationErrorCases) {
        await expectLater(
          client.completeAccountSignInCallback(url),
          throwsA(
            isA<GbridgeException>()
                .having((e) => e.status, 'status', 400)
                .having((e) => e.code, 'code', 'gbridge/validation_error'),
          ),
          reason: 'Expected 400 validation_error for $url',
        );
      }

      expect(requestCount, 0, reason: 'No HTTP request should be sent for rejected callback URLs');
    });
  });
}
