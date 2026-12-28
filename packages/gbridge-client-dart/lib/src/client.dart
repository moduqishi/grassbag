import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'agent_kernel_client.dart';
import 'bootstrap.dart';
import 'continued_question.dart';
import 'models.dart';
import 'transport.dart';
import 'vanilla_adapter.dart';
import 'vanilla_mux.dart';
import 'vanilla_normalizer.dart';

export 'agent_kernel_client.dart'
    show AgentKernelClient, AgentKernelStream, TemporaryModelChoice;

/// High-level typed client supporting BOTH:
/// 1) GrassBag's enhanced `/gbridge/v1` HTTP + WebSocket API (`dsh-gbridge` installed)
/// 2) Zero-plugin Direct Native Stock DSH (`POST /api/*` + `WS /api/remote.mux`) via
///    [enableVanillaDirectMode], so any remote machine running vanilla `dsh web`
///    works out of the box with full streaming chat, models, settings, workspaces & terminal!
class GbridgeClient implements AgentKernelClient {
  GbridgeClient(
    this.endpoint, {
    Duration? timeout,
    bool allowBadCertificates = false,
    String clientId = 'grassbag-flutter',
    int coalesceMs = 16,
    bool autoReconnect = true,
    void Function(String cookieHeader)? onCookieUpdated,
    math.Random? reconnectRandom,
  })  : _autoReconnect = autoReconnect,
        _reconnectRandom = reconnectRandom,
        _transport = GbridgeHttpTransport(
          endpoint,
          timeout: timeout,
          allowBadCertificates: allowBadCertificates,
          onCookieUpdated: onCookieUpdated,
        ) {
    _stream = GbridgeStreamClient(
      _transport,
      clientId: clientId,
      coalesceMs: coalesceMs,
      autoReconnect: autoReconnect,
      reconnectRandom: reconnectRandom,
    );
    _bootstrap = RemoteBootstrapClient(_transport);
  }

  static const String prefix = '/gbridge/v1';

  @override
  final HostEndpoint endpoint;
  final bool _autoReconnect;
  final math.Random? _reconnectRandom;
  final GbridgeHttpTransport _transport;
  late final GbridgeStreamClient _stream;
  late final RemoteBootstrapClient _bootstrap;
  VanillaDshAdapter? _vanilla;
  VanillaDshMuxEngine? _vanillaMux;
  StreamSubscription<WelcomeInfo>? _vanillaWelcomesSub;

  GbridgeHttpTransport get transport => _transport;
  @override
  GbridgeStreamClient get stream => _stream;
  RemoteBootstrapClient get bootstrap => _bootstrap;

  /// Whether this client is currently operating in zero-plugin direct stock DSH mode.
  @override
  bool get isVanillaDirect => _vanilla != null;

  @override
  String? get cookieHeader => _transport.cookieHeader;

  @override
  void setCookieHeader(String? cookie) => _transport.setCookieHeader(cookie);

  @override
  void setOnCookieUpdated(void Function(String cookieHeader)? callback) =>
      _transport.setOnCookieUpdated(callback);

  @override
  void clearPairCode() => _transport.clearPairCode();

  @override
  void evictAuthCookies() => _transport.evictDshAuthCookies();

  @override
  Map<String, String> buildAuthHeaders() => _transport.buildAuthHeaders();

  @override
  Future<Uint8List> requestAuthenticatedBytes(
    String method,
    String path, {
    Map<String, String>? query,
  }) =>
      _transport.requestBytes(method, path, query: query);

  /// Reset pooled HTTP keep-alive sockets (e.g. after Wi-Fi <-> cellular network transitions).
  @override
  void resetConnectionPool() {
    _transport.resetConnectionPool();
    _vanilla?.invalidateAllCaches(clearUnsupported: true);
  }

  /// Switch this client into zero-plugin direct stock DSH mode (`POST /api/*` + `WS /api/remote.mux`).
  Capabilities enableVanillaDirectMode({
    required String dshVersion,
    String? hostName,
    dynamic initialSessionsRaw,
  }) {
    if (_vanilla != null) {
      if (initialSessionsRaw != null) _vanilla!.seedInitialSessions(initialSessionsRaw);
      return _vanilla!.buildCapabilities();
    }
    final normalizer = VanillaDshNormalizer();
    late final VanillaDshAdapter adapter;
    final mux = VanillaDshMuxEngine(
      openSocket: _transport.openRawWebSocket,
      normalizer: normalizer,
      autoReconnect: _autoReconnect,
      reconnectRandom: _reconnectRandom,
      onAutoApprove: (clientId, eventId) async {
        await adapter.rpc(r'$events/result', {
          'clientId': clientId,
          'eventId': eventId,
          'outcome': const {'kind': 'result', 'value': 'allowed-once'},
        });
      },
      onPassWaterfall: (clientId, eventId) async {
        await adapter.rpc(r'$events/result', {
          'clientId': clientId,
          'eventId': eventId,
          'outcome': const {'kind': 'next'},
        });
      },
    );
    adapter = VanillaDshAdapter(
      transport: _transport,
      mux: mux,
      normalizer: normalizer,
      dshVersion: dshVersion,
      hostName: hostName,
    );
    if (initialSessionsRaw != null) {
      adapter.seedInitialSessions(initialSessionsRaw);
    }
    // Clear micro-caches & transient unsupported-domain flags whenever the mux reconnects!
    _vanillaWelcomesSub?.cancel();
    _vanillaWelcomesSub = mux.welcomes.listen((_) {
      adapter.invalidateAllCaches(clearUnsupported: true);
    });
    _vanillaMux = mux;
    _vanilla = adapter;
    _stream.attachVanillaMux(mux);
    return adapter.buildCapabilities();
  }

  // ---------------------------------------------------------------------------
  // Discovery, Auth & Bootstrap
  // ---------------------------------------------------------------------------
  Future<bool> exchangeAuthToken([String? token]) => _transport.exchangeAuthToken(token);

  Future<HostProbeResult> probeHost({bool includeBootstrap = false}) =>
      _bootstrap.probeHost(includeBootstrap: includeBootstrap);

  Future<Capabilities> getCapabilities() async {
    final v = _vanilla;
    if (v != null) return v.buildCapabilities();
    final json = await _transport.requestJson('GET', '$prefix/capabilities');
    return Capabilities.fromJson(json);
  }

  /// Single-round-trip cold-start payload (`capabilities`, `sessions`, `workspaces`,
  /// `models`, and fast local `account`) supported by `dsh-gbridge` >= 0.2.0.
  Future<Map<String, dynamic>> getBootstrap({bool includeArchived = true}) {
    if (_vanilla != null) {
      return Future.error(const GbridgeException(
        status: 501,
        code: 'gbridge/endpoint_unsupported',
        message: 'Bootstrap aggregate requires dsh-gbridge',
      ));
    }
    return _transport.requestJson(
      'GET',
      '$prefix/bootstrap',
      query: {if (!includeArchived) 'includeArchived': 'false'},
    );
  }

  Future<OverviewSnapshot> getOverview() async {
    final v = _vanilla;
    if (v != null) return v.getOverview();
    final json = await _transport.requestJson('GET', '$prefix/overview');
    return OverviewSnapshot.fromJson(json);
  }

  Future<WebTicket> createWebTicket({
    String? sessionId,
    String? navKind,
    String? navTarget,
  }) async {
    final v = _vanilla;
    if (v != null) {
      return v.createWebTicket(
        sessionId: sessionId,
        navKind: navKind,
        navTarget: navTarget,
      );
    }
    final json = await _transport.requestJson(
      'POST',
      '$prefix/web-ticket',
      body: {
        if (sessionId != null && sessionId.isNotEmpty) 'sessionId': sessionId,
        if (navKind != null && navKind.isNotEmpty) 'navKind': navKind,
        if (navTarget != null && navTarget.isNotEmpty) 'navTarget': navTarget,
      },
    );
    return WebTicket.fromJson(json);
  }

  @override
  Future<SessionSummary> createFallbackSession({
    String? workspaceId,
    String? title,
    bool ephemeral = false,
  }) =>
      _bootstrap.createVanillaSession(
        workspaceId: workspaceId,
        title: title,
        ephemeral: ephemeral,
      );

  @override
  Future<Map<String, dynamic>> sendFallbackPrompt(String sessionId, String text) =>
      _bootstrap.sendVanillaPrompt(sessionId, text);

  @override
  Future<Map<String, dynamic>> cancelFallbackSession(String sessionId) =>
      _bootstrap.cancelVanillaSession(sessionId);

  @override
  Future<Map<String, dynamic>> deleteFallbackSession(
    String sessionId, {
    bool ephemeral = false,
  }) =>
      _bootstrap.deleteVanillaSession(sessionId, ephemeral: ephemeral);

  @override
  Future<HelperInstallResult> installHelperBundle({
    String packageSpec = kOfficialGbridgeAcceleratedUrl,
    String? registryUrl,
    String? expectedSha256,
    String? officialReleaseTag,
    Future<Uint8List> Function(Uri uri)? fetchRemoteBytes,
    Duration pollTimeout = const Duration(seconds: 35),
    Duration pollInterval = const Duration(milliseconds: 900),
    void Function(String stage)? onProgress,
  }) {
    final fetcher = fetchRemoteBytes ??
        (Uri remoteUri) async {
          final origin = Uri(
            scheme: remoteUri.scheme,
            host: remoteUri.host,
            port: remoteUri.hasPort ? remoteUri.port : null,
          );
          final t = GbridgeHttpTransport(
            HostEndpoint.http(baseUri: origin),
            timeout: const Duration(seconds: 25),
          );
          try {
            return await t.requestBytes(
              'GET',
              remoteUri.path,
              query: remoteUri.queryParameters.isEmpty
                  ? null
                  : remoteUri.queryParameters,
            );
          } finally {
            t.close();
          }
        };
    return _bootstrap.installHelperBundleDetailed(
      packageSpec: packageSpec,
      registryUrl: registryUrl,
      expectedSha256: expectedSha256,
      officialReleaseTag: officialReleaseTag,
      fetchRemoteBytes: fetcher,
      pollTimeout: pollTimeout,
      pollInterval: pollInterval,
      onProgress: onProgress,
    );
  }

  // ---------------------------------------------------------------------------
  // SDUI v1
  // ---------------------------------------------------------------------------
  Future<List<SduiSurfaceMeta>> listSduiSurfaces() async {
    if (_vanilla != null) return const [];
    final json = await _transport.requestJson('GET', '$prefix/sdui/surfaces');
    return (json['surfaces'] as List<dynamic>?)
            ?.whereType<Map>()
            .map((m) => SduiSurfaceMeta.fromJson(Map<String, dynamic>.from(m)))
            .toList(growable: false) ??
        const [];
  }

  Future<SduiView> getSduiView(String viewId, {String? sessionId}) async {
    if (_vanilla != null) {
      throw const GbridgeException(
        status: 501,
        code: 'gbridge/endpoint_unsupported',
        message: 'SDUI views require dsh-gbridge on the remote host',
      );
    }
    final json = await _transport.requestJson(
      'GET',
      '$prefix/sdui/views/${Uri.encodeComponent(viewId)}',
      query: {if (sessionId != null) 'sessionId': sessionId},
    );
    return SduiView.fromJson(json);
  }

  Future<Map<String, dynamic>> invokeSduiAction(
    String viewId,
    String actionId, [
    Map<String, dynamic>? payload,
  ]) {
    if (_vanilla != null) {
      return Future.error(const GbridgeException(
        status: 501,
        code: 'gbridge/endpoint_unsupported',
        message: 'SDUI actions require dsh-gbridge on the remote host',
      ));
    }
    return _transport.requestJson(
      'POST',
      '$prefix/sdui/action',
      body: {
        'viewId': viewId,
        'actionId': actionId,
        if (payload != null) 'payload': payload,
      },
    );
  }

  // ---------------------------------------------------------------------------
  // Chat, Sessions & Interactions
  // ---------------------------------------------------------------------------
  Future<List<SessionSummary>> listSessions({
    String? workspaceId,
    bool includeArchived = false,
  }) async {
    final v = _vanilla;
    if (v != null) {
      return v.listSessions(workspaceId: workspaceId, includeArchived: includeArchived);
    }
    final json = await _transport.requestJson(
      'GET',
      '$prefix/sessions',
      query: {
        if (workspaceId != null) 'workspaceId': workspaceId,
        if (includeArchived) 'includeArchived': 'true',
      },
    );
    return (json['sessions'] as List<dynamic>?)
            ?.whereType<Map>()
            .map((m) => SessionSummary.fromJson(Map<String, dynamic>.from(m)))
            .toList(growable: false) ??
        const [];
  }

  Future<SessionSummary> createSession({
    String? workspaceId,
    String? cwd,
    String? title,
    String? presetId,
    String? permission,
    String? provider,
    String? model,
    String? reasoningEffort,
    bool ephemeral = false,
    TemporaryModelChoice? temporaryModel,
  }) async {
    final v = _vanilla;
    if (temporaryModel != null && (!ephemeral || v != null || temporaryModel.bootId.isEmpty)) {
      throw GbridgeException.ephemeralUnsupported;
    }
    if (v != null) {
      return v.createSession(
        workspaceId: workspaceId,
        cwd: cwd,
        title: title,
        presetId: presetId,
        permission: permission,
        provider: provider,
        model: model,
        reasoningEffort: reasoningEffort,
        ephemeral: ephemeral,
      );
    }
    final json = await _transport.requestJson(
      'POST',
      '$prefix/sessions',
      body: {
        if (!ephemeral && workspaceId != null) 'workspaceId': workspaceId,
        if (!ephemeral && cwd != null) 'cwd': cwd,
        if (!ephemeral && title != null) 'title': title,
        if (presetId != null) 'presetId': presetId,
        if (permission != null) 'permission': permission,
        if (provider != null && provider.isNotEmpty) 'provider': provider,
        if (model != null && model.isNotEmpty) 'model': model,
        if (reasoningEffort != null && reasoningEffort.isNotEmpty)
          'reasoningEffort': reasoningEffort,
        if (ephemeral) 'ephemeral': true,
      },
    );
    final raw = json['session'];
    final session = SessionSummary.fromJson(
      raw is Map<String, dynamic> ? raw : json,
    );
    // Some older bridges silently ignored ephemeral:true and returned a normal
    // session. Never upload, send to or delete an unacknowledged session.
    if (ephemeral &&
        (!session.ephemeral ||
            session.workspaceId != null ||
            !RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(session.id) ||
            session.id.startsWith('pending-session-') ||
            !RegExp(r'[/\\]ephem-[A-Za-z0-9_-]+$').hasMatch(session.cwd ?? ''))) {
      throw GbridgeException.ephemeralUnsupported;
    }
    if (temporaryModel != null) {
      final lease = session.raw['ephemeralLease'];
      if (lease is! String || !RegExp(r'^[A-Za-z0-9_-]{16,128}$').hasMatch(lease)) {
        throw GbridgeException.ephemeralUnsupported;
      }
      try {
        await selectTemporaryModel(session.id, lease: lease, choice: temporaryModel);
      } catch (_) {
        // The conversation has not been handed to the UI. Retire only this
        // verified lease. The bridge's orphan recovery covers lost responses.
        deleteSession(session.id, ephemeral: true, ephemeralLease: lease).ignore();
        rethrow;
      }
    }
    return session;
  }

  Future<List<Map<String, dynamic>>> searchSessions(String query, {int? limit}) async {
    final v = _vanilla;
    if (v != null) return v.searchSessions(query, limit: limit);
    final json = await _transport.requestJson(
      'GET',
      '$prefix/sessions/search',
      query: {
        'q': query,
        if (limit != null) 'limit': '$limit',
      },
    );
    return (json['results'] as List<dynamic>?)
            ?.whereType<Map>()
            .map((m) => Map<String, dynamic>.from(m))
            .toList(growable: false) ??
        const [];
  }

  Future<Map<String, dynamic>> patchSession(
    String sessionId, {
    String? title,
    bool? archived,
    bool? pinned,
  }) {
    final v = _vanilla;
    if (v != null) {
      return v.patchSession(sessionId, title: title, archived: archived, pinned: pinned);
    }
    return _transport.requestJson(
      'PATCH',
      '$prefix/sessions/${Uri.encodeComponent(sessionId)}',
      body: {
        if (title != null) 'title': title,
        if (archived != null) 'archived': archived,
        if (pinned != null) 'pinned': pinned,
      },
    );
  }

  Future<Map<String, dynamic>> deleteSession(
    String sessionId, {
    bool ephemeral = false,
    String? ephemeralLease,
  }) {
    final v = _vanilla;
    if (v != null) return v.deleteSession(sessionId, ephemeral: ephemeral);
    return _transport.requestJson(
      'DELETE',
      '$prefix/sessions/${Uri.encodeComponent(sessionId)}',
      query: ephemeral ? const {'ephemeral': 'true'} : null,
      body: ephemeral && ephemeralLease != null ? {'ephemeralLease': ephemeralLease} : null,
    );
  }

  /// Returns an affirmative idle receipt only; unavailable state is not idle.
  Future<bool> confirmIdleChatInput(String sessionId, {required bool ephemeral}) async {
    final direct = _vanilla;
    if (direct != null) {
      if (ephemeral) return false;
      final raw = await direct.rpc('session/state', {'request': {'sessionId': sessionId}});
      return raw is Map && raw['running'] == false &&
          raw['queue'] is List && (raw['queue'] as List).isEmpty &&
          raw['pendingInput'] is List && (raw['pendingInput'] as List).isEmpty;
    }
    final raw = await _transport.requestJson(
      'GET', '$prefix/sessions/${Uri.encodeComponent(sessionId)}/input-state',
      query: {if (ephemeral) 'ephemeral': 'true'},
    );
    return raw['sessionId'] == sessionId && raw['running'] == false &&
        raw['queued'] == 0 && raw['pendingInput'] == 0;
  }

  Future<TurnsPage> getSessionTurns(
    String sessionId, {
    int limit = 40,
    String? before,
    bool withProjections = true,
    Set<String> checkRequestIds = const {},
  }) async {
    final v = _vanilla;
    if (v != null) {
      return v.getSessionTurns(
        sessionId,
        limit: limit,
        before: before,
        withProjections: withProjections,
      );
    }
    final probes = checkRequestIds
        .where((id) => RegExp(r'^[a-zA-Z0-9_-]{1,128}$').hasMatch(id))
        .take(30)
        .join(',');
    final json = await _transport.requestJson(
      'GET',
      '$prefix/sessions/${Uri.encodeComponent(sessionId)}/turns',
      query: {
        'limit': '$limit',
        if (before != null) 'before': before,
        if (!withProjections) 'withProjections': 'false',
        if (probes.isNotEmpty) 'checkRequestIds': probes,
      },
    );
    return TurnsPage.fromJson(json);
  }

  Future<Map<String, dynamic>> getToolOutput(
    String sessionId,
    String callId, {
    int? beforeSeq,
  }) {
    final v = _vanilla;
    if (v != null) return v.getToolOutput(sessionId, callId, beforeSeq: beforeSeq);
    return _transport.requestJson(
      'GET',
      '$prefix/sessions/${Uri.encodeComponent(sessionId)}/tools/${Uri.encodeComponent(callId)}',
      query: {if (beforeSeq != null && beforeSeq > 0) 'beforeSeq': '$beforeSeq'},
    );
  }

  /// Metadata only. Never ask a normal page for evidence of a private turn
  /// and never treat an empty, failed or unrecognized response as delivery.
  Future<({bool current, bool accepted})> checkTemporaryOwner(
    String sessionId, {
    required String lease,
    String? requestId,
  }) async {
    if (_vanilla != null || lease.isEmpty) throw GbridgeException.ephemeralUnsupported;
    final json = await _transport.requestJson(
      'GET',
      '$prefix/sessions/${Uri.encodeComponent(sessionId)}/ephemeral',
      query: {if (requestId != null) 'requestId': requestId},
    );
    final current = json['v'] == 1 &&
        json['sessionId'] == sessionId &&
        json['ephemeral'] == true &&
        json['ephemeralLease'] == lease;
    return (
      current: current,
      accepted: current && requestId != null &&
          json['requestId'] == requestId && json['delivery'] == 'accepted',
    );
  }

  /// Send a user prompt with delivery mode: `auto` | `steer` | `queue` | `interrupt`.
  Future<Map<String, dynamic>> sendMessage(
    String sessionId, {
    required String text,
    String mode = 'auto',
    List<Map<String, dynamic>>? attachments,
    List<Map<String, dynamic>>? references,
    String? clientRequestId,
    bool? clearQueue,
    bool ephemeral = false,
    String? ephemeralLease,
  }) {
    final v = _vanilla;
    if (ephemeral && v != null) throw GbridgeException.ephemeralUnsupported;
    if (v != null) {
      return v.sendMessage(
        sessionId,
        text: text,
        mode: mode,
        attachments: attachments,
        references: references,
        clientRequestId: clientRequestId,
        clearQueue: clearQueue,
      );
    }
    return _transport.requestJson(
      'POST',
      '$prefix/sessions/${Uri.encodeComponent(sessionId)}/messages',
      query: ephemeral ? const {'ephemeral': 'true'} : null,
      body: {
        'text': text,
        'mode': mode,
        if (attachments != null) 'attachments': attachments,
        if (references != null) 'references': references,
        if (clientRequestId != null) 'clientRequestId': clientRequestId,
        if (ephemeral && ephemeralLease != null) 'ephemeralLease': ephemeralLease,
        if (clearQueue != null) 'clearQueue': clearQueue,
      },
    );
  }

  Future<Map<String, dynamic>> cancelSession(
    String sessionId, {
    bool clearQueue = false,
    bool ephemeral = false,
    String? ephemeralLease,
  }) async {
    final v = _vanilla;
    if (ephemeral && (v != null || clearQueue || ephemeralLease?.isNotEmpty != true) ||
        !ephemeral && ephemeralLease != null) {
      throw GbridgeException.ephemeralUnsupported;
    }
    if (v != null) return v.cancelSession(sessionId, clearQueue: clearQueue);
    return _transport.requestJson(
      'POST',
      '$prefix/sessions/${Uri.encodeComponent(sessionId)}/cancel',
      query: ephemeral ? const {'ephemeral': 'true'} : null,
      body: {
        if (clearQueue) 'clearQueue': true,
        if (ephemeral && ephemeralLease != null) 'ephemeralLease': ephemeralLease,
      },
    );
  }

  /// Enhanced plugin only. Never pass an unknown mutation to a legacy host
  /// and never emulate ordering by cancelling or posting a prompt.
  Future<bool> moveQueuedTurnFirst(
    String sessionId, {
    required String id,
    required List<String> expected,
    required String bootId,
    required bool ephemeral,
    String? ephemeralLease,
  }) async {
    if (_vanilla != null ||
        bootId.isEmpty ||
        expected.indexOf(id) < 1 ||
        (ephemeral && (ephemeralLease == null || ephemeralLease.isEmpty))) {
      return false;
    }
    final reply = await _transport.requestJson(
      'PATCH',
      '$prefix/sessions/${Uri.encodeComponent(sessionId)}/queue/next',
      query: ephemeral ? const {'ephemeral': 'true'} : null,
      body: {
        'itemId': id,
        'bootId': bootId,
        'expected': expected,
        if (ephemeral) 'ephemeralLease': ephemeralLease,
      },
    );
    final result = reply['result'];
    if (result is! Map || result['accepted'] != true) return false;
    final order = result['order'];
    final intended = [id, ...expected.where((item) => item != id)];
    if (order is! List || order.length != intended.length) return false;
    for (var i = 0; i < intended.length; i++) {
      if (order[i] != intended[i]) return false;
    }
    return true;
  }

  Future<Map<String, dynamic>> updateQueue(
    String sessionId,
    Map<String, dynamic> body, {
    bool ephemeral = false,
  }) {
    final v = _vanilla;
    if (ephemeral && v != null) throw GbridgeException.ephemeralUnsupported;
    if (v != null) return v.updateQueue(sessionId, body);
    return _transport.requestJson(
      'PATCH',
      '$prefix/sessions/${Uri.encodeComponent(sessionId)}/queue',
      query: ephemeral ? const {'ephemeral': 'true'} : null,
      body: body,
    );
  }

  Future<Map<String, dynamic>> forkSession(
    String sessionId, {
    String? turnId,
    int? atSeq,
    String? title,
    bool replaceEphemeral = false,
  }) {
    final v = _vanilla;
    if (v != null) {
      return v.forkSession(
        sessionId,
        turnId: turnId,
        atSeq: atSeq,
        title: title,
        replaceEphemeral: replaceEphemeral,
      );
    }
    return _transport.requestJson(
      'POST',
      '$prefix/sessions/${Uri.encodeComponent(sessionId)}/fork',
      body: {
        if (turnId != null) 'turnId': turnId,
        if (atSeq != null) 'atSeq': atSeq,
        if (title != null) 'title': title,
        if (replaceEphemeral) 'replaceEphemeral': true,
      },
    );
  }

  Future<Map<String, dynamic>> exportSessionMarkdown(String sessionId) {
    final v = _vanilla;
    if (v != null) return v.exportSessionMarkdown(sessionId);
    return _transport.requestJson(
      'GET',
      '$prefix/sessions/${Uri.encodeComponent(sessionId)}/export',
      query: const {'format': 'markdown'},
    );
  }

  Future<Uint8List> exportSessionZip(String sessionId, {bool includeDescendants = true}) {
    if (_vanilla != null) {
      return Future.error(const GbridgeException(
        status: 501,
        code: 'gbridge/endpoint_unsupported',
        message: 'ZIP export requires dsh-gbridge; use Markdown export in direct mode',
      ));
    }
    return _transport.requestBytes(
      'GET',
      '$prefix/sessions/${Uri.encodeComponent(sessionId)}/export',
      query: {if (!includeDescendants) 'includeDescendants': 'false'},
    );
  }

  Future<Map<String, dynamic>> listMessageFeedback(String sessionId) {
    final v = _vanilla;
    if (v != null) return v.listMessageFeedback(sessionId);
    return _transport.requestJson(
      'GET',
      '$prefix/sessions/${Uri.encodeComponent(sessionId)}/feedback',
    );
  }

  Future<Map<String, dynamic>> putMessageFeedback(
    String sessionId, {
    required String messageId,
    required String rating, // up | down | positive | negative
    String? comment,
    String? ifVersion,
  }) {
    final v = _vanilla;
    if (v != null) {
      return v.putMessageFeedback(
        sessionId,
        messageId: messageId,
        rating: rating,
        comment: comment,
        ifVersion: ifVersion,
      );
    }
    return _transport.requestJson(
      'PUT',
      '$prefix/sessions/${Uri.encodeComponent(sessionId)}/feedback',
      body: {
        'messageId': messageId,
        'rating': rating,
        if (comment != null) 'note': comment,
        if (ifVersion != null) 'ifVersion': ifVersion,
      },
    );
  }

  Future<Map<String, dynamic>> deleteMessageFeedback(
    String sessionId, {
    required String messageId,
    String? ifVersion,
  }) {
    final v = _vanilla;
    if (v != null) {
      return v.deleteMessageFeedback(sessionId, messageId: messageId, ifVersion: ifVersion);
    }
    return _transport.requestJson(
      'DELETE',
      '$prefix/sessions/${Uri.encodeComponent(sessionId)}/feedback',
      body: {
        'messageId': messageId,
        if (ifVersion != null) 'ifVersion': ifVersion,
      },
    );
  }

  Future<Map<String, dynamic>> getSessionReferences(String sessionId, {String query = ''}) {
    final v = _vanilla;
    if (v != null) return v.getSessionReferences(sessionId, query: query);
    return _transport.requestJson(
      'GET',
      '$prefix/sessions/${Uri.encodeComponent(sessionId)}/references',
      query: {if (query.isNotEmpty) 'q': query},
    );
  }

  Future<Map<String, dynamic>> listCommands({String? sessionId}) {
    final v = _vanilla;
    if (v != null) return v.listCommands(sessionId: sessionId);
    return _transport.requestJson(
      'GET',
      '$prefix/commands',
      query: {if (sessionId != null) 'sessionId': sessionId},
    );
  }

  Future<Map<String, dynamic>> listSkills({String? sessionId}) {
    final v = _vanilla;
    if (v != null) return v.listSkills(sessionId: sessionId);
    return _transport.requestJson(
      'GET',
      '$prefix/skills',
      query: {if (sessionId != null) 'sessionId': sessionId},
    );
  }

  Future<Uint8List> downloadAttachment(
    String attachmentId, {
    String? sessionId,
    String? mediaType,
    int? bytes,
    int? width,
    int? height,
  }) {
    final v = _vanilla;
    if (v != null) {
      return v.downloadAttachment(
        attachmentId,
        sessionId: sessionId,
        mediaType: mediaType,
        bytes: bytes,
        width: width,
        height: height,
      );
    }
    return _transport.requestBytes(
      'GET',
      '$prefix/attachments/${Uri.encodeComponent(attachmentId)}',
      query: {
        if (sessionId != null) 'sessionId': sessionId,
        if (mediaType != null && mediaType.isNotEmpty) 'mediaType': mediaType,
        if (bytes != null && bytes > 0) 'bytes': '$bytes',
        if (width != null && width > 0) 'width': '$width',
        if (height != null && height > 0) 'height': '$height',
      },
    );
  }

  Future<Map<String, dynamic>> getSessionGoals(String sessionId) {
    final v = _vanilla;
    if (v != null) return v.getSessionGoals(sessionId);
    return _transport.requestJson(
      'GET',
      '$prefix/sessions/${Uri.encodeComponent(sessionId)}/goals',
    );
  }

  Future<Map<String, dynamic>> mutateSessionGoal(
    String sessionId, {
    required String action, // create | edit | pause | resume | complete | clear
    Map<String, dynamic> payload = const {},
  }) {
    final v = _vanilla;
    if (v != null) return v.mutateSessionGoal(sessionId, action: action, payload: payload);
    return _transport.requestJson(
      'POST',
      '$prefix/sessions/${Uri.encodeComponent(sessionId)}/goals',
      body: {'action': action, ...payload},
    );
  }

  Future<Map<String, dynamic>> executeSlashCommand(
    String sessionId, {
    required String command,
    Map<String, dynamic>? args,
    bool ephemeral = false,
  }) {
    final v = _vanilla;
    if (ephemeral && v != null) throw GbridgeException.ephemeralUnsupported;
    if (v != null) return v.executeSlashCommand(sessionId, command: command, args: args);
    return _transport.requestJson(
      'POST',
      '$prefix/sessions/${Uri.encodeComponent(sessionId)}/commands',
      query: ephemeral ? const {'ephemeral': 'true'} : null,
      body: {
        'command': command,
        if (args != null) ...args,
      },
    );
  }

  Future<List<PendingInteraction>> listPendingInteractions() async {
    final v = _vanilla;
    if (v != null) return v.listPendingInteractions();
    final json = await _transport.requestJson('GET', '$prefix/interactions/pending');
    return (json['items'] as List<dynamic>?)
            ?.whereType<Map>()
            .map((m) => PendingInteraction.fromJson(Map<String, dynamic>.from(m)))
            .toList(growable: false) ??
        const [];
  }

  Future<Map<String, dynamic>> respondInteraction(
    String interactionId, {
    Object? decision,
    Object? answers,
    Map<String, dynamic>? outcome,
    String? sessionId,
    String? callId,
  }) async {
    final v = _vanilla;
    if (v != null) {
      return v.respondInteraction(
        interactionId,
        decision: decision,
        answers: answers,
        outcome: outcome,
        sessionId: sessionId,
        callId: callId,
      );
    }
    final receipt = await _transport.requestJson(
      'POST',
      '$prefix/interactions/${Uri.encodeComponent(interactionId)}/respond',
      body: {
        if (decision != null) 'decision': decision,
        if (answers != null) 'answers': answers,
        if (outcome != null) 'outcome': outcome,
        if (sessionId != null && sessionId.isNotEmpty) 'sessionId': sessionId,
        if (callId != null && callId.isNotEmpty) 'callId': callId,
      },
    );
    // Earlier bridges wrapped even result:false in a successful HTTP reply.
    if (receipt['continuedAnswer'] == true) {
      requireContinuedAnswerReceipt(receipt['id'] == interactionId ? receipt['result'] : null);
    }
    return receipt;
  }

  Future<Map<String, dynamic>> getPermissionsCatalog() {
    final v = _vanilla;
    if (v != null) return v.getPermissionsCatalog();
    return _transport.requestJson('GET', '$prefix/permissions/catalog');
  }

  // ---------------------------------------------------------------------------
  // Workspaces, Files, Terminals, Subagents, Jobs & Schedules
  // ---------------------------------------------------------------------------
  Future<Map<String, dynamic>> listWorkspaces() {
    final v = _vanilla;
    if (v != null) return v.listWorkspaces();
    return _transport.requestJson('GET', '$prefix/workspaces');
  }

  Future<Map<String, dynamic>> createWorkspace({required String path, String? name}) {
    final v = _vanilla;
    if (v != null) return v.createWorkspace(path: path, name: name);
    return _transport.requestJson(
      'POST',
      '$prefix/workspaces',
      body: {'path': path, if (name != null) 'name': name},
    );
  }

  Future<Map<String, dynamic>> patchWorkspace(
    String workspaceId, {
    String? name,
    String? beforeId,
  }) {
    final v = _vanilla;
    if (v != null) return v.patchWorkspace(workspaceId, name: name, beforeId: beforeId);
    return _transport.requestJson(
      'PATCH',
      '$prefix/workspaces/${Uri.encodeComponent(workspaceId)}',
      body: {
        if (name != null) 'name': name,
        if (beforeId != null) 'beforeId': beforeId,
      },
    );
  }

  Future<Map<String, dynamic>> deleteWorkspace(String workspaceId) {
    final v = _vanilla;
    if (v != null) return v.deleteWorkspace(workspaceId);
    return _transport.requestJson(
      'DELETE',
      '$prefix/workspaces/${Uri.encodeComponent(workspaceId)}',
    );
  }

  Future<Map<String, dynamic>> browseFs({String? path}) {
    final v = _vanilla;
    if (v != null) return v.browseFs(path: path);
    return _transport.requestJson(
      'GET',
      '$prefix/fs/browse',
      query: {if (path != null) 'path': path},
    );
  }

  Future<Map<String, dynamic>> mkdirFs({required String path, String? name}) {
    final v = _vanilla;
    if (v != null) return v.mkdirFs(path: path, name: name);
    return _transport.requestJson(
      'POST',
      '$prefix/fs/mkdir',
      body: {'path': path, if (name != null) 'name': name},
    );
  }

  Future<Uint8List> renderOfficePreview(String workspaceId, {required String path}) {
    if (_vanilla != null) {
      return Future.error(const GbridgeException(
        status: 501,
        code: 'gbridge/endpoint_unsupported',
        message: 'Office preview requires dsh-gbridge',
      ));
    }
    return _transport.requestBytes(
      'POST',
      '$prefix/workspaces/${Uri.encodeComponent(workspaceId)}/files/office-preview',
      query: {'path': path},
      bodyBytes: Uint8List.fromList(utf8.encode(jsonEncode({'path': path}))),
      contentType: 'application/json',
    );
  }

  Future<Map<String, dynamic>> listTerminalShells({String? sessionId}) {
    final v = _vanilla;
    if (v != null) return v.listTerminalShells(sessionId: sessionId);
    return _transport.requestJson(
      'GET',
      '$prefix/terminals/shells',
      query: {if (sessionId != null) 'sessionId': sessionId},
    );
  }

  Future<Map<String, dynamic>> patchTerminal(
    String terminalId, {
    String? sessionId,
    String? title,
    int? cols,
    int? rows,
    bool? retain,
  }) {
    final v = _vanilla;
    if (v != null) {
      return v.patchTerminal(
        terminalId,
        sessionId: sessionId,
        title: title,
        cols: cols,
        rows: rows,
        retain: retain,
      );
    }
    return _transport.requestJson(
      'PATCH',
      '$prefix/terminals/${Uri.encodeComponent(terminalId)}',
      body: {
        if (sessionId != null) 'sessionId': sessionId,
        if (title != null) 'title': title,
        if (cols != null) 'cols': cols,
        if (rows != null) 'rows': rows,
        if (retain != null) 'retain': retain,
      },
    );
  }

  Future<Map<String, dynamic>> getSessionProjections(String sessionId) {
    final v = _vanilla;
    if (v != null) return v.getSessionProjections(sessionId);
    return _transport.requestJson(
      'GET',
      '$prefix/sessions/${Uri.encodeComponent(sessionId)}/projections',
    );
  }

  Future<Map<String, dynamic>> promptSubagent(
    String subagentId, {
    required String text,
    String? parentSessionId,
    String delivery = 'steer',
  }) {
    final v = _vanilla;
    if (v != null) {
      return v.promptSubagent(
        subagentId,
        text: text,
        parentSessionId: parentSessionId,
        delivery: delivery,
      );
    }
    return _transport.requestJson(
      'POST',
      '$prefix/subagents/${Uri.encodeComponent(subagentId)}/prompt',
      body: {
        'text': text,
        'delivery': delivery,
        if (parentSessionId != null) 'parentSessionId': parentSessionId,
      },
    );
  }

  Future<Map<String, dynamic>> interruptSubagent(String subagentId, {String? parentSessionId}) {
    final v = _vanilla;
    if (v != null) return v.interruptSubagent(subagentId, parentSessionId: parentSessionId);
    return _transport.requestJson(
      'POST',
      '$prefix/subagents/${Uri.encodeComponent(subagentId)}/interrupt',
      body: {if (parentSessionId != null) 'parentSessionId': parentSessionId},
    );
  }

  Future<Map<String, dynamic>> listJobs({String? sessionId}) {
    final v = _vanilla;
    if (v != null) return v.listJobs(sessionId: sessionId);
    return _transport.requestJson(
      'GET',
      '$prefix/jobs',
      query: {if (sessionId != null) 'sessionId': sessionId},
    );
  }

  Future<Map<String, dynamic>> killJob(String jobId, {String? sessionId}) {
    final v = _vanilla;
    if (v != null) return v.killJob(jobId, sessionId: sessionId);
    return _transport.requestJson(
      'POST',
      '$prefix/jobs/${Uri.encodeComponent(jobId)}/kill',
      body: {if (sessionId != null) 'sessionId': sessionId},
    );
  }

  Future<Map<String, dynamic>> listSchedules() {
    final v = _vanilla;
    if (v != null) return v.listSchedules();
    return _transport.requestJson('GET', '$prefix/schedules');
  }

  Future<Map<String, dynamic>> createSchedule(Map<String, dynamic> body) {
    final v = _vanilla;
    if (v != null) return v.createSchedule(body);
    return _transport.requestJson('POST', '$prefix/schedules', body: body);
  }

  Future<Map<String, dynamic>> pruneInactiveSchedules() {
    final v = _vanilla;
    if (v != null) return v.pruneInactiveSchedules();
    return _transport.requestJson('POST', '$prefix/schedules/prune', body: const {});
  }

  Future<Map<String, dynamic>> getScheduleHistory(String scheduleId) {
    final v = _vanilla;
    if (v != null) return v.getScheduleHistory(scheduleId);
    return _transport.requestJson(
      'GET',
      '$prefix/schedules/${Uri.encodeComponent(scheduleId)}/history',
    );
  }

  Future<Map<String, dynamic>> patchSchedule(String scheduleId, Map<String, dynamic> body) {
    final v = _vanilla;
    if (v != null) return v.patchSchedule(scheduleId, body);
    return _transport.requestJson(
      'PATCH',
      '$prefix/schedules/${Uri.encodeComponent(scheduleId)}',
      body: body,
    );
  }

  Future<Map<String, dynamic>> deleteSchedule(String scheduleId) {
    if (_vanilla != null) {
      return _vanilla!.deleteSchedule(scheduleId);
    }
    return _transport.requestJson(
      'DELETE',
      '$prefix/schedules/${Uri.encodeComponent(scheduleId)}',
    );
  }

  Future<Map<String, dynamic>> runScheduleNow(String scheduleId) {
    final v = _vanilla;
    if (v != null) return v.runScheduleNow(scheduleId);
    return _transport.requestJson(
      'POST',
      '$prefix/schedules/${Uri.encodeComponent(scheduleId)}/run',
      body: const {},
    );
  }

  Future<Map<String, dynamic>> getWorkspaceFileTree(
    String workspaceId, {
    String? path,
    String? sessionId,
  }) {
    final v = _vanilla;
    if (v != null) return v.getWorkspaceFileTree(workspaceId, path: path, sessionId: sessionId);
    return _transport.requestJson(
      'GET',
      '$prefix/workspaces/${Uri.encodeComponent(workspaceId)}/files/tree',
      query: {
        if (path != null) 'path': path,
        if (sessionId != null) 'sessionId': sessionId,
      },
    );
  }

  Future<WorkspaceSearchResult> searchWorkspaceFiles(
    String workspaceId, {
    required String query,
    bool regex = false,
    bool caseSensitive = false,
    String? glob,
    int? maxResults,
    String? path,
    String? sessionId,
    Future<void>? cancelSignal,
  }) async {
    if (_vanilla != null) {
      throw const GbridgeException(
        status: 501,
        code: 'gbridge/endpoint_unsupported',
        message: '工作区全文搜索需要启用 GrassBag 桥接服务',
      );
    }
    final queryParams = <String, String>{
      'q': query,
      if (regex) 'regex': '1',
      if (caseSensitive) 'caseSensitive': '1',
      if (glob != null && glob.isNotEmpty) 'glob': glob,
      if (maxResults != null) 'maxResults': '$maxResults',
      if (path != null && path.isNotEmpty) 'path': path,
      if (sessionId != null && sessionId.isNotEmpty) 'sessionId': sessionId,
    };
    final reqPath = '$prefix/workspaces/${Uri.encodeComponent(workspaceId)}/files/search';
    final data = cancelSignal != null
        ? await _transport.requestJsonCancellable(
            'GET',
            reqPath,
            query: queryParams,
            cancelSignal: cancelSignal,
          )
        : await _transport.requestJson(
            'GET',
            reqPath,
            query: queryParams,
          );
    return WorkspaceSearchResult.fromJson(data);
  }

  Future<Map<String, dynamic>> readWorkspaceFile(
    String workspaceId,
    String path, {
    int? offset,
    int? limit,
    String? sessionId,
  }) {
    final v = _vanilla;
    if (v != null) {
      return v.readWorkspaceFile(
        workspaceId,
        path,
        offset: offset,
        limit: limit,
        sessionId: sessionId,
      );
    }
    return _transport.requestJson(
      'GET',
      '$prefix/workspaces/${Uri.encodeComponent(workspaceId)}/files/read',
      query: {
        'path': path,
        if (offset != null) 'offset': '$offset',
        if (limit != null) 'limit': '$limit',
        if (sessionId != null) 'sessionId': sessionId,
      },
    );
  }

  Future<Uint8List> readWorkspaceFileBytes(
    String workspaceId,
    String path, {
    String? sessionId,
  }) {
    final v = _vanilla;
    if (v != null) return v.readWorkspaceFileBytes(workspaceId, path, sessionId: sessionId);
    return _transport.requestBytes(
      'GET',
      '$prefix/workspaces/${Uri.encodeComponent(workspaceId)}/files/read',
      query: {
        'path': path,
        'binary': 'true',
        if (sessionId != null) 'sessionId': sessionId,
      },
    );
  }

  Future<Map<String, dynamic>> listWorkspaceArchive(
    String workspaceId,
    String path, {
    String? sessionId,
    int? maxEntries,
  }) {
    final v = _vanilla;
    if (v != null) {
      throw const GbridgeException(
        status: 501,
        code: 'gbridge/endpoint_unsupported',
        message: 'archive listing endpoint requires bridge mode',
      );
    }
    return _transport.requestJson(
      'GET',
      '$prefix/workspaces/${Uri.encodeComponent(workspaceId)}/files/archive/list',
      query: {
        'path': path,
        if (sessionId != null) 'sessionId': sessionId,
        if (maxEntries != null) 'maxEntries': '$maxEntries',
      },
    );
  }

  Future<Uint8List> readWorkspaceArchiveEntry(
    String workspaceId,
    String path, {
    required String entry,
    String? sessionId,
  }) {
    final v = _vanilla;
    if (v != null) {
      throw const GbridgeException(
        status: 501,
        code: 'gbridge/endpoint_unsupported',
        message: 'archive entry endpoint requires bridge mode',
      );
    }
    return _transport.requestBytes(
      'GET',
      '$prefix/workspaces/${Uri.encodeComponent(workspaceId)}/files/archive/entry',
      query: {
        'path': path,
        'entry': entry,
        if (sessionId != null) 'sessionId': sessionId,
      },
    );
  }

  Future<Map<String, dynamic>> getWorkspaceFileChanges(
    String workspaceId, {
    String? sessionId,
    String? scope,
  }) {
    final v = _vanilla;
    if (v != null) {
      return v.getWorkspaceFileChanges(workspaceId, sessionId: sessionId, scope: scope);
    }
    return _transport.requestJson(
      'GET',
      '$prefix/workspaces/${Uri.encodeComponent(workspaceId)}/files/changes',
      query: {
        if (sessionId != null) 'sessionId': sessionId,
        if (scope != null) 'scope': scope,
      },
    );
  }

  Future<Map<String, dynamic>> writeWorkspaceFile(
    String workspaceId, {
    required String path,
    required String content,
    String? encoding,
    num? expectedMtimeMs,
    bool createParents = true,
    String? sessionId,
  }) {
    if (_vanilla != null) {
      return Future.error(const GbridgeException(
        status: 501,
        code: 'gbridge/endpoint_unsupported',
        message: '代码编辑写盘需要启用 GrassBag 桥接服务',
      ));
    }
    return _transport.requestJson(
      'PUT',
      '$prefix/workspaces/${Uri.encodeComponent(workspaceId)}/files/content',
      body: {
        'path': path,
        'content': content,
        'createParents': createParents,
        if (encoding != null) 'encoding': encoding,
        if (expectedMtimeMs != null) 'expectedMtimeMs': expectedMtimeMs,
        if (sessionId != null) 'sessionId': sessionId,
      },
    );
  }

  Future<Map<String, dynamic>> mutateWorkspaceFile(
    String workspaceId, {
    required String action, // create | mkdir | rename | delete
    required String path,
    String? newPath,
    String? content,
    bool overwrite = false,
    bool recursive = true,
    String? sessionId,
  }) {
    if (_vanilla != null) {
      return Future.error(const GbridgeException(
        status: 501,
        code: 'gbridge/endpoint_unsupported',
        message: '文件增删重命名需要启用 GrassBag 桥接服务',
      ));
    }
    return _transport.requestJson(
      'POST',
      '$prefix/workspaces/${Uri.encodeComponent(workspaceId)}/files/mutate',
      body: {
        'action': action,
        'path': path,
        'overwrite': overwrite,
        'recursive': recursive,
        if (newPath != null) 'newPath': newPath,
        if (content != null) 'content': content,
        if (sessionId != null) 'sessionId': sessionId,
      },
    );
  }

  Future<Map<String, dynamic>> getWorkspaceGitStatus(
    String workspaceId, {
    String? sessionId,
  }) {
    if (_vanilla != null) {
      return Future.value(const {
        'v': 1,
        'status': {'isRepo': false},
      });
    }
    return _transport.requestJson(
      'GET',
      '$prefix/workspaces/${Uri.encodeComponent(workspaceId)}/git/status',
      query: {if (sessionId != null) 'sessionId': sessionId},
    );
  }

  Future<Map<String, dynamic>> stageWorkspaceGit(
    String workspaceId, {
    List<String>? paths,
    bool all = false,
    String? sessionId,
  }) {
    if (_vanilla != null) {
      return Future.error(const GbridgeException(
        status: 501,
        code: 'gbridge/endpoint_unsupported',
        message: 'Git 暂存需要启用 GrassBag 桥接服务',
      ));
    }
    return _transport.requestJson(
      'POST',
      '$prefix/workspaces/${Uri.encodeComponent(workspaceId)}/git/stage',
      body: {
        if (all) 'all': true,
        if (paths != null) 'paths': paths,
        if (sessionId != null) 'sessionId': sessionId,
      },
    );
  }

  Future<Map<String, dynamic>> unstageWorkspaceGit(
    String workspaceId, {
    List<String>? paths,
    bool all = false,
    String? sessionId,
  }) {
    if (_vanilla != null) {
      return Future.error(const GbridgeException(
        status: 501,
        code: 'gbridge/endpoint_unsupported',
        message: 'Git 取消暂存需要启用 GrassBag 桥接服务',
      ));
    }
    return _transport.requestJson(
      'POST',
      '$prefix/workspaces/${Uri.encodeComponent(workspaceId)}/git/unstage',
      body: {
        if (all) 'all': true,
        if (paths != null) 'paths': paths,
        if (sessionId != null) 'sessionId': sessionId,
      },
    );
  }

  Future<Map<String, dynamic>> discardWorkspaceGit(
    String workspaceId, {
    required List<String> paths,
    String? sessionId,
  }) {
    if (_vanilla != null) {
      return Future.error(const GbridgeException(
        status: 501,
        code: 'gbridge/endpoint_unsupported',
        message: 'Git 丢弃变更需要启用 GrassBag 桥接服务',
      ));
    }
    return _transport.requestJson(
      'POST',
      '$prefix/workspaces/${Uri.encodeComponent(workspaceId)}/git/discard',
      body: {
        'paths': paths,
        if (sessionId != null) 'sessionId': sessionId,
      },
    );
  }

  Future<Map<String, dynamic>> commitWorkspaceGit(
    String workspaceId, {
    required String message,
    bool stageAll = false,
    String? sessionId,
  }) {
    if (_vanilla != null) {
      return Future.error(const GbridgeException(
        status: 501,
        code: 'gbridge/endpoint_unsupported',
        message: 'Git 提交需要启用 GrassBag 桥接服务',
      ));
    }
    return _transport.requestJson(
      'POST',
      '$prefix/workspaces/${Uri.encodeComponent(workspaceId)}/git/commit',
      body: {
        'message': message,
        if (stageAll) 'stageAll': true,
        if (sessionId != null) 'sessionId': sessionId,
      },
    );
  }

  Future<Map<String, dynamic>> pushWorkspaceGit(
    String workspaceId, {
    String? remote,
    String? sessionId,
  }) {
    if (_vanilla != null) {
      return Future.error(const GbridgeException(
        status: 501,
        code: 'gbridge/endpoint_unsupported',
        message: 'Git 推送需要启用 GrassBag 桥接服务',
      ));
    }
    return _transport.requestJson(
      'POST',
      '$prefix/workspaces/${Uri.encodeComponent(workspaceId)}/git/push',
      body: {
        if (remote != null) 'remote': remote,
        if (sessionId != null) 'sessionId': sessionId,
      },
    );
  }

  Future<Map<String, dynamic>> checkoutWorkspaceGit(
    String workspaceId, {
    required String branch,
    bool create = false,
    String? sessionId,
  }) {
    if (_vanilla != null) {
      return Future.error(const GbridgeException(
        status: 501,
        code: 'gbridge/endpoint_unsupported',
        message: 'Git 分支切换需要启用 GrassBag 桥接服务',
      ));
    }
    return _transport.requestJson(
      'POST',
      '$prefix/workspaces/${Uri.encodeComponent(workspaceId)}/git/checkout',
      body: {
        'branch': branch,
        'create': create,
        if (sessionId != null) 'sessionId': sessionId,
      },
    );
  }

  Future<Map<String, dynamic>> listWorkspaceCheckpoints(
    String workspaceId, {
    String? sessionId,
  }) {
    if (_vanilla != null) {
      return Future.value(const {'v': 1, 'isRepo': false, 'checkpoints': <Object>[]});
    }
    return _transport.requestJson(
      'GET',
      '$prefix/workspaces/${Uri.encodeComponent(workspaceId)}/checkpoints',
      query: {if (sessionId != null) 'sessionId': sessionId},
    );
  }

  Future<Map<String, dynamic>> createWorkspaceCheckpoint(
    String workspaceId, {
    String? label,
    String? sessionId,
  }) {
    if (_vanilla != null) {
      return Future.error(const GbridgeException(
        status: 501,
        code: 'gbridge/endpoint_unsupported',
        message: '工作区代码快照需要启用 GrassBag 桥接服务',
      ));
    }
    return _transport.requestJson(
      'POST',
      '$prefix/workspaces/${Uri.encodeComponent(workspaceId)}/checkpoints',
      body: {
        if (label != null && label.isNotEmpty) 'label': label,
        if (sessionId != null) 'sessionId': sessionId,
      },
    );
  }

  Future<WorkspaceCheckpointDiffResult> getWorkspaceCheckpointDiff(
    String workspaceId,
    String checkpointId, {
    String? sessionId,
    Future<void>? cancelSignal,
  }) async {
    if (_vanilla != null) {
      throw const GbridgeException(
        status: 501,
        code: 'gbridge/endpoint_unsupported',
        message: '工作区代码快照差异预览需要启用 GrassBag 桥接服务',
      );
    }
    final reqPath =
        '$prefix/workspaces/${Uri.encodeComponent(workspaceId)}/checkpoints/${Uri.encodeComponent(checkpointId)}/diff';
    final queryParams = <String, String>{
      if (sessionId != null && sessionId.isNotEmpty) 'sessionId': sessionId,
    };
    final json = cancelSignal != null
        ? await _transport.requestJsonCancellable(
            'GET',
            reqPath,
            query: queryParams,
            cancelSignal: cancelSignal,
          )
        : await _transport.requestJson(
            'GET',
            reqPath,
            query: queryParams,
          );
    return WorkspaceCheckpointDiffResult.fromJson(json);
  }

  /// Shorthand alias for [getWorkspaceCheckpointDiff].
  Future<WorkspaceCheckpointDiffResult> getCheckpointDiff(
    String workspaceId,
    String checkpointId, {
    String? sessionId,
    Future<void>? cancelSignal,
  }) =>
      getWorkspaceCheckpointDiff(
        workspaceId,
        checkpointId,
        sessionId: sessionId,
        cancelSignal: cancelSignal,
      );

  Future<Map<String, dynamic>> restoreWorkspaceCheckpoint(
    String workspaceId, {
    required String checkpointId,
    List<String>? paths,
    bool skipAutoBackup = false,
    String? sessionId,
  }) {
    if (_vanilla != null) {
      return Future.error(const GbridgeException(
        status: 501,
        code: 'gbridge/endpoint_unsupported',
        message: '工作区代码快照回滚需要启用 GrassBag 桥接服务',
      ));
    }
    return _transport.requestJson(
      'POST',
      '$prefix/workspaces/${Uri.encodeComponent(workspaceId)}/checkpoints/restore',
      body: {
        'id': checkpointId,
        if (paths != null && paths.isNotEmpty) 'paths': paths,
        if (skipAutoBackup) 'skipAutoBackup': true,
        if (sessionId != null) 'sessionId': sessionId,
      },
    );
  }

  Future<Map<String, dynamic>> deleteWorkspaceCheckpoint(
    String workspaceId,
    String checkpointId, {
    String? sessionId,
  }) {
    if (_vanilla != null) {
      return Future.value(const {'v': 1, 'deleted': false});
    }
    return _transport.requestJson(
      'DELETE',
      '$prefix/workspaces/${Uri.encodeComponent(workspaceId)}/checkpoints/${Uri.encodeComponent(checkpointId)}',
      query: {if (sessionId != null) 'sessionId': sessionId},
    );
  }

  Future<Map<String, dynamic>> listListeningPorts() {
    if (_vanilla != null) {
      return Future.value(const {'v': 1, 'ports': <Object>[]});
    }
    return _transport.requestJson('GET', '$prefix/ports');
  }

  static String _encodePreviewSegment(String seg) {
    if (seg.isEmpty) return '';
    try {
      return Uri.encodeComponent(Uri.decodeComponent(seg));
    } catch (_) {
      return Uri.encodeComponent(seg);
    }
  }

  Future<PreviewHttpResult> proxyPreviewHttp(
    int port,
    String subPath, {
    String method = 'GET',
    Map<String, String>? query,
    String? rawQuery,
    Uint8List? bodyBytes,
    String? contentType,
  }) {
    if (_vanilla != null) {
      return Future.error(const GbridgeException(
        status: 501,
        code: 'gbridge/endpoint_unsupported',
        message: '实时端口预览需要启用 GrassBag 桥接服务',
      ));
    }
    final cleanSub = subPath.startsWith('/') ? subPath.substring(1) : subPath;
    final encodedSub = cleanSub.isEmpty
        ? ''
        : '/${cleanSub.split('/').map(_encodePreviewSegment).join('/')}';
    return _transport.requestPreview(
      method,
      '$prefix/preview/$port$encodedSub',
      query: query,
      rawQuery: rawQuery,
      bodyBytes: bodyBytes,
      contentType: contentType,
    );
  }

  Future<Map<String, dynamic>> uploadTemporaryFile(
    String sessionId, {
    required String lease,
    required String name,
    required String data,
  }) {
    if (_vanilla != null || sessionId.isEmpty || lease.isEmpty) {
      throw GbridgeException.ephemeralUnsupported;
    }
    return _transport.requestJson(
      'POST',
      '$prefix/uploads',
      query: {'ephemeral': 'true', 'sessionId': sessionId},
      body: {
        'ephemeralLease': lease,
        'request': {'name': name, 'data': data},
      },
    );
  }

  Future<Uint8List> uploadBinary(
    Uint8List bytes, {
    required String filename,
    String? sessionId,
    String contentType = 'application/octet-stream',
    bool ephemeral = false,
  }) {
    final v = _vanilla;
    if (ephemeral && v != null) throw GbridgeException.ephemeralUnsupported;
    if (v != null) {
      return v.uploadBinary(
        bytes,
        filename: filename,
        sessionId: sessionId,
        contentType: contentType,
      );
    }
    return _transport.requestBytes(
      'POST',
      '$prefix/uploads',
      query: {
        'filename': filename,
        if (ephemeral) 'ephemeral': 'true',
        if (sessionId != null) 'sessionId': sessionId,
      },
      bodyBytes: bytes,
      contentType: contentType,
    );
  }

  Future<Map<String, dynamic>> listTerminals({String? sessionId}) {
    final v = _vanilla;
    if (v != null) return v.listTerminals(sessionId: sessionId);
    return _transport.requestJson(
      'GET',
      '$prefix/terminals',
      query: {if (sessionId != null) 'sessionId': sessionId},
    );
  }

  Future<Map<String, dynamic>> createTerminal({
    String? cwd,
    String? shell,
    String? sessionId,
    int? cols,
    int? rows,
  }) {
    final v = _vanilla;
    if (v != null) {
      return v.createTerminal(
        cwd: cwd,
        shell: shell,
        sessionId: sessionId,
        cols: cols,
        rows: rows,
      );
    }
    return _transport.requestJson(
      'POST',
      '$prefix/terminals',
      body: {
        if (cwd != null) 'cwd': cwd,
        if (shell != null) 'shell': shell,
        if (sessionId != null) 'sessionId': sessionId,
        if (cols != null) 'cols': cols,
        if (rows != null) 'rows': rows,
      },
    );
  }

  Future<Map<String, dynamic>> closeTerminal(String terminalId, {String? sessionId}) {
    final v = _vanilla;
    if (v != null) return v.closeTerminal(terminalId, sessionId: sessionId);
    return _transport.requestJson(
      'DELETE',
      '$prefix/terminals/${Uri.encodeComponent(terminalId)}',
      query: {if (sessionId != null) 'sessionId': sessionId},
    );
  }

  Future<Map<String, dynamic>> setSessionPermission(String sessionId, String preset) async {
    final adapter = _vanilla;
    final response = adapter != null
        ? await adapter.setSessionPermission(sessionId, preset)
        : await _transport.requestJson(
            'PUT',
            '$prefix/sessions/${Uri.encodeComponent(sessionId)}/permission',
            body: {'preset': preset},
          );
    final envelope = response['result'];
    final outcome = envelope is Map ? envelope['result'] ?? envelope : null;
    if (response['ok'] == false || (outcome is Map &&
        (outcome['kind'] == 'error' || outcome['ok'] == false))) {
      throw GbridgeException(
        status: 422,
        code: 'gbridge/permission_error',
        message: outcome is Map
            ? (outcome['text']?.toString() ?? 'DSH 拒绝切换会话权限')
            : (response['text']?.toString() ?? 'DSH 拒绝切换会话权限'),
      );
    }
    return response;
  }

  // ---------------------------------------------------------------------------
  // Models, Presets, Settings, Plugins & CoT Translation
  // ---------------------------------------------------------------------------
  Future<Map<String, dynamic>> getModels({String? sessionId}) {
    final v = _vanilla;
    if (v != null) return v.getModels(sessionId: sessionId);
    return _transport.requestJson(
      'GET',
      '$prefix/models',
      query: {if (sessionId != null) 'sessionId': sessionId},
    );
  }

  Future<void> selectTemporaryModel(
    String sessionId, {
    required String lease,
    required TemporaryModelChoice choice,
  }) async {
    if (_vanilla != null || sessionId.isEmpty || lease.isEmpty || choice.bootId.isEmpty) {
      throw GbridgeException.ephemeralUnsupported;
    }
    final result = await _transport.requestJson(
      'PUT',
      '$prefix/sessions/${Uri.encodeComponent(sessionId)}/temporary-model',
      body: {
        'ephemeralLease': lease,
        'bootId': choice.bootId,
        'provider': choice.provider,
        'model': choice.model,
        if (choice.effortId.isNotEmpty) 'reasoningEffort': choice.effortId,
      },
    );
    final receipt = result['result'];
    final selected = receipt is Map ? receipt['selected'] : null;
    if (result['sessionId'] != sessionId || result['ephemeral'] != true ||
        selected is! Map || selected['provider'] != choice.provider ||
        selected['model'] != choice.model ||
        (selected['reasoningEffort'] ?? '') != choice.effortId) {
      throw const GbridgeException(status: 409, code: 'gbridge/model_unconfirmed',
          message: '主机未确认临时会话所选模型或思考深度');
    }
  }

  Future<Map<String, dynamic>> selectModel(String sessionId, Map<String, dynamic> body) {
    final v = _vanilla;
    if (v != null) return v.selectModel(sessionId, body);
    return _transport.requestJson(
      'PUT',
      '$prefix/sessions/${Uri.encodeComponent(sessionId)}/model',
      body: body,
    );
  }

  Future<Map<String, dynamic>> listPresets() {
    final v = _vanilla;
    if (v != null) return v.listPresets();
    return _transport.requestJson('GET', '$prefix/presets');
  }

  Future<Map<String, dynamic>> readPreset(String id) {
    final v = _vanilla;
    if (v != null) return v.readPreset(id);
    return _transport.requestJson('GET', '$prefix/presets/${Uri.encodeComponent(id)}');
  }

  Future<Map<String, dynamic>> importPreset(Map<String, dynamic> body) {
    if (_vanilla != null) {
      return Future.error(const GbridgeException(
        status: 501,
        code: 'gbridge/endpoint_unsupported',
        message: '本地预设导入需要在宿主机启用 dsh-gbridge 插件',
      ));
    }
    return _transport.requestJson('POST', '$prefix/presets/import', body: body);
  }

  Future<Map<String, dynamic>> createPreset(Map<String, dynamic> body) {
    if (_vanilla != null) {
      return Future.error(const GbridgeException(
        status: 501,
        code: 'gbridge/endpoint_unsupported',
        message: '创建本地预设需要在宿主机启用 dsh-gbridge 插件',
      ));
    }
    return _transport.requestJson('POST', '$prefix/presets', body: body);
  }

  Future<Map<String, dynamic>> updatePreset(String id, Map<String, dynamic> body) {
    if (_vanilla != null) {
      return Future.error(const GbridgeException(
        status: 501,
        code: 'gbridge/endpoint_unsupported',
        message: '编辑本地预设需要在宿主机启用 dsh-gbridge 插件',
      ));
    }
    return _transport.requestJson(
      'PUT',
      '$prefix/presets/${Uri.encodeComponent(id)}',
      body: body,
    );
  }

  Future<Map<String, dynamic>> deletePreset(String id) {
    if (_vanilla != null) {
      return Future.error(const GbridgeException(
        status: 501,
        code: 'gbridge/endpoint_unsupported',
        message: '删除本地预设需要在宿主机启用 dsh-gbridge 插件',
      ));
    }
    return _transport.requestJson(
      'DELETE',
      '$prefix/presets/${Uri.encodeComponent(id)}',
    );
  }

  Future<Uint8List> exportPresetZip(String id) {
    if (_vanilla != null) {
      return Future.error(const GbridgeException(
        status: 501,
        code: 'gbridge/endpoint_unsupported',
        message: '导出预设压缩包需要在宿主机启用 dsh-gbridge 插件',
      ));
    }
    return _transport.requestBytes(
      'GET',
      '$prefix/presets/${Uri.encodeComponent(id)}/export',
    );
  }

  Future<Uint8List> exportAllPresetsZip() {
    if (_vanilla != null) {
      return Future.error(const GbridgeException(
        status: 501,
        code: 'gbridge/endpoint_unsupported',
        message: '批量导出预设压缩包需要在宿主机启用 dsh-gbridge 插件',
      ));
    }
    return _transport.requestBytes('GET', '$prefix/presets/export-all');
  }

  Future<Map<String, dynamic>> selectPreset(Map<String, dynamic> body) {
    final v = _vanilla;
    if (v != null) return v.selectPreset(body);
    return _transport.requestJson('POST', '$prefix/presets/select', body: body);
  }

  Future<Map<String, dynamic>> getSettingsSchema({bool forceFresh = false}) {
    final v = _vanilla;
    if (v != null) return v.getSettingsSchema(forceFresh: forceFresh);
    return _transport.requestJson('GET', '$prefix/settings/schema', query: forceFresh ? const {'fresh': 'true'} : null);
  }

  Future<Map<String, dynamic>> getSettingsManifest() {
    final v = _vanilla;
    if (v != null) return v.getSettingsManifest();
    return _transport.requestJson('GET', '$prefix/settings/manifest');
  }

  Future<Map<String, dynamic>> checkSystemUpdate() {
    if (_vanilla != null) {
      return Future.value(const {
        'v': 1, 'hasUpdate': false, 'directMode': true,
        'error': 'DSH 直连未提供核心更新检测，请在主机上检查。',
      });
    }
    return _transport.requestJson('GET', '$prefix/system/check-update');
  }

  Future<Map<String, dynamic>> organizeWorkspacesByCwd() {
    if (_vanilla != null) {
      return Future.value(const {'v': 1, 'ok': true, 'created': 0});
    }
    return _transport.requestJson('POST', '$prefix/workspaces/organize-by-cwd', body: const {});
  }

  Future<Map<String, dynamic>> attachSessionToWorkspace(String workspaceId, String sessionId) {
    final v = _vanilla;
    if (v != null) return v.attachSessionToWorkspace(workspaceId, sessionId);
    return _transport.requestJson(
      'POST',
      '$prefix/workspaces/${Uri.encodeComponent(workspaceId)}/attach-session',
      body: {'sessionId': sessionId},
    );
  }

  Future<Map<String, dynamic>> patchSettings(Map<String, dynamic> patch) {
    final v = _vanilla;
    if (v != null) return v.patchSettings(patch);
    return _transport.requestJson('PATCH', '$prefix/settings', body: patch);
  }

  Future<Map<String, dynamic>> listPluginBundles() {
    final v = _vanilla;
    if (v != null) return v.listPluginBundles();
    return _transport.requestJson('GET', '$prefix/plugins/bundles');
  }

  Future<Map<String, dynamic>> listPluginEntries() {
    final v = _vanilla;
    if (v != null) return v.listPluginEntries();
    return _transport.requestJson('GET', '$prefix/plugins/entries');
  }

  Future<Map<String, dynamic>> listPluginInventory() {
    final v = _vanilla;
    if (v != null) return v.listPluginInventory();
    return _transport.requestJson('GET', '$prefix/plugins/inventory');
  }

  Future<Map<String, dynamic>> listPluginRegistries() {
    final v = _vanilla;
    if (v != null) return v.listPluginRegistries();
    return _transport.requestJson('GET', '$prefix/plugins/registries');
  }

  Future<Map<String, dynamic>> inspectPlugin(Map<String, dynamic> body) {
    final v = _vanilla;
    if (v != null) return v.inspectPlugin(body);
    return _transport.requestJson('POST', '$prefix/plugins/inspect', body: body);
  }

  Future<Map<String, dynamic>> installPlugin(Map<String, dynamic> body) {
    final v = _vanilla;
    if (v != null) return v.installPlugin(body);
    return _transport.requestJson('POST', '$prefix/plugins/install', body: body);
  }

  Future<Map<String, dynamic>> cancelPluginInstall(String requestId) {
    final v = _vanilla;
    if (v != null) return v.cancelPluginInstall(requestId);
    return _transport.requestJson(
      'POST',
      '$prefix/plugins/install/${Uri.encodeComponent(requestId)}/cancel',
      body: const {},
    );
  }

  Future<Map<String, dynamic>> setPluginBundleEnabled(String name, bool enabled) {
    final v = _vanilla;
    if (v != null) return v.setPluginBundleEnabled(name, enabled);
    return _transport.requestJson(
      'PATCH',
      '$prefix/plugins/bundles/${Uri.encodeComponent(name)}',
      body: {'enabled': enabled},
    );
  }

  Future<Map<String, dynamic>> setPluginEntryEnabled(String id, bool enabled) {
    final v = _vanilla;
    if (v != null) return v.setPluginEntryEnabled(id, enabled);
    return _transport.requestJson(
      'PATCH',
      '$prefix/plugins/entries/${Uri.encodeComponent(id)}',
      body: {'enabled': enabled},
    );
  }

  Future<Map<String, dynamic>> removePluginBundle(String name) {
    final v = _vanilla;
    if (v != null) return v.removePluginBundle(name);
    return _transport.requestJson(
      'DELETE',
      '$prefix/plugins/bundles/${Uri.encodeComponent(name)}',
    );
  }

  Future<Map<String, dynamic>> listDynamicCordis() {
    final v = _vanilla;
    if (v != null) return v.listDynamicCordis();
    return _transport.requestJson('GET', '$prefix/cordis/dynamic');
  }

  Future<Map<String, dynamic>> dynamicCordisAction(String id, String action, {String? agentId}) {
    final v = _vanilla;
    if (v != null) return v.dynamicCordisAction(id, action, agentId: agentId);
    return _transport.requestJson(
      'POST',
      '$prefix/cordis/dynamic/${Uri.encodeComponent(id)}/${Uri.encodeComponent(action)}',
      body: {if (agentId != null && agentId.isNotEmpty) 'agentId': agentId},
    );
  }

  Future<Map<String, dynamic>> listProviders() {
    final v = _vanilla;
    if (v != null) return v.listProviders();
    return _transport.requestJson('GET', '$prefix/providers');
  }

  Future<Map<String, dynamic>> discoverProviderModels(Map<String, dynamic> body) {
    final v = _vanilla;
    if (v != null) return v.discoverProviderModels(body);
    return _transport.requestJson('POST', '$prefix/providers/discover', body: body);
  }

  Future<Map<String, dynamic>> getModelsAutocomplete({
    String? settingsNs,
    String? provider,
    String? query,
    String? baseUrl,
    bool overwrite = false,
    bool refresh = false,
  }) {
    if (_vanilla != null) {
      return Future.error(const GbridgeException(
        status: 501,
        code: 'gbridge/endpoint_unsupported',
        message: 'models.dev host autocomplete requires dsh-gbridge',
      ));
    }
    return _transport.requestJson(
      'GET',
      '$prefix/models/autocomplete',
      query: {
        if (settingsNs != null && settingsNs.isNotEmpty) 'settingsNs': settingsNs,
        if (provider != null && provider.isNotEmpty) 'provider': provider,
        if (query != null && query.isNotEmpty) 'q': query,
        if (baseUrl != null && baseUrl.isNotEmpty) 'baseURL': baseUrl,
        if (overwrite) 'overwrite': '1',
        if (refresh) 'refresh': '1',
      },
    );
  }

  Future<Map<String, dynamic>> applyModelsAutocomplete(Map<String, dynamic> body) {
    if (_vanilla != null) {
      return Future.error(const GbridgeException(
        status: 501,
        code: 'gbridge/endpoint_unsupported',
        message: 'models.dev host autocomplete requires dsh-gbridge',
      ));
    }
    return _transport.requestJson('POST', '$prefix/models/autocomplete', body: body);
  }

  Future<Map<String, dynamic>> completeAccountSignInCallback(String callbackUrl) {
    final v = _vanilla;
    if (v != null) return v.completeAccountSignInCallback(callbackUrl);
    return accountAction('completeCallback', {'callbackUrl': callbackUrl});
  }

  Future<Map<String, dynamic>> getAccount({bool fast = false}) {
    final v = _vanilla;
    if (v != null) return v.getAccount(fast: fast);
    return _transport.requestJson(
      'GET',
      '$prefix/account',
      query: fast ? const {'fast': '1'} : null,
    );
  }

  Future<Map<String, dynamic>> accountAction(String action, [Map<String, dynamic> body = const {}]) {
    final v = _vanilla;
    if (v != null) return v.accountAction(action, body);
    return _transport.requestJson(
      'POST',
      '$prefix/account/${Uri.encodeComponent(action)}',
      body: body,
    );
  }

  Future<Map<String, dynamic>> listMcpServers() {
    final v = _vanilla;
    if (v != null) return v.listMcpServers();
    return _transport.requestJson('GET', '$prefix/mcp');
  }

  Future<Map<String, dynamic>> mcpAction(String name, String action) {
    final v = _vanilla;
    if (v != null) return v.mcpAction(name, action);
    return _transport.requestJson(
      'POST',
      '$prefix/mcp/${Uri.encodeComponent(name)}/${Uri.encodeComponent(action)}',
      body: const {},
    );
  }

  Future<Map<String, dynamic>> listWebProviders() {
    final v = _vanilla;
    if (v != null) return v.listWebProviders();
    return _transport.requestJson('GET', '$prefix/web/providers');
  }

  Future<Map<String, dynamic>> listPluginMarketIndexes() {
    final v = _vanilla;
    if (v != null) return v.listPluginMarketIndexes();
    return _transport.requestJson('GET', '$prefix/plugins/market/indexes');
  }

  Future<Map<String, dynamic>> setPluginMarketIndexes(List<String> urls) {
    final v = _vanilla;
    if (v != null) return v.setPluginMarketIndexes(urls);
    return _transport.requestJson(
      'PUT',
      '$prefix/plugins/market/indexes',
      body: {'urls': urls},
    );
  }

  Future<Map<String, dynamic>> searchPluginMarket(Map<String, dynamic> body) {
    final v = _vanilla;
    if (v != null) return v.searchPluginMarket(body);
    return _transport.requestJson('POST', '$prefix/plugins/market/search', body: body);
  }

  Future<Map<String, dynamic>> readPluginMarketDetail(Map<String, dynamic> body) {
    final v = _vanilla;
    if (v != null) return v.readPluginMarketDetail(body);
    return _transport.requestJson('POST', '$prefix/plugins/market/detail', body: body);
  }

  Future<Map<String, dynamic>> readPluginBundleDetail(
    String name, {
    String language = 'zh-CN',
    bool refresh = false,
  }) {
    final v = _vanilla;
    if (v != null) {
      return v.readPluginBundleDetail(name, language: language, refresh: refresh);
    }
    return _transport.requestJson(
      'GET',
      '$prefix/plugins/bundle-detail',
      query: {
        'name': name,
        'lang': language,
        if (refresh) 'refresh': '1',
      },
    );
  }

  Future<Uint8List> readPluginDetailFile({
    required String bundle,
    String document = 'README.md',
    required String path,
  }) {
    if (_vanilla != null) {
      return Future.error(const GbridgeException(
        status: 501,
        code: 'gbridge/endpoint_unsupported',
        message: 'Plugin detail asset reading requires dsh-gbridge',
      ));
    }
    return _transport.requestBytes(
      'GET',
      '$prefix/plugins/detail-file',
      query: {
        'bundle': bundle,
        'document': document,
        'path': path,
      },
    );
  }

  Future<Map<String, dynamic>> listPluginVersions(String name, {String? registry}) {
    final v = _vanilla;
    if (v != null) return v.listPluginVersions(name, registry: registry);
    return _transport.requestJson(
      'GET',
      '$prefix/plugins/bundle-versions',
      query: {
        'name': name,
        if (registry != null && registry.isNotEmpty) 'registry': registry,
      },
    );
  }

  Future<Map<String, dynamic>> probeFastestPluginRegistry() {
    final v = _vanilla;
    if (v != null) return v.probeFastestPluginRegistry();
    return _transport.requestJson('GET', '$prefix/plugins/registries/fastest');
  }

  Future<Map<String, dynamic>> listPluginClientModules() {
    if (_vanilla != null) {
      return Future.value(const {'v': 1, 'webUiMounted': true, 'plugins': []});
    }
    return _transport.requestJson('GET', '$prefix/plugins/client-modules');
  }

  Future<Map<String, dynamic>> updatePluginBundle(
    String name, {
    String version = 'latest',
    Map<String, dynamic>? options,
  }) {
    final v = _vanilla;
    if (v != null) return v.updatePluginBundle(name, version: version, options: options);
    return _transport.requestJson(
      'POST',
      '$prefix/plugins/bundles/${Uri.encodeComponent(name)}/update',
      body: {
        'version': version,
        if (options != null && options.isNotEmpty) 'options': options,
      },
    );
  }

  Future<Map<String, dynamic>> getPluginAutoUpdateStatus({bool check = false}) {
    final v = _vanilla;
    if (v != null) return v.getPluginAutoUpdateStatus(check: check);
    return _transport.requestJson(
      'GET',
      '$prefix/system/plugin-updates',
      query: {if (check) 'check': 'true'},
    );
  }

  Future<Map<String, dynamic>> setPluginAutoUpdateConfig({
    bool? autoUpdateBridge,
    bool? autoUpdatePlugins,
  }) {
    final v = _vanilla;
    if (v != null) {
      return v.setPluginAutoUpdateConfig(
        autoUpdateBridge: autoUpdateBridge,
        autoUpdatePlugins: autoUpdatePlugins,
      );
    }
    return _transport.requestJson(
      'PATCH',
      '$prefix/system/plugin-updates',
      body: {
        if (autoUpdateBridge != null) 'autoUpdateBridge': autoUpdateBridge,
        if (autoUpdatePlugins != null) 'autoUpdatePlugins': autoUpdatePlugins,
      },
    );
  }

  Future<Map<String, dynamic>> applyPluginAutoUpdates({
    String target = 'all',
    List<String>? names,
    bool force = false,
  }) {
    final v = _vanilla;
    if (v != null) {
      return v.applyPluginAutoUpdates(target: target, names: names, force: force);
    }
    return _transport.requestJson(
      'POST',
      '$prefix/system/plugin-updates/apply',
      body: {
        'target': target,
        if (names != null && names.isNotEmpty) 'names': names,
        if (force) 'force': true,
      },
    );
  }

  Future<Map<String, dynamic>> setTeamMode(String sessionId, bool enabled) {
    final v = _vanilla;
    if (v != null) return v.setTeamMode(sessionId, enabled);
    return _transport.requestJson(
      'POST',
      '$prefix/sessions/${Uri.encodeComponent(sessionId)}/team',
      body: {'enabled': enabled},
    );
  }

  Future<Map<String, dynamic>> getCredentials({List<String>? refs}) {
    final v = _vanilla;
    if (v != null) return v.getCredentials(refs: refs);
    return _transport.requestJson(
      'GET',
      '$prefix/credentials',
      query: {if (refs != null && refs.isNotEmpty) 'refs': refs.join(',')},
    );
  }

  Future<Map<String, dynamic>> setCredential(Map<String, dynamic> body) {
    final v = _vanilla;
    if (v != null) return v.setCredential(body);
    return _transport.requestJson('PUT', '$prefix/credentials', body: body);
  }

  Future<Map<String, dynamic>> unsetCredential(Map<String, dynamic> body) {
    final v = _vanilla;
    if (v != null) return v.unsetCredential(body);
    return _transport.requestJson('DELETE', '$prefix/credentials', body: body);
  }

  Future<Map<String, dynamic>> listSubscriptions() {
    final v = _vanilla;
    if (v != null) return v.listSubscriptions();
    return _transport.requestJson('GET', '$prefix/auth/subscriptions');
  }

  Future<Map<String, dynamic>> subscriptionAction(String action, Map<String, dynamic> body) {
    final v = _vanilla;
    if (v != null) return v.subscriptionAction(action, body);
    return _transport.requestJson(
      'POST',
      '$prefix/auth/subscriptions/${Uri.encodeComponent(action)}',
      body: body,
    );
  }

  Future<Map<String, dynamic>> getAuthUsage() {
    final v = _vanilla;
    if (v != null) return v.getAuthUsage();
    return _transport.requestJson('GET', '$prefix/auth/usage');
  }

  Future<Map<String, dynamic>> getSpeechConfig() {
    if (_vanilla != null) return _vanilla!.getSpeechConfig();
    return _transport.requestJson('GET', '$prefix/speech/config');
  }

  Future<Map<String, dynamic>> updateSpeechConfig(Map<String, dynamic> body) {
    if (_vanilla != null) return _vanilla!.updateSpeechConfig(body);
    return _transport.requestJson('PUT', '$prefix/speech/config', body: body);
  }

  Future<Map<String, dynamic>> transcribeSpeech(Map<String, dynamic> body) {
    if (_vanilla != null) return _vanilla!.transcribeSpeech(body);
    return _transport.requestJson('POST', '$prefix/speech/transcribe', body: body);
  }

  Future<Map<String, dynamic>> translateCot(String text, {String targetLang = 'zh-CN'}) {
    if (_vanilla != null) return _vanilla!.translateCot(text, targetLang: targetLang);
    return _transport.requestJson(
      'POST',
      '$prefix/tools/translate-cot',
      body: {'text': text, 'targetLanguage': targetLang, 'targetLang': targetLang},
    );
  }

  /// Pushes the device's installed Mini-Apps & enabled AI Skills catalog to `dsh-gbridge`
  /// so DSH agents can discover and invoke Mini-App Skills directly via `miniapp_*` tools.
  Future<Map<String, dynamic>> syncMiniAppCatalog(Map<String, dynamic> catalog) async {
    if (_vanilla != null) {
      return const <String, dynamic>{'ok': false, 'unsupported': true};
    }
    return _transport.requestJson(
      'POST',
      '$prefix/miniapps/catalog',
      body: catalog,
    );
  }

  /// Returns the local execution result for a `host` channel `miniapp.rpc` call initiated by DSH AI.
  Future<Map<String, dynamic>> respondMiniAppRpc({
    required String callId,
    required bool ok,
    Map<String, dynamic>? result,
    String? error,
  }) async {
    if (_vanilla != null) {
      return const <String, dynamic>{'ok': false, 'unsupported': true};
    }
    return _transport.requestJson(
      'POST',
      '$prefix/miniapps/rpc-result',
      body: <String, dynamic>{
        'callId': callId,
        'ok': ok,
        if (result != null) 'result': result,
        if (error != null && error.isNotEmpty) 'error': error,
      },
    );
  }

  Future<void> dispose() async {
    // Close HTTP transport immediately so in-flight RPCs abort cleanly on host switch.
    _transport.close(force: true);
    await _vanillaWelcomesSub?.cancel();
    _vanillaWelcomesSub = null;
    await _stream.dispose().timeout(
      const Duration(milliseconds: 500),
      onTimeout: () {},
    );
    if (_vanillaMux != null) {
      await _vanillaMux!.dispose().timeout(
        const Duration(milliseconds: 500),
        onTimeout: () {},
      );
      _vanillaMux = null;
    }
    _vanilla = null;
  }
}
