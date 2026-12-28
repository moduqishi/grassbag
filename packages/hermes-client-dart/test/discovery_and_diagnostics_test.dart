import 'package:hermes_client/hermes_client.dart';
import 'package:test/test.dart';

import 'mock_hermes_gateway.dart';

void main() {
  group('Suite 1: Discovery, Identity & Reverse-Proxy Diagnostics', () {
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

    test('executes unauthenticated discovery ladder (/health -> /status -> /auth/providers)', () async {
      final result = await client.discovery.discover();

      expect(result.reachable, isTrue);
      expect(result.health?.ok, isTrue);
      expect(result.health?.version, '0.9.2');
      expect(result.health?.commit, '21bd16a3748a');
      expect(result.status?.gatewayRunning, isTrue);
      expect(result.supportsNativePkce, isTrue);
      expect(result.supportsPasswordLogin, isTrue);
      expect(result.authRequired, isTrue);
      expect(result.providers.map((p) => p.name), containsAll(['basic', 'nous']));
      expect(result.latencyMs, isNotNull);
    });

    test('fetches authenticated /api/auth/me and /api/host/identity after login', () async {
      client.auth.authenticateWithSessionToken(gateway.validSessionToken);
      final result = await client.discovery.discover(
        includeAuthenticatedIdentity: true,
      );

      expect(result.user?.userId, 'alice');
      expect(result.user?.displayName, 'Alice Dev');
      expect(result.hostIdentity?.installId, 'hermes-install-uuid-42');
      expect(result.hostIdentity?.hostname, 'hermes-remote-box');
    });

    test('detects missing webapp.public_url when /auth/native/authorize redirects to 127.0.0.1', () async {
      gateway.simulateMissingPublicUrl = true;
      final result = await client.discovery.discover(probeReverseProxyHints: true);

      expect(
        result.issues.any((i) => i.code == 'missing_public_url'),
        isTrue,
      );
    });

    test('detects reverse-proxy HTML login page interception on /api/health', () async {
      gateway.simulateHtmlProxyInterception = true;
      final result = await client.discovery.discover();

      expect(result.reachable, isFalse);
      expect(
        result.issues.any((i) => i.code == 'proxy_html_intercepted'),
        isTrue,
      );
    });

    test('flags warning when public domain uses plain HTTP instead of HTTPS', () async {
      final publicHttpEndpoint = HermesEndpoint.parse('http://hermes.example.com:9120');
      expect(publicHttpEndpoint.isHttps, isFalse);
      expect(
        HermesDiscoveryClient.isPublicCleartextHttpUri(publicHttpEndpoint.baseUri),
        isTrue,
      );
      expect(
        HermesDiscoveryClient.isPublicCleartextHttpUri(Uri.parse('http://100.64.12.3:9120')),
        isFalse,
      );
      expect(
        HermesDiscoveryClient.isPublicCleartextHttpUri(Uri.parse('http://box.tail1234.ts.net:9120')),
        isFalse,
      );
    });

    test('preserves reverse-proxy base path prefix when resolving HTTP & WS URIs', () {
      final ep = HermesEndpoint.parse('https://proxy.example.com/hermes/');
      expect(
        ep.resolveHttpUri('/api/sessions', {'profile': 'ops'}).toString(),
        'https://proxy.example.com/hermes/api/sessions?profile=ops',
      );
      expect(
        ep.resolveWsUri('/api/ws').toString(),
        'wss://proxy.example.com/hermes/api/ws',
      );
    });
  });
}
