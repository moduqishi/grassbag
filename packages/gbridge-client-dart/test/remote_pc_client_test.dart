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
  });
}
