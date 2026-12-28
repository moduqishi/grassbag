import 'dart:io';

import 'package:hermes_client/hermes_client.dart';
import 'package:test/test.dart';

import 'mock_hermes_gateway.dart';

void main() {
  group('Suite 2 & 3: Auth (Headless Password PKCE, Browser RFC 8252, Singleflight Refresh, Portal)', () {
    late MockHermesGateway gateway;
    late HermesClient client;

    setUp(() async {
      gateway = await MockHermesGateway.start();
      client = HermesClient(endpoint: gateway.endpoint);
    });

    tearDown(() async {
      await client.dispose();
      await gateway.close();
    });

    test('3-step headless native password login acquires Bearer AT/RT + X-Hermes-Login-Id without spoofing Origin', () async {
      final bundle = await client.auth.loginWithPasswordNative(
        username: 'alice',
        password: 'secret-pass',
      );

      expect(bundle.kind, HermesAuthKind.nativePkce);
      expect(bundle.accessToken, startsWith('at-pkce-'));
      expect(bundle.refreshToken, 'rt-pkce-1');
      expect(bundle.loginId, 'login-device-001');
      expect(bundle.userId, 'alice');

      // Verify Step 2 POST /auth/password-login forwarded Cookie and NEVER spoofed Origin / Sec-Fetch-Site
      final pwReq = gateway.recordedRequests.firstWhere(
        (r) => r['method'] == 'POST' && r['path'] == '/auth/password-login',
      );
      final headers = pwReq['headers'] as Map<String, String>;
      expect(headers['cookie'], contains('hermes_native_pkce='));
      expect(headers.containsKey('origin'), isFalse);
      expect(headers.containsKey('sec-fetch-site'), isFalse);

      // Authenticated call succeeds with obtained Bearer token
      final me = await client.discovery.fetchAuthMe();
      expect(me.userId, 'alice');
    });

    test('surfaces 429 rate-limit with retryAfterSeconds on password login', () async {
      gateway.simulatePasswordRateLimit = true;
      await expectLater(
        () => client.auth.loginWithPasswordNative(
          username: 'alice',
          password: 'wrong',
        ),
        throwsA(
          isA<HermesException>()
              .having((e) => e.isRateLimited, 'isRateLimited', isTrue)
              .having((e) => e.retryAfterSeconds, 'retryAfterSeconds', 30),
        ),
      );
    });

    test('falls back to legacy Cookie login when gateway does not support native_pkce', () async {
      gateway.nativePkceSupported = false;
      final bundle = await client.auth.loginWithPassword(
        username: 'alice',
        password: 'secret-pass',
      );

      expect(bundle.kind, HermesAuthKind.legacyCookie);
      expect(bundle.cookieHeader, contains('hermes_session=legacy-cookie-val'));
      final me = await client.discovery.fetchAuthMe();
      expect(me.userId, 'alice');
    });

    test('RFC 8252 browser loopback login exchanges PKCE code and verifies CSRF state', () async {
      final bundle = await client.auth.loginWithBrowser(
        provider: 'basic',
        openBrowser: (Uri authorizeUri) async {
          // Simulate system browser hitting /auth/native/authorize -> password login -> 302 loopback callback
          final http = HttpClient();
          try {
            final req1 = await http.getUrl(authorizeUri);
            req1.followRedirects = false;
            final res1 = await req1.close();
            await res1.drain<void>();
            final cookies = res1.headers[HttpHeaders.setCookieHeader] ?? const [];
            final cookieHeader = mergeSetCookieHeaders(null, cookies);

            final req2 = await http.postUrl(
              gateway.endpoint.resolveHttpUri('/auth/password-login'),
            );
            req2.headers.contentType = ContentType.json;
            req2.headers.set(HttpHeaders.cookieHeader, cookieHeader);
            req2.write('{"provider":"basic","username":"alice","password":"secret-pass"}');
            final res2 = await req2.close();
            final body2 = await res2.transform(const SystemEncoding().decoder).join();
            final nextUrl = RegExp(r'"next":"([^"]+)"').firstMatch(body2)!.group(1)!;

            // Browser follows redirect back to 127.0.0.1:<port>/callback?code=...&state=...
            final req3 = await http.getUrl(Uri.parse(nextUrl));
            final res3 = await req3.close();
            expect(res3.statusCode, 200);
            await res3.drain<void>();
          } finally {
            http.close(force: true);
          }
        },
      );

      expect(bundle.kind, HermesAuthKind.nativePkce);
      expect(bundle.hasBearer, isTrue);
      expect(bundle.loginId, 'login-device-001');
    });

    test('loopback callback rejects mismatched CSRF state immediately with HTTP 400 and hermes/state_mismatch', () async {
      final server = await HermesLoopbackCallbackServer.start();
      try {
        final waitFuture = server.waitForCallback(
          expectedState: 'expected-state-xyz',
          timeout: const Duration(seconds: 2),
          failOnStateMismatch: true,
        );
        // Attach matcher immediately before triggering HTTP request to avoid unhandled error zone race
        final expectation = expectLater(
          waitFuture,
          throwsA(
            isA<HermesException>().having(
              (e) => e.code,
              'code',
              'hermes/state_mismatch',
            ),
          ),
        );
        final http = HttpClient();
        try {
          final badUri = server.redirectUri.replace(
            queryParameters: {'code': 'c1', 'state': 'wrong-state'},
          );
          final req = await http.getUrl(badUri);
          final res = await req.close();
          expect(res.statusCode, 400);
          await res.drain<void>();
        } finally {
          http.close(force: true);
        }
        await expectation;
        expect(server.isClosed, isTrue);
      } finally {
        await server.close();
      }
    });

    test('loopback callback closes cleanly on timeout with hermes/browser_login_timeout', () async {
      final server = await HermesLoopbackCallbackServer.start();
      try {
        await expectLater(
          server.waitForCallback(
            expectedState: 'expected-state-timeout',
            timeout: const Duration(milliseconds: 120),
          ),
          throwsA(
            isA<HermesException>().having(
              (e) => e.code,
              'code',
              'hermes/browser_login_timeout',
            ),
          ),
        );
        expect(server.isClosed, isTrue);
      } finally {
        await server.close();
      }
    });

    test('10 concurrent 401 requests trigger STRICTLY ONE /auth/native/refresh (Singleflight rotating RT safety)', () async {
      client.auth.setCredentials(
        const HermesTokenBundle(
          kind: HermesAuthKind.nativePkce,
          accessToken: 'at-expired-token',
          refreshToken: 'rt-1',
          provider: 'basic',
          userId: 'alice',
        ),
      );
      gateway.validAccessToken = 'at-different-current';
      gateway.validRefreshToken = 'rt-1';
      gateway.refreshDelay = const Duration(milliseconds: 60);

      // Fire 10 concurrent protected API requests that will all get HTTP 401 first
      final results = await Future.wait(
        List.generate(
          10,
          (_) => client.discovery.fetchAuthMe(),
        ),
      );

      expect(results, hasLength(10));
      for (final user in results) {
        expect(user.userId, 'alice');
      }
      // CRITICAL: rotating RT was refreshed EXACTLY ONCE across all 10 concurrent callers!
      expect(gateway.refreshCount, 1);
      expect(client.auth.credentials.accessToken, 'at-refreshed-1');
      expect(client.auth.credentials.refreshToken, 'rt-rotated-2');
    });

    test('5xx error during refresh NEVER wipes stored credentials', () async {
      client.auth.setCredentials(
        const HermesTokenBundle(
          kind: HermesAuthKind.nativePkce,
          accessToken: 'at-old',
          refreshToken: 'rt-1',
          provider: 'basic',
        ),
      );
      gateway.forceRefreshStatusCode = 503;

      await expectLater(
        () => client.auth.refreshAccessToken(),
        throwsA(isA<HermesException>().having((e) => e.status, 'status', 503)),
      );
      // Credentials remain intact for future retry!
      expect(client.auth.credentials.refreshToken, 'rt-1');
      expect(client.auth.credentials.accessToken, 'at-old');
    });

    test('single-device logout sends X-Hermes-Login-Id and clears local credentials', () async {
      await client.auth.loginWithPasswordNative(
        username: 'alice',
        password: 'secret-pass',
      );
      await client.auth.logout();

      expect(gateway.logoutCount, 1);
      expect(gateway.loggedOutLoginIds, contains('login-device-001'));
      expect(client.auth.credentials.isAuthenticated, isFalse);
    });

    test('Nous Portal client lists cloud agents with X-Hermes-Background and exchanges RFC 8693 Machine Pass', () async {
      final portal = HermesPortalClient(portalBaseUri: gateway.baseUri);
      try {
        final agents = await portal.listCloudAgents(
          'portal-at-123',
          background: true,
        );
        expect(agents, hasLength(1));
        expect(agents.first.agentId, 'ag-prod-1');

        final agentsReq = gateway.recordedRequests.lastWhere(
          (r) => r['path'] == '/api/agents',
        );
        expect(
          (agentsReq['headers'] as Map<String, String>)['x-hermes-background'],
          '1',
        );

        final mp = await portal.exchangeMachinePass(
          portalAccessToken: 'portal-at-123',
          agentId: 'ag-prod-1',
          portalRefreshToken: 'portal-rt-123',
        );
        expect(mp.kind, HermesAuthKind.cloudMachinePass);
        expect(mp.accessToken, 'mp-agent-agent:ag-prod-1');
        expect(mp.cloudAgentId, 'ag-prod-1');
      } finally {
        portal.close();
      }
    });
  });
}
