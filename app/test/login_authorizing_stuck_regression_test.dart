import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/kernel/hermes/hermes_kernel_adapter.dart';
import 'package:grassbag/kernel/hermes/hermes_kernel_client.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/remote_host_connect_card.dart';
import 'package:hermes_client/hermes_client.dart' show computePkceS256Challenge;
import 'package:shared_preferences/shared_preferences.dart';

/// Strict offline mock reproducing real `NousResearch/hermes-agent` wire rules:
/// 1. WS `gateway.ready` & session events wrapped in `{"method": "event", "params": {"type": ..., "payload": ...}}`
/// 2. Strict Pydantic `client.hello` refusing `skin_etag` or `client.platform` with RPC code 4000
/// 3. `GET /api/sessions` strictly requiring `archived` in `exclude | only | include` (400 on `false`/`true`)
/// 4. `GET /api/profiles/sessions/sidebar` returning Map `{recents: {sessions: [...]}}` with float epoch timestamps
/// 5. `POST /api/auth/ws-ticket` returning `{"ticket": ..., "ttl_seconds": 30}`
/// 6. `session.create` validating `source == 'gui'` and `POST /api/model/set` validating `scope == 'main'`
/// 7. Nous Portal `/api/agents` returning `dashboardUrl` & `dashboardGatewayState`
class _StrictRealHermesServer {
  _StrictRealHermesServer._(this._server);

  final HttpServer _server;
  Uri get baseUri => Uri.parse('http://127.0.0.1:${_server.port}');

  String accessToken = 'real-hermes-at-1';
  String refreshToken = 'real-hermes-rt-1';
  bool rejectSubprotocolWs = false;
  bool simulateSlowModelOptions = false;
  final Set<String> _activeTickets = <String>{};
  final Map<String, ({String challenge, String redirectUri, String state})>
      _pkce = {};
  final Map<String, ({String challenge, String user})> _codes = {};
  final List<WebSocket> _sockets = <WebSocket>[];
  final List<Map<String, dynamic>> receivedModelSetBodies = [];
  final List<Map<String, dynamic>> receivedSessionCreateParams = [];

  static Future<_StrictRealHermesServer> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final mock = _StrictRealHermesServer._(server);
    server.listen(mock._handle);
    return mock;
  }

  Future<void> close() async {
    for (final ws in List<WebSocket>.from(_sockets)) {
      try {
        await ws.close(1000, 'shutdown');
      } catch (_) {}
    }
    _sockets.clear();
    await _server.close(force: true);
  }

  Future<void> _handle(HttpRequest req) async {
    final path = req.uri.path;
    final method = req.method.toUpperCase();

    if (WebSocketTransformer.isUpgradeRequest(req)) {
      await _handleWs(req);
      return;
    }

    if (method == 'GET' && path == '/api/health') {
      return _json(req, 200, {
        'ok': true,
        'version': '0.24.0',
        'auth_required': true,
      });
    }
    if (method == 'GET' && path == '/api/status') {
      return _json(req, 200, {
        'version': '0.24.0',
        'install_id': 'real-hermes-install-99',
        'gateway_running': true,
        'gateway_state': 'running',
        'auth_required': true,
        'auth_flows': ['native_pkce', 'cookie'],
        'auth_providers': [
          {'name': 'basic', 'display_name': 'Password', 'supports_password': true},
          {'name': 'nous', 'display_name': 'Nous Portal', 'supports_password': false},
        ],
      });
    }
    if (method == 'GET' && path == '/api/auth/providers') {
      return _json(req, 200, {
        'providers': [
          {'name': 'basic', 'display_name': 'Password', 'supports_password': true},
          {'name': 'nous', 'display_name': 'Nous Portal', 'supports_password': false},
        ],
      });
    }

    // RFC 8252 Native PKCE authorize
    if (method == 'GET' && path == '/auth/native/authorize') {
      final challenge = req.uri.queryParameters['code_challenge'] ?? '';
      final redirectUri = req.uri.queryParameters['redirect_uri'] ?? '';
      final state = req.uri.queryParameters['state'] ?? '';
      final provider = req.uri.queryParameters['provider'] ?? 'basic';
      if (provider == 'nous') {
        final code = 'browser-code-${_codes.length + 1}';
        _codes[code] = (challenge: challenge, user: 'portal-user');
        final target = Uri.parse(redirectUri).replace(
          queryParameters: {'code': code, 'state': state},
        );
        req.response.statusCode = 302;
        req.response.headers.set(HttpHeaders.locationHeader, target.toString());
        await req.response.close();
        return;
      }
      final sid = 'pkce-${_pkce.length + 1}';
      _pkce[sid] = (challenge: challenge, redirectUri: redirectUri, state: state);
      req.response.statusCode = 302;
      req.response.headers.add(
        HttpHeaders.setCookieHeader,
        'hermes_native_pkce=$sid; Path=/; HttpOnly',
      );
      req.response.headers.set(HttpHeaders.locationHeader, '/login');
      await req.response.close();
      return;
    }

    if (method == 'POST' && path == '/auth/password-login') {
      final body = await _readJson(req);
      if (body['username'] != 'owner' || body['password'] != 'good-pass') {
        return _json(req, 401, {'ok': false, 'detail': 'Invalid credentials'});
      }
      final cookie = req.headers.value(HttpHeaders.cookieHeader) ?? '';
      final m = RegExp(r'hermes_native_pkce=([^;\s]+)').firstMatch(cookie);
      final rec = m != null ? _pkce[m.group(1)!] : null;
      if (rec == null) {
        return _json(req, 400, {'ok': false, 'detail': 'Missing PKCE cookie'});
      }
      final code = 'pw-code-${_codes.length + 1}';
      _codes[code] = (challenge: rec.challenge, user: 'owner');
      final next = Uri.parse(rec.redirectUri).replace(
        queryParameters: {'code': code, 'state': rec.state},
      );
      return _json(req, 200, {'ok': true, 'next': next.toString()});
    }

    if (method == 'POST' && path == '/auth/native/token') {
      final body = await _readJson(req);
      final code = body['code']?.toString() ?? '';
      final verifier = body['code_verifier']?.toString() ?? '';
      final rec = _codes.remove(code);
      if (rec == null || computePkceS256Challenge(verifier) != rec.challenge) {
        return _json(req, 400, {'detail': 'Invalid PKCE verifier'});
      }
      req.response.headers.set('X-Hermes-Login-Id', 'login-strict-1');
      return _json(req, 200, {
        'access_token': accessToken,
        'refresh_token': refreshToken,
        'token_type': 'Bearer',
        'expires_at': DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600,
        'provider': rec.user == 'portal-user' ? 'nous' : 'basic',
        'user_id': rec.user,
      });
    }

    // Nous Portal endpoints (for cloud discovery test)
    if (method == 'POST' && path == '/api/oauth/token') {
      final body = await _readJson(req);
      final grant = body['grant_type']?.toString() ?? '';
      if (grant == 'authorization_code') {
        return _json(req, 200, {
          'access_token': 'portal-at-1',
          'refresh_token': 'portal-rt-1',
          'expires_in': 3600,
        });
      }
      return _json(req, 200, {
        'access_token': accessToken,
        'expires_in': 1800,
      });
    }
    if (method == 'GET' && path == '/api/agents') {
      return _json(req, 200, {
        'agents': [
          {
            'id': 'cloud-agent-1',
            'name': 'My Real Cloud Hermes',
            'status': 'running',
            'dashboardUrl': baseUri.toString(),
            'dashboardGatewayState': 'ready',
          },
        ],
        'org': {'id': 'org-1', 'name': 'Personal', 'isPersonal': true},
      });
    }

    // Protected routes
    if (!_isAuthorized(req)) {
      return _json(req, 401, {'detail': 'Unauthorized'});
    }

    if (method == 'GET' && path == '/api/auth/me') {
      return _json(req, 200, {
        'user_id': 'owner',
        'display_name': 'Owner',
        'provider': 'basic',
      });
    }
    if (method == 'GET' && path == '/api/host/identity') {
      // Exact real `status.py:175-192` shape (no hostname/install_id!)
      return _json(req, 200, {
        'ok': true,
        'protocolVersion': 1,
        'pid': 12345,
        'role': 'dashboard',
        'servesSpa': true,
      });
    }
    if (method == 'POST' && path == '/api/auth/ws-ticket') {
      final t = 'tkt-${_activeTickets.length + 1}';
      _activeTickets.add(t);
      return _json(req, 200, {'ticket': t, 'ttl_seconds': 30});
    }
    if (method == 'GET' && path == '/api/profiles/sessions/sidebar') {
      // Exact real `profiles.py:973-978` Map shape with float epoch seconds!
      return _json(req, 200, {
        'recents': {
          'sessions': [
            {
              'id': 'real-sess-1',
              'title': 'Real Hermes Chat',
              'model': 'claude-sonnet-4',
              'started_at': 1744000000.5,
              'last_active': 1744001234.75,
              'message_count': 2,
              'is_active': false,
            },
          ],
          'has_more': false,
        },
        'cron': {'sessions': []},
        'messaging': {'sessions': []},
      });
    }
    if (method == 'GET' && path == '/api/sessions') {
      final archived = req.uri.queryParameters['archived'];
      if (archived != null &&
          archived != 'exclude' &&
          archived != 'only' &&
          archived != 'include') {
        return _json(req, 400, {
          'detail': 'archived must be one of: exclude, only, include',
        });
      }
      return _json(req, 200, {
        'sessions': [
          {
            'id': 'real-sess-1',
            'title': 'Real Hermes Chat',
            'started_at': 1744000000.5,
            'last_active': 1744001234.75,
            'message_count': 2,
          },
        ],
      });
    }
    if (method == 'GET' && path == '/api/model/options') {
      if (simulateSlowModelOptions) {
        await Future<void>.delayed(const Duration(seconds: 20));
      }
      return _json(req, 200, {'providers': []});
    }
    if (method == 'POST' && path == '/api/model/set') {
      final body = await _readJson(req);
      receivedModelSetBodies.add(body);
      final scope = body['scope']?.toString() ?? '';
      if (scope != 'main' && scope != 'auxiliary') {
        return _json(req, 422, {'detail': 'scope is required'});
      }
      return _json(req, 200, {'ok': true});
    }

    return _json(req, 200, {'ok': true});
  }

  Future<void> _handleWs(HttpRequest req) async {
    final proto = req.headers.value('sec-websocket-protocol') ?? '';
    String? ticket;
    var usedSubprotocol = false;
    for (final p in proto.split(',')) {
      final clean = p.trim();
      if (clean.startsWith('hermes-gateway-ticket.')) {
        ticket = clean.substring('hermes-gateway-ticket.'.length);
        usedSubprotocol = true;
      }
    }
    ticket ??= req.uri.queryParameters['ticket'];
    if (rejectSubprotocolWs && usedSubprotocol) {
      req.response.statusCode = 400;
      await req.response.close();
      return;
    }
    if (ticket == null || !_activeTickets.remove(ticket)) {
      req.response.statusCode = 401;
      await req.response.close();
      return;
    }

    final ws = await WebSocketTransformer.upgrade(
      req,
      protocolSelector: (p) =>
          p.contains('hermes-gateway-v1') ? 'hermes-gateway-v1' : null,
    );
    _sockets.add(ws);

    // Real Hermes `tui_gateway/ws.py:1184` wrapped `method: "event"` envelope!
    ws.add(jsonEncode({
      'jsonrpc': '2.0',
      'method': 'event',
      'params': {
        'type': 'gateway.ready',
        'payload': {
          'skin': {'name': 'default'},
          'skin_etag': 'real-skin-1',
          'change_events': true,
          'replay_epoch': 'real-epoch-1',
          'heartbeat': true,
          'session_authority': true,
          'resumed_handshake': true,
          'replay_paging': true,
        },
      },
    }));

    ws.listen((dynamic raw) {
      if (raw is! String) return;
      final msg = jsonDecode(raw) as Map<String, dynamic>;
      final id = msg['id'];
      final method = msg['method']?.toString() ?? '';
      final params = (msg['params'] is Map)
          ? Map<String, dynamic>.from(msg['params'] as Map)
          : <String, dynamic>{};

      if (method == 'client.hello') {
        final caps = (params['capabilities'] is Map)
            ? Map<String, dynamic>.from(params['capabilities'] as Map)
            : <String, dynamic>{};
        final clientInfo = (caps['client'] is Map)
            ? Map<String, dynamic>.from(caps['client'] as Map)
            : <String, dynamic>{};
        if (params.containsKey('skin_etag') || clientInfo.containsKey('platform')) {
          if (ws.readyState == WebSocket.open) {
            ws.add(jsonEncode({
              'jsonrpc': '2.0',
              'id': id,
              'error': {'code': 4000, 'message': 'Forbidden extra key'},
            }));
          }
          return;
        }
        if (ws.readyState == WebSocket.open) {
          ws.add(jsonEncode({
            'jsonrpc': '2.0',
            'id': id,
            'result': {
              'capabilities_result': {'server_requests': ['approval', 'clarify']},
              'skin_etag': 'real-skin-1',
              'per_session_replay': [],
              'open_requests': [],
            },
          }));
        }
        return;
      }
      if (method == 'gateway.ping') {
        if (ws.readyState == WebSocket.open) {
          ws.add(jsonEncode({
            'jsonrpc': '2.0',
            'id': id,
            'result': {'ok': true},
          }));
        }
        return;
      }
      if (method == 'session.create') {
        receivedSessionCreateParams.add(params);
        final source = params['source']?.toString() ?? '';
        if (!const {'cli', 'tui', 'gui', 'acp', 'tool', 'oneshot'}.contains(source) ||
            params.containsKey('reasoning_effort') ||
            params.containsKey('close_on_disconnect')) {
          if (ws.readyState == WebSocket.open) {
            ws.add(jsonEncode({
              'jsonrpc': '2.0',
              'id': id,
              'error': {'code': 4000, 'message': 'Invalid canonical session.create params'},
            }));
          }
          return;
        }
        if (ws.readyState == WebSocket.open) {
          ws.add(jsonEncode({
            'jsonrpc': '2.0',
            'id': id,
            'result': {
              'session_id': 'created-real-sess-1',
              'stored_session_id': 'created-real-sess-1',
              'messages': [],
              'message_count': 0,
            },
          }));
        }
        return;
      }
      if (ws.readyState == WebSocket.open) {
        try {
          ws.add(jsonEncode({
            'jsonrpc': '2.0',
            'id': id,
            'result': {'ok': true},
          }));
        } catch (_) {}
      }
    }, onDone: () => _sockets.remove(ws));
  }

  bool _isAuthorized(HttpRequest req) {
    final auth = req.headers.value(HttpHeaders.authorizationHeader) ?? '';
    return auth == 'Bearer $accessToken';
  }

  Future<Map<String, dynamic>> _readJson(HttpRequest req) async {
    final raw = await utf8.decoder.bind(req).join();
    if (raw.trim().isEmpty) return const <String, dynamic>{};
    final decoded = jsonDecode(raw);
    return decoded is Map ? Map<String, dynamic>.from(decoded) : const <String, dynamic>{};
  }

  Future<void> _json(HttpRequest req, int status, Object body) async {
    req.response.statusCode = status;
    req.response.headers.contentType = ContentType.json;
    req.response.write(jsonEncode(body));
    await req.response.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const secureStorageChannel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  final Map<String, String> fakeVault = <String, String>{};

  setUpAll(() {
    KernelRegistry.register(HermesKernelAdapter.instance);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorageChannel, (MethodCall call) async {
      final args = (call.arguments is Map)
          ? Map<Object?, Object?>.from(call.arguments as Map)
          : const <Object?, Object?>{};
      final key = args['key']?.toString() ?? '';
      switch (call.method) {
        case 'read':
          return fakeVault[key];
        case 'write':
          fakeVault[key] = args['value']?.toString() ?? '';
          return null;
        case 'delete':
          fakeVault.remove(key);
          return null;
        case 'deleteAll':
          fakeVault.clear();
          return null;
        case 'readAll':
          return Map<String, String>.from(fakeVault);
        default:
          return null;
      }
    });
  });

  setUp(() async {
    HttpOverrides.global = null;
    fakeVault.clear();
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('Item #360 P0 Regression: Login Stuck on Authorizing & Real Hermes Compatibility', () {
    test('password login advances authorizing -> openingSession -> ready cleanly against strict real Hermes wire', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final server = await _StrictRealHermesServer.start();
      final container = ProviderContainer();
      try {
        final notifier = container.read(appProvider.notifier);
        final stages = <PairingStage>[];

        final outcome = await notifier.loginRemoteHostWithPassword(
          rawInput: server.baseUri.toString(),
          kernelId: 'hermes',
          username: 'owner',
          password: 'good-pass',
          switchOnSuccess: true,
          onStageChanged: (s, {computerName}) => stages.add(s),
        );

        expect(outcome.connected, isTrue, reason: outcome.diagnosis.message);
        expect(stages, contains(PairingStage.authorizing));
        expect(stages, contains(PairingStage.openingSession));
        expect(stages.last, PairingStage.ready);
        expect(outcome.sessionCount, 1);

        // Verify real Hermes createSession (`source: 'gui'`, `reasoning`) & selectModel (`scope: 'main'`)!
        final directClient = HermesKernelClient(
          KernelClientConfig(
            endpoint: HostEndpoint.http(
              baseUri: server.baseUri,
              token: server.accessToken,
            ),
            autoReconnect: false,
            authMode: 'password',
          ),
        );
        try {
          await directClient.stream.connect();
          final created = await directClient.createSession(
            title: 'Smoke',
            reasoningEffort: 'high',
            ephemeral: true,
          );
          expect(created.id, 'created-real-sess-1');
          expect(server.receivedSessionCreateParams.single['source'], 'gui');
          expect(server.receivedSessionCreateParams.single['reasoning'], 'high');
          expect(
            server.receivedSessionCreateParams.single.containsKey('close_on_disconnect'),
            isFalse,
          );

          await directClient.selectModel(created.id, {
            'provider': 'anthropic',
            'model': 'claude-sonnet-4',
          });
          expect(server.receivedModelSetBodies.single['scope'], 'main');
          expect(server.receivedModelSetBodies.single['provider'], 'anthropic');
        } finally {
          await directClient.dispose();
        }
      } finally {
        container.dispose();
        await server.close();
      }
    });

    test('wrong password exits authorizing -> failed immediately without hanging', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final server = await _StrictRealHermesServer.start();
      final container = ProviderContainer();
      try {
        final notifier = container.read(appProvider.notifier);
        final stages = <PairingStage>[];

        final outcome = await notifier.loginRemoteHostWithPassword(
          rawInput: server.baseUri.toString(),
          kernelId: 'hermes',
          username: 'owner',
          password: 'wrong-password',
          onStageChanged: (s, {computerName}) => stages.add(s),
        );

        expect(outcome.connected, isFalse);
        expect(stages.first, PairingStage.authorizing);
        expect(stages.last, PairingStage.failed);
        expect(outcome.diagnosis.message, contains('用户名、密码或令牌不正确'));
      } finally {
        container.dispose();
        await server.close();
      }
    });

    test('browser PKCE login succeeds end-to-end (including subprotocol -> queryTicket fallback) and supports in-app WebView mode', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final server = await _StrictRealHermesServer.start();
      server.rejectSubprotocolWs = true;
      final container = ProviderContainer();
      try {
        final notifier = container.read(appProvider.notifier);

        // 1. Standard loopback browser PKCE flow
        final loopbackOutcome = await notifier.loginRemoteHostWithBrowser(
          rawInput: server.baseUri.toString(),
          kernelId: 'hermes',
          providerId: 'nous',
          switchOnSuccess: false,
          launchExternalBrowserOverride: (Uri authUrl) async {
            final http = HttpClient();
            try {
              final req = await http.getUrl(authUrl);
              req.followRedirects = true;
              final res = await req.close();
              await res.drain<void>();
            } finally {
              http.close(force: true);
            }
            return true;
          },
        );
        expect(loopbackOutcome.connected, isTrue, reason: loopbackOutcome.diagnosis.message);

        // 2. In-App WebView PKCE flow (zero loopback socket!)
        final inAppOutcome = await notifier.loginRemoteHostWithBrowser(
          rawInput: server.baseUri.toString(),
          kernelId: 'hermes',
          providerId: 'nous',
          switchOnSuccess: false,
          runInAppBrowser: (Uri authorizeUri, String redirectPrefix) async {
            final http = HttpClient();
            try {
              final req = await http.getUrl(authorizeUri);
              req.followRedirects = false;
              final res = await req.close();
              final loc = res.headers.value(HttpHeaders.locationHeader);
              await res.drain<void>();
              expect(loc, isNotNull);
              expect(loc!.startsWith(redirectPrefix), isTrue);
              return Uri.parse(loc);
            } finally {
              http.close(force: true);
            }
          },
        );
        expect(inAppOutcome.connected, isTrue, reason: inAppOutcome.diagnosis.message);
      } finally {
        container.dispose();
        await server.close();
      }
    });

    test('cloud discovery parses real Nous Portal dashboardUrl & supports immediate cancellation', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final server = await _StrictRealHermesServer.start();
      final container = ProviderContainer();
      try {
        final notifier = container.read(appProvider.notifier);

        // 1. In-app PKCE cloud discovery parses real `dashboardUrl`
        final res = await notifier.discoverCloudKernelInstances(
          kernelId: 'hermes',
          portalBaseUrl: server.baseUri.toString(),
          runInAppBrowser: (Uri authorizeUri, String redirectPrefix) async {
            expect(authorizeUri.query, contains('agents%3Aread%20agents%3Aconnect'));
            final state = authorizeUri.queryParameters['state']!;
            return Uri.parse(redirectPrefix).replace(
              queryParameters: {'code': 'portal-code-1', 'state': state},
            );
          },
        );
        expect(res.instances, hasLength(1));
        expect(res.instances.single.name, 'My Real Cloud Hermes');
        expect(res.instances.single.url, server.baseUri.toString());
        expect(res.instances.single.status, 'ready');

        // 2. Cancel signal aborts pending browser cloud discovery immediately
        final cancel = Completer<void>();
        final pending = notifier.discoverCloudKernelInstances(
          kernelId: 'hermes',
          portalBaseUrl: server.baseUri.toString(),
          cancelSignal: cancel.future,
          launchExternalBrowserOverride: (_) async {
            cancel.complete();
            return true;
          },
        );
        await expectLater(
          pending,
          throwsA(predicate((e) => e.toString().contains('login_cancelled'))),
        );
      } finally {
        container.dispose();
        await server.close();
      }
    });

    testWidgets(
      'RemoteHostConnectCard cancel button IMMEDIATELY aborts pending browser login and exits authorizing stage',
      variant: TargetPlatformVariant.only(TargetPlatform.macOS),
      (tester) async {
      _StrictRealHermesServer? server;
      await tester.runAsync(() async {
        server = await _StrictRealHermesServer.start();
      });
      addTearDown(() async {
        await server?.close();
      });

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark)
                .toMaterialTheme(),
            home: Scaffold(
              body: SingleChildScrollView(
                padding: const EdgeInsets.all(16),
                child: RemoteHostConnectCard(
                  initialKernelId: 'hermes',
                  initialInput: server!.baseUri.toString(),
                  autoScanLan: false,
                  // Never delivers loopback callback — simulates frozen/abandoned system browser
                  launchExternalBrowserOverride: (_) async => true,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Tap "打开系统浏览器登录"
      final browserBtn = find.byKey(const ValueKey('dual-login-browser-btn'));
      expect(browserBtn, findsOneWidget);
      await tester.ensureVisible(browserBtn);
      await tester.tap(browserBtn);
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();

      // Progress card should be visible in authorizing stage with Cancel button
      expect(find.byKey(const ValueKey('pair-progress-card')), findsOneWidget);
      expect(find.byKey(const ValueKey('pair-cancel-btn')), findsOneWidget);

      // Tap Cancel — must IMMEDIATELY exit authorizing stage and return to idle!
      await tester.tap(find.byKey(const ValueKey('pair-cancel-btn')));
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pump();

      expect(find.byKey(const ValueKey('pair-progress-card')), findsNothing);
      expect(find.byKey(const ValueKey('dual-login-browser-btn')), findsOneWidget);
    });
  });
}
