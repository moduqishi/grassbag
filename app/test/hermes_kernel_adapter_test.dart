import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/kernel/hermes/hermes_kernel_adapter.dart';
import 'package:grassbag/kernel/hermes/hermes_kernel_client.dart';
import 'package:grassbag/kernel/hermes/hermes_provider_codec.dart';
import 'package:grassbag/kernel/hermes/hermes_schema_normalizer.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/remote_host_connect_card.dart';
import 'package:grassbag/ui/settings/dsh_dynamic_sections.dart';
import 'package:hermes_client/hermes_client.dart' show computePkceS256Challenge;
import 'package:shared_preferences/shared_preferences.dart';

/// Lightweight 100% offline in-process mock Hermes Gateway for Milestone 3 E2E tests.
class _LoopbackHermesGateway {
  _LoopbackHermesGateway._(this._server);

  final HttpServer _server;
  Uri get baseUri => Uri.parse('http://127.0.0.1:${_server.port}');

  String validAccessToken = 'hermes-at-initial';
  String validRefreshToken = 'hermes-rt-1';
  String validLoginId = 'login-device-001';
  int refreshCount = 0;
  int logoutCount = 0;
  final List<String> loggedOutLoginIds = [];
  final List<Map<String, dynamic>> receivedRpcRequests = [];
  final List<Map<String, dynamic>> receivedClientHelloParams = [];
  final List<String> receivedWsSubprotocols = [];
  final List<WebSocket> activeSockets = [];
  final Map<Object, Completer<Map<String, dynamic>>> _reverseResponses = {};
  final Map<String, ({String challenge, String redirectUri, String state, String provider})>
      _pkceSessions = {};
  final Map<String, ({String challenge, String username})> _authCodes = {};
  final Set<String> _activeTickets = {};

  static Future<_LoopbackHermesGateway> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final gw = _LoopbackHermesGateway._(server);
    server.listen(gw._handle);
    return gw;
  }

  Future<void> close() async {
    for (final ws in List<WebSocket>.from(activeSockets)) {
      try {
        await ws.close(1000, 'shutdown');
      } catch (_) {}
    }
    activeSockets.clear();
    await _server.close(force: true);
  }

  void pushNotification(String method, [Map<String, dynamic> params = const {}]) {
    activeSockets.last.add(jsonEncode({
      'jsonrpc': '2.0',
      'method': method,
      'params': params,
    }));
  }

  Future<Map<String, dynamic>> sendReverseRequest({
    required Object id,
    required String method,
    Map<String, dynamic> params = const {},
  }) {
    final completer = Completer<Map<String, dynamic>>();
    _reverseResponses[id] = completer;
    activeSockets.last.add(jsonEncode({
      'jsonrpc': '2.0',
      'id': id,
      'method': method,
      'params': params,
    }));
    return completer.future.timeout(const Duration(seconds: 5));
  }

  Future<void> _handle(HttpRequest req) async {
    final path = req.uri.path;
    final method = req.method.toUpperCase();

    if (WebSocketTransformer.isUpgradeRequest(req)) {
      await _handleWs(req);
      return;
    }

    // --- Unauthenticated discovery ---
    if (method == 'GET' && path == '/api/health') {
      return _json(req, 200, {
        'ok': true,
        'version': '0.12.0',
        'auth_required': true,
      });
    }
    if (method == 'GET' && path == '/api/status') {
      return _json(req, 200, {
        'version': '0.12.0',
        'gateway_running': true,
        'gateway_state': 'running',
        'overall': 'healthy',
        'auth_required': true,
        'auth_flows': ['native_pkce', 'cookie'],
        'auth_providers': [
          {'name': 'basic', 'display_name': 'Password', 'supports_password': true},
          {'name': 'nous', 'display_name': 'Nous Research', 'supports_password': false},
        ],
      });
    }
    if (method == 'GET' && path == '/api/auth/providers') {
      return _json(req, 200, {
        'auth_required': true,
        'flows': ['native_pkce', 'cookie'],
        'providers': [
          {'name': 'basic', 'display_name': 'Password', 'supports_password': true},
          {'name': 'nous', 'display_name': 'Nous Research', 'supports_password': false},
        ],
      });
    }

    // --- RFC 8252 Native PKCE authorize (browser & headless password) ---
    if (method == 'GET' && path == '/auth/native/authorize') {
      final challenge = req.uri.queryParameters['code_challenge'] ?? '';
      final redirectUri = req.uri.queryParameters['redirect_uri'] ?? '';
      final state = req.uri.queryParameters['state'] ?? '';
      final rawProvider = req.uri.queryParameters['provider'] ?? '';
      final provider = rawProvider.isEmpty ? 'nous' : rawProvider;
      final sid = 'pkce-${_pkceSessions.length + 1}';
      _pkceSessions[sid] = (
        challenge: challenge,
        redirectUri: redirectUri,
        state: state,
        provider: provider,
      );
      req.response.headers.add(
        HttpHeaders.setCookieHeader,
        'hermes_native_pkce=$sid; Path=/; HttpOnly',
      );
      if (provider != 'basic') {
        final code = 'browser-code-${_authCodes.length + 1}';
        _authCodes[code] = (challenge: challenge, username: 'alice@nous');
        final callback = Uri.parse(redirectUri).replace(
          queryParameters: {'code': code, 'state': state},
        );
        req.response
          ..statusCode = 302
          ..headers.set(HttpHeaders.locationHeader, callback.toString());
        await req.response.close();
        return;
      }
      req.response
        ..statusCode = 302
        ..headers.set(HttpHeaders.locationHeader, '/login?next=native');
      await req.response.close();
      return;
    }

    if (method == 'POST' && path == '/auth/password-login') {
      final body = await _readBodyMap(req);
      final cookie = req.headers.value(HttpHeaders.cookieHeader) ?? '';
      final sidMatch = RegExp(r'hermes_native_pkce=([^;\s]+)').firstMatch(cookie);
      final sid = sidMatch?.group(1) ?? '';
      final session = _pkceSessions[sid];
      final username = body['username']?.toString() ?? '';
      final password = body['password']?.toString() ?? '';
      if (session == null || username != 'alice' || password != 'correct-horse-battery') {
        return _json(req, 401, {'ok': false, 'error': 'invalid_credentials', 'detail': '账号或密码错误'});
      }
      final code = 'pwd-code-${_authCodes.length + 1}';
      _authCodes[code] = (challenge: session.challenge, username: username);
      final callback = Uri.parse(session.redirectUri).replace(
        queryParameters: {'code': code, 'state': session.state},
      );
      return _json(req, 200, {'ok': true, 'next': callback.toString()});
    }

    if (method == 'POST' && path == '/auth/native/token') {
      final body = await _readBodyMap(req);
      final code = body['code']?.toString() ?? '';
      final verifier = body['code_verifier']?.toString() ?? '';
      final entry = _authCodes.remove(code);
      if (entry == null) {
        return _json(req, 400, {'error': 'invalid_grant'});
      }
      final computed = computePkceS256Challenge(verifier);
      if (computed != entry.challenge) {
        return _json(req, 400, {'error': 'pkce_mismatch'});
      }
      return _json(req, 200, {
        'access_token': validAccessToken,
        'refresh_token': validRefreshToken,
        'expires_in': 3600,
        'login_id': validLoginId,
        'user': {'username': entry.username},
      });
    }

    if (method == 'POST' && path == '/auth/native/refresh') {
      final body = await _readBodyMap(req);
      final rt = body['refresh_token']?.toString() ?? '';
      if (rt != validRefreshToken) {
        return _json(req, 401, {'error': 'invalid_refresh_token'});
      }
      refreshCount++;
      validAccessToken = 'hermes-at-rotated-$refreshCount';
      validRefreshToken = 'hermes-rt-${refreshCount + 1}';
      return _json(req, 200, {
        'access_token': validAccessToken,
        'refresh_token': validRefreshToken,
        'expires_in': 3600,
        'login_id': validLoginId,
      });
    }

    if (method == 'POST' && path == '/auth/native/logout') {
      logoutCount++;
      final loginIdHeader = req.headers.value('x-hermes-login-id') ?? '';
      final body = await _readBodyMap(req);
      final lid = loginIdHeader.isNotEmpty
          ? loginIdHeader
          : (body['login_id']?.toString() ?? '');
      if (lid.isNotEmpty) loggedOutLoginIds.add(lid);
      return _json(req, 200, {'ok': true});
    }

    // --- Authenticated routes ---
    final auth = req.headers.value(HttpHeaders.authorizationHeader) ?? '';
    if (auth != 'Bearer $validAccessToken') {
      return _json(req, 401, {'error': 'unauthorized', 'detail': 'Bearer token expired or invalid'});
    }

    if (method == 'GET' && path == '/api/auth/me') {
      return _json(req, 200, {
        'authenticated': true,
        'username': 'alice',
        'login_id': validLoginId,
        'profile': 'default',
      });
    }
    if (method == 'GET' && path == '/api/host/identity') {
      return _json(req, 200, {
        'hostname': 'hermes-prod-01',
        'platform': 'linux',
        'arch': 'arm64',
        'profile': 'default',
        'version': '0.12.0',
      });
    }
    if (method == 'POST' && path == '/api/auth/ws-ticket') {
      final ticket = 'ws-tkt-${_activeTickets.length + 1}';
      _activeTickets.add(ticket);
      return _json(req, 200, {'ticket': ticket, 'expires_in': 30});
    }
    if (method == 'GET' && (path == '/api/sessions' || path == '/api/profiles/sessions/sidebar')) {
      return _json(req, 200, {
        'sessions': [
          {
            'id': 's-hermes-1',
            'title': 'Hermes 架构审查',
            'model': 'nous/hermes-4-405b',
            'created_at': '2026-04-01T10:00:00Z',
            'updated_at': '2026-04-01T10:05:00Z',
            'message_count': 2,
          },
        ],
      });
    }
    if (method == 'GET' && path == '/api/sessions/search') {
      final q = req.uri.queryParameters['q'] ?? '';
      return _json(req, 200, {
        'results': [
          {
            'session_id': 's-hermes-1',
            'title': 'Hermes 架构审查',
            'snippet': '命中 FTS5 关键词：$q',
            'updated_at': '2026-04-01T10:05:00Z',
          },
        ],
      });
    }
    if (method == 'GET' && path == '/api/sessions/s-hermes-1/messages') {
      return _json(req, 200, {
        'messages': [
          {'id': 1, 'role': 'user', 'content': '检查 Hermes 状态'},
          {'id': 2, 'role': 'assistant', 'content': '一切运行正常'},
        ],
      });
    }
    if (method == 'GET' && path == '/api/cron/jobs') {
      return _json(req, 200, {
        'jobs': [
          {
            'id': 'cron-1',
            'name': '每日巡检',
            'schedule': '0 9 * * *',
            'prompt': '检查集群健康度',
            'enabled': true,
          },
        ],
      });
    }
    if (method == 'GET' && path == '/api/mcp/servers') {
      return _json(req, 200, {
        'servers': [
          {'name': 'filesystem', 'transport': 'stdio', 'enabled': true, 'connected': true},
        ],
      });
    }
    if (method == 'GET' && (path == '/api/model/options' || path == '/api/models/options')) {
      return _json(req, 200, {
        'current': {'provider': 'nous', 'model': 'hermes-4-405b'},
        'providers': [
          {
            'id': 'nous',
            'name': 'Nous Research',
            'configured': true,
            'models': [
              {
                'id': 'hermes-4-405b',
                'name': 'Hermes 4 405B',
                'context_length': 131072,
                'supports_reasoning': true,
              },
            ],
          },
        ],
      });
    }
    if (method == 'GET' && path == '/api/model/info') {
      return _json(req, 200, {
        'provider': 'nous',
        'model': 'hermes-4-405b',
        'reasoning_effort': 'high',
      });
    }
    if (method == 'GET' && path == '/api/config/schema') {
      return _json(req, 200, {
        'tabs': [
          {
            'id': 'general',
            'title': '通用设置',
            'fields': [
              {
                'key': 'agent.max_turns',
                'type': 'integer',
                'title': '最大轮次',
                'default': 40,
                'minimum': 1,
                'maximum': 200,
              },
              {
                'key': 'display.compact',
                'type': 'boolean',
                'title': '紧凑模式',
                'default': false,
              },
            ],
          },
        ],
      });
    }
    if (method == 'GET' && path == '/api/config') {
      return _json(req, 200, {
        'config': {
          'agent': {'max_turns': 40},
          'display': {'compact': false},
        },
      });
    }
    if (method == 'PUT' && path == '/api/config') {
      final body = await _readBodyMap(req);
      return _json(req, 200, {'ok': true, 'applied': body});
    }
    if (method == 'GET' && path == '/api/profiles') {
      return _json(req, 200, {
        'active': 'default',
        'profiles': [
          {'name': 'default', 'active': true},
        ],
      });
    }

    return _json(req, 200, {'ok': true});
  }

  Future<void> _handleWs(HttpRequest req) async {
    final protoHeader = req.headers.value('sec-websocket-protocol') ?? '';
    receivedWsSubprotocols.add(protoHeader);
    final protocols = protoHeader
        .split(',')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    String? chosen;
    for (final p in protocols) {
      if (p == 'hermes-gateway-v1') chosen = p;
    }
    final ws = await WebSocketTransformer.upgrade(
      req,
      protocolSelector: (_) => chosen ?? 'hermes-gateway-v1',
    );
    activeSockets.add(ws);
    ws.add(jsonEncode({
      'jsonrpc': '2.0',
      'method': 'gateway.ready',
      'params': {
        'version': '0.12.0',
        'replay_epoch': 'epoch-m3',
        'resumed_handshake': true,
        'change_events': true,
        'heartbeat': true,
        'session_authority': true,
      },
    }));
    ws.listen((raw) {
      final msg = jsonDecode(raw.toString()) as Map<String, dynamic>;
      if (msg.containsKey('id') && !msg.containsKey('method')) {
        final c = _reverseResponses.remove(msg['id']);
        c?.complete(msg);
        return;
      }
      final method = msg['method']?.toString() ?? '';
      final params = msg['params'] is Map
          ? Map<String, dynamic>.from(msg['params'] as Map)
          : <String, dynamic>{};
      receivedRpcRequests.add({'method': method, 'params': params});
      if (method == 'client.hello') {
        receivedClientHelloParams.add(params);
        try {
          if (ws.readyState == WebSocket.open) {
            ws.add(jsonEncode({
              'jsonrpc': '2.0',
              'id': msg['id'],
              'result': {
                'resumed': true,
                'replay_epoch': 'epoch-m3',
                'seq': 1,
              },
            }));
          }
        } catch (_) {}
        return;
      }
      if (msg.containsKey('id')) {
        try {
          if (ws.readyState == WebSocket.open) {
            ws.add(jsonEncode({
              'jsonrpc': '2.0',
              'id': msg['id'],
              'result': {'ok': true, 'method': method},
            }));
          }
        } catch (_) {}
      }
    });
  }

  Future<Map<String, dynamic>> _readBodyMap(HttpRequest req) async {
    final text = await utf8.decoder.bind(req).join();
    if (text.trim().isEmpty) return <String, dynamic>{};
    final ct = req.headers.contentType?.mimeType ?? '';
    if (ct.contains('application/x-www-form-urlencoded')) {
      return Uri.splitQueryString(text);
    }
    final decoded = jsonDecode(text);
    return decoded is Map<String, dynamic> ? decoded : <String, dynamic>{};
  }

  Future<void> _json(HttpRequest req, int status, Map<String, dynamic> data) async {
    req.response
      ..statusCode = status
      ..headers.contentType = ContentType.json
      ..write(jsonEncode(data));
    await req.response.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const nativeChannel = MethodChannel('dev.grassbag/native');
  const nativeEventsChannel = MethodChannel('dev.grassbag/native_events');
  final Map<String, String> fakeVault = <String, String>{};

  setUp(() async {
    fakeVault.clear();
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagStorage.instance.resetCacheForTest();
    KernelRegistry.resetForTest();
    GrassBagController.allowLoopbackRemoteForTest = true;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(nativeEventsChannel, (MethodCall call) async => null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(nativeChannel, (MethodCall call) async {
      final args = call.arguments is Map ? Map<String, dynamic>.from(call.arguments as Map) : const <String, dynamic>{};
      switch (call.method) {
        case 'vault.put':
          fakeVault[args['key']?.toString() ?? ''] = args['value']?.toString() ?? '';
          return true;
        case 'vault.get':
          return fakeVault[args['key']?.toString() ?? ''];
        case 'vault.delete':
          fakeVault.remove(args['key']?.toString() ?? '');
          return true;
        case 'net.localIps':
          return <String>[];
        case 'auth.openWebBrowser':
          return true;
        case 'auth.dismissWebBrowser':
          return true;
        case 'auth.activateApp':
          return true;
        default:
          return null;
      }
    });
  });

  tearDown(() {
    GrassBagController.allowLoopbackRemoteForTest = false;
    GrassBagStorage.instance.resetCacheForTest();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(nativeChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(nativeEventsChannel, null);
  });

  group('Milestone 3 · KernelRegistry & Pure-Remote Hermes Invariants', () {
    test('Hermes is registered as remote-only and strictly barred from local containers', () {
      final hermes = KernelRegistry.resolve('hermes');
      expect(hermes, same(HermesKernelAdapter.instance));
      expect(hermes.descriptor.kernelId, 'hermes');
      expect(hermes.descriptor.defaultPort, 9120);
      expect(hermes.descriptor.supportsLocalContainer, isFalse);
      expect(hermes.capabilities.localContainer, isFalse);
      expect(hermes.capabilities.passwordAuth, isTrue);
      expect(hermes.capabilities.browserPkceAuth, isTrue);
      expect(hermes.capabilities.portalCloudAuth, isTrue);
      expect(hermes.capabilities.encryptedCredentialVault, isTrue);

      expect(KernelRegistry.isLocalKernelAllowed('hermes'), isFalse);
      expect(
        KernelRegistry.localAdapters.any((a) => a.descriptor.kernelId == 'hermes'),
        isFalse,
      );
      expect(
        KernelRegistry.remoteAdapters.map((a) => a.descriptor.kernelId),
        containsAll(<String>['dsh', 'hermes']),
      );
    });

    test('HermesSchemaNormalizer & HermesProviderCodec normalize schema and models', () {
      const normalizer = HermesSchemaNormalizer();
      final spec = normalizer.normalizeToFieldSpec(<String, dynamic>{
        'tabs': [
          {
            'id': 'general',
            'title': '通用设置',
            'fields': [
              {'key': 'agent.max_turns', 'type': 'integer', 'title': '最大轮次', 'default': 40},
              {'key': 'display.compact', 'type': 'boolean', 'title': '紧凑模式', 'default': false},
            ],
          },
        ],
      });
      expect(spec.properties, isNotEmpty);

      final ops = normalizer.computeMutationOps(
        const <String, dynamic>{
          'agent': {'max_turns': 40},
          'display': {'compact': true},
        },
        const <String, dynamic>{
          'agent': {'max_turns': 80},
        },
      );
      expect(ops, isNotEmpty);
      final putBody = normalizer.buildPutConfigPayload(ops);
      expect(putBody['agent'], isA<Map>());
      expect((putBody['agent'] as Map)['max_turns'], 80);
      expect(putBody['unset'], isA<List>());

      const codec = HermesProviderCodec();
      final catalog = codec.buildModelCatalogPayload(
        optionsRaw: const <String, dynamic>{
          'current': {'provider': 'nous', 'model': 'hermes-4-405b'},
          'providers': [
            {
              'id': 'nous',
              'name': 'Nous Research',
              'configured': true,
              'models': [
                {'id': 'hermes-4-405b', 'name': 'Hermes 4 405B', 'context_length': 131072},
              ],
            },
          ],
        },
        infoRaw: const <String, dynamic>{
          'provider': 'nous',
          'model': 'hermes-4-405b',
          'reasoning_effort': 'high',
        },
      );
      expect(catalog['providers'], isA<List>());
      expect((catalog['providers'] as List), isNotEmpty);
    });
  });

  group('Milestone 3 · End-to-End Offline Loopback Hermes Gateway', () {
    test(
      'Password login -> Vault persistence -> WS (server_requests:true) -> streaming/approval/clarify/sudo/steer/interrupt/Cron/MCP/Models/Schema -> Refresh rotation -> Single-device logout',
      () async {
        final gw = await _LoopbackHermesGateway.start();
        final container = ProviderContainer();
        addTearDown(() async {
          container.dispose();
          await gw.close();
        });

        final ctrl = container.read(appProvider.notifier);

        // 1. Unauthenticated discovery
        final discovery = await ctrl.discoverRemoteKernelHost(
          gw.baseUri.toString(),
          kernelId: 'hermes',
        );
        expect(discovery.reachable, isTrue);
        expect(discovery.version, '0.12.0');
        expect(discovery.supportsPasswordLogin, isTrue);
        expect(discovery.supportsNativePkce, isTrue);
        expect(discovery.browserProviders.map((p) => p.id), contains('nous'));

        // 2. Headless 3-step username/password login + atomic connect
        final outcome = await ctrl.loginRemoteHostWithPassword(
          rawInput: gw.baseUri.toString(),
          kernelId: 'hermes',
          username: 'alice',
          password: 'correct-horse-battery',
          hostName: '生产 Hermes',
          switchOnSuccess: true,
        );
        expect(outcome.connected, isTrue, reason: outcome.diagnosis.message);
        final savedHost = outcome.host!;
        expect(savedHost.kernelId, 'hermes');
        expect(savedHost.authMode, 'password');
        expect(savedHost.authUsername, 'alice');

        // 3. Credentials MUST be strictly in Native Vault and NEVER in SharedPreferences
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(fakeVault[GrassBagController.hostTokenVaultKey(savedHost.id)], 'hermes-at-initial');
        expect(fakeVault[GrassBagController.hostRefreshVaultKey(savedHost.id)], 'hermes-rt-1');
        expect(fakeVault[GrassBagController.hostLoginIdVaultKey(savedHost.id)], 'login-device-001');

        final prefs = await SharedPreferences.getInstance();
        final rawPrefsDump = prefs.getKeys().map((k) => '${prefs.get(k)}').join('\n');
        expect(rawPrefsDump, isNot(contains('hermes-at-initial')));
        expect(rawPrefsDump, isNot(contains('hermes-rt-1')));
        expect(rawPrefsDump, isNot(contains('correct-horse-battery')));

        // 4. Verify WS client.hello requested `server_requests: true` and ticket subprotocol
        expect(gw.receivedClientHelloParams, isNotEmpty);
        final helloCaps = gw.receivedClientHelloParams.last['capabilities'] as Map?;
        expect(helloCaps?['server_requests'], isTrue);
        expect(
          gw.receivedWsSubprotocols.any((h) => h.contains('hermes-gateway-v1')),
          isTrue,
        );

        // 5. Exercise HermesKernelClient APIs directly on the live client
        final live = ctrl.liveClient! as HermesKernelClient;
        final caps = await live.getCapabilities();
        expect(caps.domains['chat']?.ok, isTrue);
        expect(caps.domains['sessions']?.ok, isTrue);
        expect(caps.domains['models']?.ok, isTrue);
        expect(caps.domains['schedules']?.ok, isTrue);
        expect(caps.domains['mcp']?.ok, isTrue);
        expect(caps.domains['terminal']?.ok, isTrue);

        // Sessions + FTS5 + messages
        final sessions = await live.listSessions();
        expect(sessions.map((s) => s.id), contains('s-hermes-1'));
        final searchHits = await live.searchSessions('Hermes');
        expect(searchHits, isNotEmpty);
        final turnsPage = await live.getSessionTurns('s-hermes-1');
        expect(turnsPage.turns, isNotEmpty);

        // Cron, MCP, Models, Config Schema
        final cronJobs = await live.listSchedules();
        expect(cronJobs, isNotEmpty);
        final mcpList = await live.listMcpServers();
        expect(mcpList, isNotEmpty);
        final modelCatalog = await live.getModels();
        expect(modelCatalog['providers'], isNotEmpty);
        final schemaRaw = await live.getSettingsSchema();
        expect(schemaRaw, isNotEmpty);

        // Streaming turn frames (start -> reasoning -> tool -> delta -> complete)
        final frames = <StreamFrame>[];
        final frameSub = live.stream.frames.listen(frames.add);
        addTearDown(frameSub.cancel);

        gw.pushNotification('message.start', {'session_id': 's-hermes-1', 'turn_id': 't1'});
        gw.pushNotification('reasoning.delta', {'session_id': 's-hermes-1', 'delta': '先检查节点状态'});
        gw.pushNotification('tool.start', {
          'session_id': 's-hermes-1',
          'tool_call_id': 'tc-1',
          'name': 'shell',
          'arguments': {'command': 'uname -a'},
        });
        gw.pushNotification('tool.complete', {
          'session_id': 's-hermes-1',
          'tool_call_id': 'tc-1',
          'name': 'shell',
          'output': 'Linux arm64',
        });
        gw.pushNotification('message.delta', {'session_id': 's-hermes-1', 'delta': '集群运行正常。'});
        gw.pushNotification('message.complete', {
          'session_id': 's-hermes-1',
          'turn_id': 't1',
          'content': '集群运行正常。',
        });
        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(frames.length, greaterThanOrEqualTo(4));

        // P0 Reverse Interaction 1: approval -> auto sends `approval.received` + `approval.respond`
        final approvalFuture = gw.sendReverseRequest(
          id: 'rev-approval-1',
          method: 'approval',
          params: {
            'session_id': 's-hermes-1',
            'request_id': 'apr-1',
            'command': 'rm -rf /tmp/build',
            'risk': 'high',
            'reason': '清理临时构建目录',
          },
        );
        await Future<void>.delayed(const Duration(milliseconds: 60));
        expect(
          gw.receivedRpcRequests.any((r) => r['method'] == 'approval.received'),
          isTrue,
          reason: 'Must auto-ACK approval.received to sync gateway timeout',
        );
        final pendingApproval = await live.listPendingInteractions();
        expect(pendingApproval, isNotEmpty);
        await live.respondInteraction(
          pendingApproval.last.id,
          decision: 'allow_once',
          sessionId: 's-hermes-1',
        );
        final approvalResp = await approvalFuture;
        expect(approvalResp['result'], isNotNull);

        // P0 Reverse Interaction 2: clarify -> clarify.respond
        final clarifyFuture = gw.sendReverseRequest(
          id: 'rev-clarify-1',
          method: 'clarify',
          params: {
            'session_id': 's-hermes-1',
            'questions': [
              {
                'id': 'q1',
                'prompt': '选择部署环境',
                'options': ['staging', 'prod'],
              },
            ],
          },
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));
        final pendingClarify = await live.listPendingInteractions();
        expect(pendingClarify, isNotEmpty);
        await live.respondInteraction(
          pendingClarify.last.id,
          answers: const {'q1': 'staging'},
          sessionId: 's-hermes-1',
        );
        final clarifyResp = await clarifyFuture;
        expect(clarifyResp['result'], isNotNull);

        // P0 Reverse Interaction 3: sudo secret input -> request.answer
        final sudoFuture = gw.sendReverseRequest(
          id: 'rev-sudo-1',
          method: 'sudo',
          params: {'session_id': 's-hermes-1', 'prompt': '请输入 sudo 密码'},
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));
        final pendingSudo = await live.listPendingInteractions();
        expect(pendingSudo, isNotEmpty);
        await live.respondInteraction(
          pendingSudo.last.id,
          answers: 's3cr3t-sudo',
          sessionId: 's-hermes-1',
        );
        final sudoResp = await sudoFuture;
        expect(sudoResp['result'], isNotNull);

        // Control Lane: steer + interrupt
        await live.sendMessage('s-hermes-1', text: '请顺便检查磁盘占用', mode: 'steer');
        await live.cancelSession('s-hermes-1');
        expect(gw.receivedRpcRequests.any((r) => r['method'] == 'session.steer'), isTrue);
        expect(gw.receivedRpcRequests.any((r) => r['method'] == 'session.interrupt'), isTrue);

        // 6. Singleflight rotating Refresh Token automatically rotates & persists back to Vault!
        gw.validAccessToken = 'expired-force-401';
        await live.listSessions();
        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(gw.refreshCount, 1);
        expect(
          fakeVault[GrassBagController.hostTokenVaultKey(savedHost.id)],
          'hermes-at-rotated-1',
        );
        expect(
          fakeVault[GrassBagController.hostRefreshVaultKey(savedHost.id)],
          'hermes-rt-2',
        );

        // 7. Single-device logout calls POST /auth/native/logout with login_id and clears Vault
        await ctrl.logoutRemoteKernelHost(savedHost.id);
        expect(gw.logoutCount, 1);
        expect(gw.loggedOutLoginIds, contains('login-device-001'));
        expect(fakeVault[GrassBagController.hostTokenVaultKey(savedHost.id)], isNull);
        expect(fakeVault[GrassBagController.hostRefreshVaultKey(savedHost.id)], isNull);
        expect(fakeVault[GrassBagController.hostLoginIdVaultKey(savedHost.id)], isNull);
        expect(container.read(appProvider).connectionPhase, ConnectionPhase.needsAuth);
      },
    );

    test('RFC 8252 Browser PKCE login completes end-to-end via loopback callback', () async {
      final gw = await _LoopbackHermesGateway.start();
      final container = ProviderContainer();
      addTearDown(() async {
        container.dispose();
        await gw.close();
      });

      final ctrl = container.read(appProvider.notifier);
      Uri? launchedBrowserUrl;

      final outcome = await ctrl.loginRemoteHostWithBrowser(
        rawInput: gw.baseUri.toString(),
        kernelId: 'hermes',
        providerId: 'nous',
        hostName: 'Nous OAuth Hermes',
        switchOnSuccess: true,
        launchExternalBrowserOverride: (Uri authorizeUrl) async {
          launchedBrowserUrl = authorizeUrl;
          // Simulate system browser following redirects from /auth/native/authorize -> 127.0.0.1 callback
          final http = HttpClient();
          try {
            final req = await http.getUrl(authorizeUrl);
            req.followRedirects = true;
            final res = await req.close();
            await res.drain<void>();
          } finally {
            http.close(force: true);
          }
          return true;
        },
      );

      expect(launchedBrowserUrl, isNotNull);
      expect(launchedBrowserUrl!.path, '/auth/native/authorize');
      expect(outcome.connected, isTrue, reason: outcome.diagnosis.message);
      expect(outcome.host!.kernelId, 'hermes');
      expect(outcome.host!.authMode, 'browser');
      expect(fakeVault[GrassBagController.hostTokenVaultKey(outcome.host!.id)], 'hermes-at-initial');
    });
  });

  group('Milestone 3 · Dual-Mode Login & Multi-Host Badge Widget Tests', () {
    testWidgets('RemoteHostConnectCard switches to Hermes, logs in with password, and triggers browser login', (tester) async {
      final prevHttpOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = prevHttpOverrides);

      final gw = await tester.runAsync(_LoopbackHermesGateway.start);
      addTearDown(() => tester.runAsync(() => gw!.close()));

      ManagedHost? connectedHost;
      Uri? browserTriggeredUrl;

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme(),
            home: Scaffold(
              body: SingleChildScrollView(
                padding: const EdgeInsets.all(16),
                child: RemoteHostConnectCard(
                  autoScanLan: false,
                  connectImmediately: false,
                  onConnectedHost: (h) => connectedHost = h,
                  launchExternalBrowserOverride: (Uri url) async {
                    browserTriggeredUrl = url;
                    final http = HttpClient();
                    try {
                      final req = await http.getUrl(url);
                      req.followRedirects = true;
                      final res = await req.close();
                      await res.drain<void>();
                    } finally {
                      http.close(force: true);
                    }
                    return true;
                  },
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Switch kernel segmented control from DSH -> Hermes
      expect(find.byKey(const ValueKey('pair-kernel-segmented')), findsOneWidget);
      await tester.tap(find.text('Hermes'));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('dual-login-addr-input')), findsOneWidget);
      expect(find.byKey(const ValueKey('dual-login-username-input')), findsOneWidget);
      expect(find.byKey(const ValueKey('dual-login-password-input')), findsOneWidget);
      expect(find.byKey(const ValueKey('dual-login-browser-btn')), findsOneWidget);

      // Enter loopback mock Hermes address + credentials and submit password login
      await tester.enterText(find.byKey(const ValueKey('dual-login-addr-input')), gw!.baseUri.toString());
      await tester.enterText(find.byKey(const ValueKey('dual-login-username-input')), 'alice');
      await tester.enterText(find.byKey(const ValueKey('dual-login-password-input')), 'correct-horse-battery');
      await tester.pump();

      Future<void> waitForReadyCard() async {
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
          await tester.pump(const Duration(milliseconds: 50));
          if (find.text('打开会话').evaluate().isNotEmpty) break;
        }
      }

      await tester.ensureVisible(find.byKey(const ValueKey('dual-login-password-submit-btn')));
      await tester.tap(find.byKey(const ValueKey('dual-login-password-submit-btn')));
      await tester.pump();
      await waitForReadyCard();

      expect(
        find.text('打开会话'),
        findsOneWidget,
        reason: 'Visible texts: ${tester.widgetList<Text>(find.byType(Text)).map((w) => w.data).whereType<String>().toList()}',
      );
      await tester.tap(find.text('打开会话'));
      await tester.pump(const Duration(milliseconds: 100));
      expect(connectedHost?.kernelId, 'hermes');

      // Also verify browser PKCE button flow on a fresh card initialized directly on Hermes
      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey('browser-login-scope'),
          child: MaterialApp(
            theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark).toMaterialTheme(),
            home: Scaffold(
              body: SingleChildScrollView(
                padding: const EdgeInsets.all(16),
                child: RemoteHostConnectCard(
                  key: const ValueKey('browser-login-card'),
                  autoScanLan: false,
                  connectImmediately: false,
                  initialKernelId: 'hermes',
                  initialInput: gw.baseUri.toString(),
                  launchExternalBrowserOverride: (Uri url) async {
                    browserTriggeredUrl = url;
                    final http = HttpClient();
                    try {
                      final req = await http.getUrl(url);
                      req.followRedirects = true;
                      final res = await req.close();
                      await res.drain<void>();
                    } finally {
                      http.close(force: true);
                    }
                    return true;
                  },
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 200));

      await tester.ensureVisible(find.byKey(const ValueKey('dual-login-browser-btn')));
      await tester.tap(find.byKey(const ValueKey('dual-login-browser-btn')));
      await tester.pump();
      await waitForReadyCard();

      expect(browserTriggeredUrl, isNotNull);
      expect(
        find.text('打开会话'),
        findsOneWidget,
        reason: 'Visible texts: ${tester.widgetList<Text>(find.byType(Text)).map((w) => w.data).whereType<String>().toList()}',
      );
      // Dispose widget tree cleanly and flush WS close + HTTP keep-alive pool timers
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
      await tester.pump(const Duration(seconds: 20));
      await tester.pump(const Duration(seconds: 20));
    });

    testWidgets('HomeDefaultHostPickerSheetBody renders Hermes kernel badge only for non-default kernel hosts', (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      final ctrl = container.read(appProvider.notifier);
      final dshHost = ctrl.addRemoteHost(
        'http://192.168.1.50:3080',
        name: '办公室 Mac',
        kernelId: 'dsh',
        autoProbe: false,
        silent: true,
      )!;
      final hermesHost = ctrl.addRemoteHost(
        'https://hermes.example.com',
        name: '云端 Hermes 节点',
        kernelId: 'hermes',
        autoProbe: false,
        silent: true,
      )!;

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme(),
            home: const Scaffold(
              body: SingleChildScrollView(
                padding: EdgeInsets.all(16),
                child: HomeDefaultHostPickerSheetBody(),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(ValueKey('home-default-kernel-badge-${hermesHost.id}')), findsOneWidget);
      expect(find.byKey(ValueKey('home-default-kernel-badge-${dshHost.id}')), findsNothing);
      expect(find.byType(GrassBagKernelBadge), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 2));
    });
  });
}
