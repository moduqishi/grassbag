import 'dart:convert';

import 'package:meta/meta.dart';

/// Helper parsers for loose JSON payloads returned by Hermes Gateway.
Map<String, dynamic> asJsonMap(Object? raw) {
  if (raw is Map<String, dynamic>) return raw;
  if (raw is Map) {
    return <String, dynamic>{
      for (final entry in raw.entries) entry.key.toString(): entry.value,
    };
  }
  return const <String, dynamic>{};
}

List<Map<String, dynamic>> asJsonMapList(Object? raw) {
  if (raw is! List) return const <Map<String, dynamic>>[];
  return <Map<String, dynamic>>[
    for (final item in raw)
      if (item is Map) asJsonMap(item),
  ];
}

List<String> asStringList(Object? raw) {
  if (raw is! List) return const <String>[];
  return <String>[
    for (final item in raw)
      if (item != null) item.toString(),
  ];
}

int? asIntOrNull(Object? raw) {
  if (raw is int) return raw;
  if (raw is num) return raw.toInt();
  if (raw is String) return int.tryParse(raw.trim());
  return null;
}

double? asDoubleOrNull(Object? raw) {
  if (raw is double) return raw;
  if (raw is num) return raw.toDouble();
  if (raw is String) return double.tryParse(raw.trim());
  return null;
}

bool? asBoolOrNull(Object? raw) {
  if (raw is bool) return raw;
  if (raw is String) {
    final lower = raw.trim().toLowerCase();
    if (lower == 'true') return true;
    if (lower == 'false') return false;
  }
  return null;
}

String? asNonEmptyString(Object? raw) {
  if (raw == null) return null;
  final s = raw.toString().trim();
  return s.isEmpty ? null : s;
}

// -----------------------------------------------------------------------------
// Endpoint, Errors & Connection Phase
// -----------------------------------------------------------------------------

/// Per-host TLS trust policy for self-signed HTTPS servers.
///
/// Never disables TLS verification globally; always scopes to target `host:port`.
@immutable
class HermesTlsPolicy {
  const HermesTlsPolicy({
    this.allowSelfSigned = false,
    this.pinnedSha256Fingerprint,
    this.onCertificateObserved,
  });

  /// Opt-in trust for self-signed certificates on the exact target `host:port`.
  final bool allowSelfSigned;

  /// Optional TOFU SHA-256 fingerprint (64 hex chars, optional colons/`sha256:` prefix).
  /// When set, the server certificate's DER SHA-256 MUST match this fingerprint.
  final String? pinnedSha256Fingerprint;

  /// Optional callback invoked when a certificate is observed on a bad-cert callback
  /// (enabling TOFU fingerprint capture & confirmation flows).
  final void Function(String host, int port, String sha256Hex)? onCertificateObserved;
}

/// Target Hermes Gateway Webapp Listener endpoint (strictly remote HTTP/HTTPS).
@immutable
class HermesEndpoint {
  HermesEndpoint({
    required Uri baseUri,
    this.tlsPolicy = const HermesTlsPolicy(),
    this.defaultProfile,
  }) : baseUri = _normalizeBaseUri(baseUri) {
    if (this.baseUri.scheme != 'http' && this.baseUri.scheme != 'https') {
      throw ArgumentError.value(
        baseUri,
        'baseUri',
        'HermesEndpoint requires an http:// or https:// URI',
      );
    }
    if (this.baseUri.host.isEmpty) {
      throw ArgumentError.value(baseUri, 'baseUri', 'Host must not be empty');
    }
  }

  factory HermesEndpoint.parse(
    String rawUrl, {
    HermesTlsPolicy tlsPolicy = const HermesTlsPolicy(),
    String? defaultProfile,
  }) {
    final trimmed = rawUrl.trim();
    final withScheme = RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]*://').hasMatch(trimmed)
        ? trimmed
        : 'https://$trimmed';
    return HermesEndpoint(
      baseUri: Uri.parse(withScheme),
      tlsPolicy: tlsPolicy,
      defaultProfile: defaultProfile,
    );
  }

  final Uri baseUri;
  final HermesTlsPolicy tlsPolicy;
  final String? defaultProfile;

  int get effectivePort =>
      baseUri.hasPort ? baseUri.port : (baseUri.scheme == 'https' ? 443 : 80);

  bool get isHttps => baseUri.scheme == 'https';

  /// Resolves a relative API path against [baseUri], preserving any reverse-proxy
  /// base path prefix (e.g. `https://host.example.com/hermes`).
  Uri resolveHttpUri(String path, [Map<String, String>? queryParameters]) {
    final normalizedPath = path.startsWith('/') ? path : '/$path';
    final basePath = baseUri.path.endsWith('/')
        ? baseUri.path.substring(0, baseUri.path.length - 1)
        : baseUri.path;
    final mergedPath = '$basePath$normalizedPath';
    return Uri(
      scheme: baseUri.scheme,
      host: baseUri.host,
      port: baseUri.hasPort ? baseUri.port : null,
      path: mergedPath,
      queryParameters:
          (queryParameters == null || queryParameters.isEmpty) ? null : queryParameters,
    );
  }

  /// Resolves a WebSocket `ws://` / `wss://` URI against [baseUri].
  Uri resolveWsUri(String path, [Map<String, String>? queryParameters]) {
    final httpUri = resolveHttpUri(path, queryParameters);
    return httpUri.replace(scheme: httpUri.scheme == 'https' ? 'wss' : 'ws');
  }

  static Uri _normalizeBaseUri(Uri uri) {
    final cleanPath = uri.path == '/'
        ? ''
        : uri.path.replaceFirst(RegExp(r'/+$'), '');
    return Uri(
      scheme: uri.scheme.toLowerCase(),
      host: uri.host,
      port: uri.hasPort ? uri.port : null,
      path: cleanPath,
    );
  }
}

/// Structured HTTP / WebSocket / JSON-RPC error surfaced by `hermes_client`.
class HermesException implements Exception {
  const HermesException({
    required this.status,
    required this.code,
    required this.message,
    this.rpcCode,
    this.retryAfterSeconds,
    this.details,
  });

  final int status;
  final String code;
  final String message;
  final int? rpcCode;
  final int? retryAfterSeconds;
  final Object? details;

  bool get isUnauthorized => status == 401 || code == 'hermes/unauthorized';
  bool get isForbidden => status == 403 || code == 'hermes/forbidden';
  bool get isRateLimited => status == 429 || code == 'hermes/rate_limited';
  bool get isConflict => status == 409 || code == 'hermes/conflict';
  bool get isNotFound => status == 404 || code == 'hermes/not_found';
  bool get isServerError => status >= 500 && status < 600;
  bool get isNetworkError => status == 0;

  @override
  String toString() =>
      'HermesException(status: $status, code: $code${rpcCode != null ? ', rpcCode: $rpcCode' : ''}: $message)';
}

/// High-level connection lifecycle for a remote Hermes Gateway.
enum HermesConnectionPhase {
  disconnected,
  connecting,
  handshaking,
  connected,
  reconnecting,
  needsAuth,
  error,
}

/// WebSocket close codes documented in Hermes Gateway (`web_server_chat.py`).
abstract final class HermesWsCloseCode {
  static const int unauthorized = 4001;
  static const int unauthorizedAlt = 4401;
  static const int forbidden = 4003;
  static const int forbiddenAlt = 4403;
  static const int notFound = 4004;
  static const int notFoundAlt = 4404;
  static const int timeout = 4008;
  static const int timeoutAlt = 4408;
  static const int rateLimited = 4429;

  static bool isAuthFailure(int? code) =>
      code == unauthorized || code == unauthorizedAlt;
  static bool isRateLimited(int? code) => code == rateLimited;
}

// -----------------------------------------------------------------------------
// Discovery, Status, Auth & Identity Models
// -----------------------------------------------------------------------------

@immutable
class HermesHealth {
  const HermesHealth({
    required this.ok,
    this.version = '',
    this.displayVersion = '',
    this.commit = '',
    this.authRequired = false,
    this.raw = const <String, dynamic>{},
  });

  factory HermesHealth.fromJson(Map<String, dynamic> json) {
    return HermesHealth(
      ok: json['ok'] == true,
      version: json['version']?.toString() ?? '',
      displayVersion:
          json['displayVersion']?.toString() ?? json['version']?.toString() ?? '',
      commit: json['commit']?.toString() ?? '',
      authRequired: json['auth_required'] == true,
      raw: Map<String, dynamic>.unmodifiable(json),
    );
  }

  final bool ok;
  final String version;
  final String displayVersion;
  final String commit;
  final bool authRequired;
  final Map<String, dynamic> raw;
}

@immutable
class HermesAuthProviderInfo {
  const HermesAuthProviderInfo({
    required this.name,
    required this.displayName,
    this.supportsPassword = false,
    this.raw = const <String, dynamic>{},
  });

  factory HermesAuthProviderInfo.fromJson(Map<String, dynamic> json) {
    final name = json['name']?.toString() ?? '';
    return HermesAuthProviderInfo(
      name: name,
      displayName: json['display_name']?.toString() ?? name,
      supportsPassword: json['supports_password'] == true,
      raw: Map<String, dynamic>.unmodifiable(json),
    );
  }

  final String name;
  final String displayName;
  final bool supportsPassword;
  final Map<String, dynamic> raw;
}

@immutable
class HermesGatewayStatus {
  const HermesGatewayStatus({
    this.version = '',
    this.releaseDate = '',
    this.gatewayRunning = false,
    this.gatewayState = 'unknown',
    this.overall = 'unknown',
    this.components = const <String, dynamic>{},
    this.authRequired = false,
    this.authProviders = const <HermesAuthProviderInfo>[],
    this.authFlows = const <String>[],
    this.peerAccess = const <String, dynamic>{},
    this.raw = const <String, dynamic>{},
  });

  factory HermesGatewayStatus.fromJson(Map<String, dynamic> json) {
    return HermesGatewayStatus(
      version: json['version']?.toString() ?? '',
      releaseDate: json['release_date']?.toString() ?? '',
      gatewayRunning: json['gateway_running'] == true,
      gatewayState: json['gateway_state']?.toString() ?? 'unknown',
      overall: json['overall']?.toString() ?? 'unknown',
      components: Map<String, dynamic>.unmodifiable(asJsonMap(json['components'])),
      authRequired: json['auth_required'] == true,
      authProviders: asJsonMapList(json['auth_providers'])
          .map(HermesAuthProviderInfo.fromJson)
          .toList(growable: false),
      authFlows: asStringList(json['auth_flows']),
      peerAccess: Map<String, dynamic>.unmodifiable(asJsonMap(json['peer_access'])),
      raw: Map<String, dynamic>.unmodifiable(json),
    );
  }

  final String version;
  final String releaseDate;
  final bool gatewayRunning;
  final String gatewayState;
  final String overall;
  final Map<String, dynamic> components;
  final bool authRequired;
  final List<HermesAuthProviderInfo> authProviders;
  final List<String> authFlows;
  final Map<String, dynamic> peerAccess;
  final Map<String, dynamic> raw;

  bool get supportsNativePkce => authFlows.contains('native_pkce');
  bool get supportsPasswordLogin =>
      authProviders.any((p) => p.supportsPassword || p.name == 'basic');
  bool get isSessionTokenOnlyMode => authRequired && authProviders.isEmpty;
}

@immutable
class HermesAuthUser {
  const HermesAuthUser({
    required this.userId,
    required this.provider,
    this.displayName = '',
    this.expiresAt,
    this.raw = const <String, dynamic>{},
  });

  factory HermesAuthUser.fromJson(Map<String, dynamic> json) {
    final userId = json['user_id']?.toString() ?? '';
    return HermesAuthUser(
      userId: userId,
      provider: json['provider']?.toString() ?? '',
      displayName: json['display_name']?.toString() ?? userId,
      expiresAt: asIntOrNull(json['expires_at']),
      raw: Map<String, dynamic>.unmodifiable(json),
    );
  }

  final String userId;
  final String provider;
  final String displayName;
  final int? expiresAt;
  final Map<String, dynamic> raw;
}

@immutable
class HermesHostIdentity {
  const HermesHostIdentity({
    required this.installId,
    this.profile = 'default',
    this.surface = 'webapp',
    this.pid,
    this.hostname = '',
    this.raw = const <String, dynamic>{},
  });

  factory HermesHostIdentity.fromJson(Map<String, dynamic> json) {
    return HermesHostIdentity(
      installId: json['install_id']?.toString() ?? '',
      profile: json['profile']?.toString() ?? 'default',
      surface: json['surface']?.toString() ?? 'webapp',
      pid: asIntOrNull(json['pid']),
      hostname: json['hostname']?.toString() ?? '',
      raw: Map<String, dynamic>.unmodifiable(json),
    );
  }

  final String installId;
  final String profile;
  final String surface;
  final int? pid;
  final String hostname;
  final Map<String, dynamic> raw;
}

/// Auth mode held by a [HermesTokenBundle] / [HermesAuthCredentials].
enum HermesAuthKind {
  none,
  nativePkce,
  legacyCookie,
  sessionToken,
  cloudMachinePass,
}

/// Immutable token & cookie credential bundle for a Hermes Gateway host.
@immutable
class HermesTokenBundle {
  const HermesTokenBundle({
    required this.kind,
    this.accessToken,
    this.refreshToken,
    this.expiresAtEpochSec,
    this.provider,
    this.userId,
    this.loginId,
    this.cookieHeader,
    this.useSessionTokenHeader = false,
    this.portalAccessToken,
    this.portalRefreshToken,
    this.cloudAgentId,
  });

  const HermesTokenBundle.none()
      : kind = HermesAuthKind.none,
        accessToken = null,
        refreshToken = null,
        expiresAtEpochSec = null,
        provider = null,
        userId = null,
        loginId = null,
        cookieHeader = null,
        useSessionTokenHeader = false,
        portalAccessToken = null,
        portalRefreshToken = null,
        cloudAgentId = null;

  factory HermesTokenBundle.sessionToken(
    String token, {
    bool useSessionTokenHeader = false,
  }) {
    return HermesTokenBundle(
      kind: HermesAuthKind.sessionToken,
      accessToken: token,
      provider: 'session-token',
      useSessionTokenHeader: useSessionTokenHeader,
    );
  }

  factory HermesTokenBundle.fromTokenJson(
    Map<String, dynamic> json, {
    HermesAuthKind kind = HermesAuthKind.nativePkce,
    String? loginId,
    String? previousRefreshToken,
    String? previousProvider,
    String? previousUserId,
  }) {
    final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final expiresAt = asIntOrNull(json['expires_at']) ??
        (() {
          final expiresIn = asIntOrNull(json['expires_in']);
          return expiresIn != null ? nowSec + expiresIn : null;
        })();
    return HermesTokenBundle(
      kind: kind,
      accessToken: asNonEmptyString(json['access_token']),
      refreshToken:
          asNonEmptyString(json['refresh_token']) ?? previousRefreshToken,
      expiresAtEpochSec: expiresAt,
      provider: asNonEmptyString(json['provider']) ?? previousProvider,
      userId: asNonEmptyString(json['user_id']) ?? previousUserId,
      loginId: asNonEmptyString(loginId) ?? asNonEmptyString(json['login_id']),
    );
  }

  final HermesAuthKind kind;
  final String? accessToken;
  final String? refreshToken;
  final int? expiresAtEpochSec;
  final String? provider;
  final String? userId;
  final String? loginId;
  final String? cookieHeader;
  final bool useSessionTokenHeader;
  final String? portalAccessToken;
  final String? portalRefreshToken;
  final String? cloudAgentId;

  bool get hasBearer => accessToken != null && accessToken!.isNotEmpty;
  bool get hasCookie => cookieHeader != null && cookieHeader!.isNotEmpty;
  bool get hasRefreshToken => refreshToken != null && refreshToken!.isNotEmpty;
  bool get isAuthenticated => hasBearer || hasCookie;

  bool isExpiredOrNearExpiry({Duration skew = const Duration(seconds: 60)}) {
    final exp = expiresAtEpochSec;
    if (exp == null) return false;
    final threshold =
        (DateTime.now().millisecondsSinceEpoch ~/ 1000) + skew.inSeconds;
    return exp <= threshold;
  }

  HermesTokenBundle copyWith({
    HermesAuthKind? kind,
    String? accessToken,
    String? refreshToken,
    int? expiresAtEpochSec,
    String? provider,
    String? userId,
    String? loginId,
    String? cookieHeader,
    bool? useSessionTokenHeader,
    String? portalAccessToken,
    String? portalRefreshToken,
    String? cloudAgentId,
  }) {
    return HermesTokenBundle(
      kind: kind ?? this.kind,
      accessToken: accessToken ?? this.accessToken,
      refreshToken: refreshToken ?? this.refreshToken,
      expiresAtEpochSec: expiresAtEpochSec ?? this.expiresAtEpochSec,
      provider: provider ?? this.provider,
      userId: userId ?? this.userId,
      loginId: loginId ?? this.loginId,
      cookieHeader: cookieHeader ?? this.cookieHeader,
      useSessionTokenHeader:
          useSessionTokenHeader ?? this.useSessionTokenHeader,
      portalAccessToken: portalAccessToken ?? this.portalAccessToken,
      portalRefreshToken: portalRefreshToken ?? this.portalRefreshToken,
      cloudAgentId: cloudAgentId ?? this.cloudAgentId,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'kind': kind.name,
        if (accessToken != null) 'access_token': accessToken,
        if (refreshToken != null) 'refresh_token': refreshToken,
        if (expiresAtEpochSec != null) 'expires_at': expiresAtEpochSec,
        if (provider != null) 'provider': provider,
        if (userId != null) 'user_id': userId,
        if (loginId != null) 'login_id': loginId,
        if (cookieHeader != null) 'cookie_header': cookieHeader,
        if (useSessionTokenHeader) 'use_session_token_header': true,
        if (portalAccessToken != null) 'portal_access_token': portalAccessToken,
        if (portalRefreshToken != null)
          'portal_refresh_token': portalRefreshToken,
        if (cloudAgentId != null) 'cloud_agent_id': cloudAgentId,
      };
}

/// Discovery & reverse-proxy diagnosis severity.
enum HermesDiagnosticSeverity { info, warning, error }

@immutable
class HermesDiagnosticIssue {
  const HermesDiagnosticIssue({
    required this.code,
    required this.severity,
    required this.title,
    required this.message,
    this.suggestion,
  });

  final String code;
  final HermesDiagnosticSeverity severity;
  final String title;
  final String message;
  final String? suggestion;
}

@immutable
class HermesDiscoveryResult {
  const HermesDiscoveryResult({
    required this.endpoint,
    required this.reachable,
    this.health,
    this.status,
    this.providers = const <HermesAuthProviderInfo>[],
    this.user,
    this.hostIdentity,
    this.issues = const <HermesDiagnosticIssue>[],
    this.latencyMs,
  });

  final HermesEndpoint endpoint;
  final bool reachable;
  final HermesHealth? health;
  final HermesGatewayStatus? status;
  final List<HermesAuthProviderInfo> providers;
  final HermesAuthUser? user;
  final HermesHostIdentity? hostIdentity;
  final List<HermesDiagnosticIssue> issues;
  final int? latencyMs;

  bool get authRequired =>
      status?.authRequired ?? health?.authRequired ?? false;
  bool get supportsNativePkce => status?.supportsNativePkce ?? false;
  bool get supportsPasswordLogin =>
      providers.any((p) => p.supportsPassword || p.name == 'basic') ||
      (status?.supportsPasswordLogin ?? false);
  bool get isSessionTokenOnlyMode => authRequired && providers.isEmpty;
}

/// Hosted Hermes Cloud agent entry returned by `GET /api/agents` on Nous Portal.
@immutable
class HermesCloudAgent {
  const HermesCloudAgent({
    required this.agentId,
    required this.name,
    required this.url,
    this.status = 'unknown',
    this.raw = const <String, dynamic>{},
  });

  factory HermesCloudAgent.fromJson(Map<String, dynamic> json) {
    final id = (json['agentId'] ?? json['agent_id'] ?? json['id'] ?? '').toString();
    final url = (json['dashboardUrl'] ??
            json['dashboard_url'] ??
            json['url'] ??
            json['gateway_url'] ??
            '')
        .toString();
    final status = (json['dashboardGatewayState'] ??
            json['dashboard_gateway_state'] ??
            json['status'] ??
            'unknown')
        .toString();
    return HermesCloudAgent(
      agentId: id,
      name: (json['name'] ?? json['display_name'] ?? id).toString(),
      url: url,
      status: status,
      raw: Map<String, dynamic>.unmodifiable(json),
    );
  }

  final String agentId;
  final String name;
  final String url;
  final String status;
  final Map<String, dynamic> raw;
}

/// One-time WebSocket ticket minted by `/api/auth/ws-ticket` or `/api/webapp/socket-ticket`.
@immutable
class HermesWsTicket {
  const HermesWsTicket({
    required this.ticket,
    this.socket,
    this.expiresInSeconds,
    this.raw = const <String, dynamic>{},
  });

  factory HermesWsTicket.fromJson(
    Map<String, dynamic> json, {
    String? socket,
  }) {
    return HermesWsTicket(
      ticket: (json['ticket'] ?? json['ws_ticket'] ?? '').toString(),
      socket: socket ?? asNonEmptyString(json['socket']),
      expiresInSeconds:
          asIntOrNull(json['ttl_seconds'] ?? json['expires_in']),
      raw: Map<String, dynamic>.unmodifiable(json),
    );
  }

  final String ticket;
  final String? socket;
  final int? expiresInSeconds;
  final Map<String, dynamic> raw;
}

// -----------------------------------------------------------------------------
// Gateway Handshake & Protocol Metadata Models
// -----------------------------------------------------------------------------

@immutable
class HermesGatewayReady {
  const HermesGatewayReady({
    this.skin = const <String, dynamic>{},
    this.skinEtag,
    this.changeEvents = false,
    this.replayEpoch,
    this.heartbeat = false,
    this.sessionAuthority = false,
    this.replySurface = false,
    this.resumedHandshake = false,
    this.replayPaging = false,
    this.raw = const <String, dynamic>{},
  });

  factory HermesGatewayReady.fromJson(Map<String, dynamic> json) {
    return HermesGatewayReady(
      skin: Map<String, dynamic>.unmodifiable(asJsonMap(json['skin'])),
      skinEtag: asNonEmptyString(json['skin_etag']),
      changeEvents: json['change_events'] == true,
      replayEpoch: asNonEmptyString(json['replay_epoch']),
      heartbeat: json['heartbeat'] == true,
      sessionAuthority: json['session_authority'] == true,
      replySurface: json['reply_surface'] == true,
      resumedHandshake: json['resumed_handshake'] == true,
      replayPaging: json['replay_paging'] == true,
      raw: Map<String, dynamic>.unmodifiable(json),
    );
  }

  final Map<String, dynamic> skin;
  final String? skinEtag;
  final bool changeEvents;
  final String? replayEpoch;
  final bool heartbeat;
  final bool sessionAuthority;
  final bool replySurface;
  final bool resumedHandshake;
  final bool replayPaging;
  final Map<String, dynamic> raw;
}

@immutable
class HermesSessionReplayChunk {
  const HermesSessionReplayChunk({
    required this.sessionId,
    this.truncated = false,
    this.epoch,
    this.events = const <HermesGatewayEvent>[],
    this.raw = const <String, dynamic>{},
  });

  factory HermesSessionReplayChunk.fromJson(Map<String, dynamic> json) {
    final sessionId = json['session_id']?.toString() ?? '';
    final rawEvents = asJsonMapList(json['events']);
    final events = <HermesGatewayEvent>[];
    for (final ev in rawEvents) {
      final method = ev['type']?.toString() ?? ev['method']?.toString() ?? '';
      Map<String, dynamic> params;
      if (ev['payload'] is Map) {
        final payload = asJsonMap(ev['payload']);
        params = <String, dynamic>{
          ...payload,
          if (ev['session_id'] != null) 'session_id': ev['session_id'],
          if (ev['seq'] != null) 'seq': ev['seq'],
          if (ev['replay_epoch'] != null) 'replay_epoch': ev['replay_epoch'],
          if (ev['epoch'] != null) 'epoch': ev['epoch'],
          if (ev['authority_epoch'] != null)
            'authority_epoch': ev['authority_epoch'],
          if (ev['execution_generation'] != null)
            'execution_generation': ev['execution_generation'],
          if (ev['admission_id'] != null) 'admission_id': ev['admission_id'],
        };
      } else if (ev['params'] is Map) {
        params = asJsonMap(ev['params']);
      } else {
        params = ev;
      }
      if (method.isNotEmpty) {
        events.add(HermesGatewayEvent.fromNotification(method, params));
      }
    }
    return HermesSessionReplayChunk(
      sessionId: sessionId,
      truncated:
          json['truncated'] == true || json['snapshot_required'] == true,
      epoch: asNonEmptyString(json['replay_epoch'] ?? json['epoch']),
      events: List<HermesGatewayEvent>.unmodifiable(events),
      raw: Map<String, dynamic>.unmodifiable(json),
    );
  }

  final String sessionId;
  final bool truncated;
  final String? epoch;
  final List<HermesGatewayEvent> events;
  final Map<String, dynamic> raw;
}

@immutable
class HermesHelloResult {
  const HermesHelloResult({
    this.capabilitiesResult = const <String, dynamic>{},
    this.skinEtag,
    this.perSessionReplay = const <HermesSessionReplayChunk>[],
    this.openRequests = const <HermesServerRequest>[],
    this.raw = const <String, dynamic>{},
  });

  factory HermesHelloResult.fromJson(Map<String, dynamic> json) {
    final replays = <HermesSessionReplayChunk>[];
    final rawReplays = json['per_session_replay'];
    if (rawReplays is List) {
      for (final item in rawReplays) {
        if (item is Map) {
          replays.add(HermesSessionReplayChunk.fromJson(asJsonMap(item)));
        }
      }
    } else if (rawReplays is Map) {
      for (final entry in rawReplays.entries) {
        if (entry.value is Map) {
          final m = asJsonMap(entry.value);
          replays.add(HermesSessionReplayChunk.fromJson({
            'session_id': entry.key.toString(),
            ...m,
          }));
        }
      }
    }
    final openReqs = <HermesServerRequest>[];
    for (final item in asJsonMapList(json['open_requests'])) {
      final Object? id = item['id'] ?? item['request_id'];
      final method = (item['method'] ?? item['kind'] ?? '').toString();
      final params = item['params'] is Map ? asJsonMap(item['params']) : item;
      if (id != null && method.isNotEmpty) {
        openReqs.add(HermesServerRequest(
          id: id,
          method: method,
          params: params,
          recoveredFromReplay: true,
        ));
      }
    }
    return HermesHelloResult(
      capabilitiesResult:
          Map<String, dynamic>.unmodifiable(asJsonMap(json['capabilities_result'])),
      skinEtag: asNonEmptyString(json['skin_etag']),
      perSessionReplay: List<HermesSessionReplayChunk>.unmodifiable(replays),
      openRequests: List<HermesServerRequest>.unmodifiable(openReqs),
      raw: Map<String, dynamic>.unmodifiable(json),
    );
  }

  final Map<String, dynamic> capabilitiesResult;
  final String? skinEtag;
  final List<HermesSessionReplayChunk> perSessionReplay;
  final List<HermesServerRequest> openRequests;
  final Map<String, dynamic> raw;
}

// -----------------------------------------------------------------------------
// 21 Server -> Client Reverse Request Contracts & 83 Notification Events
// -----------------------------------------------------------------------------

/// Canonical catalog of all 21 Server -> Client JSON-RPC reverse requests.
abstract final class HermesServerRequestMethods {
  static const String approval = 'approval';
  static const String clarify = 'clarify';
  static const String sudo = 'sudo';
  static const String secret = 'secret';
  static const String vaultCode = 'vault.code';
  static const String vaultSaveLogin = 'vault.save_login';
  static const String vaultUnlockPrompt = 'vault.unlock_prompt';
  static const String displayInstallSudo = 'display.install.sudo';
  static const String deviceAuthorize = 'device.authorize';
  static const String deviceExec = 'device.exec';
  static const String deviceCancel = 'device.cancel';
  static const String deviceRelease = 'device.release';
  static const String setupBeat = 'setup_beat';
  static const String themeApply = 'theme.apply';
  static const String themePick = 'theme.pick';
  static const String pluginRequest = 'plugin.request';
  static const String previewRead = 'preview.read';
  static const String previewAct = 'preview.act';
  static const String terminalRead = 'terminal.read';
  static const String windowRead = 'window.read';
  static const String tour = 'tour';

  static const Set<String> all = <String>{
    approval,
    clarify,
    sudo,
    secret,
    vaultCode,
    vaultSaveLogin,
    vaultUnlockPrompt,
    displayInstallSudo,
    deviceAuthorize,
    deviceExec,
    deviceCancel,
    deviceRelease,
    setupBeat,
    themeApply,
    themePick,
    pluginRequest,
    previewRead,
    previewAct,
    terminalRead,
    windowRead,
    tour,
  };
}

/// Incoming Server -> Client JSON-RPC 2.0 reverse request.
@immutable
class HermesServerRequest {
  const HermesServerRequest({
    required this.id,
    required this.method,
    required this.params,
    this.recoveredFromReplay = false,
  });

  final Object id;
  final String method;
  final Map<String, dynamic> params;
  final bool recoveredFromReplay;

  String? get sessionId => asNonEmptyString(params['session_id']);
  String? get requestId => asNonEmptyString(params['request_id']);
}

/// High-level semantic category for the 83 Server -> Client notification events.
enum HermesEventCategory {
  streaming,
  tools,
  subagent,
  session,
  interaction,
  background,
  voice,
  display,
  changeSignal,
  uiExtension,
  unknown,
}

/// Canonical catalog of all 83 Server -> Client notification methods.
abstract final class HermesNotificationMethods {
  // 1. Streaming & Reasoning (10)
  static const String messageStart = 'message.start';
  static const String messageDelta = 'message.delta';
  static const String messageInterim = 'message.interim';
  static const String messageComplete = 'message.complete';
  static const String reasoningStarted = 'reasoning.started';
  static const String reasoningDelta = 'reasoning.delta';
  static const String reasoningAvailable = 'reasoning.available';
  static const String thinkingDelta = 'thinking.delta';
  static const String promptSuggestion = 'prompt.suggestion';
  static const String messageReaction = 'message.reaction';
  static const String reaction = 'reaction';

  // 2. Tools & Risk (6)
  static const String toolGenerating = 'tool.generating';
  static const String toolStart = 'tool.start';
  static const String toolProgress = 'tool.progress';
  static const String toolComplete = 'tool.complete';
  static const String toolOutputRisk = 'tool.output_risk';
  static const String todoUpdated = 'todo.updated';

  // 3. Subagents (6)
  static const String subagentSpawnRequested = 'subagent.spawn_requested';
  static const String subagentStart = 'subagent.start';
  static const String subagentThinking = 'subagent.thinking';
  static const String subagentTool = 'subagent.tool';
  static const String subagentProgress = 'subagent.progress';
  static const String subagentComplete = 'subagent.complete';

  // 4. Session Metadata, Status & Usage (13)
  static const String gatewayReady = 'gateway.ready';
  static const String gatewayPing = 'gateway.ping';
  static const String sessionInfo = 'session.info';
  static const String sessionUsage = 'session.usage';
  static const String sessionTitle = 'session.title';
  static const String sessionUpdated = 'session.updated';
  static const String sessionControlUpdate = 'session.control.update';
  static const String sessionReclaimed = 'session.reclaimed';
  static const String sessionResumeProgress = 'session.resume_progress';
  static const String statusUpdate = 'status.update';
  static const String agentPrint = 'agent.print';
  static const String notice = 'notice';
  static const String error = 'error';
  static const String notificationShow = 'notification.show';
  static const String notificationClear = 'notification.clear';

  // 5. Interaction Cancel, Canonical Prompts, BTW, Background & Review
  static const String requestCancel = 'request.cancel';
  static const String approvalCancelled = 'approval.cancelled';
  static const String approvalRequest = 'approval.request';
  static const String approvalSettled = 'approval.settled';
  static const String clarifyRequest = 'clarify.request';
  static const String clarifySettled = 'clarify.settled';
  static const String btwComplete = 'btw.complete';
  static const String backgroundComplete = 'background.complete';
  static const String reviewSummary = 'review.summary';

  // 6. Terminal Processes, Browser & MoA (7)
  static const String agentTerminalOutput = 'agent.terminal.output';
  static const String terminalClose = 'terminal.close';
  static const String browserProgress = 'browser.progress';
  static const String moaProgress = 'moa.progress';
  static const String moaReference = 'moa.reference';
  static const String moaPhase = 'moa.phase';
  static const String moaAggregating = 'moa.aggregating';

  // 7. Voice & Wake Word (5)
  static const String voiceStatus = 'voice.status';
  static const String voicePartial = 'voice.partial';
  static const String voiceTranscript = 'voice.transcript';
  static const String voiceInterrupted = 'voice.interrupted';
  static const String wakeDetected = 'wake.detected';

  // 8. Bot Screen Display (4)
  static const String displayStatus = 'display.status';
  static const String displayLease = 'display.lease';
  static const String displayInstallLog = 'display.install.log';
  static const String displayInstallDone = 'display.install.done';

  // 9. Global Change Signals (10)
  static const String sessionsChanged = 'sessions.changed';
  static const String projectsChanged = 'projects.changed';
  static const String groupsChanged = 'groups.changed';
  static const String cronChanged = 'cron.changed';
  static const String skillsChanged = 'skills.changed';
  static const String platformsChanged = 'platforms.changed';
  static const String pairingChanged = 'pairing.changed';
  static const String modelCatalogChanged = 'model_catalog.changed';
  static const String botRelayOutboxPending = 'bot_relay.outbox.pending';
  static const String providerAuthChanged = 'provider.auth.changed';

  // 10. Connectors, Billing, Skin, Pet, Plugin & UI Directives (17)
  static const String connectionRequest = 'connection.request';
  static const String connectionUpdate = 'connection.update';
  static const String billingStepUpVerification = 'billing.step_up.verification';
  static const String freeTierChallenge = 'free_tier.challenge';
  static const String setupReady = 'setup.ready';
  static const String onboardingEnded = 'onboarding.ended';
  static const String skinChanged = 'skin.changed';
  static const String petChanged = 'pet.changed';
  static const String petGenerateProgress = 'pet.generate.progress';
  static const String petHatchProgress = 'pet.hatch.progress';
  static const String pluginCard = 'plugin.card';
  static const String paneReveal = 'pane.reveal';
  static const String previewOpen = 'preview.open';
  static const String previewClose = 'preview.close';
  static const String previewRestartProgress = 'preview.restart.progress';
  static const String previewRestartComplete = 'preview.restart.complete';
  static const String tipShow = 'tip.show';

  static const Set<String> streamingEvents = <String>{
    messageStart,
    messageDelta,
    messageInterim,
    messageComplete,
    reasoningStarted,
    reasoningDelta,
    reasoningAvailable,
    thinkingDelta,
    promptSuggestion,
    messageReaction,
    reaction,
  };

  static const Set<String> toolEvents = <String>{
    toolGenerating,
    toolStart,
    toolProgress,
    toolComplete,
    toolOutputRisk,
    todoUpdated,
  };

  static const Set<String> subagentEvents = <String>{
    subagentSpawnRequested,
    subagentStart,
    subagentThinking,
    subagentTool,
    subagentProgress,
    subagentComplete,
  };

  static const Set<String> sessionEvents = <String>{
    gatewayReady,
    gatewayPing,
    sessionInfo,
    sessionUsage,
    sessionTitle,
    sessionUpdated,
    sessionControlUpdate,
    sessionReclaimed,
    sessionResumeProgress,
    statusUpdate,
    agentPrint,
    notice,
    error,
    notificationShow,
    notificationClear,
  };

  static const Set<String> interactionEvents = <String>{
    requestCancel,
    approvalCancelled,
    approvalRequest,
    approvalSettled,
    clarifyRequest,
    clarifySettled,
    btwComplete,
    backgroundComplete,
    reviewSummary,
  };

  static const Set<String> backgroundEvents = <String>{
    agentTerminalOutput,
    terminalClose,
    browserProgress,
    moaProgress,
    moaReference,
    moaPhase,
    moaAggregating,
  };

  static const Set<String> voiceEvents = <String>{
    voiceStatus,
    voicePartial,
    voiceTranscript,
    voiceInterrupted,
    wakeDetected,
  };

  static const Set<String> displayEvents = <String>{
    displayStatus,
    displayLease,
    displayInstallLog,
    displayInstallDone,
  };

  static const Set<String> changeSignalEvents = <String>{
    sessionsChanged,
    projectsChanged,
    groupsChanged,
    cronChanged,
    skillsChanged,
    platformsChanged,
    pairingChanged,
    modelCatalogChanged,
    botRelayOutboxPending,
    providerAuthChanged,
  };

  static const Set<String> uiExtensionEvents = <String>{
    connectionRequest,
    connectionUpdate,
    billingStepUpVerification,
    freeTierChallenge,
    setupReady,
    onboardingEnded,
    skinChanged,
    petChanged,
    petGenerateProgress,
    petHatchProgress,
    pluginCard,
    paneReveal,
    previewOpen,
    previewClose,
    previewRestartProgress,
    previewRestartComplete,
    tipShow,
  };

  static HermesEventCategory classify(String method) {
    if (streamingEvents.contains(method)) return HermesEventCategory.streaming;
    if (toolEvents.contains(method)) return HermesEventCategory.tools;
    if (subagentEvents.contains(method)) return HermesEventCategory.subagent;
    if (sessionEvents.contains(method)) return HermesEventCategory.session;
    if (interactionEvents.contains(method)) {
      return HermesEventCategory.interaction;
    }
    if (backgroundEvents.contains(method)) {
      return HermesEventCategory.background;
    }
    if (voiceEvents.contains(method)) return HermesEventCategory.voice;
    if (displayEvents.contains(method)) return HermesEventCategory.display;
    if (changeSignalEvents.contains(method)) {
      return HermesEventCategory.changeSignal;
    }
    if (uiExtensionEvents.contains(method)) {
      return HermesEventCategory.uiExtension;
    }
    return HermesEventCategory.unknown;
  }

  /// Complete set of all 83+ canonical notification methods (excluding `gateway.ping`).
  static final Set<String> all = <String>{
    ...streamingEvents,
    ...toolEvents,
    ...subagentEvents,
    ...sessionEvents,
    ...interactionEvents,
    ...backgroundEvents,
    ...voiceEvents,
    ...displayEvents,
    ...changeSignalEvents,
    ...uiExtensionEvents,
  };
}

/// Strongly-typed Server -> Client notification envelope.
@immutable
class HermesGatewayEvent {
  const HermesGatewayEvent({
    required this.method,
    required this.category,
    required this.params,
    this.sessionId,
    this.seq,
    this.epoch,
    this.authorityEpoch,
    this.executionGeneration,
  });

  factory HermesGatewayEvent.fromNotification(
    String method,
    Map<String, dynamic> params,
  ) {
    return HermesGatewayEvent(
      method: method,
      category: HermesNotificationMethods.classify(method),
      params: Map<String, dynamic>.unmodifiable(params),
      sessionId: asNonEmptyString(params['session_id']),
      seq: asIntOrNull(params['seq']),
      epoch: asNonEmptyString(params['replay_epoch'] ?? params['epoch']),
      authorityEpoch: asIntOrNull(params['authority_epoch']),
      executionGeneration: asIntOrNull(params['execution_generation']),
    );
  }

  final String method;
  final HermesEventCategory category;
  final Map<String, dynamic> params;
  final String? sessionId;
  final int? seq;
  final String? epoch;
  final int? authorityEpoch;
  final int? executionGeneration;

  bool get isChangeSignal => category == HermesEventCategory.changeSignal;
}

/// Emitted when event replay for a session was truncated or epoch changed and
/// callers must re-fetch authoritative session history (`GET /api/sessions/{id}/messages`).
@immutable
class HermesReplayTruncatedEvent {
  const HermesReplayTruncatedEvent({
    required this.sessionId,
    this.previousEpoch,
    this.newEpoch,
  });

  final String sessionId;
  final String? previousEpoch;
  final String? newEpoch;
}

// -----------------------------------------------------------------------------
// Domain 1: Sessions, Projects, Messages, Timeline, Context & Rollback
// -----------------------------------------------------------------------------

@immutable
class HermesSession {
  const HermesSession({
    required this.id,
    this.storedSessionId,
    this.lineageRootId,
    this.title = '',
    this.preview = '',
    this.profile = 'default',
    this.source = '',
    this.cwd,
    this.projectId,
    this.gitBranch,
    this.model,
    this.provider,
    this.archived = false,
    this.hidden = false,
    this.isInternalChild = false,
    this.pinned = false,
    this.unread = false,
    this.running = false,
    this.messageCount = 0,
    this.revision,
    this.generation,
    this.createdAt,
    this.updatedAt,
    this.raw = const <String, dynamic>{},
  });

  factory HermesSession.fromJson(Map<String, dynamic> json) {
    final id = (json['id'] ?? json['session_id'] ?? '').toString();
    final rawCreated = json['created_at'] ?? json['started_at'];
    final rawUpdated =
        json['last_active'] ?? json['updated_at'] ?? json['last_active_at'] ?? rawCreated;
    final rawTitle = (json['title'] ?? '').toString().trim();
    final rawPreview = (json['preview'] ?? '').toString().trim();
    return HermesSession(
      id: id,
      storedSessionId: asNonEmptyString(json['stored_session_id']),
      lineageRootId: asNonEmptyString(
        json['lineage_root_id'] ?? json['_lineage_root_id'],
      ),
      title: rawTitle,
      preview: rawPreview,
      profile: asNonEmptyString(json['profile']) ?? 'default',
      source: (json['source'] ?? '').toString(),
      cwd: asNonEmptyString(json['cwd']),
      projectId: asNonEmptyString(json['project_id']),
      gitBranch: asNonEmptyString(json['git_branch']),
      model: asNonEmptyString(json['model']),
      provider: asNonEmptyString(json['provider']),
      archived: json['archived'] == true,
      hidden: json['hidden'] == true,
      isInternalChild: json['is_internal_child'] == true,
      pinned: json['pinned'] == true,
      unread: json['unread'] == true,
      running: json['is_running'] == true ||
          json['running'] == true ||
          json['is_active'] == true ||
          json['status'] == 'running',
      messageCount: asIntOrNull(json['message_count']) ?? 0,
      revision: asIntOrNull(json['revision']),
      generation:
          asIntOrNull(json['generation'] ?? json['execution_generation']),
      createdAt: rawCreated?.toString(),
      updatedAt: rawUpdated?.toString(),
      raw: Map<String, dynamic>.unmodifiable(json),
    );
  }

  /// Display title matching official Hermes Desktop/Mobile fallback (`title` -> `preview`).
  String get displayTitle => title.isNotEmpty ? title : preview;

  final String id;
  final String? storedSessionId;
  final String? lineageRootId;
  final String title;
  final String preview;
  final String profile;
  final String source;
  final String? cwd;
  final String? projectId;
  final String? gitBranch;
  final String? model;
  final String? provider;
  final bool archived;
  final bool hidden;
  final bool isInternalChild;
  final bool pinned;
  final bool unread;
  final bool running;
  final int messageCount;
  final int? revision;
  final int? generation;
  final String? createdAt;
  final String? updatedAt;
  final Map<String, dynamic> raw;
}

@immutable
class HermesMessage {
  const HermesMessage({
    required this.id,
    required this.role,
    this.content = '',
    this.rowId,
    this.turnId,
    this.reasoning,
    this.toolCalls = const <Map<String, dynamic>>[],
    this.toolCallId,
    this.toolName,
    this.displayKind,
    this.truncated = false,
    this.createdAt,
    this.raw = const <String, dynamic>{},
  });

  factory HermesMessage.fromJson(Map<String, dynamic> json) {
    final extracted = _extractHermesMessageContent(json);
    final extractedReasoning = _extractHermesMessageReasoning(json, extracted.thinking);
    final parsedToolCalls = _parseToolCalls(json['tool_calls']);
    final rowId = asIntOrNull(json['row_id'] ?? (json['id'] is int ? json['id'] : null));
    return HermesMessage(
      id: (json['id'] ?? json['message_id'] ?? json['row_id'] ?? '').toString(),
      role: json['role']?.toString() ?? 'assistant',
      content: extracted.text,
      rowId: rowId,
      turnId: asNonEmptyString(json['turn_id']),
      reasoning: extractedReasoning,
      toolCalls: parsedToolCalls,
      toolCallId: asNonEmptyString(json['tool_call_id']),
      toolName: asNonEmptyString(json['tool_name'] ?? json['name']),
      displayKind: asNonEmptyString(json['display_kind']),
      truncated: json['truncated'] == true,
      createdAt: (json['timestamp'] ?? json['created_at'])?.toString(),
      raw: Map<String, dynamic>.unmodifiable(json),
    );
  }

  static ({String text, String? thinking}) _extractHermesMessageContent(
    Map<String, dynamic> json,
  ) {
    // Real Hermes `TranscriptRow.as_wire_row()` sets `display_content` as the
    // UI-ready projection (when present), and `content` as String | null | List<block>.
    final rawDisplay = json['display_content'];
    if (rawDisplay is String && rawDisplay.isNotEmpty) {
      return (text: rawDisplay, thinking: null);
    }

    final rawContent = json['content'] ?? json['text'];
    if (rawContent is String) {
      if (rawContent.isNotEmpty) return (text: rawContent, thinking: null);
    } else if (rawContent is List) {
      final textParts = <String>[];
      final thinkingParts = <String>[];
      for (final block in rawContent) {
        if (block is String) {
          if (block.isNotEmpty) textParts.add(block);
          continue;
        }
        if (block is! Map) continue;
        final b = asJsonMap(block);
        final type = (b['type'] ?? '').toString().toLowerCase();
        if (type == 'thinking' || type == 'reasoning' || type == 'redacted_thinking') {
          final t = (b['thinking'] ?? b['text'] ?? b['summary'] ?? '').toString();
          if (t.isNotEmpty) thinkingParts.add(t);
        } else if (type == 'text' || type == 'output_text' || type == 'input_text') {
          final t = (b['text'] ?? b['content'] ?? '').toString();
          if (t.isNotEmpty) textParts.add(t);
        } else if (type == 'image_url' || type == 'image') {
          textParts.add('[图片附件]');
        } else if (type == 'input_audio' || type == 'audio') {
          textParts.add('[语音附件]');
        } else if (b['text'] is String && (b['text'] as String).isNotEmpty) {
          textParts.add(b['text'] as String);
        }
      }
      final joinedText = textParts.join('\n');
      final joinedThinking = thinkingParts.isEmpty ? null : thinkingParts.join('\n');
      if (joinedText.isNotEmpty || joinedThinking != null) {
        return (text: joinedText, thinking: joinedThinking);
      }
    } else if (rawContent is Map) {
      final m = asJsonMap(rawContent);
      final t = (m['text'] ?? m['content'] ?? '').toString();
      if (t.isNotEmpty) return (text: t, thinking: null);
    }

    // Fallback for Responses-API assistant rows (`codex_message_items`).
    final codexItems = json['codex_message_items'];
    if (codexItems is List && codexItems.isNotEmpty) {
      final parts = <String>[];
      for (final item in codexItems) {
        if (item is! Map) continue;
        final m = asJsonMap(item);
        final c = m['content'];
        if (c is String && c.isNotEmpty) {
          parts.add(c);
        } else if (c is List) {
          for (final sub in c) {
            if (sub is Map) {
              final t = (sub['text'] ?? '').toString();
              if (t.isNotEmpty) parts.add(t);
            }
          }
        } else if (m['text'] is String && (m['text'] as String).isNotEmpty) {
          parts.add(m['text'] as String);
        }
      }
      if (parts.isNotEmpty) {
        return (text: parts.join('\n'), thinking: null);
      }
    }

    return (text: '', thinking: null);
  }

  static String? _extractHermesMessageReasoning(
    Map<String, dynamic> json,
    String? blockThinking,
  ) {
    final direct = asNonEmptyString(
      json['display_reasoning'] ??
          json['reasoning'] ??
          json['reasoning_content'] ??
          json['thinking'],
    );
    if (direct != null) return direct;
    if (blockThinking != null && blockThinking.trim().isNotEmpty) {
      return blockThinking;
    }
    final details = json['reasoning_details'];
    if (details is List && details.isNotEmpty) {
      final parts = <String>[];
      for (final d in details) {
        if (d is String && d.trim().isNotEmpty) {
          parts.add(d.trim());
        } else if (d is Map) {
          final t = (d['text'] ?? d['summary'] ?? d['thinking'] ?? '').toString().trim();
          if (t.isNotEmpty) parts.add(t);
        }
      }
      if (parts.isNotEmpty) return parts.join('\n');
    }
    return null;
  }

  static List<Map<String, dynamic>> _parseToolCalls(Object? raw) {
    if (raw == null) return const <Map<String, dynamic>>[];
    if (raw is List) return asJsonMapList(raw);
    if (raw is String) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty) return const <Map<String, dynamic>>[];
      try {
        final decoded = jsonDecode(trimmed);
        if (decoded is List) return asJsonMapList(decoded);
      } catch (_) {}
    }
    return const <Map<String, dynamic>>[];
  }

  final String id;
  final String role;
  final String content;
  final int? rowId;
  final String? turnId;
  final String? reasoning;
  final List<Map<String, dynamic>> toolCalls;
  final String? toolCallId;
  final String? toolName;
  final String? displayKind;
  final bool truncated;
  final String? createdAt;
  final Map<String, dynamic> raw;
}

/// Paginated response from `GET /api/sessions/{session_id}/messages`.
@immutable
class HermesMessagesPage {
  const HermesMessagesPage({
    required this.messages,
    this.hasMore = false,
    this.nextCursor,
    this.total,
    this.etag,
    this.fromCache = false,
    this.raw = const <String, dynamic>{},
  });

  final List<HermesMessage> messages;
  final bool hasMore;
  final int? nextCursor;
  final int? total;
  final String? etag;
  final bool fromCache;
  final Map<String, dynamic> raw;
}

@immutable
class HermesTimelineEntry {
  const HermesTimelineEntry({
    required this.rowId,
    required this.preview,
    this.role = 'user',
    this.timestamp,
    this.raw = const <String, dynamic>{},
  });

  factory HermesTimelineEntry.fromJson(Map<String, dynamic> json) {
    return HermesTimelineEntry(
      rowId: asIntOrNull(json['row_id']) ?? 0,
      preview: (json['preview'] ?? json['text'] ?? '').toString(),
      role: json['role']?.toString() ?? 'user',
      timestamp: asNonEmptyString(json['timestamp'] ?? json['created_at']),
      raw: Map<String, dynamic>.unmodifiable(json),
    );
  }

  final int rowId;
  final String preview;
  final String role;
  final String? timestamp;
  final Map<String, dynamic> raw;
}

@immutable
class HermesContextBreakdown {
  const HermesContextBreakdown({
    this.totalTokens = 0,
    this.contextWindow = 0,
    this.categories = const <String, dynamic>{},
    this.contextFiles = const <Map<String, dynamic>>[],
    this.promptCache = const <String, dynamic>{},
    this.raw = const <String, dynamic>{},
  });

  factory HermesContextBreakdown.fromJson(Map<String, dynamic> json) {
    return HermesContextBreakdown(
      totalTokens: asIntOrNull(json['total_tokens']) ?? 0,
      contextWindow: asIntOrNull(json['context_window'] ?? json['max_tokens']) ?? 0,
      categories: Map<String, dynamic>.unmodifiable(asJsonMap(json['categories'])),
      contextFiles: asJsonMapList(json['context_files'] ?? json['files']),
      promptCache: Map<String, dynamic>.unmodifiable(asJsonMap(json['prompt_cache'])),
      raw: Map<String, dynamic>.unmodifiable(json),
    );
  }

  final int totalTokens;
  final int contextWindow;
  final Map<String, dynamic> categories;
  final List<Map<String, dynamic>> contextFiles;
  final Map<String, dynamic> promptCache;
  final Map<String, dynamic> raw;
}

@immutable
class HermesProject {
  const HermesProject({
    required this.id,
    required this.name,
    this.primaryCwd,
    this.folders = const <String>[],
    this.archived = false,
    this.agents = const <String>[],
    this.raw = const <String, dynamic>{},
  });

  factory HermesProject.fromJson(Map<String, dynamic> json) {
    final id = (json['id'] ?? json['project_id'] ?? '').toString();
    return HermesProject(
      id: id,
      name: (json['name'] ?? json['title'] ?? id).toString(),
      primaryCwd: asNonEmptyString(json['primary_cwd'] ?? json['cwd']),
      folders: asStringList(json['folders']),
      archived: json['archived'] == true,
      agents: asStringList(json['agents']),
      raw: Map<String, dynamic>.unmodifiable(json),
    );
  }

  final String id;
  final String name;
  final String? primaryCwd;
  final List<String> folders;
  final bool archived;
  final List<String> agents;
  final Map<String, dynamic> raw;
}

@immutable
class HermesRollbackCheckpoint {
  const HermesRollbackCheckpoint({
    required this.hash,
    this.index,
    this.summary = '',
    this.timestamp,
    this.files = const <String>[],
    this.raw = const <String, dynamic>{},
  });

  factory HermesRollbackCheckpoint.fromJson(Map<String, dynamic> json) {
    return HermesRollbackCheckpoint(
      hash: (json['hash'] ?? json['id'] ?? '').toString(),
      index: asIntOrNull(json['index']),
      summary: (json['summary'] ?? json['message'] ?? '').toString(),
      timestamp: asNonEmptyString(json['timestamp'] ?? json['created_at']),
      files: asStringList(json['files']),
      raw: Map<String, dynamic>.unmodifiable(json),
    );
  }

  final String hash;
  final int? index;
  final String summary;
  final String? timestamp;
  final List<String> files;
  final Map<String, dynamic> raw;
}

// -----------------------------------------------------------------------------
// Domain 2: Memory, Pending Memory & Memory Providers
// -----------------------------------------------------------------------------

@immutable
class HermesMemoryState {
  const HermesMemoryState({
    this.memoryMd = '',
    this.userMd = '',
    this.activeProvider,
    this.providers = const <Map<String, dynamic>>[],
    this.builtinFiles = const <String, int>{},
    this.pendingCount = 0,
    this.raw = const <String, dynamic>{},
  });

  factory HermesMemoryState.fromJson(Map<String, dynamic> json) {
    final rawFiles = asJsonMap(json['builtin_files']);
    final builtinFiles = <String, int>{
      for (final e in rawFiles.entries)
        e.key: asIntOrNull(e.value) ?? 0,
    };
    return HermesMemoryState(
      memoryMd: (json['memory'] ?? json['memory_md'] ?? '').toString(),
      userMd: (json['user'] ?? json['user_md'] ?? '').toString(),
      activeProvider: asNonEmptyString(
        json['active'] ?? json['provider'] ?? json['active_provider'],
      ),
      providers: asJsonMapList(json['providers']),
      builtinFiles: Map<String, int>.unmodifiable(builtinFiles),
      pendingCount: asIntOrNull(json['pending_count']) ?? 0,
      raw: Map<String, dynamic>.unmodifiable(json),
    );
  }

  final String memoryMd;
  final String userMd;
  final String? activeProvider;
  final List<Map<String, dynamic>> providers;
  final Map<String, int> builtinFiles;
  final int pendingCount;
  final Map<String, dynamic> raw;
}

@immutable
class HermesPendingMemory {
  const HermesPendingMemory({
    required this.id,
    required this.content,
    this.target = 'memory',
    this.action = 'add',
    this.sessionId,
    this.createdAt,
    this.summary = '',
    this.stale = false,
    this.operations = const <Map<String, dynamic>>[],
    this.raw = const <String, dynamic>{},
  });

  factory HermesPendingMemory.fromJson(Map<String, dynamic> json) {
    final ops = asJsonMapList(json['operations']);
    final summary = (json['summary'] ?? '').toString().trim();
    var content = (json['content'] ?? json['text'] ?? '').toString().trim();
    if (content.isEmpty) {
      final parts = <String>[];
      if (summary.isNotEmpty) parts.add(summary);
      for (final op in ops) {
        final opAction = (op['action'] ?? '').toString().trim();
        final opContent = (op['content'] ?? op['new_text'] ?? op['entry'] ?? op['old_text'] ?? '')
            .toString()
            .trim();
        if (opContent.isNotEmpty) {
          parts.add(opAction.isNotEmpty ? '[$opAction] $opContent' : opContent);
        }
      }
      content = parts.join('\n');
    }
    return HermesPendingMemory(
      id: (json['id'] ?? '').toString(),
      content: content,
      target: json['target']?.toString() ?? 'memory',
      action: json['action']?.toString() ?? 'add',
      sessionId: asNonEmptyString(json['session_id']),
      createdAt: (json['created_at'])?.toString(),
      summary: summary,
      stale: json['stale'] == true,
      operations: List<Map<String, dynamic>>.unmodifiable(ops),
      raw: Map<String, dynamic>.unmodifiable(json),
    );
  }

  final String id;
  final String content;
  final String target;
  final String action;
  final String? sessionId;
  final String? createdAt;
  final String summary;
  final bool stale;
  final List<Map<String, dynamic>> operations;
  final Map<String, dynamic> raw;
}

// -----------------------------------------------------------------------------
// Domain 3: Skills, Skills Hub, Security Scan, Curator & Learning Graph
// -----------------------------------------------------------------------------

@immutable
class HermesSkill {
  const HermesSkill({
    required this.name,
    this.description = '',
    this.source = 'local',
    this.enabled = true,
    this.locked = false,
    this.path,
    this.raw = const <String, dynamic>{},
  });

  factory HermesSkill.fromJson(Map<String, dynamic> json) {
    return HermesSkill(
      name: (json['name'] ?? json['id'] ?? '').toString(),
      description: json['description']?.toString() ?? '',
      source: (json['provenance'] ?? json['source'] ?? 'local').toString(),
      enabled: json['disabled'] == true ? false : (json['enabled'] != false),
      locked: json['locked'] == true,
      path: asNonEmptyString(json['path']),
      raw: Map<String, dynamic>.unmodifiable(json),
    );
  }

  final String name;
  final String description;
  final String source;
  final bool enabled;
  final bool locked;
  final String? path;
  final Map<String, dynamic> raw;
}

@immutable
class HermesHubSkill {
  const HermesHubSkill({
    required this.identifier,
    required this.name,
    this.source = '',
    this.description = '',
    this.installed = false,
    this.raw = const <String, dynamic>{},
  });

  factory HermesHubSkill.fromJson(Map<String, dynamic> json) {
    final id = (json['identifier'] ?? json['id'] ?? json['name'] ?? '').toString();
    return HermesHubSkill(
      identifier: id,
      name: (json['name'] ?? id).toString(),
      source: json['source']?.toString() ?? '',
      description: json['description']?.toString() ?? '',
      installed: json['installed'] == true,
      raw: Map<String, dynamic>.unmodifiable(json),
    );
  }

  final String identifier;
  final String name;
  final String source;
  final String description;
  final bool installed;
  final Map<String, dynamic> raw;
}

@immutable
class HermesSkillScanReport {
  const HermesSkillScanReport({
    required this.verdict,
    this.policy = 'ask',
    this.findings = const <Map<String, dynamic>>[],
    this.tier1 = const <String, dynamic>{},
    this.raw = const <String, dynamic>{},
  });

  factory HermesSkillScanReport.fromJson(Map<String, dynamic> json) {
    return HermesSkillScanReport(
      verdict: json['verdict']?.toString() ?? 'unknown',
      policy: json['policy']?.toString() ?? 'ask',
      findings: asJsonMapList(json['findings']),
      tier1: Map<String, dynamic>.unmodifiable(asJsonMap(json['tier1'])),
      raw: Map<String, dynamic>.unmodifiable(json),
    );
  }

  final String verdict;
  final String policy;
  final List<Map<String, dynamic>> findings;
  final Map<String, dynamic> tier1;
  final Map<String, dynamic> raw;
}

// -----------------------------------------------------------------------------
// Domain 4: Cron Jobs, Runs, Blueprints & Inbox
// -----------------------------------------------------------------------------

@immutable
class HermesCronJob {
  const HermesCronJob({
    required this.id,
    required this.name,
    this.schedule = '',
    this.prompt = '',
    this.enabled = true,
    this.paused = false,
    this.pinned = false,
    this.profile = 'default',
    this.deliver,
    this.failureDeliver,
    this.timezone,
    this.model,
    this.provider,
    this.lastRunAt,
    this.nextRunAt,
    this.raw = const <String, dynamic>{},
  });

  factory HermesCronJob.fromJson(Map<String, dynamic> json) {
    final id = (json['id'] ?? json['job_id'] ?? '').toString();
    return HermesCronJob(
      id: id,
      name: (json['name'] ?? id).toString(),
      schedule: json['schedule']?.toString() ?? '',
      prompt: json['prompt']?.toString() ?? '',
      enabled: json['enabled'] != false,
      paused: json['paused'] == true || json['state'] == 'paused',
      pinned: json['pinned'] == true,
      profile: json['profile']?.toString() ?? 'default',
      deliver: asNonEmptyString(json['deliver']),
      failureDeliver: asNonEmptyString(json['failure_deliver']),
      timezone: asNonEmptyString(json['timezone']),
      model: asNonEmptyString(json['model']),
      provider: asNonEmptyString(json['provider']),
      lastRunAt: asNonEmptyString(json['last_run_at']),
      nextRunAt: asNonEmptyString(json['next_run_at']),
      raw: Map<String, dynamic>.unmodifiable(json),
    );
  }

  final String id;
  final String name;
  final String schedule;
  final String prompt;
  final bool enabled;
  final bool paused;
  final bool pinned;
  final String profile;
  final String? deliver;
  final String? failureDeliver;
  final String? timezone;
  final String? model;
  final String? provider;
  final String? lastRunAt;
  final String? nextRunAt;
  final Map<String, dynamic> raw;
}

@immutable
class HermesCronRun {
  const HermesCronRun({
    required this.id,
    required this.status,
    this.startedAt,
    this.finishedAt,
    this.sessionId,
    this.error,
    this.outputPreview,
    this.raw = const <String, dynamic>{},
  });

  factory HermesCronRun.fromJson(Map<String, dynamic> json) {
    final rawOutcome = json['execution_outcome'];
    final outcome = asJsonMap(rawOutcome);
    final derivedStatus = asNonEmptyString(
          (rawOutcome is String ? rawOutcome : null) ??
              outcome['status'] ??
              json['status'],
        ) ??
        (json['is_active'] == true || json['scheduler_owned'] == true
            ? 'running'
            : (json['ended_at'] != null ? 'completed' : 'unknown'));
    final id = (json['id'] ?? json['run_id'] ?? json['execution_id'] ?? '').toString();
    final isSessionRow =
        !id.startsWith('cron_output:') && (json['source'] == 'cron' || json['session_id'] != null);
    return HermesCronRun(
      id: id,
      status: derivedStatus,
      startedAt: (json['started_at'])?.toString(),
      finishedAt: (json['finished_at'] ?? json['ended_at'])?.toString(),
      sessionId: asNonEmptyString(json['session_id']) ?? (isSessionRow && id.isNotEmpty ? id : null),
      error: asNonEmptyString(json['error'] ?? json['failure_reason']),
      outputPreview: asNonEmptyString(
        json['output_preview'] ?? json['preview'] ?? json['summary'] ?? json['title'],
      ),
      raw: Map<String, dynamic>.unmodifiable(json),
    );
  }

  final String id;
  final String status;
  final String? startedAt;
  final String? finishedAt;
  final String? sessionId;
  final String? error;
  final String? outputPreview;
  final Map<String, dynamic> raw;
}

// -----------------------------------------------------------------------------
// Domain 5: Profiles, Models, Toolsets, MCP, Config & Env
// -----------------------------------------------------------------------------

@immutable
class HermesProfile {
  const HermesProfile({
    required this.name,
    this.displayName = '',
    this.description = '',
    this.model,
    this.provider,
    this.isActive = false,
    this.uiMeta = const <String, dynamic>{},
    this.raw = const <String, dynamic>{},
  });

  factory HermesProfile.fromJson(Map<String, dynamic> json) {
    final name = (json['name'] ?? json['id'] ?? 'default').toString();
    return HermesProfile(
      name: name,
      displayName: json['display_name']?.toString() ?? name,
      description: json['description']?.toString() ?? '',
      model: asNonEmptyString(json['model']),
      provider: asNonEmptyString(json['provider']),
      isActive: json['active'] == true || json['is_active'] == true,
      uiMeta: Map<String, dynamic>.unmodifiable(asJsonMap(json['ui_meta'])),
      raw: Map<String, dynamic>.unmodifiable(json),
    );
  }

  final String name;
  final String displayName;
  final String description;
  final String? model;
  final String? provider;
  final bool isActive;
  final Map<String, dynamic> uiMeta;
  final Map<String, dynamic> raw;
}

@immutable
class HermesMcpServer {
  const HermesMcpServer({
    required this.name,
    this.transport = 'stdio',
    this.enabled = true,
    this.status = 'unknown',
    this.url,
    this.command,
    this.tools = const <String>[],
    this.raw = const <String, dynamic>{},
  });

  factory HermesMcpServer.fromJson(Map<String, dynamic> json) {
    return HermesMcpServer(
      name: json['name']?.toString() ?? '',
      transport: json['transport']?.toString() ?? 'stdio',
      enabled: json['enabled'] != false,
      status: json['status']?.toString() ?? 'unknown',
      url: asNonEmptyString(json['url']),
      command: asNonEmptyString(json['command']),
      tools: asStringList(json['tools']),
      raw: Map<String, dynamic>.unmodifiable(json),
    );
  }

  final String name;
  final String transport;
  final bool enabled;
  final String status;
  final String? url;
  final String? command;
  final List<String> tools;
  final Map<String, dynamic> raw;
}

@immutable
class HermesEnvEntry {
  const HermesEnvEntry({
    required this.key,
    required this.isSet,
    this.redactedValue = '',
    this.provider,
    this.channelManaged = false,
    this.raw = const <String, dynamic>{},
  });

  factory HermesEnvEntry.fromJson(Map<String, dynamic> json, {String? keyOverride}) {
    return HermesEnvEntry(
      key: keyOverride ?? (json['key'] ?? json['name'] ?? '').toString(),
      isSet: json['is_set'] == true,
      redactedValue: json['redacted_value']?.toString() ?? '',
      provider: asNonEmptyString(json['provider_label'] ?? json['provider']),
      channelManaged: json['channel_managed'] == true,
      raw: Map<String, dynamic>.unmodifiable(json),
    );
  }

  final String key;
  final bool isSet;
  final String redactedValue;
  final String? provider;
  final bool channelManaged;
  final Map<String, dynamic> raw;
}

@immutable
class HermesConfigSchema {
  const HermesConfigSchema({
    this.tabs = const <String>[],
    this.fields = const <Map<String, dynamic>>[],
    this.raw = const <String, dynamic>{},
  });

  factory HermesConfigSchema.fromJson(Map<String, dynamic> json) {
    final tabs = asStringList(
      json['category_order'] ?? json['tabs'] ?? json['groups'] ?? json['sections'],
    );
    final rawFields = json['fields'] ?? json['properties'];
    final fields = <Map<String, dynamic>>[];
    if (rawFields is List) {
      fields.addAll(asJsonMapList(rawFields));
    } else if (rawFields is Map) {
      for (final entry in rawFields.entries) {
        if (entry.value is Map) {
          final m = asJsonMap(entry.value);
          fields.add(<String, dynamic>{
            'key': entry.key.toString(),
            'path': entry.key.toString(),
            ...m,
          });
        }
      }
    }
    return HermesConfigSchema(
      tabs: tabs,
      fields: List<Map<String, dynamic>>.unmodifiable(fields),
      raw: Map<String, dynamic>.unmodifiable(json),
    );
  }

  final List<String> tabs;
  final List<Map<String, dynamic>> fields;
  final Map<String, dynamic> raw;
}

// -----------------------------------------------------------------------------
// Domain 6: Messaging Platforms, Group Chats, Files, Git, Subagents
// -----------------------------------------------------------------------------

@immutable
class HermesMessagingPlatform {
  const HermesMessagingPlatform({
    required this.id,
    required this.name,
    this.enabled = false,
    this.connected = false,
    this.status = 'disconnected',
    this.raw = const <String, dynamic>{},
  });

  factory HermesMessagingPlatform.fromJson(Map<String, dynamic> json) {
    final id = (json['id'] ?? json['platform'] ?? json['name'] ?? '').toString();
    final state = (json['state'] ?? json['gateway_state'] ?? json['status'] ?? 'disconnected')
        .toString();
    final stateLower = state.toLowerCase();
    return HermesMessagingPlatform(
      id: id,
      name: (json['display_name'] ?? json['label'] ?? json['name'] ?? id).toString(),
      enabled: json['enabled'] == true,
      connected: json['connected'] == true ||
          stateLower == 'connected' ||
          stateLower == 'running' ||
          stateLower == 'ok',
      status: state,
      raw: Map<String, dynamic>.unmodifiable(json),
    );
  }

  final String id;
  final String name;
  final bool enabled;
  final bool connected;
  final String status;
  final Map<String, dynamic> raw;
}

@immutable
class HermesGroupChat {
  const HermesGroupChat({
    required this.roomId,
    required this.name,
    this.members = const <Map<String, dynamic>>[],
    this.status = 'idle',
    this.raw = const <String, dynamic>{},
  });

  factory HermesGroupChat.fromJson(Map<String, dynamic> json) {
    final id = (json['room_id'] ?? json['id'] ?? '').toString();
    return HermesGroupChat(
      roomId: id,
      name: (json['name'] ?? json['title'] ?? id).toString(),
      members: asJsonMapList(json['members']),
      status: json['status']?.toString() ?? 'idle',
      raw: Map<String, dynamic>.unmodifiable(json),
    );
  }

  final String roomId;
  final String name;
  final List<Map<String, dynamic>> members;
  final String status;
  final Map<String, dynamic> raw;
}

@immutable
class HermesWorkspaceFile {
  const HermesWorkspaceFile({
    required this.name,
    required this.path,
    required this.isDir,
    this.size,
    this.modifiedAt,
    this.raw = const <String, dynamic>{},
  });

  factory HermesWorkspaceFile.fromJson(Map<String, dynamic> json) {
    final path = (json['path'] ?? json['name'] ?? '').toString();
    return HermesWorkspaceFile(
      name: (json['name'] ?? path.split('/').last).toString(),
      path: path,
      isDir: json['isDirectory'] == true ||
          json['is_dir'] == true ||
          json['type'] == 'dir' ||
          json['type'] == 'directory',
      size: asIntOrNull(json['size']),
      modifiedAt: (json['modified_at'] ?? json['mtime'])?.toString(),
      raw: Map<String, dynamic>.unmodifiable(json),
    );
  }

  final String name;
  final String path;
  final bool isDir;
  final int? size;
  final String? modifiedAt;
  final Map<String, dynamic> raw;
}

@immutable
class HermesSubagent {
  const HermesSubagent({
    required this.subagentId,
    this.parentId,
    this.childSessionId,
    this.goal = '',
    this.status = 'running',
    this.model,
    this.toolCount = 0,
    this.raw = const <String, dynamic>{},
  });

  factory HermesSubagent.fromJson(Map<String, dynamic> json) {
    return HermesSubagent(
      subagentId: (json['subagent_id'] ?? json['id'] ?? '').toString(),
      parentId: asNonEmptyString(json['parent_id']),
      childSessionId: asNonEmptyString(json['child_session_id']),
      goal: json['goal']?.toString() ?? '',
      status: json['status']?.toString() ?? 'running',
      model: asNonEmptyString(json['model']),
      toolCount: asIntOrNull(json['tool_count']) ?? 0,
      raw: Map<String, dynamic>.unmodifiable(json),
    );
  }

  final String subagentId;
  final String? parentId;
  final String? childSessionId;
  final String goal;
  final String status;
  final String? model;
  final int toolCount;
  final Map<String, dynamic> raw;
}

/// Result of a conditional HTTP GET supporting `ETag` / `304 Not Modified`.
@immutable
class HermesCachedResponse<T> {
  const HermesCachedResponse({
    required this.data,
    this.etag,
    this.fromCache = false,
  });

  final T data;
  final String? etag;
  final bool fromCache;
}
