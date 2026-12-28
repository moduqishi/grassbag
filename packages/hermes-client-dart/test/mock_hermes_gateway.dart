import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:hermes_client/hermes_client.dart';

/// 100% offline in-process mock Hermes Gateway + Nous Portal server for E2E testing.
class MockHermesGateway {
  MockHermesGateway._(this._server);

  final HttpServer _server;

  Uri get baseUri => Uri.parse('http://127.0.0.1:${_server.port}');
  HermesEndpoint get endpoint => HermesEndpoint(baseUri: baseUri);

  // Configurable behavior switches
  bool authRequired = true;
  bool nativePkceSupported = true;
  bool gatewayRunning = true;
  bool simulateMissingPublicUrl = false;
  bool simulateHtmlProxyInterception = false;
  bool simulatePasswordRateLimit = false;
  bool resumedHandshake = true;
  bool useCanonicalEventEnvelope = true;
  bool rejectSubprotocolTicket = false;
  bool rejectClientHelloWithMethodNotFound = false;
  int? forceRefreshStatusCode;
  Duration refreshDelay = Duration.zero;
  String replayEpoch = 'epoch-1';

  // Active credential state
  String validAccessToken = 'at-initial';
  String validRefreshToken = 'rt-1';
  String validSessionToken = 'sess-tok-secret';
  String validLegacyCookie = 'hermes_session=legacy-cookie-val';
  int refreshCount = 0;
  int logoutCount = 0;
  int wsUpgradeCount = 0;
  int sessionsGetCount = 0;
  int messagesGetCount = 0;
  int notModifiedCount = 0;

  // Recorded observations for assertions
  final List<Map<String, dynamic>> recordedRequests = [];
  final List<String> mintedTickets = [];
  final Set<String> activeTickets = {};
  final Map<String, String> ticketScopes = {};
  final Set<String> usedTickets = {};
  final Set<String> spentRefreshTokens = {};
  final Map<String, ({String challenge, String redirectUri, String state, String provider})>
      _pkceSessions = {};
  final Map<String, ({String challenge, String provider, String username})>
      _authCodes = {};
  final Map<String, String> _displayTickets = {};
  final List<String> loggedOutLoginIds = [];

  // Active main WS sockets & RPC recordings
  final List<WebSocket> activeGatewaySockets = [];
  final List<Map<String, dynamic>> receivedClientHelloParams = [];
  final List<Map<String, dynamic>> receivedRpcRequests = [];
  final Map<Object, Completer<Map<String, dynamic>>> _reverseRequestResponses = {};

  // Configurable next `client.hello` replay payload
  List<Map<String, dynamic>> nextPerSessionReplay = const [];
  List<Map<String, dynamic>> nextOpenRequests = const [];

  // ETag state
  String sessionsEtag = '"sessions-v1"';
  String messagesEtag = '"messages-v1"';
  String sidebarEtag = '"sidebar-v1"';

  static Future<MockHermesGateway> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final mock = MockHermesGateway._(server);
    server.listen(mock._handleRequest);
    return mock;
  }

  Future<void> close() async {
    for (final ws in List<WebSocket>.from(activeGatewaySockets)) {
      try {
        await ws.close(1000, 'server_shutdown');
      } catch (_) {}
    }
    activeGatewaySockets.clear();
    await _server.close(force: true);
  }

  /// Sends a Server -> Client JSON-RPC reverse request over the latest active WS
  /// and resolves with the raw JSON-RPC response frame returned by the client.
  Future<Map<String, dynamic>> sendServerReverseRequest({
    required Object id,
    required String method,
    Map<String, dynamic> params = const <String, dynamic>{},
  }) async {
    final ws = activeGatewaySockets.last;
    final completer = Completer<Map<String, dynamic>>();
    _reverseRequestResponses[id] = completer;
    ws.add(jsonEncode(<String, dynamic>{
      'jsonrpc': '2.0',
      'id': id,
      'method': method,
      'params': params,
    }));
    return completer.future.timeout(const Duration(seconds: 5));
  }

  /// Pushes a Server -> Client JSON-RPC notification over the latest active WS.
  void pushNotification(
    String method, [
    Map<String, dynamic> params = const <String, dynamic>{},
  ]) {
    final ws = activeGatewaySockets.last;
    ws.add(jsonEncode(<String, dynamic>{
      'jsonrpc': '2.0',
      'method': method,
      'params': params,
    }));
  }

  /// Closes the latest active main WS with the given [code] and [reason].
  Future<void> closeLatestGatewaySocket(int code, [String reason = 'closed']) async {
    if (activeGatewaySockets.isEmpty) return;
    final ws = activeGatewaySockets.last;
    await ws.close(code, reason);
  }

  Future<void> _handleRequest(HttpRequest req) async {
    final path = req.uri.path;
    final method = req.method.toUpperCase();
    final headersMap = <String, String>{};
    req.headers.forEach((name, values) {
      headersMap[name.toLowerCase()] = values.join(', ');
    });
    recordedRequests.add(<String, dynamic>{
      'method': method,
      'path': path,
      'query': Map<String, String>.from(req.uri.queryParameters),
      'headers': headersMap,
    });

    if (WebSocketTransformer.isUpgradeRequest(req)) {
      await _handleWebSocketUpgrade(req);
      return;
    }

    if (simulateHtmlProxyInterception && path == '/api/health') {
      req.response
        ..statusCode = 200
        ..headers.contentType = ContentType.html
        ..write('<!doctype html><html><body>Login Portal</body></html>');
      await req.response.close();
      return;
    }

    // --- Unauthenticated Discovery ---
    if (method == 'GET' && path == '/api/health') {
      return _json(req, 200, <String, dynamic>{
        'ok': true,
        'version': '0.9.2',
        'displayVersion': '0.9.2-hermes',
        'commit': '21bd16a3748a',
        'auth_required': authRequired,
      });
    }
    if (method == 'GET' && path == '/api/status') {
      return _json(req, 200, <String, dynamic>{
        'version': '0.9.2',
        'release_date': '2026-04-01',
        'gateway_running': gatewayRunning,
        'gateway_state': gatewayRunning ? 'running' : 'stopped',
        'overall': gatewayRunning ? 'healthy' : 'degraded',
        'auth_required': authRequired,
        'auth_flows': nativePkceSupported ? ['native_pkce', 'cookie'] : ['cookie'],
        'auth_providers': [
          {
            'name': 'basic',
            'display_name': 'Password',
            'supports_password': true,
          },
          {
            'name': 'nous',
            'display_name': 'Nous Research',
            'supports_password': false,
          },
        ],
      });
    }
    if (method == 'GET' && path == '/api/auth/providers') {
      return _json(req, 200, <String, dynamic>{
        'providers': [
          {
            'name': 'basic',
            'display_name': 'Password',
            'supports_password': true,
          },
          {
            'name': 'nous',
            'display_name': 'Nous Research',
            'supports_password': false,
          },
        ],
      });
    }

    // --- Auth Routes ---
    if (method == 'GET' && path == '/auth/native/authorize') {
      if (!nativePkceSupported) {
        return _json(req, 404, {'detail': 'Not Found'});
      }
      final challenge = req.uri.queryParameters['code_challenge'] ?? '';
      final redirectUri = req.uri.queryParameters['redirect_uri'] ?? '';
      final state = req.uri.queryParameters['state'] ?? '';
      final provider = req.uri.queryParameters['provider'] ?? 'basic';
      final sid = 'pkce_${_pkceSessions.length + 1}';
      _pkceSessions[sid] = (
        challenge: challenge,
        redirectUri: redirectUri,
        state: state,
        provider: provider,
      );
      req.response.statusCode = 302;
      req.response.headers.add(
        HttpHeaders.setCookieHeader,
        'hermes_native_pkce=$sid; Path=/; HttpOnly',
      );
      req.response.headers.add(
        HttpHeaders.setCookieHeader,
        'hermes_csrf=csrf-ok; Path=/',
      );
      req.response.headers.set(
        HttpHeaders.locationHeader,
        simulateMissingPublicUrl ? 'http://127.0.0.1:9120/login' : '/login',
      );
      await req.response.close();
      return;
    }

    if (method == 'POST' && path == '/auth/password-login') {
      if (simulatePasswordRateLimit) {
        req.response.statusCode = 429;
        req.response.headers.set('Retry-After', '30');
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({'detail': 'Too many attempts'}));
        await req.response.close();
        return;
      }
      final body = await _readJsonBody(req);
      final username = body['username']?.toString() ?? '';
      final password = body['password']?.toString() ?? '';
      final provider = body['provider']?.toString() ?? 'basic';
      if (username != 'alice' || password != 'secret-pass') {
        return _json(req, 401, {'ok': false, 'detail': 'Invalid credentials'});
      }
      final cookieHeader = req.headers.value(HttpHeaders.cookieHeader) ?? '';
      final match = RegExp(r'hermes_native_pkce=([^;\s]+)').firstMatch(cookieHeader);
      if (match != null) {
        final sid = match.group(1)!;
        final pkce = _pkceSessions[sid];
        if (pkce == null) {
          return _json(req, 400, {'ok': false, 'detail': 'Unknown PKCE cookie'});
        }
        final code = 'code_${_authCodes.length + 1}';
        _authCodes[code] = (
          challenge: pkce.challenge,
          provider: provider,
          username: username,
        );
        final next = Uri.parse(pkce.redirectUri).replace(queryParameters: {
          'code': code,
          'state': pkce.state,
        });
        return _json(req, 200, {'ok': true, 'next': next.toString()});
      }
      // Legacy cookie login
      req.response.statusCode = 200;
      req.response.headers.contentType = ContentType.json;
      req.response.headers.add(
        HttpHeaders.setCookieHeader,
        '$validLegacyCookie; Path=/; HttpOnly',
      );
      req.response.write(jsonEncode({'ok': true, 'next': '/'}));
      await req.response.close();
      return;
    }

    if (method == 'POST' && path == '/auth/native/token') {
      final body = await _readJsonBody(req);
      final code = body['code']?.toString() ?? '';
      final verifier = body['code_verifier']?.toString() ?? '';
      final record = _authCodes.remove(code);
      if (record == null) {
        return _json(req, 400, {'detail': 'Invalid or expired authorization code'});
      }
      final computed = computePkceS256Challenge(verifier);
      if (computed != record.challenge) {
        return _json(req, 400, {'detail': 'PKCE code_verifier mismatch'});
      }
      validAccessToken = 'at-pkce-${DateTime.now().microsecondsSinceEpoch}';
      validRefreshToken = 'rt-pkce-1';
      req.response.statusCode = 200;
      req.response.headers.contentType = ContentType.json;
      req.response.headers.set('X-Hermes-Login-Id', 'login-device-001');
      req.response.write(jsonEncode({
        'access_token': validAccessToken,
        'refresh_token': validRefreshToken,
        'expires_in': 3600,
        'provider': record.provider,
        'user_id': record.username,
      }));
      await req.response.close();
      return;
    }

    if (method == 'POST' && path == '/auth/native/refresh') {
      refreshCount++;
      if (refreshDelay > Duration.zero) {
        await Future<void>.delayed(refreshDelay);
      }
      if (forceRefreshStatusCode != null) {
        return _json(req, forceRefreshStatusCode!, {
          'detail': 'Forced refresh error $forceRefreshStatusCode',
        });
      }
      final body = await _readJsonBody(req);
      final rt = body['refresh_token']?.toString() ?? '';
      if (spentRefreshTokens.contains(rt)) {
        // Rotating Refresh Token reuse detection!
        return _json(req, 401, {'detail': 'Refresh token reuse detected'});
      }
      if (rt != validRefreshToken) {
        return _json(req, 401, {'detail': 'Invalid refresh_token'});
      }
      spentRefreshTokens.add(rt);
      validAccessToken = 'at-refreshed-$refreshCount';
      validRefreshToken = 'rt-rotated-${refreshCount + 1}';
      return _json(req, 200, {
        'access_token': validAccessToken,
        'refresh_token': validRefreshToken,
        'expires_in': 3600,
        'provider': 'basic',
        'user_id': 'alice',
      });
    }

    if (method == 'POST' && path == '/auth/native/logout') {
      logoutCount++;
      final body = await _readJsonBody(req);
      final lid = body['login_id']?.toString();
      if (lid != null && lid.isNotEmpty) {
        loggedOutLoginIds.add(lid);
      }
      return _json(req, 200, {'ok': true});
    }

    // --- Nous Portal Mock (RFC 8252 & RFC 8693) ---
    if (method == 'POST' && path == '/api/oauth/token') {
      final body = await _readJsonBody(req);
      final grant = body['grant_type']?.toString() ?? '';
      if (grant == 'urn:ietf:params:oauth:grant-type:token-exchange') {
        if (body['subject_token'] != 'portal-at-123') {
          return _json(req, 401, {'detail': 'Invalid subject_token'});
        }
        return _json(req, 200, {
          'access_token': 'mp-agent-${body['audience']}',
          'expires_in': 1800,
          'token_type': 'Bearer',
        });
      }
      return _json(req, 200, {
        'access_token': 'portal-at-123',
        'refresh_token': 'portal-rt-123',
        'expires_in': 3600,
      });
    }
    if (method == 'GET' && path == '/api/agents') {
      if (req.headers.value('authorization') != 'Bearer portal-at-123') {
        return _json(req, 401, {'detail': 'Portal auth required'});
      }
      return _json(req, 200, {
        'agents': [
          {
            'agentId': 'ag-prod-1',
            'name': 'Production Hermes',
            'url': baseUri.toString(),
            'status': 'running',
          },
        ],
      });
    }

    // --- Auth Gate for Protected /api/* Routes ---
    if (authRequired && !_isAuthorizedHttp(req)) {
      return _json(req, 401, {'detail': 'Unauthorized'});
    }

    // --- Authenticated Identity & Ticket Endpoints ---
    if (method == 'GET' && path == '/api/auth/me') {
      return _json(req, 200, {
        'user_id': 'alice',
        'provider': 'basic',
        'display_name': 'Alice Dev',
      });
    }
    if (method == 'GET' && path == '/api/host/identity') {
      return _json(req, 200, {
        'install_id': 'hermes-install-uuid-42',
        'profile': 'default',
        'surface': 'webapp',
        'pid': 9120,
        'hostname': 'hermes-remote-box',
      });
    }
    if (method == 'POST' && path == '/api/auth/ws-ticket') {
      final ticket = _mintTicket('gateway');
      return _json(req, 200, {'ticket': ticket, 'ttl_seconds': 30});
    }
    if (method == 'POST' && path == '/api/webapp/socket-ticket') {
      final socketParam = req.uri.queryParameters['socket'];
      if (socketParam != null && socketParam.isNotEmpty) {
        final ticket = _mintTicket(socketParam);
        return _json(req, 200, {
          'ticket': ticket,
          'socket': socketParam,
          'ttl_seconds': 30,
        });
      }
      final body = await _readJsonBody(req);
      final sockets = asStringList(body['sockets']);
      final map = <String, String>{};
      for (final s in sockets) {
        map[s] = _mintTicket(s);
      }
      return _json(req, 200, {'tickets': map, 'ttl_seconds': 30});
    }

    // --- 12 Domain REST Endpoints (aligned 1:1 with NousResearch/hermes-agent) ---

    // `hermes_cli/web_routers/models.py`: GET /api/model/options (build_model_options_payload)
    if (method == 'GET' && path == '/api/model/options') {
      return _json(req, 200, {
        'provider': 'openrouter',
        'model': 'anthropic/claude-sonnet-4',
        'providers': [
          {
            'slug': 'openrouter',
            'name': 'OpenRouter',
            'authenticated': true,
            'is_current': true,
            'models': [
              'anthropic/claude-sonnet-4',
              'openai/gpt-5',
            ],
            'capabilities': {
              'anthropic/claude-sonnet-4': {
                'reasoning': true,
                'can_disable_reasoning': true,
                'reasoning_efforts': ['low', 'medium', 'high'],
                'context_window': 200000,
                'vision': true,
              },
              'openai/gpt-5': {
                'reasoning': true,
                'can_disable_reasoning': false,
                'reasoning_efforts': ['low', 'medium', 'high', 'xhigh'],
                'context_window': 400000,
                'vision': true,
              },
            },
          },
          {
            'slug': 'nous',
            'name': 'Nous Research',
            'authenticated': true,
            'is_current': false,
            'models': ['hermes-4-405b'],
            'capabilities': {
              'hermes-4-405b': {
                'reasoning': true,
                'context_window': 131072,
              },
            },
          },
        ],
      });
    }
    // `hermes_cli/web_routers/models.py`: GET /api/model/info
    if (method == 'GET' && path == '/api/model/info') {
      return _json(req, 200, {
        'provider': 'openrouter',
        'model': 'anthropic/claude-sonnet-4',
        'reasoning_effort': 'high',
        'context_window': 200000,
      });
    }
    // `hermes_cli/web_routers/models.py`: POST /api/model/set
    if (method == 'POST' && path == '/api/model/set') {
      final body = await _readJsonBody(req);
      return _json(req, 200, {
        'ok': true,
        'provider': body['provider'] ?? 'openrouter',
        'model': body['model'] ?? 'anthropic/claude-sonnet-4',
        'scope': body['scope'] ?? 'main',
      });
    }

    // `hermes_cli/web_routers/sessions.py`: GET /api/sessions
    if (method == 'GET' && path == '/api/sessions') {
      final archivedParam = req.uri.queryParameters['archived'];
      if (archivedParam != null &&
          archivedParam != 'exclude' &&
          archivedParam != 'only' &&
          archivedParam != 'include') {
        return _json(req, 400, {
          'detail': 'archived must be one of: exclude, only, include',
        });
      }
      sessionsGetCount++;
      if (req.headers.value(HttpHeaders.ifNoneMatchHeader) == sessionsEtag) {
        notModifiedCount++;
        req.response.statusCode = 304;
        await req.response.close();
        return;
      }
      req.response.headers.set(HttpHeaders.etagHeader, sessionsEtag);
      return _json(req, 200, {
        'sessions': [
          {
            'id': 'sess-1',
            'title': 'Remote Hermes Build',
            'preview': 'Build and verify remote Hermes',
            'profile': 'default',
            'source': 'gui',
            'message_count': 4,
            'pinned': true,
            'started_at': 1744000000.0,
            'last_active': 1744000300.5,
          },
        ],
        'total': 1,
      });
    }
    // `hermes_cli/web_routers/sessions.py`: GET /api/sessions/{id}/messages
    if (method == 'GET' && path == '/api/sessions/sess-1/messages') {
      messagesGetCount++;
      if (req.headers.value(HttpHeaders.ifNoneMatchHeader) == messagesEtag) {
        notModifiedCount++;
        req.response.statusCode = 304;
        await req.response.close();
        return;
      }
      req.response.headers.set(HttpHeaders.etagHeader, messagesEtag);
      return _json(req, 200, {
        'messages': [
          {
            'id': 1,
            'row_id': 1,
            'role': 'user',
            'content': 'Hello Hermes',
            'display_content': 'Hello Hermes',
            'timestamp': 1744000100.25,
          },
          {
            'id': 2,
            'row_id': 2,
            'role': 'assistant',
            'content': 'Hi from remote!',
            'display_content': 'Hi from remote!',
            'display_reasoning': 'Checked gateway state.',
            'timestamp': 1744000102.75,
          },
        ],
        'pagination': {
          'has_more': false,
          'next_cursor': null,
          'total': 2,
        },
      });
    }
    // `hermes_cli/web_routers/profiles.py`: GET /api/profiles/sessions/sidebar
    if (method == 'GET' && path == '/api/profiles/sessions/sidebar') {
      if (req.headers.value(HttpHeaders.ifNoneMatchHeader) == sidebarEtag) {
        notModifiedCount++;
        req.response.statusCode = 304;
        await req.response.close();
        return;
      }
      req.response.headers.set(HttpHeaders.etagHeader, sidebarEtag);
      return _json(req, 200, {
        'recents': {
          'sessions': [
            {
              'id': 'sess-1',
              'title': 'Remote Hermes Build',
              'profile': 'default',
              'source': 'gui',
              'last_active': 1744000300.5,
              'pinned': true,
            },
          ],
          'total': 1,
        },
        'cron': {'sessions': [], 'total': 0},
        'messaging': {'sessions': [], 'total': 0},
      });
    }
    // `hermes_cli/web_routers/ops.py`: GET /api/memory
    if (method == 'GET' && path == '/api/memory') {
      return _json(req, 200, {
        'active': 'honcho',
        'memory': '# Memory\n- Likes Dart',
        'user': '# User\n- Alice',
        'providers': [
          {'id': 'honcho', 'name': 'Honcho', 'active': true, 'configured': true},
        ],
        'builtin_files': {'memory': 22, 'user': 15},
        'pending_count': 1,
      });
    }
    // `hermes_cli/web_routers/memory_pending.py`: GET /api/memory/pending
    if (method == 'GET' && path == '/api/memory/pending') {
      return _json(req, 200, {
        'write_approval': true,
        'items': [
          {
            'id': 'pm-1',
            'summary': 'Prefers strict-casts',
            'target': 'memory',
            'action': 'add',
            'stale': false,
            'operations': [
              {'op': 'add', 'target': 'memory', 'content': 'Prefers strict-casts'},
            ],
          },
        ],
      });
    }
    if (method == 'POST' && path == '/api/memory/pending/pm-1/approve') {
      return _json(req, 200, {'ok': true, 'id': 'pm-1', 'status': 'approved'});
    }
    if (method == 'POST' && path == '/api/memory/pending/pm-1/discard') {
      return _json(req, 200, {'ok': true, 'id': 'pm-1', 'status': 'discarded'});
    }
    // `hermes_cli/web_routers/skills.py`: GET /api/skills (returns top-level list)
    if (method == 'GET' && path == '/api/skills') {
      return _jsonAny(req, 200, [
        {
          'name': 'git-review',
          'description': 'PR review skill',
          'enabled': true,
          'provenance': 'bundled',
        },
      ]);
    }
    // `hermes_cli/web_routers/skills.py`: GET /api/skills/hub/scan?identifier=...
    if (method == 'GET' && path == '/api/skills/hub/scan') {
      return _json(req, 200, {
        'verdict': 'caution',
        'policy': 'ask',
        'findings': [
          {'rule': 'shell-exec', 'severity': 'medium'},
        ],
        'tier1': {'passed': true},
      });
    }
    // `hermes_cli/web_routers/cron.py`: GET /api/cron/jobs (returns top-level list)
    if (method == 'GET' && path == '/api/cron/jobs') {
      return _jsonAny(req, 200, [
        {
          'id': 'cron-1',
          'name': 'Daily Digest',
          'schedule': '0 9 * * *',
          'prompt': 'Summarize repos',
          'enabled': true,
        },
      ]);
    }
    // `hermes_cli/web_routers/cron.py`: GET /api/cron/jobs/{id}/runs
    if (method == 'GET' && path == '/api/cron/jobs/cron-1/runs') {
      return _json(req, 200, {
        'runs': [
          {
            'id': 'run-1',
            'session_id': 'cron-sess-1',
            'execution_outcome': 'succeeded',
            'preview': 'All green',
            'started_at': 1744000000.0,
            'ended_at': 1744000012.0,
          },
        ],
      });
    }
    // `hermes_cli/web_routers/config_env.py`: GET /api/config/schema
    if (method == 'GET' && path == '/api/config/schema') {
      return _json(req, 200, {
        'category_order': ['general', 'models', 'security'],
        'fields': {
          'model.default': {
            'type': 'string',
            'category': 'models',
            'description': 'Default model',
          },
        },
      });
    }
    // `hermes_cli/web_routers/config_env.py`: GET /api/env (Record<string, EnvVarInfo>)
    if (method == 'GET' && path == '/api/env') {
      return _json(req, 200, {
        'OPENAI_API_KEY': {
          'is_set': true,
          'redacted_value': 'sk-***',
          'provider_label': 'OpenAI',
        },
      });
    }
    if (method == 'POST' && path == '/api/env/reveal') {
      final body = await _readJsonBody(req);
      return _json(req, 200, {
        'key': body['key'],
        'value': 'sk-revealed-secret-value',
      });
    }
    // `hermes_cli/web_routers/git.py`: GET /api/git/review/list?path=...
    if (method == 'GET' && (path == '/api/git/review/list' || path == '/api/git/review')) {
      return _json(req, 200, {
        'branch': 'main',
        'files': [
          {'path': 'lib/main.dart', 'additions': 12, 'deletions': 2},
        ],
      });
    }
    // `hermes_cli/web_routers/messaging.py`: GET /api/messaging/platforms
    if (method == 'GET' && path == '/api/messaging/platforms') {
      return _json(req, 200, {
        'platforms': [
          {'id': 'telegram', 'name': 'Telegram', 'enabled': true, 'connected': true, 'state': 'connected'},
          {'id': 'discord', 'name': 'Discord', 'enabled': false, 'connected': false, 'state': 'disconnected'},
        ],
      });
    }
    // `hermes_cli/web_routers/mcp.py`: GET /api/mcp/servers
    if (method == 'GET' && path == '/api/mcp/servers') {
      return _json(req, 200, {
        'servers': [
          {'name': 'github', 'transport': 'stdio', 'enabled': true, 'status': 'connected'},
        ],
      });
    }
    if (method == 'GET' && path == '/api/subagents') {
      return _json(req, 200, {
        'subagents': [
          {'subagent_id': 'sub-1', 'goal': 'Audit tests', 'status': 'running'},
        ],
      });
    }
    if (method == 'POST' && (path == '/api/chat/file-upload' || path == '/api/files/upload-stream')) {
      final bytes = await _readRawBytes(req);
      final text = utf8.decode(bytes, allowMalformed: true);
      final contentType = req.headers.contentType?.toString() ?? '';
      return _json(req, 200, {
        'ok': true,
        'file_id': 'file-99',
        'bytes_received': bytes.length,
        'is_multipart': contentType.startsWith('multipart/form-data'),
        'contains_payload': text.contains('hello-upload-bytes'),
      });
    }
    if (method == 'GET' && (path == '/api/media' || path.startsWith('/api/files/'))) {
      final full = Uint8List.fromList(utf8.encode('0123456789ABCDEFGHIJ'));
      final rangeHeader = req.headers.value(HttpHeaders.rangeHeader);
      if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
        final parts = rangeHeader.substring(6).split('-');
        final start = int.parse(parts[0]);
        final end = parts.length > 1 && parts[1].isNotEmpty
            ? int.parse(parts[1])
            : full.length - 1;
        final slice = full.sublist(start, end + 1);
        req.response.statusCode = 206;
        req.response.headers.set('Content-Range', 'bytes $start-$end/${full.length}');
        req.response.add(slice);
        await req.response.close();
        return;
      }
      req.response.statusCode = 200;
      req.response.add(full);
      await req.response.close();
      return;
    }

    // Default fallback JSON for other domain endpoints
    return _json(req, 200, {'ok': true, 'path': path, 'method': method});
  }

  Future<void> _handleWebSocketUpgrade(HttpRequest req) async {
    final path = req.uri.path;

    // 1. Main /api/ws
    if (path == '/api/ws') {
      final protoHeader = req.headers.value('sec-websocket-protocol') ?? '';
      final offered = protoHeader
          .split(',')
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .toList();
      String? subprotocolTicket;
      for (final p in offered) {
        if (p.startsWith('hermes-gateway-ticket.')) {
          subprotocolTicket = p.substring('hermes-gateway-ticket.'.length);
        }
      }
      final queryTicket = req.uri.queryParameters['ticket'];
      final queryToken = req.uri.queryParameters['token'];

      if (authRequired) {
        final ticket = subprotocolTicket ?? queryTicket;
        if (ticket != null) {
          if (!_consumeTicket(ticket, expectedScope: 'gateway')) {
            req.response.statusCode = 401;
            await req.response.close();
            return;
          }
        } else if (queryToken != null) {
          if (queryToken != validAccessToken && queryToken != validSessionToken) {
            req.response.statusCode = 401;
            await req.response.close();
            return;
          }
        } else if (!_isAuthorizedHttp(req)) {
          req.response.statusCode = 401;
          await req.response.close();
          return;
        }
      }

      if (rejectSubprotocolTicket &&
          (req.headers.value('sec-websocket-protocol') ?? '')
              .contains('hermes-gateway-ticket.')) {
        req.response.statusCode = 400;
        req.response.write('proxy rejected ticket subprotocol');
        await req.response.close();
        return;
      }
      wsUpgradeCount++;
      final ws = await WebSocketTransformer.upgrade(
        req,
        protocolSelector: (protocols) =>
            protocols.contains('hermes-gateway-v1') ? 'hermes-gateway-v1' : null,
      );
      activeGatewaySockets.add(ws);

      // Immediately emit gateway.ready (real `tui_gateway/ws.py` wraps in `method: "event"`!)
      final readyPayload = <String, dynamic>{
        'skin': {'name': 'default'},
        'skin_etag': 'skin-v1',
        'change_events': true,
        'replay_epoch': replayEpoch,
        'heartbeat': true,
        'session_authority': true,
        'reply_surface': true,
        'resumed_handshake': resumedHandshake,
        'replay_paging': true,
      };
      ws.add(jsonEncode(
        useCanonicalEventEnvelope
            ? {
                'jsonrpc': '2.0',
                'method': 'event',
                'params': {
                  'type': 'gateway.ready',
                  'payload': readyPayload,
                },
              }
            : {
                'jsonrpc': '2.0',
                'method': 'gateway.ready',
                'params': readyPayload,
              },
      ));

      ws.listen(
        (dynamic raw) => _handleGatewayWsMessage(ws, raw),
        onDone: () => activeGatewaySockets.remove(ws),
      );
      return;
    }

    // 2. Host Terminal WS (/api/host-terminal) — strictly forbids ?token=
    if (path == '/api/host-terminal') {
      if (req.uri.queryParameters.containsKey('token')) {
        req.response.statusCode = 403;
        req.response.write('token query param forbidden on host-terminal');
        await req.response.close();
        return;
      }
      final ticket = _extractWsTicket(req);
      if (ticket == null || !_consumeTicket(ticket, expectedScope: 'host-terminal')) {
        req.response.statusCode = 401;
        await req.response.close();
        return;
      }
      final ws = await WebSocketTransformer.upgrade(req);
      final sid = req.uri.queryParameters['session_id'] ?? 'pty-session-1';
      ws.add(jsonEncode({'type': 'ready', 'session_id': sid, 'cwd': req.uri.queryParameters['cwd'] ?? '/'}));
      ws.listen((dynamic raw) {
        if (raw is String) {
          final map = asJsonMap(jsonDecode(raw));
          if (map['type'] == 'input') {
            ws.add(jsonEncode({'type': 'output', 'data': 'echo:${map['data']}'}));
          } else if (map['type'] == 'resize') {
            ws.add(jsonEncode({'type': 'resized', 'cols': map['cols'], 'rows': map['rows']}));
          } else if (map['type'] == 'ping') {
            ws.add(jsonEncode({'type': 'pong'}));
          }
        }
      });
      return;
    }

    // 3. Streaming STT WS (/api/audio/transcribe-stream)
    if (path == '/api/audio/transcribe-stream') {
      final ticket = _extractWsTicket(req);
      if (authRequired &&
          (ticket == null || !_consumeTicket(ticket, expectedScope: 'transcribe-stream'))) {
        req.response.statusCode = 401;
        await req.response.close();
        return;
      }
      final ws = await WebSocketTransformer.upgrade(req);
      int pcmBytesReceived = 0;
      ws.listen((dynamic raw) {
        if (raw is String) {
          final map = asJsonMap(jsonDecode(raw));
          if (map['type'] == 'start') {
            ws.add(jsonEncode({'type': 'ready', 'sample_rate': map['sample_rate']}));
          } else if (map['type'] == 'commit' || map['type'] == 'stop') {
            ws.add(jsonEncode({
              'type': 'final',
              'text': 'transcribed $pcmBytesReceived bytes',
              'is_final': true,
            }));
          }
        } else if (raw is List<int>) {
          pcmBytesReceived += raw.length;
          ws.add(jsonEncode({'type': 'partial', 'text': 'chunk $pcmBytesReceived'}));
        }
      });
      return;
    }

    // 4. Streaming TTS WS (/api/audio/speak-stream)
    if (path == '/api/audio/speak-stream') {
      final ticket = _extractWsTicket(req);
      if (authRequired &&
          (ticket == null || !_consumeTicket(ticket, expectedScope: 'speak-stream'))) {
        req.response.statusCode = 401;
        await req.response.close();
        return;
      }
      final ws = await WebSocketTransformer.upgrade(req);
      ws.listen((dynamic raw) {
        if (raw is String) {
          final map = asJsonMap(jsonDecode(raw));
          if (map['type'] == 'speak') {
            final uid = map['utterance_id']?.toString() ?? 'utt-1';
            ws.add(jsonEncode({'type': 'audio_start', 'utterance_id': uid, 'sample_rate': 24000, 'channels': 1}));
            ws.add(Uint8List.fromList([1, 2, 3, 4, 5, 6, 7, 8]));
            ws.add(jsonEncode({'type': 'audio_end', 'utterance_id': uid}));
          }
        }
      });
      return;
    }

    // 5. Bot Screen Display WS (/api/display/ws)
    if (path == '/api/display/ws') {
      final dt = req.uri.queryParameters['display_ticket'];
      if (dt == null || !_displayTickets.containsKey(dt)) {
        req.response.statusCode = 401;
        await req.response.close();
        return;
      }
      final ws = await WebSocketTransformer.upgrade(req);
      ws.add(Uint8List.fromList([0x52, 0x46, 0x42, 0x20])); // "RFB "
      ws.listen((dynamic raw) {
        if (raw is List<int>) {
          ws.add(Uint8List.fromList(raw));
        }
      });
      return;
    }

    req.response.statusCode = 404;
    await req.response.close();
  }

  void _handleGatewayWsMessage(WebSocket ws, dynamic raw) {
    if (raw is! String) return;
    final msg = asJsonMap(jsonDecode(raw));
    final hasMethod = msg['method'] is String;
    final hasId = msg.containsKey('id') && msg['id'] != null;

    if (!hasMethod && hasId) {
      // Response to a Server -> Client reverse request!
      final completer = _reverseRequestResponses.remove(msg['id']);
      if (completer != null && !completer.isCompleted) {
        completer.complete(msg);
      }
      return;
    }

    if (hasMethod && hasId) {
      final id = msg['id'];
      final method = msg['method'] as String;
      final params = asJsonMap(msg['params']);
      receivedRpcRequests.add({'id': id, 'method': method, 'params': params});

      if (method == 'client.hello') {
        receivedClientHelloParams.add(params);
        if (rejectClientHelloWithMethodNotFound) {
          if (ws.readyState == WebSocket.open) {
            ws.add(jsonEncode({
              'jsonrpc': '2.0',
              'id': id,
              'error': {'code': -32601, 'message': 'Method not found: client.hello'},
            }));
          }
          return;
        }
        // Strict Pydantic parity with `ClientHelloParams` & `CanonicalClientIdentity`!
        final caps = asJsonMap(params['capabilities']);
        final clientInfo = asJsonMap(caps['client']);
        if (params.containsKey('skin_etag') || clientInfo.containsKey('platform')) {
          if (ws.readyState == WebSocket.open) {
            ws.add(jsonEncode({
              'jsonrpc': '2.0',
              'id': id,
              'error': {
                'code': 4000,
                'message': 'Unknown key in client.hello / client identity',
              },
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
              'skin_etag': 'skin-v1',
              'per_session_replay': nextPerSessionReplay,
              'open_requests': nextOpenRequests,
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
      if (method == 'ping') {
        if (ws.readyState == WebSocket.open) {
          ws.add(jsonEncode({
            'jsonrpc': '2.0',
            'id': id,
            'result': {'pong': true},
          }));
        }
        return;
      }
      if (method == 'display.observe') {
        final dt = 'disp-ticket-${_displayTickets.length + 1}';
        _displayTickets[dt] = 'viewer-1';
        ws.add(jsonEncode({
          'jsonrpc': '2.0',
          'id': id,
          'result': {
            'display_ticket': dt,
            'viewer_id': 'viewer-1',
            'width': 1280,
            'height': 720,
          },
        }));
        return;
      }
      if (method == 'groups.list') {
        ws.add(jsonEncode({
          'jsonrpc': '2.0',
          'id': id,
          'result': {
            'groups': [
              {'room_id': 'room-1', 'name': 'Core Engineering', 'status': 'active'},
            ],
          },
        }));
        return;
      }
      if (method == 'subagent.steer') {
        ws.add(jsonEncode({
          'jsonrpc': '2.0',
          'id': id,
          'result': {'ok': true, 'subagent_id': params['subagent_id']},
        }));
        return;
      }
      if (ws.readyState == WebSocket.open) {
        ws.add(jsonEncode({
          'jsonrpc': '2.0',
          'id': id,
          'result': {'ok': true, 'method': method, 'echo': params},
        }));
      }
    }
  }

  String _mintTicket(String scope) {
    final t = 'tkt_${scope}_${mintedTickets.length + 1}';
    mintedTickets.add(t);
    activeTickets.add(t);
    ticketScopes[t] = scope;
    return t;
  }

  bool _consumeTicket(String ticket, {required String expectedScope}) {
    if (usedTickets.contains(ticket)) return false;
    if (!activeTickets.remove(ticket)) return false;
    if (ticketScopes[ticket] != expectedScope) return false;
    usedTickets.add(ticket);
    return true;
  }

  String? _extractWsTicket(HttpRequest req) {
    final protoHeader = req.headers.value('sec-websocket-protocol') ?? '';
    for (final part in protoHeader.split(',')) {
      final p = part.trim();
      if (p.startsWith('hermes-gateway-ticket.')) {
        return p.substring('hermes-gateway-ticket.'.length);
      }
    }
    return req.uri.queryParameters['ticket'];
  }

  bool _isAuthorizedHttp(HttpRequest req) {
    final auth = req.headers.value(HttpHeaders.authorizationHeader);
    if (auth == 'Bearer $validAccessToken' || auth == 'Bearer $validSessionToken') {
      return true;
    }
    final sessionHeader = req.headers.value('x-hermes-session-token');
    if (sessionHeader == validSessionToken || sessionHeader == validAccessToken) {
      return true;
    }
    final cookie = req.headers.value(HttpHeaders.cookieHeader) ?? '';
    if (cookie.contains(validLegacyCookie)) {
      return true;
    }
    return false;
  }

  Future<Map<String, dynamic>> _readJsonBody(HttpRequest req) async {
    final bytes = await _readRawBytes(req);
    if (bytes.isEmpty) return const <String, dynamic>{};
    return asJsonMap(jsonDecode(utf8.decode(bytes)));
  }

  Future<Uint8List> _readRawBytes(HttpRequest req) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in req) {
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  Future<void> _json(HttpRequest req, int status, Map<String, dynamic> body) async {
    return _jsonAny(req, status, body);
  }

  Future<void> _jsonAny(HttpRequest req, int status, Object body) async {
    req.response.statusCode = status;
    req.response.headers.contentType = ContentType.json;
    req.response.write(jsonEncode(body));
    await req.response.close();
  }
}
