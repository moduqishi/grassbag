import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'auth.dart';
import 'discovery.dart';
import 'gateway_socket.dart';
import 'models.dart';
import 'specialized_sockets.dart';
import 'transport.dart';

/// Top-level pure-Dart SDK facade for remote `NousResearch/hermes-agent`
/// Gateway Webapp Listeners (port 9120 by default).
///
/// Organizes the full Hermes protocol into cleanly typed subsystems:
/// - [discovery] — Unauthenticated probe ladder, identity & reverse-proxy diagnostics
/// - [auth] — 3-step headless native password PKCE, browser RFC 8252, session token,
///   Singleflight rotating RT refresh, single-device logout, one-time WS tickets
/// - [gateway] — Bidirectional JSON-RPC 2.0 `/api/ws` socket (`client.hello`,
///   21 reverse requests, 83 notifications, Control Lane, watchdog & reconnect)
/// - 12 functional domain APIs:
///   1. [sessions] (Sessions, Projects, Messages w/ ETag/304, Timeline, Context, Rollback)
///   2. [chat] (Prompts, Control Lane, BTW/Background, Attachments, Slash Commands, Voice)
///   3. [memory] (Memory, Pending Memory Approve/Discard, Memory Providers)
///   4. [skills] (Local Skills, Skills Hub, Security Scan, Curator, Learning Graph)
///   5. [cron] (Jobs, Runs, Delivery Targets, Blueprints, Inbox)
///   6. [profiles] (Profiles, Soul, Auto-Describe, Sidebar w/ ETag/304, Export/Import)
///   7. [models] (Models, Auxiliary, MoA, Providers OAuth, Custom Endpoints, Pool, Local GGUF)
///   8. [tools] (Toolsets, Terminal Backends, Browser, Computer Use, MCP Servers, Delegation)
///   9. [config] (`config.yaml` + Schema/Defaults/Issues/Raw, `.env` + Reveal, UI Prefs)
///   10. [messaging] (21 Platforms, Pairing, Webhooks, Relay, Group Chats RPCs, Plugins Hub)
///   11. [files] (Managed Files, Media Range/Stream, Workspace FS, Git Review, Linear, Host PTY)
///   12. [ops] (Subagents, Background Processes, Vault, System, Logs, Analytics, Maintenance, Display)
class HermesClient {
  HermesClient({
    required this.endpoint,
    HermesTokenBundle initialCredentials = const HermesTokenBundle.none(),
    HermesWsAuthMode wsAuthMode = HermesWsAuthMode.subprotocolTicket,
    Duration httpTimeout = const Duration(seconds: 25),
    HermesHttpTransport? transport,
    HermesEtagCache? etagCache,
    void Function(HermesTokenBundle bundle)? onCredentialsChanged,
    void Function(HermesException error)? onAuthRevoked,
    String clientName = 'grassbag',
    String clientVersion = '1.0.0',
    String clientPlatform = 'dart',
    Duration heartbeatInterval = const Duration(seconds: 15),
    Duration livenessTimeout = const Duration(seconds: 45),
    Duration initialReconnectDelay = const Duration(milliseconds: 500),
    bool autoReconnect = true,
    math.Random? random,
  }) : transport = transport ??
            createHermesHttpTransport(
              endpoint,
              timeout: httpTimeout,
              etagCache: etagCache,
            ) {
    discovery = HermesDiscoveryClient(this.transport);
    auth = HermesAuthManager(
      this.transport,
      initialCredentials: initialCredentials,
      onCredentialsChanged: onCredentialsChanged,
      onAuthRevoked: onAuthRevoked,
      random: random,
    );
    gateway = HermesGatewaySocket(
      transport: this.transport,
      authManager: auth,
      authMode: wsAuthMode,
      clientName: clientName,
      clientVersion: clientVersion,
      clientPlatform: clientPlatform,
      heartbeatInterval: heartbeatInterval,
      livenessTimeout: livenessTimeout,
      initialReconnectDelay: initialReconnectDelay,
      autoReconnect: autoReconnect,
      random: random,
    );
    sessions = HermesSessionsApi(this.transport, gateway);
    chat = HermesChatApi(this.transport, auth, gateway);
    memory = HermesMemoryApi(this.transport);
    skills = HermesSkillsApi(this.transport);
    cron = HermesCronApi(this.transport);
    profiles = HermesProfilesApi(this.transport, gateway);
    models = HermesModelsApi(this.transport);
    tools = HermesToolsApi(this.transport);
    config = HermesConfigApi(this.transport);
    messaging = HermesMessagingApi(this.transport, gateway);
    files = HermesFilesApi(this.transport, auth);
    ops = HermesOpsApi(this.transport, gateway);
  }

  final HermesEndpoint endpoint;
  final HermesHttpTransport transport;

  late final HermesDiscoveryClient discovery;
  late final HermesAuthManager auth;
  late final HermesGatewaySocket gateway;

  late final HermesSessionsApi sessions;
  late final HermesChatApi chat;
  late final HermesMemoryApi memory;
  late final HermesSkillsApi skills;
  late final HermesCronApi cron;
  late final HermesProfilesApi profiles;
  late final HermesModelsApi models;
  late final HermesToolsApi tools;
  late final HermesConfigApi config;
  late final HermesMessagingApi messaging;
  late final HermesFilesApi files;
  late final HermesOpsApi ops;

  /// Resets pooled HTTP sockets (e.g. after Wi-Fi <-> cellular switch).
  void resetConnectionPool() => transport.resetConnectionPool();

  /// Closes WebSocket and HTTP resources cleanly.
  Future<void> dispose() async {
    await gateway.dispose();
    transport.close();
  }
}

Map<String, String> _profileQuery(
  String? profile, [
  Map<String, String>? extra,
]) {
  return <String, String>{
    if (profile != null && profile.isNotEmpty) 'profile': profile,
    if (extra != null) ...extra,
  };
}

String _encodeSegment(String raw) => Uri.encodeComponent(raw);

// =============================================================================
// Domain 1: Sessions, Projects, Messages, Timeline, Context & Rollback
// =============================================================================

class HermesSessionsApi {
  HermesSessionsApi(this._transport, this._gateway);

  final HermesHttpTransport _transport;
  final HermesGatewaySocket _gateway;

  Future<HermesCachedResponse<List<HermesSession>>> listSessions({
    String? profile,
    String? projectId,
    bool? archived,
    int? limit,
    int? offset,
    bool background = false,
  }) async {
    final res = await _transport.requestCachedJson(
      '/api/sessions',
      query: _profileQuery(profile, <String, String>{
        if (projectId != null && projectId.isNotEmpty) 'project_id': projectId,
        // Real `hermes_cli/web_routers/sessions.py` requires: exclude | only | include
        if (archived != null) 'archived': archived ? 'only' : 'exclude',
        if (limit != null) 'limit': '$limit',
        if (offset != null) 'offset': '$offset',
      }),
      background: background,
    );
    final rawList = res.data['sessions'] ?? res.data['items'] ?? res.data['data'];
    final items = asJsonMapList(rawList)
        .map(HermesSession.fromJson)
        .toList(growable: false);
    return HermesCachedResponse<List<HermesSession>>(
      data: items,
      etag: res.etag,
      fromCache: res.fromCache,
    );
  }

  Future<HermesSession> getSession(String sessionId, {String? profile}) async {
    final json = await _transport.requestJson(
      'GET',
      '/api/sessions/${_encodeSegment(sessionId)}',
      query: _profileQuery(profile),
    );
    return HermesSession.fromJson(
      json['session'] is Map ? asJsonMap(json['session']) : json,
    );
  }

  Future<HermesCachedResponse<List<HermesMessage>>> getMessages(
    String sessionId, {
    String? profile,
    bool includeToolMessages = true,
    int? offset,
    int? limit,
    bool background = false,
  }) async {
    final res = await _transport.requestCachedJson(
      '/api/sessions/${_encodeSegment(sessionId)}/messages',
      query: _profileQuery(profile, <String, String>{
        'include_tool_messages': includeToolMessages ? 'true' : 'false',
        if (offset != null) 'offset': '$offset',
        if (limit != null) 'limit': '$limit',
      }),
      background: background,
    );
    final rawList = res.data['messages'] ?? res.data['data'];
    final items = asJsonMapList(rawList)
        .map(HermesMessage.fromJson)
        .toList(growable: false);
    return HermesCachedResponse<List<HermesMessage>>(
      data: items,
      etag: res.etag,
      fromCache: res.fromCache,
    );
  }

  Future<List<HermesTimelineEntry>> getTimeline(
    String sessionId, {
    String? profile,
  }) async {
    final json = await _transport.requestJson(
      'GET',
      '/api/sessions/${_encodeSegment(sessionId)}/timeline',
      query: _profileQuery(profile),
    );
    final rawList = json['timeline'] ?? json['entries'] ?? json['data'];
    return asJsonMapList(rawList)
        .map(HermesTimelineEntry.fromJson)
        .toList(growable: false);
  }

  Future<HermesMessage> getMessageByRowId(
    String sessionId,
    int rowId, {
    String? profile,
  }) async {
    final json = await _transport.requestJson(
      'GET',
      '/api/sessions/${_encodeSegment(sessionId)}/messages/$rowId',
      query: _profileQuery(profile),
    );
    return HermesMessage.fromJson(
      json['message'] is Map ? asJsonMap(json['message']) : json,
    );
  }

  Future<Map<String, dynamic>> updateSession(
    String sessionId, {
    String? title,
    bool? archived,
    bool? pinned,
    bool? unread,
    String? projectId,
    String? profile,
  }) =>
      _transport.requestJson(
        'PATCH',
        '/api/sessions/${_encodeSegment(sessionId)}',
        query: _profileQuery(profile),
        body: <String, dynamic>{
          if (title != null) 'title': title,
          if (archived != null) 'archived': archived,
          if (pinned != null) 'pinned': pinned,
          if (unread != null) 'unread': unread,
          if (projectId != null) 'project_id': projectId,
        },
      );

  Future<Map<String, dynamic>> deleteSession(
    String sessionId, {
    String? profile,
  }) =>
      _transport.requestJson(
        'DELETE',
        '/api/sessions/${_encodeSegment(sessionId)}',
        query: _profileQuery(profile),
      );

  Future<List<Map<String, dynamic>>> searchSessions(
    String queryText, {
    String? profile,
    int? limit,
  }) async {
    final json = await _transport.requestJson(
      'GET',
      '/api/sessions/search',
      query: _profileQuery(profile, <String, String>{
        'q': queryText,
        if (limit != null) 'limit': '$limit',
      }),
    );
    return asJsonMapList(json['results'] ?? json['sessions'] ?? json['data']);
  }

  Future<Map<String, dynamic>> exportSession(
    String sessionId, {
    String format = 'json',
    String? profile,
  }) =>
      _transport.requestJson(
        'GET',
        '/api/sessions/${_encodeSegment(sessionId)}/export',
        query: _profileQuery(profile, <String, String>{'format': format}),
      );

  Future<Map<String, dynamic>> importSession(
    Map<String, dynamic> payload, {
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/sessions/import',
        query: _profileQuery(profile),
        body: payload,
      );

  Future<Map<String, dynamic>> undoSession(
    String sessionId, {
    int? steps,
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/sessions/${_encodeSegment(sessionId)}/undo',
        query: _profileQuery(profile),
        body: <String, dynamic>{
          if (steps != null) 'steps': steps,
        },
      );

  Future<Map<String, dynamic>> branchSession(
    String sessionId, {
    int? atRowId,
    String? title,
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/sessions/${_encodeSegment(sessionId)}/branch',
        query: _profileQuery(profile),
        body: <String, dynamic>{
          if (atRowId != null) 'row_id': atRowId,
          if (title != null) 'title': title,
        },
      );

  Future<Map<String, dynamic>> compressSession(
    String sessionId, {
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/sessions/${_encodeSegment(sessionId)}/compress',
        query: _profileQuery(profile),
      );

  Future<HermesContextBreakdown> getContextBreakdown(
    String sessionId, {
    String? profile,
  }) async {
    final json = await _transport.requestJson(
      'GET',
      '/api/sessions/${_encodeSegment(sessionId)}/context-breakdown',
      query: _profileQuery(profile),
    );
    return HermesContextBreakdown.fromJson(json);
  }

  Future<List<HermesRollbackCheckpoint>> listRollbackCheckpoints(
    String sessionId, {
    String? profile,
  }) async {
    final json = await _transport.requestJson(
      'GET',
      '/api/sessions/${_encodeSegment(sessionId)}/rollback/checkpoints',
      query: _profileQuery(profile),
    );
    return asJsonMapList(json['checkpoints'] ?? json['data'])
        .map(HermesRollbackCheckpoint.fromJson)
        .toList(growable: false);
  }

  Future<Map<String, dynamic>> previewRollback(
    String sessionId,
    String checkpointHash, {
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/sessions/${_encodeSegment(sessionId)}/rollback/preview',
        query: _profileQuery(profile),
        body: <String, dynamic>{'hash': checkpointHash},
      );

  Future<Map<String, dynamic>> executeRollback(
    String sessionId,
    String checkpointHash, {
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/sessions/${_encodeSegment(sessionId)}/rollback',
        query: _profileQuery(profile),
        body: <String, dynamic>{'hash': checkpointHash},
      );

  // Projects
  Future<HermesCachedResponse<List<HermesProject>>> listProjects({
    String? profile,
    bool background = false,
  }) async {
    final res = await _transport.requestCachedJson(
      '/api/projects',
      query: _profileQuery(profile),
      background: background,
    );
    final items = asJsonMapList(res.data['projects'] ?? res.data['data'])
        .map(HermesProject.fromJson)
        .toList(growable: false);
    return HermesCachedResponse<List<HermesProject>>(
      data: items,
      etag: res.etag,
      fromCache: res.fromCache,
    );
  }

  Future<HermesProject> createProject({
    required String name,
    String? primaryCwd,
    List<String>? folders,
    String? profile,
  }) async {
    final json = await _transport.requestJson(
      'POST',
      '/api/projects',
      query: _profileQuery(profile),
      body: <String, dynamic>{
        'name': name,
        if (primaryCwd != null) 'primary_cwd': primaryCwd,
        if (folders != null) 'folders': folders,
      },
    );
    return HermesProject.fromJson(
      json['project'] is Map ? asJsonMap(json['project']) : json,
    );
  }

  Future<Map<String, dynamic>> updateProject(
    String projectId,
    Map<String, dynamic> patch, {
    String? profile,
  }) =>
      _transport.requestJson(
        'PATCH',
        '/api/projects/${_encodeSegment(projectId)}',
        query: _profileQuery(profile),
        body: patch,
      );

  Future<Map<String, dynamic>> deleteProject(
    String projectId, {
    String? profile,
  }) =>
      _transport.requestJson(
        'DELETE',
        '/api/projects/${_encodeSegment(projectId)}',
        query: _profileQuery(profile),
      );

  // Session RPCs
  Future<Map<String, dynamic>> createSessionRpc({
    String? profile,
    String? projectId,
    String? cwd,
    String? title,
    String? model,
  }) =>
      _gateway.requestMap('session.create', <String, dynamic>{
        if (profile != null) 'profile': profile,
        if (projectId != null) 'project_id': projectId,
        if (cwd != null) 'cwd': cwd,
        if (title != null) 'title': title,
        if (model != null) 'model': model,
      });

  Future<Map<String, dynamic>> selectSessionRpc(
    String sessionId, {
    String? profile,
  }) =>
      _gateway.requestMap('session.activate', <String, dynamic>{
        'session_id': sessionId,
        if (profile != null) 'profile': profile,
      });

  Future<Map<String, dynamic>> forkSessionRpc(
    String sessionId, {
    int? atRowId,
    String? title,
  }) =>
      _gateway.requestMap('session.branch', <String, dynamic>{
        'session_id': sessionId,
        if (atRowId != null) 'count': atRowId,
        if (title != null) 'name': title,
      });
}

// =============================================================================
// Domain 2: Chat, Control Lane, Attachments, Slash Commands & Voice
// =============================================================================

class HermesChatApi {
  HermesChatApi(this._transport, this._auth, this._gateway);

  final HermesHttpTransport _transport;
  final HermesAuthManager _auth;
  final HermesGatewaySocket _gateway;

  Future<Map<String, dynamic>> sendMessage(
    String sessionId,
    String text, {
    List<Map<String, dynamic>>? attachments,
    String? profile,
    String? model,
    String? reasoningEffort,
    bool? background,
  }) =>
      _gateway.requestMap(
        background == true ? 'prompt.background' : 'prompt.submit',
        <String, dynamic>{
          'session_id': sessionId,
          'text': text,
          if (attachments != null && attachments.isNotEmpty)
            'attachments': attachments,
          if (profile != null) 'profile': profile,
        },
      );

  Future<Map<String, dynamic>> sendBtw(
    String sessionId,
    String text, {
    String? profile,
  }) =>
      _gateway.requestMap('prompt.btw', <String, dynamic>{
        'session_id': sessionId,
        'text': text,
        if (profile != null) 'profile': profile,
      });

  Future<Map<String, dynamic>> interrupt(String sessionId) =>
      _gateway.interruptSession(sessionId);

  Future<Map<String, dynamic>> steer(String sessionId, String text) =>
      _gateway.steerSession(sessionId, text);

  Future<Map<String, dynamic>> redirect(String sessionId, String text) =>
      _gateway.redirectSession(sessionId, text);

  Future<Map<String, dynamic>> respondApproval(
    String requestId, {
    required String decision,
    String? sessionId,
    String? note,
  }) =>
      _gateway.respondApproval(
        requestId,
        decision: decision,
        sessionId: sessionId,
        note: note,
      );

  Future<Map<String, dynamic>> respondClarify(
    String requestId, {
    required Object answer,
    String? sessionId,
  }) =>
      _gateway.respondClarify(
        requestId,
        answer: answer,
        sessionId: sessionId,
      );

  Future<Map<String, dynamic>> uploadAttachment({
    required String filename,
    required Uint8List bytes,
    String contentType = 'application/octet-stream',
    String? sessionId,
    String? profile,
  }) =>
      _transport.uploadMultipart(
        '/api/chat/file-upload',
        query: _profileQuery(profile),
        fields: <String, String>{
          if (sessionId != null) 'session_id': sessionId,
        },
        files: <HermesMultipartFile>[
          HermesMultipartFile(
            fieldName: 'file',
            filename: filename,
            bytes: bytes,
            contentType: contentType,
          ),
        ],
      );

  Future<Map<String, dynamic>> renderPdfPages(
    String fileId, {
    List<int>? pages,
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/chat/pdf-pages',
        query: _profileQuery(profile),
        body: <String, dynamic>{
          'file_id': fileId,
          if (pages != null) 'pages': pages,
        },
      );

  Future<List<Map<String, dynamic>>> listSlashCommands({
    String? profile,
  }) async {
    final json = await _transport.requestJson(
      'GET',
      '/api/commands',
      query: _profileQuery(profile),
    );
    return asJsonMapList(json['commands'] ?? json['data']);
  }

  Future<List<Map<String, dynamic>>> completeSlashCommand(
    String queryText, {
    String? sessionId,
    String? profile,
  }) async {
    final json = await _transport.requestJson(
      'GET',
      '/api/commands/complete',
      query: _profileQuery(profile, <String, String>{
        'q': queryText,
        if (sessionId != null) 'session_id': sessionId,
      }),
    );
    return asJsonMapList(json['completions'] ?? json['items'] ?? json['data']);
  }

  Future<Map<String, dynamic>> executeSlashCommand(
    String sessionId,
    String command, {
    String? profile,
  }) =>
      _gateway.requestMap('slash.exec', <String, dynamic>{
        'session_id': sessionId,
        'command': command,
        if (profile != null) 'profile': profile,
      });

  // Voice REST + Realtime Voice Live + Wake Word + Streaming WS
  Future<Map<String, dynamic>> getVoiceStatus({String? profile}) =>
      _transport.requestJson(
        'GET',
        '/api/voice/status',
        query: _profileQuery(profile),
      );

  Future<Map<String, dynamic>> getVoiceConfig({String? profile}) =>
      _transport.requestJson(
        'GET',
        '/api/audio/voice-config',
        query: _profileQuery(profile),
      );

  Future<Map<String, dynamic>> getVoiceLiveStatus({String? profile}) =>
      _transport.requestJson(
        'GET',
        '/api/audio/voice-live/status',
        query: _profileQuery(profile),
      );

  Future<List<Map<String, dynamic>>> listGeminiLiveModels({
    String? profile,
  }) async {
    final json = await _transport.requestJson(
      'GET',
      '/api/audio/voice-live/gemini/models',
      query: _profileQuery(profile),
    );
    return asJsonMapList(json['models'] ?? json['items'] ?? json['data']);
  }

  Future<List<Map<String, dynamic>>> listElevenLabsVoices({
    String? profile,
  }) async {
    final json = await _transport.requestJson(
      'GET',
      '/api/audio/elevenlabs/voices',
      query: _profileQuery(profile),
    );
    return asJsonMapList(json['voices'] ?? json['items'] ?? json['data']);
  }

  Future<Map<String, dynamic>> createVoiceLiveSession(
    Map<String, dynamic> payload, {
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/audio/voice-live/session',
        query: _profileQuery(profile),
        body: payload,
      );

  Future<Map<String, dynamic>> releaseVoiceLiveSession(
    String sessionId, {
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/audio/voice-live/release',
        query: _profileQuery(profile),
        body: <String, dynamic>{'session_id': sessionId},
      );

  Future<Map<String, dynamic>> wakeStatusRpc() =>
      _gateway.requestMap('wake.status');

  Future<Map<String, dynamic>> wakeStartRpc({String? phrase}) =>
      _gateway.requestMap('wake.start', <String, dynamic>{
        if (phrase != null && phrase.isNotEmpty) 'phrase': phrase,
      });

  Future<Map<String, dynamic>> wakeStopRpc() =>
      _gateway.requestMap('wake.stop');

  Future<Map<String, dynamic>> wakePauseRpc() =>
      _gateway.requestMap('wake.pause');

  Future<Map<String, dynamic>> wakeResumeRpc() =>
      _gateway.requestMap('wake.resume');

  Future<Map<String, dynamic>> transcribeAudio({
    required Uint8List audioBytes,
    String filename = 'audio.wav',
    String contentType = 'audio/wav',
    String? language,
    String? profile,
  }) =>
      _transport.uploadMultipart(
        '/api/audio/transcribe',
        query: _profileQuery(profile),
        fields: <String, String>{
          if (language != null) 'language': language,
        },
        files: <HermesMultipartFile>[
          HermesMultipartFile(
            fieldName: 'file',
            filename: filename,
            bytes: audioBytes,
            contentType: contentType,
          ),
        ],
      );

  Future<HermesRawHttpResponse> speakAudio(
    String text, {
    String? voice,
    String? format,
    String? profile,
  }) =>
      _transport.sendRaw(
        method: 'POST',
        path: '/api/audio/speak',
        query: _profileQuery(profile),
        bodyBytes: Uint8List.fromList(
          '{"text":${_jsonString(text)}${voice != null ? ',"voice":${_jsonString(voice)}' : ''}${format != null ? ',"format":${_jsonString(format)}' : ''}}'
              .codeUnits,
        ),
        contentType: 'application/json',
      );

  Future<Map<String, dynamic>> getWakeConfig({String? profile}) =>
      _transport.requestJson(
        'GET',
        '/api/wake/config',
        query: _profileQuery(profile),
      );

  Future<Map<String, dynamic>> updateWakeConfig(
    Map<String, dynamic> config, {
    String? profile,
  }) =>
      _transport.requestJson(
        'PUT',
        '/api/wake/config',
        query: _profileQuery(profile),
        body: config,
      );

  Future<HermesTranscribeStreamSocket> openTranscribeStream({
    String? profile,
  }) =>
      HermesTranscribeStreamSocket.connect(
        transport: _transport,
        authManager: _auth,
        profile: profile,
      );

  Future<HermesSpeakStreamSocket> openSpeakStream({String? profile}) =>
      HermesSpeakStreamSocket.connect(
        transport: _transport,
        authManager: _auth,
        profile: profile,
      );
}

String _jsonString(String raw) =>
    '"${raw.replaceAll('\\', '\\\\').replaceAll('"', '\\"').replaceAll('\n', '\\n')}"';

// =============================================================================
// Domain 3: Memory, Pending Memory & Memory Providers
// =============================================================================

class HermesMemoryApi {
  HermesMemoryApi(this._transport);

  final HermesHttpTransport _transport;

  Future<HermesMemoryState> getMemory({String? profile}) async {
    final json = await _transport.requestJson(
      'GET',
      '/api/memory',
      query: _profileQuery(profile),
    );
    return HermesMemoryState.fromJson(json);
  }

  Future<Map<String, dynamic>> updateMemory({
    String? memoryMd,
    String? userMd,
    String? profile,
  }) =>
      _transport.requestJson(
        'PUT',
        '/api/memory',
        query: _profileQuery(profile),
        body: <String, dynamic>{
          if (memoryMd != null) 'memory': memoryMd,
          if (userMd != null) 'user': userMd,
        },
      );

  Future<Map<String, dynamic>> resetMemory({
    String? target,
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/memory/reset',
        query: _profileQuery(profile),
        body: <String, dynamic>{
          if (target != null) 'target': target,
        },
      );

  Future<List<HermesPendingMemory>> listPending({String? profile}) async {
    final json = await _transport.requestJson(
      'GET',
      '/api/memory/pending',
      query: _profileQuery(profile),
    );
    return asJsonMapList(json['pending'] ?? json['items'] ?? json['data'])
        .map(HermesPendingMemory.fromJson)
        .toList(growable: false);
  }

  Future<Map<String, dynamic>> approvePending(
    String pendingId, {
    String? editedContent,
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/memory/pending/${_encodeSegment(pendingId)}/approve',
        query: _profileQuery(profile),
        body: <String, dynamic>{
          if (editedContent != null) 'content': editedContent,
        },
      );

  Future<Map<String, dynamic>> discardPending(
    String pendingId, {
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/memory/pending/${_encodeSegment(pendingId)}/discard',
        query: _profileQuery(profile),
      );

  Future<List<Map<String, dynamic>>> listProviders({String? profile}) async {
    final json = await _transport.requestJson(
      'GET',
      '/api/memory/providers',
      query: _profileQuery(profile),
    );
    return asJsonMapList(json['providers'] ?? json['data']);
  }

  Future<Map<String, dynamic>> configureProvider(
    String provider,
    Map<String, dynamic> settings, {
    String? profile,
  }) =>
      _transport.requestJson(
        'PUT',
        '/api/memory/providers/${_encodeSegment(provider)}',
        query: _profileQuery(profile),
        body: settings,
      );

  Future<Map<String, dynamic>> setupProvider(
    String provider, {
    Map<String, dynamic>? params,
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/memory/providers/${_encodeSegment(provider)}/setup',
        query: _profileQuery(profile),
        body: params ?? const <String, dynamic>{},
      );

  Future<Map<String, dynamic>> setActiveProvider(
    String provider, {
    String? profile,
  }) =>
      _transport.requestJson(
        'PUT',
        '/api/memory/provider',
        query: _profileQuery(profile),
        body: <String, dynamic>{'provider': provider},
      );

  Future<Map<String, dynamic>> getProviderConfig(
    String provider, {
    String? profile,
  }) =>
      _transport.requestJson(
        'GET',
        '/api/memory/providers/${_encodeSegment(provider)}/config',
        query: _profileQuery(profile),
      );

  Future<Map<String, dynamic>> updateProviderConfig(
    String provider,
    Map<String, dynamic> config, {
    String? profile,
  }) =>
      _transport.requestJson(
        'PUT',
        '/api/memory/providers/${_encodeSegment(provider)}/config',
        query: _profileQuery(profile),
        body: config,
      );

  Future<Map<String, dynamic>> startProviderOAuth(
    String provider, {
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/${_encodeSegment(provider)}/oauth/start',
        query: _profileQuery(profile),
      );

  Future<Map<String, dynamic>> getProviderOAuthStatus(
    String provider, {
    String? profile,
  }) =>
      _transport.requestJson(
        'GET',
        '/${_encodeSegment(provider)}/oauth/status',
        query: _profileQuery(profile),
      );
}

// =============================================================================
// Domain 4: Skills, Skills Hub, Security Scan, Curator & Learning Graph
// =============================================================================

class HermesSkillsApi {
  HermesSkillsApi(this._transport);

  final HermesHttpTransport _transport;

  Future<List<HermesSkill>> listSkills({String? profile}) async {
    final json = await _transport.requestJson(
      'GET',
      '/api/skills',
      query: _profileQuery(profile),
    );
    return asJsonMapList(json['skills'] ?? json['data'])
        .map(HermesSkill.fromJson)
        .toList(growable: false);
  }

  Future<Map<String, dynamic>> getSkill(String name, {String? profile}) =>
      _transport.requestJson(
        'GET',
        '/api/skills/${_encodeSegment(name)}',
        query: _profileQuery(profile),
      );

  Future<Map<String, dynamic>> createSkill(
    Map<String, dynamic> payload, {
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/skills',
        query: _profileQuery(profile),
        body: payload,
      );

  Future<Map<String, dynamic>> updateSkill(
    String name,
    Map<String, dynamic> payload, {
    String? profile,
  }) =>
      _transport.requestJson(
        'PUT',
        '/api/skills/${_encodeSegment(name)}',
        query: _profileQuery(profile),
        body: payload,
      );

  Future<Map<String, dynamic>> deleteSkill(String name, {String? profile}) =>
      _transport.requestJson(
        'DELETE',
        '/api/skills/${_encodeSegment(name)}',
        query: _profileQuery(profile),
      );

  Future<Map<String, dynamic>> toggleSkill(
    String name, {
    required bool enabled,
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/skills/${_encodeSegment(name)}/toggle',
        query: _profileQuery(profile),
        body: <String, dynamic>{'enabled': enabled},
      );

  Future<Map<String, dynamic>> setSkillLock(
    String name, {
    required bool locked,
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/skills/${_encodeSegment(name)}/lock',
        query: _profileQuery(profile),
        body: <String, dynamic>{'locked': locked},
      );

  Future<Map<String, dynamic>> reloadSkills({String? profile}) =>
      _transport.requestJson(
        'POST',
        '/api/skills/reload',
        query: _profileQuery(profile),
      );

  // Skills Hub
  Future<List<Map<String, dynamic>>> listHubSources() async {
    final json = await _transport.requestJson('GET', '/api/skills/hub/sources');
    return asJsonMapList(json['sources'] ?? json['data']);
  }

  Future<List<HermesHubSkill>> listOfficialHubSkills() async {
    final json =
        await _transport.requestJson('GET', '/api/skills/hub/official');
    return asJsonMapList(json['skills'] ?? json['data'])
        .map(HermesHubSkill.fromJson)
        .toList(growable: false);
  }

  Future<List<HermesHubSkill>> searchHub(
    String queryText, {
    String? source,
  }) async {
    final json = await _transport.requestJson(
      'GET',
      '/api/skills/hub/search',
      query: <String, String>{
        'q': queryText,
        if (source != null && source.isNotEmpty) 'source': source,
      },
    );
    return asJsonMapList(json['skills'] ?? json['results'] ?? json['data'])
        .map(HermesHubSkill.fromJson)
        .toList(growable: false);
  }

  Future<Map<String, dynamic>> previewHubSkill(
    String identifier, {
    String? source,
  }) =>
      _transport.requestJson(
        'GET',
        '/api/skills/hub/preview',
        query: <String, String>{
          'identifier': identifier,
          if (source != null && source.isNotEmpty) 'source': source,
        },
      );

  Future<HermesSkillScanReport> scanHubSkill(
    String identifier, {
    String? source,
  }) async {
    final json = await _transport.requestJson(
      'POST',
      '/api/skills/hub/scan',
      body: <String, dynamic>{
        'identifier': identifier,
        if (source != null) 'source': source,
      },
    );
    return HermesSkillScanReport.fromJson(json);
  }

  Future<Map<String, dynamic>> installHubSkill(
    String identifier, {
    String? source,
    bool force = false,
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/skills/hub/install',
        query: _profileQuery(profile),
        body: <String, dynamic>{
          'identifier': identifier,
          if (source != null) 'source': source,
          if (force) 'force': true,
        },
      );

  Future<Map<String, dynamic>> confirmHubInstall(
    String token, {
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/skills/hub/install/confirm',
        query: _profileQuery(profile),
        body: <String, dynamic>{'token': token},
      );

  Future<Map<String, dynamic>> uninstallHubSkill(
    String name, {
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/skills/hub/uninstall',
        query: _profileQuery(profile),
        body: <String, dynamic>{'name': name},
      );

  Future<Map<String, dynamic>> updateHubSkill(
    String name, {
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/skills/hub/update',
        query: _profileQuery(profile),
        body: <String, dynamic>{'name': name},
      );

  Future<Map<String, dynamic>> getCuratorStatus({String? profile}) =>
      _transport.requestJson(
        'GET',
        '/api/skills/curator',
        query: _profileQuery(profile),
      );

  Future<Map<String, dynamic>> setCuratorPaused(
    bool paused, {
    String? profile,
  }) =>
      _transport.requestJson(
        'PUT',
        '/api/curator/paused',
        query: _profileQuery(profile),
        body: <String, dynamic>{'paused': paused},
      );

  Future<Map<String, dynamic>> runCurator({String? profile}) =>
      _transport.requestJson(
        'POST',
        '/api/skills/curator/run',
        query: _profileQuery(profile),
      );

  Future<Map<String, dynamic>> getLearningGraph({String? profile}) =>
      _transport.requestJson(
        'GET',
        '/api/skills/learning-graph',
        query: _profileQuery(profile),
      );

  Future<Map<String, dynamic>> getLearningNode(
    String nodeId, {
    String? profile,
  }) =>
      _transport.requestJson(
        'GET',
        '/api/learning/node',
        query: _profileQuery(profile, <String, String>{'id': nodeId}),
      );

  Future<Map<String, dynamic>> updateLearningNode(
    String nodeId,
    Map<String, dynamic> patch, {
    String? profile,
  }) =>
      _transport.requestJson(
        'PUT',
        '/api/learning/node',
        query: _profileQuery(profile, <String, String>{'id': nodeId}),
        body: <String, dynamic>{'id': nodeId, ...patch},
      );

  Future<Map<String, dynamic>> deleteLearningNode(
    String nodeId, {
    String? profile,
  }) =>
      _transport.requestJson(
        'DELETE',
        '/api/learning/node',
        query: _profileQuery(profile, <String, String>{'id': nodeId}),
      );

  Future<Map<String, dynamic>> getActionStatus(String actionName) =>
      _transport.requestJson(
        'GET',
        '/api/actions/${_encodeSegment(actionName)}/status',
      );
}

// =============================================================================
// Domain 5: Cron Jobs, Runs, Blueprints & Inbox
// =============================================================================

class HermesCronApi {
  HermesCronApi(this._transport);

  final HermesHttpTransport _transport;

  Future<List<HermesCronJob>> listJobs({String? profile}) async {
    final json = await _transport.requestJson(
      'GET',
      '/api/cron/jobs',
      query: _profileQuery(profile),
    );
    return asJsonMapList(json['jobs'] ?? json['data'])
        .map(HermesCronJob.fromJson)
        .toList(growable: false);
  }

  Future<HermesCronJob> getJob(String jobId, {String? profile}) async {
    final json = await _transport.requestJson(
      'GET',
      '/api/cron/jobs/${_encodeSegment(jobId)}',
      query: _profileQuery(profile),
    );
    return HermesCronJob.fromJson(
      json['job'] is Map ? asJsonMap(json['job']) : json,
    );
  }

  Future<HermesCronJob> createJob(
    Map<String, dynamic> payload, {
    String? profile,
  }) async {
    final json = await _transport.requestJson(
      'POST',
      '/api/cron/jobs',
      query: _profileQuery(profile),
      body: payload,
    );
    return HermesCronJob.fromJson(
      json['job'] is Map ? asJsonMap(json['job']) : json,
    );
  }

  Future<Map<String, dynamic>> updateJob(
    String jobId,
    Map<String, dynamic> patch, {
    String? profile,
  }) =>
      _transport.requestJson(
        'PATCH',
        '/api/cron/jobs/${_encodeSegment(jobId)}',
        query: _profileQuery(profile),
        body: patch,
      );

  Future<Map<String, dynamic>> deleteJob(String jobId, {String? profile}) =>
      _transport.requestJson(
        'DELETE',
        '/api/cron/jobs/${_encodeSegment(jobId)}',
        query: _profileQuery(profile),
      );

  Future<Map<String, dynamic>> pauseJob(String jobId, {String? profile}) =>
      _transport.requestJson(
        'POST',
        '/api/cron/jobs/${_encodeSegment(jobId)}/pause',
        query: _profileQuery(profile),
      );

  Future<Map<String, dynamic>> resumeJob(String jobId, {String? profile}) =>
      _transport.requestJson(
        'POST',
        '/api/cron/jobs/${_encodeSegment(jobId)}/resume',
        query: _profileQuery(profile),
      );

  Future<Map<String, dynamic>> triggerJob(String jobId, {String? profile}) =>
      _transport.requestJson(
        'POST',
        '/api/cron/jobs/${_encodeSegment(jobId)}/trigger',
        query: _profileQuery(profile),
      );

  Future<Map<String, dynamic>> cancelJob(String jobId, {String? profile}) =>
      _transport.requestJson(
        'POST',
        '/api/cron/jobs/${_encodeSegment(jobId)}/cancel',
        query: _profileQuery(profile),
      );

  Future<List<HermesCronRun>> listJobRuns(
    String jobId, {
    int? limit,
    String? profile,
  }) async {
    final json = await _transport.requestJson(
      'GET',
      '/api/cron/jobs/${_encodeSegment(jobId)}/runs',
      query: _profileQuery(profile, <String, String>{
        if (limit != null) 'limit': '$limit',
      }),
    );
    return asJsonMapList(json['runs'] ?? json['data'])
        .map(HermesCronRun.fromJson)
        .toList(growable: false);
  }

  Future<List<Map<String, dynamic>>> listDeliveryTargets({
    String? profile,
  }) async {
    final json = await _transport.requestJson(
      'GET',
      '/api/cron/delivery-targets',
      query: _profileQuery(profile),
    );
    return asJsonMapList(json['targets'] ?? json['data']);
  }

  Future<List<Map<String, dynamic>>> listBlueprints() async {
    final json = await _transport.requestJson('GET', '/api/cron/blueprints');
    return asJsonMapList(json['blueprints'] ?? json['data']);
  }

  Future<Map<String, dynamic>> instantiateBlueprint(
    String blueprintId, {
    Map<String, dynamic>? overrides,
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/cron/blueprints/${_encodeSegment(blueprintId)}/instantiate',
        query: _profileQuery(profile),
        body: overrides ?? const <String, dynamic>{},
      );

  Future<List<Map<String, dynamic>>> listInbox({String? profile}) async {
    final json = await _transport.requestJson(
      'GET',
      '/api/cron/inbox',
      query: _profileQuery(profile),
    );
    return asJsonMapList(json['items'] ?? json['inbox'] ?? json['data']);
  }

  Future<Map<String, dynamic>> markInboxRead(
    String itemId, {
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/cron/inbox/${_encodeSegment(itemId)}/read',
        query: _profileQuery(profile),
        body: <String, dynamic>{'id': itemId, 'read': true},
      );
}

// =============================================================================
// Domain 6: Profiles, Soul, Auto-Describe & Sidebar
// =============================================================================

class HermesProfilesApi {
  HermesProfilesApi(this._transport, this._gateway);

  final HermesHttpTransport _transport;
  final HermesGatewaySocket _gateway;

  Future<List<HermesProfile>> listProfiles() async {
    final json = await _transport.requestJson('GET', '/api/profiles');
    return asJsonMapList(json['profiles'] ?? json['data'])
        .map(HermesProfile.fromJson)
        .toList(growable: false);
  }

  Future<HermesProfile> getActiveProfile() async {
    final json = await _transport.requestJson('GET', '/api/profiles/active');
    return HermesProfile.fromJson(
      json['profile'] is Map ? asJsonMap(json['profile']) : json,
    );
  }

  Future<Map<String, dynamic>> switchProfile(String name) =>
      _transport.requestJson(
        'POST',
        '/api/profiles/active',
        body: <String, dynamic>{'name': name, 'profile': name},
      );

  Future<HermesProfile> createProfile(Map<String, dynamic> payload) async {
    final json = await _transport.requestJson(
      'POST',
      '/api/profiles',
      body: payload,
    );
    return HermesProfile.fromJson(
      json['profile'] is Map ? asJsonMap(json['profile']) : json,
    );
  }

  Future<Map<String, dynamic>> updateProfile(
    String name,
    Map<String, dynamic> patch,
  ) =>
      _transport.requestJson(
        'PATCH',
        '/api/profiles/${_encodeSegment(name)}',
        body: patch,
      );

  Future<Map<String, dynamic>> deleteProfile(String name) =>
      _transport.requestJson(
        'DELETE',
        '/api/profiles/${_encodeSegment(name)}',
      );

  Future<Map<String, dynamic>> getSoul(String name) => _transport.requestJson(
        'GET',
        '/api/profiles/${_encodeSegment(name)}/soul',
      );

  Future<Map<String, dynamic>> updateSoul(String name, String content) =>
      _transport.requestJson(
        'PUT',
        '/api/profiles/${_encodeSegment(name)}/soul',
        body: <String, dynamic>{'content': content},
      );

  Future<Map<String, dynamic>> updateDescription(
    String name,
    String description,
  ) =>
      _transport.requestJson(
        'PUT',
        '/api/profiles/${_encodeSegment(name)}/description',
        body: <String, dynamic>{'description': description},
      );

  Future<Map<String, dynamic>> describeAuto(String name) =>
      _transport.requestJson(
        'POST',
        '/api/profiles/${_encodeSegment(name)}/describe-auto',
      );

  Future<Map<String, dynamic>> setProfileModel(
    String name, {
    required String model,
    String? provider,
  }) =>
      _transport.requestJson(
        'PUT',
        '/api/profiles/${_encodeSegment(name)}/model',
        body: <String, dynamic>{
          'model': model,
          if (provider != null) 'provider': provider,
        },
      );

  Future<HermesCachedResponse<Map<String, dynamic>>> getSidebar({
    bool background = false,
  }) =>
      _transport.requestCachedJson(
        '/api/profiles/sidebar',
        background: background,
      );

  Future<Map<String, dynamic>> exportProfile(String name) =>
      _transport.requestJson(
        'GET',
        '/api/profiles/${_encodeSegment(name)}/export',
      );

  Future<Map<String, dynamic>> importProfile(Map<String, dynamic> bundle) =>
      _transport.requestJson('POST', '/api/profiles/import', body: bundle);

  Future<Map<String, dynamic>> listProfilesRpc() =>
      _gateway.requestMap('profiles.list');

  Future<Map<String, dynamic>> switchProfileRpc(String name) =>
      _gateway.requestMap('profiles.switch', <String, dynamic>{'name': name});
}

// =============================================================================
// Domain 7: Models, Providers OAuth, Custom Endpoints, Pool & Local Models
// =============================================================================

class HermesModelsApi {
  HermesModelsApi(this._transport);

  final HermesHttpTransport _transport;

  Future<Map<String, dynamic>> getModelInfo({String? profile}) =>
      _transport.requestJson(
        'GET',
        '/api/models/info',
        query: _profileQuery(profile),
      );

  Future<Map<String, dynamic>> listModelOptions({String? profile}) =>
      _transport.requestJson(
        'GET',
        '/api/models/options',
        query: _profileQuery(profile),
      );

  Future<Map<String, dynamic>> setModel({
    required String model,
    String? provider,
    String? reasoningEffort,
    String? profile,
    String scope = 'main',
    String task = '',
  }) =>
      _transport.requestJson(
        'POST',
        '/api/model/set',
        query: _profileQuery(profile),
        body: <String, dynamic>{
          'scope': scope,
          'provider': provider ?? '',
          'model': model,
          if (task.isNotEmpty) 'task': task,
          if (reasoningEffort != null) 'reasoning_effort': reasoningEffort,
        },
      );

  Future<Map<String, dynamic>> getAuxiliaryModels({String? profile}) =>
      _transport.requestJson(
        'GET',
        '/api/models/auxiliary',
        query: _profileQuery(profile),
      );

  Future<Map<String, dynamic>> setAuxiliaryModels(
    Map<String, dynamic> config, {
    String? profile,
  }) =>
      _transport.requestJson(
        'PUT',
        '/api/models/auxiliary',
        query: _profileQuery(profile),
        body: config,
      );

  Future<Map<String, dynamic>> getMoaConfig({String? profile}) =>
      _transport.requestJson(
        'GET',
        '/api/models/moa',
        query: _profileQuery(profile),
      );

  Future<Map<String, dynamic>> setMoaConfig(
    Map<String, dynamic> config, {
    String? profile,
  }) =>
      _transport.requestJson(
        'PUT',
        '/api/models/moa',
        query: _profileQuery(profile),
        body: config,
      );

  Future<List<Map<String, dynamic>>> listProviders() async {
    final json = await _transport.requestJson('GET', '/api/providers');
    return asJsonMapList(json['providers'] ?? json['data']);
  }

  Future<Map<String, dynamic>> startProviderOAuth(String provider) =>
      _transport.requestJson(
        'POST',
        '/api/providers/${_encodeSegment(provider)}/oauth/start',
      );

  Future<Map<String, dynamic>> getProviderOAuthStatus(String provider) =>
      _transport.requestJson(
        'GET',
        '/api/providers/${_encodeSegment(provider)}/oauth/status',
      );

  Future<List<Map<String, dynamic>>> listCustomEndpoints() async {
    final json =
        await _transport.requestJson('GET', '/api/models/custom-endpoints');
    return asJsonMapList(json['endpoints'] ?? json['data']);
  }

  Future<Map<String, dynamic>> saveCustomEndpoint(
    Map<String, dynamic> endpoint,
  ) =>
      _transport.requestJson(
        'POST',
        '/api/models/custom-endpoints',
        body: endpoint,
      );

  Future<Map<String, dynamic>> deleteCustomEndpoint(String id) =>
      _transport.requestJson(
        'DELETE',
        '/api/models/custom-endpoints/${_encodeSegment(id)}',
      );

  Future<Map<String, dynamic>> getCredentialPool() =>
      _transport.requestJson('GET', '/api/credentials/pool');

  Future<Map<String, dynamic>> addCredentialPoolEntry(
    Map<String, dynamic> entry,
  ) =>
      _transport.requestJson('POST', '/api/credentials/pool', body: entry);

  Future<Map<String, dynamic>> listLocalModels() =>
      _transport.requestJson('GET', '/api/local-models');

  Future<Map<String, dynamic>> getLocalModelsStatus() =>
      _transport.requestJson('GET', '/api/local-models/status');

  Future<Map<String, dynamic>> getLocalModelsHardware() =>
      _transport.requestJson('GET', '/api/local-models/hardware');

  Future<List<Map<String, dynamic>>> listLocalModelJobs() async {
    final json = await _transport.requestJson('GET', '/api/local-models/jobs');
    return asJsonMapList(json['jobs'] ?? json['data']);
  }

  Future<List<Map<String, dynamic>>> searchLocalModels(String queryText) async {
    final json = await _transport.requestJson(
      'GET',
      '/api/local-models/search',
      query: <String, String>{'q': queryText},
    );
    return asJsonMapList(json['results'] ?? json['models'] ?? json['data']);
  }

  Future<Map<String, dynamic>> downloadLocalModel(
    Map<String, dynamic> payload,
  ) =>
      _transport.requestJson(
        'POST',
        '/api/local-models/download',
        body: payload,
      );

  Future<Map<String, dynamic>> pauseLocalModelDownload(String jobId) =>
      _transport.requestJson(
        'POST',
        '/api/local-models/download/pause',
        body: <String, dynamic>{'job_id': jobId, 'id': jobId},
      );

  Future<Map<String, dynamic>> resumeLocalModelDownload(String jobId) =>
      _transport.requestJson(
        'POST',
        '/api/local-models/download/resume',
        body: <String, dynamic>{'job_id': jobId, 'id': jobId},
      );

  Future<Map<String, dynamic>> activateLocalModel(String modelId) =>
      _transport.requestJson(
        'POST',
        '/api/local-models/activate',
        body: <String, dynamic>{'model_id': modelId, 'id': modelId},
      );

  Future<Map<String, dynamic>> ejectLocalModel() =>
      _transport.requestJson('POST', '/api/local-models/eject');

  Future<Map<String, dynamic>> deleteLocalModel(String modelId) =>
      _transport.requestJson(
        'DELETE',
        '/api/local-models/models/${_encodeSegment(modelId)}',
      );

  Future<Map<String, dynamic>> loadLocalModel(String modelPath) =>
      _transport.requestJson(
        'POST',
        '/api/local-models/load',
        body: <String, dynamic>{'model_path': modelPath},
      );

  Future<Map<String, dynamic>> unloadLocalModel() =>
      _transport.requestJson('POST', '/api/local-models/unload');
}

// =============================================================================
// Domain 8: Toolsets, Terminal Backends, Browser, Computer Use, MCP, Delegation
// =============================================================================

class HermesToolsApi {
  HermesToolsApi(this._transport);

  final HermesHttpTransport _transport;

  Future<Map<String, dynamic>> listToolsets({String? profile}) =>
      _transport.requestJson(
        'GET',
        '/api/toolsets',
        query: _profileQuery(profile),
      );

  Future<Map<String, dynamic>> updateToolsets(
    Map<String, dynamic> payload, {
    String? profile,
  }) =>
      _transport.requestJson(
        'PUT',
        '/api/toolsets',
        query: _profileQuery(profile),
        body: payload,
      );

  Future<Map<String, dynamic>> toggleToolset(
    String name, {
    required bool enabled,
    String? profile,
  }) =>
      _transport.requestJson(
        'PUT',
        '/api/tools/toolsets/${_encodeSegment(name)}',
        query: _profileQuery(profile),
        body: <String, dynamic>{'enabled': enabled},
      );

  Future<Map<String, dynamic>> listTerminalBackends({String? profile}) =>
      _transport.requestJson(
        'GET',
        '/api/terminal/backends',
        query: _profileQuery(profile),
      );

  Future<Map<String, dynamic>> setTerminalBackend(
    String backend, {
    String? profile,
  }) =>
      _transport.requestJson(
        'PUT',
        '/api/tools/terminal/backend',
        query: _profileQuery(profile),
        body: <String, dynamic>{'backend': backend},
      );

  Future<Map<String, dynamic>> getBrowserStatus({String? profile}) =>
      _transport.requestJson(
        'GET',
        '/api/browser/status',
        query: _profileQuery(profile),
      );

  Future<Map<String, dynamic>> getComputerUseStatus({String? profile}) =>
      _transport.requestJson(
        'GET',
        '/api/computer-use/status',
        query: _profileQuery(profile),
      );

  Future<List<HermesMcpServer>> listMcpServers({String? profile}) async {
    final json = await _transport.requestJson(
      'GET',
      '/api/mcp/servers',
      query: _profileQuery(profile),
    );
    return asJsonMapList(json['servers'] ?? json['data'])
        .map(HermesMcpServer.fromJson)
        .toList(growable: false);
  }

  Future<Map<String, dynamic>> saveMcpServer(
    Map<String, dynamic> server, {
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/mcp/servers',
        query: _profileQuery(profile),
        body: server,
      );

  Future<Map<String, dynamic>> updateMcpServer(
    String name,
    Map<String, dynamic> server, {
    String? profile,
  }) =>
      _transport.requestJson(
        'PUT',
        '/api/mcp/servers/${_encodeSegment(name)}',
        query: _profileQuery(profile),
        body: server,
      );

  Future<Map<String, dynamic>> deleteMcpServer(
    String name, {
    String? profile,
  }) =>
      _transport.requestJson(
        'DELETE',
        '/api/mcp/servers/${_encodeSegment(name)}',
        query: _profileQuery(profile),
      );

  Future<Map<String, dynamic>> testMcpServer(
    String name, {
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/mcp/servers/${_encodeSegment(name)}/test',
        query: _profileQuery(profile),
      );

  Future<Map<String, dynamic>> setMcpServerEnabled(
    String name, {
    required bool enabled,
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/mcp/servers/${_encodeSegment(name)}/enabled',
        query: _profileQuery(profile),
        body: <String, dynamic>{'enabled': enabled},
      );

  Future<List<Map<String, dynamic>>> listMcpServerTools(
    String name, {
    String? profile,
  }) async {
    final json = await _transport.requestJson(
      'GET',
      '/api/mcp/servers/${_encodeSegment(name)}/tools',
      query: _profileQuery(profile),
    );
    return asJsonMapList(json['tools'] ?? json['data']);
  }

  Future<Map<String, dynamic>> startMcpServerOAuth(
    String name, {
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/mcp/servers/${_encodeSegment(name)}/oauth/start',
        query: _profileQuery(profile),
      );

  Future<Map<String, dynamic>> getDelegationConfig({String? profile}) =>
      _transport.requestJson(
        'GET',
        '/api/delegation/config',
        query: _profileQuery(profile),
      );

  Future<Map<String, dynamic>> updateDelegationConfig(
    Map<String, dynamic> config, {
    String? profile,
  }) =>
      _transport.requestJson(
        'PUT',
        '/api/delegation/config',
        query: _profileQuery(profile),
        body: config,
      );
}

// =============================================================================
// Domain 9: Config (Schema / Defaults / Issues / Raw), .env & UI Preferences
// =============================================================================

class HermesConfigApi {
  HermesConfigApi(this._transport);

  final HermesHttpTransport _transport;

  Future<Map<String, dynamic>> getConfig({String? profile}) =>
      _transport.requestJson(
        'GET',
        '/api/config',
        query: _profileQuery(profile),
      );

  Future<Map<String, dynamic>> updateConfig(
    Map<String, dynamic> patch, {
    String? profile,
  }) =>
      _transport.requestJson(
        'PUT',
        '/api/config',
        query: _profileQuery(profile),
        body: patch,
      );

  Future<HermesConfigSchema> getSchema({String? profile}) async {
    final json = await _transport.requestJson(
      'GET',
      '/api/config/schema',
      query: _profileQuery(profile),
    );
    return HermesConfigSchema.fromJson(json);
  }

  Future<Map<String, dynamic>> getDefaults({String? profile}) =>
      _transport.requestJson(
        'GET',
        '/api/config/defaults',
        query: _profileQuery(profile),
      );

  Future<List<Map<String, dynamic>>> getIssues({String? profile}) async {
    final json = await _transport.requestJson(
      'GET',
      '/api/config/issues',
      query: _profileQuery(profile),
    );
    return asJsonMapList(json['issues'] ?? json['data']);
  }

  Future<Map<String, dynamic>> getRawYaml({String? profile}) =>
      _transport.requestJson(
        'GET',
        '/api/config/raw',
        query: _profileQuery(profile),
      );

  Future<Map<String, dynamic>> putRawYaml(
    String yamlContent, {
    String? profile,
  }) =>
      _transport.requestJson(
        'PUT',
        '/api/config/raw',
        query: _profileQuery(profile),
        body: <String, dynamic>{'raw': yamlContent, 'content': yamlContent},
      );

  Future<List<HermesEnvEntry>> listEnv({String? profile}) async {
    final json = await _transport.requestJson(
      'GET',
      '/api/env',
      query: _profileQuery(profile),
    );
    return asJsonMapList(json['entries'] ?? json['env'] ?? json['data'])
        .map(HermesEnvEntry.fromJson)
        .toList(growable: false);
  }

  Future<Map<String, dynamic>> setEnv(
    String key,
    String value, {
    String? profile,
  }) =>
      _transport.requestJson(
        'PUT',
        '/api/env',
        query: _profileQuery(profile),
        body: <String, dynamic>{'key': key, 'value': value},
      );

  Future<Map<String, dynamic>> deleteEnv(String key, {String? profile}) =>
      _transport.requestJson(
        'DELETE',
        '/api/env/${_encodeSegment(key)}',
        query: _profileQuery(profile),
      );

  Future<Map<String, dynamic>> revealEnv(String key, {String? profile}) =>
      _transport.requestJson(
        'POST',
        '/api/env/reveal',
        query: _profileQuery(profile),
        body: <String, dynamic>{'key': key},
      );

  Future<Map<String, dynamic>> getUiPreferences() =>
      _transport.requestJson('GET', '/api/ui/preferences');

  Future<Map<String, dynamic>> updateUiPreferences(
    Map<String, dynamic> prefs,
  ) =>
      _transport.requestJson('PUT', '/api/ui/preferences', body: prefs);
}

// =============================================================================
// Domain 10: 21 Messaging Platforms, Pairing, Webhooks, Relay, Groups, Plugins
// =============================================================================

class HermesMessagingApi {
  HermesMessagingApi(this._transport, this._gateway);

  final HermesHttpTransport _transport;
  final HermesGatewaySocket _gateway;

  Future<List<HermesMessagingPlatform>> listMessagingPlatforms({
    String? profile,
  }) async {
    final json = await _transport.requestJson(
      'GET',
      '/api/messaging/platforms',
      query: _profileQuery(profile),
    );
    return asJsonMapList(json['platforms'] ?? json['items'] ?? json['data'])
        .map(HermesMessagingPlatform.fromJson)
        .toList(growable: false);
  }

  Future<Map<String, dynamic>> getMessagingPlatformsSignature({
    String? profile,
  }) =>
      _transport.requestJson(
        'GET',
        '/api/messaging/platforms/signature',
        query: _profileQuery(profile),
      );

  Future<Map<String, dynamic>> updateMessagingPlatform(
    String platformId,
    Map<String, dynamic> config, {
    String? profile,
  }) =>
      _transport.requestJson(
        'PUT',
        '/api/messaging/platforms/${_encodeSegment(platformId)}',
        query: _profileQuery(profile),
        body: config,
      );

  Future<Map<String, dynamic>> testMessagingPlatform(
    String platformId, {
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/messaging/platforms/${_encodeSegment(platformId)}/test',
        query: _profileQuery(profile),
      );

  Future<Map<String, dynamic>> startPlatformOnboarding(
    String platformId, {
    Map<String, dynamic>? params,
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/messaging/onboarding/start',
        query: _profileQuery(profile),
        body: <String, dynamic>{
          'platform': platformId,
          'platform_id': platformId,
          if (params != null) ...params,
        },
      );

  Future<Map<String, dynamic>> getPlatformOnboarding(
    String onboardingId, {
    String? profile,
  }) =>
      _transport.requestJson(
        'GET',
        '/api/messaging/onboarding/${_encodeSegment(onboardingId)}',
        query: _profileQuery(profile),
      );

  Future<Map<String, dynamic>> applyPlatformOnboarding(
    String onboardingId, {
    Map<String, dynamic>? params,
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/messaging/onboarding/${_encodeSegment(onboardingId)}/apply',
        query: _profileQuery(profile),
        body: params ?? const <String, dynamic>{},
      );

  Future<Map<String, dynamic>> cancelPlatformOnboarding(
    String onboardingId, {
    String? profile,
  }) =>
      _transport.requestJson(
        'DELETE',
        '/api/messaging/onboarding/${_encodeSegment(onboardingId)}',
        query: _profileQuery(profile),
      );

  Future<List<HermesMessagingPlatform>> listPlatforms({
    String? profile,
  }) async {
    final json = await _transport.requestJson(
      'GET',
      '/api/platforms',
      query: _profileQuery(profile),
    );
    return asJsonMapList(json['platforms'] ?? json['data'])
        .map(HermesMessagingPlatform.fromJson)
        .toList(growable: false);
  }

  Future<Map<String, dynamic>> updatePlatform(
    String platformId,
    Map<String, dynamic> config, {
    String? profile,
  }) =>
      _transport.requestJson(
        'PUT',
        '/api/platforms/${_encodeSegment(platformId)}',
        query: _profileQuery(profile),
        body: config,
      );

  Future<Map<String, dynamic>> testPlatform(
    String platformId, {
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/platforms/${_encodeSegment(platformId)}/test',
        query: _profileQuery(profile),
      );

  Future<Map<String, dynamic>> installPlatform(
    String platformId, {
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/platforms/${_encodeSegment(platformId)}/install',
        query: _profileQuery(profile),
      );

  Future<Map<String, dynamic>> listPairings({String? profile}) =>
      _transport.requestJson(
        'GET',
        '/api/pairing',
        query: _profileQuery(profile),
      );

  Future<Map<String, dynamic>> approvePairing(
    String code, {
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/pairing/approve',
        query: _profileQuery(profile),
        body: <String, dynamic>{'code': code},
      );

  Future<Map<String, dynamic>> rejectPairing(
    String code, {
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/pairing/reject',
        query: _profileQuery(profile),
        body: <String, dynamic>{'code': code},
      );

  Future<Map<String, dynamic>> revokePairing(
    String codeOrId, {
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/pairing/revoke',
        query: _profileQuery(profile),
        body: <String, dynamic>{'id': codeOrId, 'code': codeOrId},
      );

  Future<Map<String, dynamic>> clearPendingPairings({String? profile}) =>
      _transport.requestJson(
        'POST',
        '/api/pairing/clear-pending',
        query: _profileQuery(profile),
      );

  Future<List<Map<String, dynamic>>> listWebhooks({String? profile}) async {
    final json = await _transport.requestJson(
      'GET',
      '/api/webhooks',
      query: _profileQuery(profile),
    );
    return asJsonMapList(json['webhooks'] ?? json['data']);
  }

  Future<Map<String, dynamic>> setWebhooksEnabled(
    bool enabled, {
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/webhooks/enable',
        query: _profileQuery(profile),
        body: <String, dynamic>{'enabled': enabled},
      );

  Future<Map<String, dynamic>> setWebhookEnabled(
    String name, {
    required bool enabled,
    String? profile,
  }) =>
      _transport.requestJson(
        'PUT',
        '/api/webhooks/${_encodeSegment(name)}/enabled',
        query: _profileQuery(profile),
        body: <String, dynamic>{'enabled': enabled},
      );

  Future<Map<String, dynamic>> createWebhook(
    Map<String, dynamic> payload, {
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/webhooks',
        query: _profileQuery(profile),
        body: payload,
      );

  Future<Map<String, dynamic>> getRelayStatus({String? profile}) =>
      _transport.requestJson(
        'GET',
        '/api/relay/status',
        query: _profileQuery(profile),
      );

  // Gateway Group Chats (21 `groups.*` JSON-RPC methods)
  Future<List<HermesGroupChat>> listGroupsRpc() async {
    final res = await _gateway.requestMap('groups.list');
    return asJsonMapList(res['groups'] ?? res['rooms'] ?? res['data'])
        .map(HermesGroupChat.fromJson)
        .toList(growable: false);
  }

  Future<HermesGroupChat> createGroupRpc({
    required String name,
    List<String>? members,
    String? topic,
  }) async {
    final res = await _gateway.requestMap('groups.create', <String, dynamic>{
      'name': name,
      if (members != null) 'members': members,
      if (topic != null) 'topic': topic,
    });
    return HermesGroupChat.fromJson(
      res['group'] is Map ? asJsonMap(res['group']) : res,
    );
  }

  Future<Map<String, dynamic>> sendGroupMessageRpc(
    String roomId,
    String text,
  ) =>
      _gateway.requestMap('groups.send', <String, dynamic>{
        'room_id': roomId,
        'text': text,
      });

  Future<Map<String, dynamic>> stopGroupRpc(String roomId) =>
      _gateway.requestMap('groups.stop', <String, dynamic>{'room_id': roomId});

  Future<List<HermesGroupChat>> listAllGroupsRpc() async {
    final res = await _gateway.requestMap('groups.list_all');
    return asJsonMapList(res['groups'] ?? res['rooms'] ?? res['data'])
        .map(HermesGroupChat.fromJson)
        .toList(growable: false);
  }

  Future<Map<String, dynamic>> getGroupLogRpc(
    String roomId, {
    int? sinceSeq,
    int? limit,
  }) =>
      _gateway.requestMap('groups.log', <String, dynamic>{
        'room_id': roomId,
        if (sinceSeq != null) 'since_seq': sinceSeq,
        if (limit != null) 'limit': limit,
      });

  Future<Map<String, dynamic>> getGroupStateRpc(String roomId) =>
      _gateway.requestMap('groups.state', <String, dynamic>{
        'room_id': roomId,
      });

  Future<Map<String, dynamic>> approveGroupRpc(
    String roomId,
    String approvalId, {
    required String choice,
    String? reason,
  }) =>
      _gateway.requestMap('groups.approve', <String, dynamic>{
        'room_id': roomId,
        'approval_id': approvalId,
        'request_id': approvalId,
        'choice': choice,
        if (reason != null && reason.isNotEmpty) 'reason': reason,
      });

  Future<Map<String, dynamic>> continueGroupRpc(String roomId) =>
      _gateway.requestMap('groups.continue', <String, dynamic>{
        'room_id': roomId,
      });

  Future<Map<String, dynamic>> retryGroupRpc(String roomId) =>
      _gateway.requestMap('groups.retry', <String, dynamic>{
        'room_id': roomId,
      });

  Future<Map<String, dynamic>> discardGroupRpc(String roomId) =>
      _gateway.requestMap('groups.discard', <String, dynamic>{
        'room_id': roomId,
      });

  Future<Map<String, dynamic>> renameGroupRpc(String roomId, String name) =>
      _gateway.requestMap('groups.rename', <String, dynamic>{
        'room_id': roomId,
        'name': name,
      });

  Future<Map<String, dynamic>> disbandGroupRpc(String roomId) =>
      _gateway.requestMap('groups.disband', <String, dynamic>{
        'room_id': roomId,
      });

  Future<Map<String, dynamic>> updateGroupContextRpc(
    String roomId, {
    String? goal,
    String? notes,
  }) =>
      _gateway.requestMap('groups.context', <String, dynamic>{
        'room_id': roomId,
        if (goal != null) 'goal': goal,
        if (notes != null) 'notes': notes,
      });

  Future<Map<String, dynamic>> updateGroupMembersRpc(
    String roomId,
    List<String> members,
  ) =>
      _gateway.requestMap('groups.members.update', <String, dynamic>{
        'room_id': roomId,
        'members': members,
      });

  Future<Map<String, dynamic>> callGroupRpc(
    String subMethod, [
    Map<String, dynamic> params = const <String, dynamic>{},
  ]) =>
      _gateway.requestMap(
        subMethod.startsWith('groups.') ? subMethod : 'groups.$subMethod',
        params,
      );

  // Plugins Hub
  Future<List<Map<String, dynamic>>> listPlugins() async {
    final json = await _transport.requestJson('GET', '/api/plugins');
    return asJsonMapList(json['plugins'] ?? json['data']);
  }

  Future<Map<String, dynamic>> installPlugin(Map<String, dynamic> spec) =>
      _transport.requestJson('POST', '/api/plugins/install', body: spec);

  Future<Map<String, dynamic>> togglePlugin(
    String name, {
    required bool enabled,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/plugins/${_encodeSegment(name)}/toggle',
        body: <String, dynamic>{'enabled': enabled},
      );
}

// =============================================================================
// Domain 11: Files, Media, Workspace FS, Git Review, Linear & Host Terminal
// =============================================================================

class HermesFilesApi {
  HermesFilesApi(this._transport, this._auth);

  final HermesHttpTransport _transport;
  final HermesAuthManager _auth;

  // Managed files & media
  Future<List<Map<String, dynamic>>> listManagedFiles({String? profile}) async {
    final json = await _transport.requestJson(
      'GET',
      '/api/files',
      query: _profileQuery(profile),
    );
    return asJsonMapList(json['files'] ?? json['data']);
  }

  Future<Map<String, dynamic>> uploadManagedFile({
    required String filename,
    required Uint8List bytes,
    String contentType = 'application/octet-stream',
    String? profile,
  }) =>
      _transport.uploadMultipart(
        '/api/files/upload-stream',
        query: _profileQuery(profile),
        files: <HermesMultipartFile>[
          HermesMultipartFile(
            fieldName: 'file',
            filename: filename,
            bytes: bytes,
            contentType: contentType,
          ),
        ],
      );

  Future<HermesRawHttpResponse> downloadManagedFile(
    String fileId, {
    int? rangeStart,
    int? rangeEnd,
    String? profile,
  }) =>
      _transport.downloadBytes(
        '/api/files/${_encodeSegment(fileId)}',
        query: _profileQuery(profile),
        rangeStart: rangeStart,
        rangeEnd: rangeEnd,
      );

  Future<HermesRawHttpResponse> downloadMedia(
    String mediaPath, {
    int? rangeStart,
    int? rangeEnd,
  }) =>
      _transport.downloadBytes(
        '/api/media',
        query: <String, String>{'path': mediaPath},
        rangeStart: rangeStart,
        rangeEnd: rangeEnd,
      );

  Stream<List<int>> streamMedia(
    String mediaPath, {
    int? rangeStart,
    int? rangeEnd,
  }) =>
      _transport.openByteStream(
        '/api/media',
        query: <String, String>{'path': mediaPath},
        rangeStart: rangeStart,
        rangeEnd: rangeEnd,
      );

  // Workspace FS
  Future<List<HermesWorkspaceFile>> listDirectory(
    String dirPath, {
    String? profile,
  }) async {
    final json = await _transport.requestJson(
      'GET',
      '/api/fs/list',
      query: _profileQuery(profile, <String, String>{'path': dirPath}),
    );
    return asJsonMapList(json['entries'] ?? json['files'] ?? json['data'])
        .map(HermesWorkspaceFile.fromJson)
        .toList(growable: false);
  }

  Future<Map<String, dynamic>> readWorkspaceFile(
    String filePath, {
    String? profile,
  }) =>
      _transport.requestJson(
        'GET',
        '/api/fs/read',
        query: _profileQuery(profile, <String, String>{'path': filePath}),
      );

  Future<Map<String, dynamic>> writeWorkspaceFile(
    String filePath,
    String content, {
    String? profile,
  }) =>
      _transport.requestJson(
        'PUT',
        '/api/fs/write',
        query: _profileQuery(profile),
        body: <String, dynamic>{'path': filePath, 'content': content},
      );

  Future<Map<String, dynamic>> exportReport(
    Map<String, dynamic> payload, {
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/reports/export',
        query: _profileQuery(profile),
        body: payload,
      );

  // Git Review (22 routes)
  Future<Map<String, dynamic>> getGitStatus({
    required String cwd,
    String? profile,
  }) =>
      _transport.requestJson(
        'GET',
        '/api/git/status',
        query: _profileQuery(profile, <String, String>{'cwd': cwd}),
      );

  Future<Map<String, dynamic>> getGitReview({
    required String cwd,
    String? base,
    String? profile,
  }) =>
      _transport.requestJson(
        'GET',
        '/api/git/review',
        query: _profileQuery(profile, <String, String>{
          'cwd': cwd,
          if (base != null) 'base': base,
        }),
      );

  Future<Map<String, dynamic>> getGitDiff({
    required String cwd,
    String? filePath,
    bool staged = false,
    String? profile,
  }) =>
      _transport.requestJson(
        'GET',
        '/api/git/diff',
        query: _profileQuery(profile, <String, String>{
          'cwd': cwd,
          if (filePath != null) 'path': filePath,
          if (staged) 'staged': 'true',
        }),
      );

  Future<Map<String, dynamic>> stageGitFiles({
    required String cwd,
    required List<String> paths,
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/git/stage',
        query: _profileQuery(profile),
        body: <String, dynamic>{'cwd': cwd, 'paths': paths},
      );

  Future<Map<String, dynamic>> commitGitChanges({
    required String cwd,
    required String message,
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/git/commit',
        query: _profileQuery(profile),
        body: <String, dynamic>{'cwd': cwd, 'message': message},
      );

  Future<Map<String, dynamic>> getGitBranches({
    required String cwd,
    String? profile,
  }) =>
      _transport.requestJson(
        'GET',
        '/api/git/branches',
        query: _profileQuery(profile, <String, String>{'cwd': cwd}),
      );

  Future<Map<String, dynamic>> getGitBaseBranches({
    required String cwd,
    String? profile,
  }) =>
      _transport.requestJson(
        'GET',
        '/api/git/base-branches',
        query: _profileQuery(profile, <String, String>{'cwd': cwd}),
      );

  Future<Map<String, dynamic>> listGitWorktrees({
    required String cwd,
    String? profile,
  }) =>
      _transport.requestJson(
        'GET',
        '/api/git/worktrees',
        query: _profileQuery(profile, <String, String>{'cwd': cwd}),
      );

  Future<Map<String, dynamic>> switchGitBranch({
    required String cwd,
    required String branch,
    bool create = false,
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/git/branch/switch',
        query: _profileQuery(profile),
        body: <String, dynamic>{
          'cwd': cwd,
          'branch': branch,
          if (create) 'create': true,
        },
      );

  Future<Map<String, dynamic>> addGitWorktree({
    required String cwd,
    required String path,
    String? branch,
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/git/worktree/add',
        query: _profileQuery(profile),
        body: <String, dynamic>{
          'cwd': cwd,
          'path': path,
          if (branch != null && branch.isNotEmpty) 'branch': branch,
        },
      );

  Future<Map<String, dynamic>> removeGitWorktree({
    required String cwd,
    required String path,
    bool force = false,
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/git/worktree/remove',
        query: _profileQuery(profile),
        body: <String, dynamic>{
          'cwd': cwd,
          'path': path,
          if (force) 'force': true,
        },
      );

  Future<Map<String, dynamic>> listGitReviewFiles({
    required String cwd,
    String? base,
    String? profile,
  }) =>
      _transport.requestJson(
        'GET',
        '/api/git/review/list',
        query: _profileQuery(profile, <String, String>{
          'cwd': cwd,
          if (base != null && base.isNotEmpty) 'base': base,
        }),
      );

  Future<Map<String, dynamic>> getGitReviewDiff({
    required String cwd,
    required String path,
    bool staged = false,
    String? base,
    String? profile,
  }) =>
      _transport.requestJson(
        'GET',
        '/api/git/review/diff',
        query: _profileQuery(profile, <String, String>{
          'cwd': cwd,
          'path': path,
          if (staged) 'staged': 'true',
          if (base != null && base.isNotEmpty) 'base': base,
        }),
      );

  Future<Map<String, dynamic>> getGitFileDiff({
    required String cwd,
    required String path,
    bool staged = false,
    String? profile,
  }) =>
      _transport.requestJson(
        'GET',
        '/api/git/file-diff',
        query: _profileQuery(profile, <String, String>{
          'cwd': cwd,
          'path': path,
          if (staged) 'staged': 'true',
        }),
      );

  Future<Map<String, dynamic>> getGitCommitContext({
    required String cwd,
    String? profile,
  }) =>
      _transport.requestJson(
        'GET',
        '/api/git/review/commit-context',
        query: _profileQuery(profile, <String, String>{'cwd': cwd}),
      );

  Future<Map<String, dynamic>> revParseGit({
    required String cwd,
    String ref = 'HEAD',
    String? profile,
  }) =>
      _transport.requestJson(
        'GET',
        '/api/git/review/rev-parse',
        query: _profileQuery(profile, <String, String>{'cwd': cwd, 'ref': ref}),
      );

  Future<Map<String, dynamic>> getGitShipInfo({
    required String cwd,
    String? base,
    String? profile,
  }) =>
      _transport.requestJson(
        'GET',
        '/api/git/review/ship-info',
        query: _profileQuery(profile, <String, String>{
          'cwd': cwd,
          if (base != null && base.isNotEmpty) 'base': base,
        }),
      );

  Future<Map<String, dynamic>> listGitReviewPrs({
    required String cwd,
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/git/review/pr-list',
        query: _profileQuery(profile),
        body: <String, dynamic>{'cwd': cwd},
      );

  Future<Map<String, dynamic>> stageGitReviewFiles({
    required String cwd,
    required List<String> paths,
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/git/review/stage',
        query: _profileQuery(profile),
        body: <String, dynamic>{'cwd': cwd, 'paths': paths},
      );

  Future<Map<String, dynamic>> unstageGitReviewFiles({
    required String cwd,
    required List<String> paths,
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/git/review/unstage',
        query: _profileQuery(profile),
        body: <String, dynamic>{'cwd': cwd, 'paths': paths},
      );

  Future<Map<String, dynamic>> revertGitReviewFiles({
    required String cwd,
    required List<String> paths,
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/git/review/revert',
        query: _profileQuery(profile),
        body: <String, dynamic>{'cwd': cwd, 'paths': paths},
      );

  Future<Map<String, dynamic>> commitGitReview({
    required String cwd,
    required String message,
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/git/review/commit',
        query: _profileQuery(profile),
        body: <String, dynamic>{'cwd': cwd, 'message': message},
      );

  Future<Map<String, dynamic>> pushGitReview({
    required String cwd,
    String? remote,
    String? branch,
    bool setUpstream = false,
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/git/review/push',
        query: _profileQuery(profile),
        body: <String, dynamic>{
          'cwd': cwd,
          if (remote != null && remote.isNotEmpty) 'remote': remote,
          if (branch != null && branch.isNotEmpty) 'branch': branch,
          if (setUpstream) 'set_upstream': true,
        },
      );

  Future<Map<String, dynamic>> createGitReviewPr({
    required String cwd,
    required String title,
    required String body,
    String? baseBranch,
    bool draft = false,
    String? profile,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/git/review/create-pr',
        query: _profileQuery(profile),
        body: <String, dynamic>{
          'cwd': cwd,
          'title': title,
          'body': body,
          if (baseBranch != null && baseBranch.isNotEmpty) 'base': baseBranch,
          if (draft) 'draft': true,
        },
      );

  Future<Map<String, dynamic>> getGitGhAuth({
    required String cwd,
    String? profile,
  }) =>
      _transport.requestJson(
        'GET',
        '/api/git/gh-auth',
        query: _profileQuery(profile, <String, String>{'cwd': cwd}),
      );

  Future<Map<String, dynamic>> getGitHubPr({
    required String cwd,
    String? branch,
    String? profile,
  }) =>
      _transport.requestJson(
        'GET',
        '/api/git/github-pr',
        query: _profileQuery(profile, <String, String>{
          'cwd': cwd,
          if (branch != null && branch.isNotEmpty) 'branch': branch,
        }),
      );

  Future<Map<String, dynamic>> getLinearIssue(
    String issueId, {
    String? profile,
  }) =>
      _transport.requestJson(
        'GET',
        '/api/linear/issue',
        query: _profileQuery(profile, <String, String>{'id': issueId}),
      );

  Future<Map<String, dynamic>> callGitRoute(
    String method,
    String subPath, {
    Map<String, String>? query,
    Object? body,
  }) =>
      _transport.requestJson(
        method,
        subPath.startsWith('/api/git/') ? subPath : '/api/git/$subPath',
        query: query,
        body: body,
      );

  // Linear & Host Terminal
  Future<List<Map<String, dynamic>>> listLinearIssues({
    String? queryText,
    String? profile,
  }) async {
    final json = await _transport.requestJson(
      'GET',
      '/api/linear/issues',
      query: _profileQuery(profile, <String, String>{
        if (queryText != null && queryText.isNotEmpty) 'q': queryText,
      }),
    );
    return asJsonMapList(json['issues'] ?? json['data']);
  }

  Future<HermesHostTerminalSocket> openHostTerminal({
    String? sessionId,
    String? cwd,
    String? profile,
    bool useSubprotocolTicket = false,
  }) =>
      HermesHostTerminalSocket.connect(
        transport: _transport,
        authManager: _auth,
        sessionId: sessionId,
        cwd: cwd,
        profile: profile,
        useSubprotocolTicket: useSubprotocolTicket,
      );
}

// =============================================================================
// Domain 12: Subagents, Processes, Vault, System, Analytics, Ops & Display
// =============================================================================

class HermesOpsApi {
  HermesOpsApi(this._transport, this._gateway);

  final HermesHttpTransport _transport;
  final HermesGatewaySocket _gateway;

  // Subagents & Delegation
  Future<List<HermesSubagent>> listSubagents({
    String? sessionId,
    String? profile,
  }) async {
    final json = await _transport.requestJson(
      'GET',
      '/api/subagents',
      query: _profileQuery(profile, <String, String>{
        if (sessionId != null) 'session_id': sessionId,
      }),
    );
    return asJsonMapList(json['subagents'] ?? json['data'])
        .map(HermesSubagent.fromJson)
        .toList(growable: false);
  }

  Future<Map<String, dynamic>> tailSubagentRpc(String subagentId) =>
      _gateway.requestMap('subagent.tail', <String, dynamic>{
        'subagent_id': subagentId,
      });

  Future<Map<String, dynamic>> steerSubagentRpc(
    String subagentId,
    String text,
  ) =>
      _gateway.requestMap('subagent.steer', <String, dynamic>{
        'subagent_id': subagentId,
        'text': text,
      });

  Future<Map<String, dynamic>> interruptSubagentRpc(String subagentId) =>
      _gateway.requestMap('subagent.interrupt', <String, dynamic>{
        'subagent_id': subagentId,
      });

  Future<Map<String, dynamic>> pauseDelegationRpc(String sessionId) =>
      _gateway.requestMap('delegation.pause', <String, dynamic>{
        'session_id': sessionId,
      });

  Future<Map<String, dynamic>> resumeDelegationRpc(String sessionId) =>
      _gateway.requestMap('delegation.resume', <String, dynamic>{
        'session_id': sessionId,
      });

  // Background Processes
  Future<List<Map<String, dynamic>>> listBackgroundProcesses({
    String? profile,
  }) async {
    final json = await _transport.requestJson(
      'GET',
      '/api/processes',
      query: _profileQuery(profile),
    );
    return asJsonMapList(json['processes'] ?? json['data']);
  }

  Future<Map<String, dynamic>> killBackgroundProcess(String processId) =>
      _transport.requestJson(
        'POST',
        '/api/processes/${_encodeSegment(processId)}/kill',
      );

  // Credential Vault RPCs
  Future<Map<String, dynamic>> vaultStatusRpc() =>
      _gateway.requestMap('vault.status');

  Future<Map<String, dynamic>> vaultUnlockRpc(String passphrase) =>
      _gateway.requestMap('vault.unlock', <String, dynamic>{
        'passphrase': passphrase,
      });

  Future<Map<String, dynamic>> vaultLockRpc() =>
      _gateway.requestMap('vault.lock');

  // System, Logs & Analytics
  Future<Map<String, dynamic>> getSystemStats({bool background = false}) =>
      _transport.requestJson(
        'GET',
        '/api/system/stats',
        background: background,
      );

  Future<Map<String, dynamic>> getLogs({
    int? lines,
    String? level,
    String? source,
  }) =>
      _transport.requestJson(
        'GET',
        '/api/logs',
        query: <String, String>{
          if (lines != null) 'lines': '$lines',
          if (level != null) 'level': level,
          if (source != null) 'source': source,
        },
      );

  Future<Map<String, dynamic>> getUsageAnalytics({
    String? range,
    String? profile,
  }) =>
      _transport.requestJson(
        'GET',
        '/api/analytics/usage',
        query: _profileQuery(profile, <String, String>{
          if (range != null) 'range': range,
        }),
      );

  Future<Map<String, dynamic>> getModelAnalytics({
    String? range,
    String? profile,
  }) =>
      _transport.requestJson(
        'GET',
        '/api/analytics/models',
        query: _profileQuery(profile, <String, String>{
          if (range != null) 'range': range,
        }),
      );

  // Gateway Lifecycle, Update, Doctor, Security Audit, Backup, Hooks, Transfer
  Future<Map<String, dynamic>> restartGateway() =>
      _transport.requestJson('POST', '/api/gateway/restart');

  Future<Map<String, dynamic>> checkUpdate() =>
      _transport.requestJson('GET', '/api/update/check');

  Future<Map<String, dynamic>> applyUpdate() =>
      _transport.requestJson('POST', '/api/update/apply');

  Future<Map<String, dynamic>> runDoctor() =>
      _transport.requestJson('POST', '/api/doctor');

  Future<Map<String, dynamic>> runSecurityAudit() =>
      _transport.requestJson('POST', '/api/security-audit');

  Future<Map<String, dynamic>> createBackup() =>
      _transport.requestJson('POST', '/api/backup');

  Future<Map<String, dynamic>> listHooks({String? profile}) =>
      _transport.requestJson(
        'GET',
        '/api/hooks',
        query: _profileQuery(profile),
      );

  Future<Map<String, dynamic>> updateHooks(
    Map<String, dynamic> hooks, {
    String? profile,
  }) =>
      _transport.requestJson(
        'PUT',
        '/api/hooks',
        query: _profileQuery(profile),
        body: hooks,
      );

  Future<Map<String, dynamic>> exportTransferBundle({
    Map<String, dynamic>? options,
  }) =>
      _transport.requestJson(
        'POST',
        '/api/transfer/export',
        body: options ?? const <String, dynamic>{},
      );

  Future<Map<String, dynamic>> importTransferBundle(
    Map<String, dynamic> bundle,
  ) =>
      _transport.requestJson('POST', '/api/transfer/import', body: bundle);

  // Bot Screen Display (REST + JSON-RPC + RFB WebSocket)
  Future<Map<String, dynamic>> getDisplayStatus() =>
      _transport.requestJson('GET', '/api/display/status');

  Future<Map<String, dynamic>> displayStatusRpc() =>
      _gateway.requestMap('display.status');

  Future<Map<String, dynamic>> displayStartRpc({
    Map<String, dynamic>? params,
  }) =>
      _gateway.requestMap('display.start', params ?? const <String, dynamic>{});

  Future<Map<String, dynamic>> displayStopRpc() =>
      _gateway.requestMap('display.stop');

  Future<Map<String, dynamic>> displayInstallRpc() =>
      _gateway.requestMap('display.install');

  Future<Map<String, dynamic>> displayObserveRpc({String? sessionId}) =>
      _gateway.requestMap('display.observe', <String, dynamic>{
        if (sessionId != null && sessionId.isNotEmpty) 'session_id': sessionId,
      });

  Future<Map<String, dynamic>> displayThumbnailRpc({
    int? maxWidth,
    int? quality,
  }) =>
      _gateway.requestMap('display.thumbnail', <String, dynamic>{
        if (maxWidth != null) 'max_width': maxWidth,
        if (quality != null) 'quality': quality,
      });

  Future<Map<String, dynamic>> displayAcquireLeaseRpc({
    String? viewerId,
    int? ttlSeconds,
  }) =>
      _gateway.requestMap('display.lease.acquire', <String, dynamic>{
        if (viewerId != null && viewerId.isNotEmpty) 'viewer_id': viewerId,
        if (ttlSeconds != null) 'ttl_seconds': ttlSeconds,
      });

  Future<Map<String, dynamic>> displayReleaseLeaseRpc({String? viewerId}) =>
      _gateway.requestMap('display.lease.release', <String, dynamic>{
        if (viewerId != null && viewerId.isNotEmpty) 'viewer_id': viewerId,
      });

  Uri resolveDisplayWsUri(String displayTicket) => _transport.endpoint
      .resolveWsUri('/api/display/ws', <String, String>{
        'display_ticket': displayTicket,
      });

  Future<HermesDisplaySocket> openDisplay({String? sessionId}) =>
      HermesDisplaySocket.observeAndConnect(
        transport: _transport,
        gateway: _gateway,
        sessionId: sessionId,
      );
}
