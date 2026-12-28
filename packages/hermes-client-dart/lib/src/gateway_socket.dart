import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:meta/meta.dart';

import 'auth.dart';
import 'models.dart';
import 'transport.dart';
import 'ws_connector.dart';

/// How `/api/ws` presents its one-time WebSocket ticket or auth token.
enum HermesWsAuthMode {
  /// Preferred & default: `Sec-WebSocket-Protocol: hermes-gateway-v1, hermes-gateway-ticket.<ticket>`
  /// so tickets are NEVER exposed in URLs or reverse-proxy access logs.
  subprotocolTicket,

  /// Fallback for reverse proxies that strip non-standard subprotocol headers:
  /// `/api/ws?ticket=<ticket>`
  queryTicket,

  /// Legacy query-token fallback: `/api/ws?token=<token>`
  queryToken,

  /// Unauthenticated LAN gateway without tickets.
  none,
}

/// Callback handling a Server -> Client JSON-RPC 2.0 reverse request.
/// Return value is serialized as the JSON-RPC `result` field.
typedef HermesServerRequestHandler = FutureOr<Object?> Function(
  HermesServerRequest request,
);

/// Bidirectional JSON-RPC 2.0 `/api/ws` engine for Hermes Gateway.
///
/// Implements the complete Hermes Gateway WebSocket protocol:
/// - Single-use WS ticket minting on every connect/reconnect (never reused!)
/// - `gateway.ready` -> folded `client.hello` (`server_requests: true`,
///   `desktop_local: false`, `watermarks`, `session_epochs`, `session_profiles`,
///   `replay_budget_bytes: 4 MiB`) + fallback `client.capabilities` / `session.events.since`
/// - Per-session monotonic `seq` watermark & `epoch` tracking + `truncated` detection
/// - 21 Server -> Client reverse requests with instant `-32601` auto-rejection for
///   unhandled methods (preventing 300s server hangs) + `open_requests` recovery
/// - 83 Server -> Client notification events classified by [HermesEventCategory]
/// - Configurable 15s `ping` heartbeat + 45s liveness watchdog (reset on any frame)
/// - Exponential backoff reconnect with jitter + `4001`/`4401` Singleflight RT refresh
class HermesGatewaySocket {
  HermesGatewaySocket({
    required this.transport,
    required this.authManager,
    this.authMode = HermesWsAuthMode.subprotocolTicket,
    this.clientName = 'grassbag',
    this.clientVersion = '1.0.0',
    this.clientPlatform = 'dart',
    this.replayBudgetBytes = 4 * 1024 * 1024,
    this.handshakeTimeout = const Duration(seconds: 10),
    this.requestTimeout = const Duration(seconds: 30),
    this.heartbeatInterval = const Duration(seconds: 15),
    this.livenessTimeout = const Duration(seconds: 45),
    this.initialReconnectDelay = const Duration(milliseconds: 500),
    this.maxReconnectDelay = const Duration(seconds: 20),
    this.autoReconnect = true,
    this.wsConnector,
    math.Random? random,
  }) : _random = random ?? math.Random();

  final HermesHttpTransport transport;
  final HermesAuthManager authManager;
  final HermesWsAuthMode authMode;
  final String clientName;
  final String clientVersion;
  final String clientPlatform;
  final int replayBudgetBytes;
  final Duration handshakeTimeout;
  final Duration requestTimeout;
  final Duration heartbeatInterval;
  final Duration livenessTimeout;
  final Duration initialReconnectDelay;
  final Duration maxReconnectDelay;
  final bool autoReconnect;

  /// Optional custom WS connector override (useful for unit tests).
  final Future<HermesRawWebSocket> Function(
    Uri uri, {
    Iterable<String>? protocols,
    Map<String, dynamic>? headers,
    HermesHttpTransport? transport,
    Duration timeout,
  })? wsConnector;

  final math.Random _random;

  final StreamController<HermesConnectionPhase> _phaseController =
      StreamController<HermesConnectionPhase>.broadcast();
  final StreamController<HermesGatewayEvent> _eventsController =
      StreamController<HermesGatewayEvent>.broadcast();
  final StreamController<HermesServerRequest> _serverRequestsController =
      StreamController<HermesServerRequest>.broadcast();
  final StreamController<HermesReplayTruncatedEvent> _replayTruncatedController =
      StreamController<HermesReplayTruncatedEvent>.broadcast();

  final Map<String, HermesServerRequestHandler> _reverseHandlers = {};
  HermesServerRequestHandler? _fallbackReverseHandler;

  final Map<int, _PendingRpc> _pendingRpcs = {};
  final Map<String, int> _watermarks = {};
  final Map<String, String> _sessionEpochs = {};
  final Map<String, String> _sessionProfiles = {};
  final Map<String, int> _sessionGenerations = {};
  final Map<String, int> _sessionRevisions = {};

  HermesConnectionPhase _phase = HermesConnectionPhase.disconnected;
  HermesRawWebSocket? _socket;
  StreamSubscription<Object>? _socketSub;
  HermesGatewayReady? _lastReady;
  HermesHelloResult? _lastHello;
  String? _replayEpoch;
  String? _skinEtag;

  Timer? _heartbeatTimer;
  Timer? _livenessTimer;
  Timer? _reconnectTimer;

  int _nextRpcId = 1;
  int _reconnectAttempt = 0;
  int _connectionGen = 0;
  bool _manualDisconnect = false;
  bool _disposed = false;

  Completer<HermesGatewayReady>? _readyCompleter;

  HermesConnectionPhase get phase => _phase;
  bool get isConnected => _phase == HermesConnectionPhase.connected;
  HermesGatewayReady? get lastReady => _lastReady;
  HermesHelloResult? get lastHello => _lastHello;
  String? get replayEpoch => _replayEpoch;
  String? get skinEtag => _skinEtag;
  Map<String, int> get watermarks => Map<String, int>.unmodifiable(_watermarks);
  Map<String, String> get sessionEpochs =>
      Map<String, String>.unmodifiable(_sessionEpochs);
  Map<String, String> get sessionProfiles =>
      Map<String, String>.unmodifiable(_sessionProfiles);
  bool get isCanonicalSessionAuthority => _lastReady?.sessionAuthority == true;
  int? sessionGeneration(String sessionId) => _sessionGenerations[sessionId];
  int? sessionRevision(String sessionId) => _sessionRevisions[sessionId];

  Stream<HermesConnectionPhase> get phases => _phaseController.stream;
  Stream<HermesGatewayEvent> get events => _eventsController.stream;
  Stream<HermesServerRequest> get serverRequests =>
      _serverRequestsController.stream;
  Stream<HermesReplayTruncatedEvent> get replayTruncated =>
      _replayTruncatedController.stream;

  // ---------------------------------------------------------------------------
  // Reverse Request Handler Registration (21 Server -> Client methods)
  // ---------------------------------------------------------------------------

  void registerServerRequestHandler(
    String method,
    HermesServerRequestHandler handler,
  ) {
    _reverseHandlers[method] = handler;
  }

  void unregisterServerRequestHandler(String method) {
    _reverseHandlers.remove(method);
  }

  void setFallbackServerRequestHandler(HermesServerRequestHandler? handler) {
    _fallbackReverseHandler = handler;
  }

  // ---------------------------------------------------------------------------
  // Watermark & Session Tracking
  // ---------------------------------------------------------------------------

  /// Registers or updates a session's watermark, profile & canonical authority state.
  void trackSession(
    String sessionId, {
    int? watermark,
    String? epoch,
    String? profile,
    int? executionGeneration,
    int? revision,
  }) {
    if (watermark != null) {
      _watermarks[sessionId] = watermark;
    } else {
      _watermarks.putIfAbsent(sessionId, () => 0);
    }
    if (epoch != null && epoch.isNotEmpty) {
      _sessionEpochs[sessionId] = epoch;
    }
    if (profile != null && profile.isNotEmpty) {
      _sessionProfiles[sessionId] = profile;
    }
    if (executionGeneration != null) {
      _sessionGenerations[sessionId] = executionGeneration;
    }
    if (revision != null) {
      _sessionRevisions[sessionId] = revision;
    }
  }

  void untrackSession(String sessionId) {
    _watermarks.remove(sessionId);
    _sessionEpochs.remove(sessionId);
    _sessionProfiles.remove(sessionId);
  }

  void resetSessionWatermark(String sessionId) {
    _watermarks[sessionId] = 0;
    _sessionEpochs.remove(sessionId);
  }

  // ---------------------------------------------------------------------------
  // Connect / Disconnect Lifecycle
  // ---------------------------------------------------------------------------

  Future<HermesHelloResult?> connect() async {
    if (_disposed) {
      throw const HermesException(
        status: 0,
        code: 'hermes/socket_disposed',
        message: 'HermesGatewaySocket has been disposed',
      );
    }
    _manualDisconnect = false;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    return _openAndHandshake();
  }

  Future<void> disconnect() async {
    _manualDisconnect = true;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _stopTimers();
    _failAllPendingRpcs(
      const HermesException(
        status: 0,
        code: 'hermes/ws_disconnected',
        message: 'Disconnected by client',
      ),
    );
    await _closeSocketInternal(1000, 'client_disconnect');
    _setPhase(HermesConnectionPhase.disconnected);
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await disconnect();
    await _phaseController.close();
    await _eventsController.close();
    await _serverRequestsController.close();
    await _replayTruncatedController.close();
  }

  Future<HermesHelloResult?> _openAndHandshake() async {
    final gen = ++_connectionGen;
    _setPhase(_reconnectAttempt > 0
        ? HermesConnectionPhase.reconnecting
        : HermesConnectionPhase.connecting);

    await _closeSocketInternal();

    final modesToTry = <HermesWsAuthMode>[
      authMode,
      if (authMode == HermesWsAuthMode.subprotocolTicket &&
          authManager.credentials.isAuthenticated)
        HermesWsAuthMode.queryTicket,
    ];

    Object? lastConnectError;
    HermesGatewayReady? ready;

    for (var i = 0; i < modesToTry.length; i++) {
      final attemptMode = modesToTry[i];
      if (gen != _connectionGen || _manualDisconnect || _disposed) {
        return null;
      }

      try {
        final connectionSpec = await _buildWsConnectionSpec(attemptMode);
        final connector = wsConnector ?? connectHermesWebSocket;
        final socket = await connector(
          connectionSpec.uri,
          protocols: connectionSpec.protocols,
          headers: connectionSpec.headers,
          transport: transport,
          timeout: handshakeTimeout,
        );

        if (gen != _connectionGen || _manualDisconnect || _disposed) {
          await socket.close(1000, 'superseded');
          return null;
        }

        _socket = socket;
        _readyCompleter = Completer<HermesGatewayReady>();
        _setPhase(HermesConnectionPhase.handshaking);

        _socketSub = socket.messages.listen(
          (frame) => _onRawFrame(gen, frame),
          onError: (Object err, StackTrace st) {
            if (gen == _connectionGen) {
              _handleSocketClosed(gen, error: err);
            }
          },
          onDone: () {
            if (gen == _connectionGen) {
              _handleSocketClosed(gen);
            }
          },
          cancelOnError: false,
        );

        _resetLivenessWatchdog(gen);

        // Wait for initial `gateway.ready` notification from Hermes Gateway.
        ready = await _readyCompleter!.future.timeout(handshakeTimeout);
        lastConnectError = null;
        break;
      } catch (e) {
        lastConnectError = e;
        await _closeSocketInternal(1002, 'handshake_retry');
        final canFallbackToQuery = i + 1 < modesToTry.length &&
            _isRetryableSubprotocolFailure(e);
        if (!canFallbackToQuery) {
          rethrow;
        }
      }
    }

    if (ready == null) {
      if (lastConnectError != null) {
        Error.throwWithStackTrace(lastConnectError, StackTrace.current);
      }
      return null;
    }

    if (gen != _connectionGen || _manualDisconnect || _disposed) {
      return null;
    }

    _lastReady = ready;
    if (ready.skinEtag != null) {
      _skinEtag = ready.skinEtag;
    }

    HermesHelloResult? helloResult;
    try {
      if (ready.resumedHandshake) {
        try {
          helloResult = await _performFoldedClientHello(ready);
        } on HermesException catch (e) {
          // Match official `json-rpc-channel.ts`: if `client.hello` is refused
          // (-32601 / 4000 / 4001) or times out, fall back on the SAME socket
          // to legacy `client.capabilities` + `session.events.since`.
          if (e.code == 'hermes/ws_disconnected' ||
              e.code == 'hermes/ws_not_connected') {
            rethrow;
          }
          await _performLegacyHandshake();
        }
      } else {
        await _performLegacyHandshake();
      }
    } catch (_) {
      await _closeSocketInternal(1002, 'handshake_failed');
      rethrow;
    }

    if (gen != _connectionGen || _manualDisconnect || _disposed) {
      return null;
    }

    if (ready.replayEpoch != null) {
      _replayEpoch = ready.replayEpoch;
    }
    _lastHello = helloResult;
    _reconnectAttempt = 0;
    _setPhase(HermesConnectionPhase.connected);
    _startHeartbeat(gen);
    return helloResult;
  }

  static bool _isRetryableSubprotocolFailure(Object error) {
    if (error is! HermesException) return false;
    return error.code == 'hermes/ws_upgrade_failed' ||
        error.code == 'hermes/ws_closed_before_ready';
  }

  Future<({Uri uri, List<String>? protocols, Map<String, dynamic>? headers})>
      _buildWsConnectionSpec([HermesWsAuthMode? modeOverride]) async {
    final effectiveMode = modeOverride ?? authMode;
    final creds = authManager.credentials;
    final query = <String, String>{};
    List<String>? protocols;
    Map<String, dynamic>? headers;

    if (effectiveMode == HermesWsAuthMode.none || !creds.isAuthenticated) {
      protocols = const <String>['hermes-gateway-v1'];
    } else if (effectiveMode == HermesWsAuthMode.queryToken && creds.hasBearer) {
      query['token'] = creds.accessToken!;
      protocols = const <String>['hermes-gateway-v1'];
    } else if (effectiveMode == HermesWsAuthMode.subprotocolTicket ||
        effectiveMode == HermesWsAuthMode.queryTicket) {
      // ALWAYS mint a brand-new single-use ticket (30s TTL) on every connect/reconnect!
      String? ticket;
      try {
        final minted = await _mintFreshGatewayTicket();
        ticket = minted.ticket;
      } on HermesException catch (e) {
        if (creds.kind == HermesAuthKind.legacyCookie && creds.hasCookie) {
          headers = <String, dynamic>{'Cookie': creds.cookieHeader!};
        } else if ((e.isNotFound || e.status == 501) && creds.hasBearer) {
          // Very old gateway without /api/auth/ws-ticket: fallback to query token.
          query['token'] = creds.accessToken!;
        } else {
          rethrow;
        }
      }

      if (ticket != null && ticket.isNotEmpty) {
        if (effectiveMode == HermesWsAuthMode.subprotocolTicket) {
          protocols = <String>[
            'hermes-gateway-v1',
            'hermes-gateway-ticket.$ticket',
          ];
        } else {
          query['ticket'] = ticket;
          protocols = const <String>['hermes-gateway-v1'];
        }
      } else {
        protocols = const <String>['hermes-gateway-v1'];
      }
    }

    if (creds.kind == HermesAuthKind.legacyCookie &&
        creds.hasCookie &&
        headers == null) {
      headers = <String, dynamic>{'Cookie': creds.cookieHeader!};
    }

    final uri = transport.endpoint.resolveWsUri('/api/ws', query);
    return (uri: uri, protocols: protocols, headers: headers);
  }

  Future<HermesWsTicket> _mintFreshGatewayTicket() async {
    try {
      return await authManager.mintGatewayWsTicket();
    } on HermesException catch (e) {
      if (e.isNotFound) {
        return authManager.mintSocketTicket(socket: 'gateway');
      }
      rethrow;
    }
  }

  /// Strict `ClientCapabilitiesParams` payload matching `tui_gateway/contracts/liveness.py`.
  /// Uses ONLY valid `CanonicalClientIdentity` fields (`name`, `version`, `kind`)
  /// — never unknown keys like `platform` which strict Pydantic refuses with 4000.
  Map<String, dynamic> _buildCapabilitiesPayload({bool includeClient = true}) {
    final cleanVersion = clientVersion.trim().replaceAll(RegExp(r'\s+'), '');
    return <String, dynamic>{
      'server_requests': true,
      'desktop_local': false,
      if (includeClient)
        'client': <String, dynamic>{
          'name': _sanitizeClientName(clientName),
          if (cleanVersion.isNotEmpty)
            'version': cleanVersion.length > 64
                ? cleanVersion.substring(0, 64)
                : cleanVersion,
          'kind': _resolveClientKind(clientPlatform),
        },
    };
  }

  static String _sanitizeClientName(String raw) {
    final lower = raw.trim().toLowerCase().replaceAll(RegExp(r'[^a-z0-9._-]'), '-');
    if (lower.isEmpty || !RegExp(r'^[a-z0-9]').hasMatch(lower)) {
      return 'grassbag';
    }
    return lower.length > 64 ? lower.substring(0, 64) : lower;
  }

  static String _resolveClientKind(String platform) {
    final p = platform.trim().toLowerCase();
    if (p == 'ios' || p == 'android' || p == 'mobile') return 'mobile';
    if (p == 'web' || p == 'webapp') return 'webapp';
    if (p == 'tui') return 'tui';
    return 'desktop';
  }

  Future<HermesHelloResult> _performFoldedClientHello(
    HermesGatewayReady ready,
  ) async {
    // Strictly matches `ClientHelloParams` in `tui_gateway/contracts/canonical_hello.py`:
    // - NEVER sends `skin_etag` (result-only field; sending it fails Pydantic extra=forbid!)
    // - Only sends `replay_budget_bytes` when `ready.replayPaging == true`.
    final params = <String, dynamic>{
      'capabilities': _buildCapabilitiesPayload(),
      if (_replayEpoch != null) 'replay_epoch': _replayEpoch,
      if (_watermarks.isNotEmpty)
        'watermarks': Map<String, int>.from(_watermarks),
      if (_sessionEpochs.isNotEmpty)
        'session_epochs': Map<String, String>.from(_sessionEpochs),
      if (_sessionProfiles.isNotEmpty)
        'session_profiles': Map<String, String>.from(_sessionProfiles),
      if (ready.replayPaging) 'replay_budget_bytes': replayBudgetBytes,
    };

    final raw = await _sendRpcInternal(
      'client.hello',
      params,
      timeoutOverride: handshakeTimeout,
    );
    final result = HermesHelloResult.fromJson(asJsonMap(raw));
    if (result.skinEtag != null) {
      _skinEtag = result.skinEtag;
    }

    // 1. Replay buffered per-session events & detect truncation / epoch change.
    for (final chunk in result.perSessionReplay) {
      final prevEpoch = _sessionEpochs[chunk.sessionId];
      final epochChanged =
          prevEpoch != null && chunk.epoch != null && prevEpoch != chunk.epoch;
      if (chunk.truncated || epochChanged) {
        _emitReplayTruncated(HermesReplayTruncatedEvent(
          sessionId: chunk.sessionId,
          previousEpoch: prevEpoch,
          newEpoch: chunk.epoch,
        ));
      }
      if (chunk.epoch != null) {
        _sessionEpochs[chunk.sessionId] = chunk.epoch!;
      }
      for (final ev in chunk.events) {
        _processNotificationEvent(ev);
      }
    }

    // 2. Recover any pending open Server -> Client reverse requests (approvals/clarify/vault).
    for (final req in result.openRequests) {
      _dispatchServerRequest(req);
    }

    return result;
  }

  Future<void> _performLegacyHandshake() async {
    try {
      await _sendRpcInternal(
        'client.capabilities',
        _buildCapabilitiesPayload(includeClient: false),
        timeoutOverride: handshakeTimeout,
      );
    } on HermesException catch (e) {
      // Older servers without `client.capabilities` return -32601; ignore cleanly.
      if (e.rpcCode != -32601) {
        if (e.code == 'hermes/ws_disconnected' ||
            e.code == 'hermes/ws_not_connected') {
          rethrow;
        }
      }
    }
    for (final entry in List<MapEntry<String, int>>.from(_watermarks.entries)) {
      final sid = entry.key;
      final sinceSeq = entry.value;
      try {
        final res = asJsonMap(await _sendRpcInternal(
          'session.events.since',
          <String, dynamic>{
            'session_id': sid,
            'last_sequence': sinceSeq,
            if (_sessionEpochs[sid] != null) 'replay_epoch': _sessionEpochs[sid],
          },
          timeoutOverride: handshakeTimeout,
        ));
        final chunk = HermesSessionReplayChunk.fromJson({
          'session_id': sid,
          ...res,
        });
        final prevEpoch = _sessionEpochs[sid];
        if (chunk.truncated ||
            (prevEpoch != null &&
                chunk.epoch != null &&
                prevEpoch != chunk.epoch)) {
          _emitReplayTruncated(HermesReplayTruncatedEvent(
            sessionId: sid,
            previousEpoch: prevEpoch,
            newEpoch: chunk.epoch,
          ));
        }
        if (chunk.epoch != null) {
          _sessionEpochs[sid] = chunk.epoch!;
        }
        for (final ev in chunk.events) {
          _processNotificationEvent(ev);
        }
      } catch (_) {
        // Legacy replay is best-effort per session.
      }
    }
  }

  // ---------------------------------------------------------------------------
  // Inbound Frame Handling
  // ---------------------------------------------------------------------------

  void _onRawFrame(int gen, Object frame) {
    if (gen != _connectionGen) return;
    // ANY valid inbound frame resets the liveness watchdog!
    _resetLivenessWatchdog(gen);

    if (frame is! String) return;
    final Object? decoded;
    try {
      decoded = jsonDecode(frame);
    } catch (_) {
      return;
    }
    if (decoded is! Map) return;
    final msg = asJsonMap(decoded);

    final hasMethod = msg['method'] is String && (msg['method'] as String).isNotEmpty;
    final hasId = msg.containsKey('id') && msg['id'] != null;

    if (hasMethod && hasId) {
      // Server -> Client JSON-RPC 2.0 Reverse Request!
      final Object reqId = msg['id'] as Object;
      final req = HermesServerRequest(
        id: reqId,
        method: msg['method'] as String,
        params: asJsonMap(msg['params']),
      );
      if (req.method == HermesNotificationMethods.gatewayPing) {
        _sendRawJson(<String, dynamic>{
          'jsonrpc': '2.0',
          'id': req.id,
          'result': <String, dynamic>{'pong': true},
        });
        return;
      }
      _dispatchServerRequest(req);
      return;
    }

    if (hasMethod && !hasId) {
      // Server -> Client JSON-RPC 2.0 Notification!
      // Official `NousResearch/hermes-agent` (`tui_gateway/ws.py`) wraps ALL events in:
      //   {"jsonrpc": "2.0", "method": "event", "params": {"type": "<event>", "payload": {...}, ...}}
      // Also support flat notifications `{"method": "<event>", "params": {...}}` for legacy compatibility.
      final rawMethod = msg['method'] as String;
      final rawParams = asJsonMap(msg['params']);
      late final String effectiveMethod;
      late final Map<String, dynamic> effectiveParams;

      if (rawMethod == 'event') {
        final eventType = asNonEmptyString(rawParams['type']);
        if (eventType == null) return;
        effectiveMethod = eventType;
        final payloadMap = rawParams['payload'] is Map
            ? asJsonMap(rawParams['payload'])
            : const <String, dynamic>{};
        effectiveParams = <String, dynamic>{
          ...payloadMap,
          if (rawParams['session_id'] != null)
            'session_id': rawParams['session_id'],
          if (rawParams['seq'] != null) 'seq': rawParams['seq'],
          if (rawParams['replay_epoch'] != null)
            'replay_epoch': rawParams['replay_epoch'],
          if (rawParams['epoch'] != null) 'epoch': rawParams['epoch'],
          if (rawParams['authority_epoch'] != null)
            'authority_epoch': rawParams['authority_epoch'],
          if (rawParams['execution_generation'] != null)
            'execution_generation': rawParams['execution_generation'],
          if (rawParams['admission_id'] != null)
            'admission_id': rawParams['admission_id'],
        };
      } else {
        effectiveMethod = rawMethod;
        effectiveParams = rawParams;
      }

      if (effectiveMethod == HermesNotificationMethods.gatewayReady) {
        final ready = HermesGatewayReady.fromJson(effectiveParams);
        if (_readyCompleter != null && !_readyCompleter!.isCompleted) {
          _readyCompleter!.complete(ready);
        }
      } else if (effectiveMethod == HermesNotificationMethods.gatewayPing) {
        // Echo lightweight pong notification if server sends ping as notification.
        _sendRawJson(<String, dynamic>{
          'jsonrpc': '2.0',
          'method': 'client.pong',
          'params': <String, dynamic>{
            if (effectiveParams['ts'] != null) 'ts': effectiveParams['ts'],
          },
        });
      }

      final event =
          HermesGatewayEvent.fromNotification(effectiveMethod, effectiveParams);
      _processNotificationEvent(event);
      return;
    }

    if (!hasMethod && hasId) {
      // Response to an outbound Client -> Server RPC request.
      final rawId = msg['id'];
      final id = rawId is int ? rawId : int.tryParse(rawId.toString());
      if (id == null) return;
      final pending = _pendingRpcs.remove(id);
      if (pending == null) return;
      pending.timer.cancel();

      if (msg['error'] is Map) {
        final errMap = asJsonMap(msg['error']);
        final rpcCode = asIntOrNull(errMap['code']) ?? -32000;
        final errMsg = errMap['message']?.toString() ?? 'JSON-RPC error';
        pending.completer.completeError(
          HermesException(
            status: rpcCode == -32001 ? 401 : 400,
            code: 'hermes/rpc_error',
            rpcCode: rpcCode,
            message: errMsg,
            details: errMap['data'] ?? errMap,
          ),
        );
      } else {
        pending.completer.complete(msg['result']);
      }
    }
  }

  void _processNotificationEvent(HermesGatewayEvent event) {
    final sid = event.sessionId;
    if (sid != null) {
      if (event.epoch != null) {
        final prevEpoch = _sessionEpochs[sid];
        if (prevEpoch != null && prevEpoch != event.epoch) {
          _sessionEpochs[sid] = event.epoch!;
          _watermarks[sid] = event.seq ?? 0;
          _emitReplayTruncated(HermesReplayTruncatedEvent(
            sessionId: sid,
            previousEpoch: prevEpoch,
            newEpoch: event.epoch,
          ));
        } else {
          _sessionEpochs[sid] = event.epoch!;
        }
      }
      if (event.seq != null) {
        final current = _watermarks[sid];
        if (current == null || event.seq! > current) {
          _watermarks[sid] = event.seq!;
        }
      }
      final gen = event.executionGeneration ??
          asIntOrNull(event.params['execution_generation'] ?? event.params['generation']);
      if (gen != null) {
        final prevGen = _sessionGenerations[sid];
        if (prevGen == null || gen >= prevGen) {
          _sessionGenerations[sid] = gen;
        }
      }
      final rev = asIntOrNull(event.params['revision']);
      if (rev != null) {
        final prevRev = _sessionRevisions[sid];
        if (prevRev == null || rev >= prevRev) {
          _sessionRevisions[sid] = rev;
        }
      }
    }

    if (!_eventsController.isClosed) {
      _eventsController.add(event);
    }
  }

  void _dispatchServerRequest(HermesServerRequest request) {
    if (!_serverRequestsController.isClosed) {
      _serverRequestsController.add(request);
    }

    final handler = _reverseHandlers[request.method] ?? _fallbackReverseHandler;
    if (handler == null) {
      // CRITICAL: Immediately reject unhandled reverse requests with -32601
      // so Hermes Gateway NEVER blocks waiting up to 300 seconds!
      _sendRawJson(<String, dynamic>{
        'jsonrpc': '2.0',
        'id': request.id,
        'error': <String, dynamic>{
          'code': -32601,
          'message': 'Method not supported by client: ${request.method}',
        },
      });
      return;
    }

    Future<void>.microtask(() async {
      try {
        final result = await handler(request);
        _sendRawJson(<String, dynamic>{
          'jsonrpc': '2.0',
          'id': request.id,
          'result': result ?? const <String, dynamic>{},
        });
      } on HermesException catch (e) {
        _sendRawJson(<String, dynamic>{
          'jsonrpc': '2.0',
          'id': request.id,
          'error': <String, dynamic>{
            'code': e.rpcCode ?? -32000,
            'message': e.message,
          },
        });
      } catch (e) {
        _sendRawJson(<String, dynamic>{
          'jsonrpc': '2.0',
          'id': request.id,
          'error': <String, dynamic>{
            'code': -32000,
            'message': e.toString(),
          },
        });
      }
    });
  }

  // ---------------------------------------------------------------------------
  // Heartbeat, Watchdog & Reconnect State Machine
  // ---------------------------------------------------------------------------

  void _startHeartbeat(int gen) {
    _heartbeatTimer?.cancel();
    if (heartbeatInterval <= Duration.zero) return;
    _heartbeatTimer = Timer.periodic(heartbeatInterval, (_) async {
      if (gen != _connectionGen || !isConnected) return;
      try {
        await ping();
      } catch (_) {
        // Liveness watchdog or socket close handles recovery.
      }
    });
  }

  void _resetLivenessWatchdog(int gen) {
    _livenessTimer?.cancel();
    if (livenessTimeout <= Duration.zero) return;
    _livenessTimer = Timer(livenessTimeout, () {
      if (gen != _connectionGen || _manualDisconnect || _disposed) return;
      _closeSocketInternal(4008, 'liveness_timeout').ignore();
      _handleSocketClosed(gen, forcedCloseCode: 4008);
    });
  }

  void _stopTimers() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _livenessTimer?.cancel();
    _livenessTimer = null;
  }

  void _handleSocketClosed(int gen, {Object? error, int? forcedCloseCode}) {
    if (gen != _connectionGen) return;
    final closeCode = forcedCloseCode ?? _socket?.closeCode;
    _stopTimers();
    _socketSub?.cancel().ignore();
    _socketSub = null;
    _socket = null;

    if (_readyCompleter != null && !_readyCompleter!.isCompleted) {
      _readyCompleter!.completeError(
        HermesException(
          status: HermesWsCloseCode.isAuthFailure(closeCode) ? 401 : 0,
          code: 'hermes/ws_closed_before_ready',
          message: 'WebSocket closed before gateway.ready (code: $closeCode)',
          details: error,
        ),
      );
    }

    _failAllPendingRpcs(
      HermesException(
        status: HermesWsCloseCode.isAuthFailure(closeCode) ? 401 : 0,
        code: 'hermes/ws_disconnected',
        message: 'WebSocket disconnected (code: ${closeCode ?? 'unknown'})',
        details: error,
      ),
    );

    if (_manualDisconnect || _disposed) {
      _setPhase(HermesConnectionPhase.disconnected);
      return;
    }

    if (HermesWsCloseCode.isAuthFailure(closeCode)) {
      _handleAuthFailureReconnect(gen);
      return;
    }

    if (!autoReconnect) {
      _setPhase(HermesConnectionPhase.disconnected);
      return;
    }

    _scheduleReconnect(
      gen,
      extraDelay: HermesWsCloseCode.isRateLimited(closeCode)
          ? const Duration(seconds: 5)
          : Duration.zero,
    );
  }

  void _handleAuthFailureReconnect(int gen) {
    if (!authManager.credentials.hasRefreshToken) {
      _setPhase(HermesConnectionPhase.needsAuth);
      return;
    }
    _setPhase(HermesConnectionPhase.reconnecting);
    Future<void>.microtask(() async {
      try {
        await authManager.refreshAccessToken();
        if (gen != _connectionGen || _manualDisconnect || _disposed) return;
        if (autoReconnect) {
          await _openAndHandshake();
        }
      } on HermesException catch (e) {
        if (gen != _connectionGen || _manualDisconnect || _disposed) return;
        if (e.isUnauthorized || e.isForbidden) {
          _setPhase(HermesConnectionPhase.needsAuth);
        } else if (autoReconnect) {
          // Transient 5xx / timeout during refresh — keep credentials and retry!
          _scheduleReconnect(gen);
        }
      } catch (_) {
        if (gen != _connectionGen || _manualDisconnect || _disposed) return;
        if (autoReconnect) {
          _scheduleReconnect(gen);
        }
      }
    });
  }

  void _scheduleReconnect(int gen, {Duration extraDelay = Duration.zero}) {
    if (_manualDisconnect || _disposed || !autoReconnect) return;
    _setPhase(HermesConnectionPhase.reconnecting);
    _reconnectAttempt++;

    final factor = math.pow(2, math.min(_reconnectAttempt - 1, 6)).toDouble();
    final baseMs = (initialReconnectDelay.inMilliseconds * factor).round();
    final cappedMs = math.min(baseMs, maxReconnectDelay.inMilliseconds);
    final jitterMs = cappedMs > 0 ? _random.nextInt(math.max(1, cappedMs ~/ 3)) : 0;
    final delay = Duration(milliseconds: cappedMs + jitterMs) + extraDelay;

    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(delay, () async {
      if (gen != _connectionGen || _manualDisconnect || _disposed) return;
      try {
        await _openAndHandshake();
      } on HermesException catch (e) {
        if (_manualDisconnect || _disposed) return;
        if (e.isUnauthorized || e.isForbidden) {
          _handleAuthFailureReconnect(_connectionGen);
        } else {
          _scheduleReconnect(_connectionGen);
        }
      } catch (_) {
        if (_manualDisconnect || _disposed) return;
        _scheduleReconnect(_connectionGen);
      }
    });
  }

  Future<void> _closeSocketInternal([int? code, String? reason]) async {
    final sub = _socketSub;
    final sock = _socket;
    _socketSub = null;
    _socket = null;
    try {
      await sub?.cancel();
    } catch (_) {}
    try {
      await sock?.close(code, reason);
    } catch (_) {}
  }

  void _setPhase(HermesConnectionPhase next) {
    if (_phase == next) return;
    _phase = next;
    if (!_phaseController.isClosed) {
      _phaseController.add(next);
    }
  }

  void _emitReplayTruncated(HermesReplayTruncatedEvent event) {
    if (!_replayTruncatedController.isClosed) {
      _replayTruncatedController.add(event);
    }
  }

  // ---------------------------------------------------------------------------
  // Outbound JSON-RPC 2.0 Request / Notification API
  // ---------------------------------------------------------------------------

  /// Sends a JSON-RPC 2.0 request and resolves its `result`.
  Future<Object?> request(
    String method, [
    Map<String, dynamic> params = const <String, dynamic>{},
    Duration? timeoutOverride,
  ]) {
    if (_socket == null) {
      return Future<Object?>.error(
        const HermesException(
          status: 0,
          code: 'hermes/ws_not_connected',
          message: 'WebSocket is not connected',
        ),
      );
    }
    return _sendRpcInternal(method, params, timeoutOverride: timeoutOverride);
  }

  /// Sends a JSON-RPC 2.0 request expecting a JSON object result.
  Future<Map<String, dynamic>> requestMap(
    String method, [
    Map<String, dynamic> params = const <String, dynamic>{},
    Duration? timeoutOverride,
  ]) async {
    final res = await request(method, params, timeoutOverride);
    return asJsonMap(res);
  }

  /// Sends a fire-and-forget JSON-RPC 2.0 notification (no `id`).
  void notify(
    String method, [
    Map<String, dynamic> params = const <String, dynamic>{},
  ]) {
    _sendRawJson(<String, dynamic>{
      'jsonrpc': '2.0',
      'method': method,
      'params': params,
    });
  }

  Future<Object?> _sendRpcInternal(
    String method,
    Map<String, dynamic> params, {
    Duration? timeoutOverride,
  }) {
    final sock = _socket;
    if (sock == null) {
      return Future<Object?>.error(
        const HermesException(
          status: 0,
          code: 'hermes/ws_not_connected',
          message: 'WebSocket is not connected',
        ),
      );
    }
    final id = _nextRpcId++;
    final completer = Completer<Object?>();
    final effectiveTimeout = timeoutOverride ?? requestTimeout;
    final timer = Timer(effectiveTimeout, () {
      final pending = _pendingRpcs.remove(id);
      if (pending != null && !pending.completer.isCompleted) {
        pending.completer.completeError(
          HermesException(
            status: 0,
            code: 'hermes/rpc_timeout',
            message: 'JSON-RPC method "$method" timed out after ${effectiveTimeout.inSeconds}s',
          ),
        );
      }
    });

    _pendingRpcs[id] = _PendingRpc(completer: completer, timer: timer);
    _sendRawJson(<String, dynamic>{
      'jsonrpc': '2.0',
      'id': id,
      'method': method,
      'params': params,
    });
    return completer.future;
  }

  void _sendRawJson(Map<String, dynamic> payload) {
    final sock = _socket;
    if (sock == null) return;
    sock.sendText(jsonEncode(payload));
  }

  void _failAllPendingRpcs(HermesException error) {
    final entries = List<_PendingRpc>.from(_pendingRpcs.values);
    _pendingRpcs.clear();
    for (final p in entries) {
      p.timer.cancel();
      if (!p.completer.isCompleted) {
        p.completer.completeError(error);
      }
    }
  }

  // ---------------------------------------------------------------------------
  // Control Lane Convenience Methods (High-Priority Real-Time RPCs)
  // ---------------------------------------------------------------------------

  Future<Map<String, dynamic>> ping() async {
    if (_lastReady?.heartbeat == true) {
      try {
        return await requestMap('gateway.ping');
      } on HermesException catch (e) {
        if (e.rpcCode != -32601) rethrow;
      }
    }
    return requestMap('ping');
  }

  Future<Map<String, dynamic>> interruptSession(
    String sessionId, {
    int? executionGeneration,
  }) {
    final gen = executionGeneration ?? _sessionGenerations[sessionId];
    return requestMap('session.interrupt', <String, dynamic>{
      'session_id': sessionId,
      if (gen != null) 'execution_generation': gen,
    });
  }

  Future<Map<String, dynamic>> steerSession(
    String sessionId,
    String text, {
    String? profile,
    int? executionGeneration,
  }) {
    final gen = executionGeneration ?? _sessionGenerations[sessionId];
    return requestMap('session.steer', <String, dynamic>{
      'session_id': sessionId,
      'text': text,
      if (profile != null) 'profile': profile,
      if (gen != null) 'execution_generation': gen,
    });
  }

  Future<Map<String, dynamic>> redirectSession(
    String sessionId,
    String text, {
    String? profile,
    int? executionGeneration,
  }) {
    final gen = executionGeneration ?? _sessionGenerations[sessionId];
    return requestMap('session.redirect', <String, dynamic>{
      'session_id': sessionId,
      'text': text,
      if (profile != null) 'profile': profile,
      if (gen != null) 'execution_generation': gen,
    });
  }

  Future<Map<String, dynamic>> cancelPrompt(
    String sessionId, {
    String? promptId,
  }) =>
      requestMap('prompt.cancel', <String, dynamic>{
        'session_id': sessionId,
        if (promptId != null && promptId.isNotEmpty) 'admission_id': promptId,
      });

  Future<Map<String, dynamic>> replaceQueuedPrompt(
    String sessionId,
    String promptId,
    String text, {
    String? submissionId,
  }) =>
      requestMap('prompt.replace_queued', <String, dynamic>{
        'session_id': sessionId,
        'admission_id': promptId,
        'submission_id': submissionId ?? promptId,
        'text': text,
      });

  Future<Map<String, dynamic>> steerQueuedPrompt(
    String sessionId,
    String promptId,
  ) =>
      requestMap('prompt.steer_queued', <String, dynamic>{
        'session_id': sessionId,
        'admission_id': promptId,
      });

  Future<Map<String, dynamic>> approvalReceived(
    String requestId, {
    String? sessionId,
  }) =>
      requestMap('approval.received', <String, dynamic>{
        'request_id': requestId,
        if (sessionId != null) 'session_id': sessionId,
      });

  Future<Map<String, dynamic>> respondApproval(
    String requestId, {
    required String decision,
    String? sessionId,
    String? note,
    int? executionGeneration,
  }) {
    final gen = executionGeneration ??
        (sessionId != null ? _sessionGenerations[sessionId] : null);
    if (isCanonicalSessionAuthority && sessionId != null && gen != null) {
      return requestMap('approval.respond', <String, dynamic>{
        'session_id': sessionId,
        'execution_generation': gen,
        'prompt_id': requestId,
        'choice': decision,
      });
    }
    return requestMap('approval.respond', <String, dynamic>{
      'request_id': requestId,
      'prompt_id': requestId,
      'choice': decision,
      'decision': decision,
      if (sessionId != null) 'session_id': sessionId,
      if (gen != null) 'execution_generation': gen,
      if (note != null) 'note': note,
    });
  }

  Future<Map<String, dynamic>> lockClarify(
    String requestId, {
    String? sessionId,
    int? executionGeneration,
  }) {
    final gen = executionGeneration ??
        (sessionId != null ? _sessionGenerations[sessionId] : null);
    return requestMap('clarify.lock', <String, dynamic>{
      'request_id': requestId,
      'prompt_id': requestId,
      if (sessionId != null) 'session_id': sessionId,
      if (gen != null) 'execution_generation': gen,
    });
  }

  Future<Map<String, dynamic>> respondClarify(
    String requestId, {
    required Object answer,
    String? sessionId,
    int? executionGeneration,
  }) {
    final gen = executionGeneration ??
        (sessionId != null ? _sessionGenerations[sessionId] : null);
    if (isCanonicalSessionAuthority && sessionId != null && gen != null) {
      return requestMap('clarify.respond', <String, dynamic>{
        'session_id': sessionId,
        'execution_generation': gen,
        'prompt_id': requestId,
        'answers': answer,
      });
    }
    return requestMap('clarify.respond', <String, dynamic>{
      'request_id': requestId,
      'prompt_id': requestId,
      'answer': answer,
      'answers': answer,
      if (sessionId != null) 'session_id': sessionId,
      if (gen != null) 'execution_generation': gen,
    });
  }

  Future<Map<String, dynamic>> answerServerRequestRpc(
    String requestId,
    Map<String, dynamic> result,
  ) =>
      requestMap('server.request.answer', <String, dynamic>{
        'request_id': requestId,
        'result': result,
      });

  Future<Map<String, dynamic>> reportClientActivity({
    required bool active,
    String? sessionId,
  }) =>
      requestMap('client.activity', <String, dynamic>{
        'active': active,
        if (sessionId != null) 'session_id': sessionId,
      });
}

@immutable
class _PendingRpc {
  const _PendingRpc({required this.completer, required this.timer});

  final Completer<Object?> completer;
  final Timer timer;
}
