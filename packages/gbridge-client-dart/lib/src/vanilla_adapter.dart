import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'continued_question.dart';
import 'models.dart';
import 'transport.dart';
import 'vanilla_mux.dart';
import 'vanilla_normalizer.dart';

/// Direct adapter translating GrassBag's high-level [GbridgeClient] operations
/// directly onto stock `@deepseek-ai/dsh` (`dsh web`) native `POST /api/<ns>/<method>`
/// + `WS /api/remote.mux` endpoints — ZERO plugins required on the remote host!
class VanillaDshAdapter {
  VanillaDshAdapter({
    required this.transport,
    required this.mux,
    required this.normalizer,
    required this.dshVersion,
    this.hostName,
  });

  final GbridgeHttpTransport transport;
  final VanillaDshMuxEngine mux;
  final VanillaDshNormalizer normalizer;
  final String dshVersion;
  final String? hostName;

  int _rpcSeq = 0;

  // 2.5s single-flight + TTL micro-cache for bursty read-only discovery RPCs on connect/refresh
  // (avoids 3x settings/describe & duplicate throwaway WS workspace/follow streams!).
  static const Duration _microCacheTtl = Duration(milliseconds: 2500);
  final Map<String, ({DateTime expiresAt, dynamic value})> _readCache = {};
  final Map<String, Future<dynamic>> _inFlightReads = {};
  final Map<String, int> _cacheGen = {};
  final Set<String> _ephemeralSessionIds = <String>{};
  final Set<String> _deletedSessionIds = <String>{};

  void _rememberDeletedSessionId(String sessionId) {
    final clean = sessionId.trim();
    if (clean.isEmpty) return;
    _deletedSessionIds.remove(clean);
    _deletedSessionIds.add(clean);
    while (_deletedSessionIds.length > 1024) {
      _deletedSessionIds.remove(_deletedSessionIds.first);
    }
  }

  bool _isHiddenSessionId(String sessionId) =>
      sessionId.isEmpty ||
      _ephemeralSessionIds.contains(sessionId) ||
      _deletedSessionIds.contains(sessionId);

  void _invalidateCacheKey(String key) {
    _cacheGen[key] = (_cacheGen[key] ?? 0) + 1;
    _readCache.remove(key);
    _inFlightReads.remove(key);
  }

  /// Clear all short-TTL read caches & in-flight dedup entries (e.g. on reconnect or network handoff)
  /// so post-reconnect reads never coalesce onto stale/hung requests or pre-restart data.
  void invalidateAllCaches({bool clearUnsupported = false}) {
    for (final k in <String>{..._readCache.keys, ..._inFlightReads.keys, ..._cacheGen.keys}) {
      _cacheGen[k] = (_cacheGen[k] ?? 0) + 1;
    }
    _readCache.clear();
    _inFlightReads.clear();
    if (clearUnsupported) {
      _unsupportedDomains.clear();
    }
  }

  static bool _isSchemaMismatchError(Object err) {
    if (err is! GbridgeException) return false;
    final lowerCode = err.code.toLowerCase();
    final lowerMsg = err.message.toLowerCase();
    return err.status == 400 ||
        err.status == 404 ||
        err.status == 422 ||
        err.status == 501 ||
        lowerCode.contains('invocation-unavailable') ||
        lowerCode.contains('method-unavailable') ||
        lowerCode.contains('bad-request') ||
        lowerCode.contains('input-invalid') ||
        lowerCode.contains('arguments-invalid') ||
        lowerCode.contains('invalid_argument') ||
        lowerMsg.contains('invalid arguments');
  }

  Future<T> _cachedRead<T>(String key, Future<T> Function() loader) {
    final now = DateTime.now();
    final cached = _readCache[key];
    if (cached != null && now.isBefore(cached.expiresAt)) {
      return Future<T>.value(cached.value as T);
    }
    final existing = _inFlightReads[key];
    if (existing != null) {
      return existing.then((v) => v as T);
    }
    final gen = _cacheGen[key] ?? 0;
    final future = loader().then<dynamic>((val) {
      if ((_cacheGen[key] ?? 0) == gen) {
        _readCache[key] = (expiresAt: DateTime.now().add(_microCacheTtl), value: val);
      }
      return val;
    });
    _inFlightReads[key] = future;
    future.whenComplete(() {
      if (identical(_inFlightReads[key], future)) {
        _inFlightReads.remove(key);
      }
    }).ignore();
    return future.then((v) => v as T);
  }

  void seedInitialSessions(dynamic raw) {
    if (raw == null) return;
    _readCache['session/list'] = (
      expiresAt: DateTime.now().add(const Duration(seconds: 5)),
      value: raw,
    );
  }

  void _invalidateCachesForMutation(String method) {
    if (method.startsWith('workspace/') ||
        method == 'session/create' ||
        method == 'session/fork' ||
        method == 'session/prompt' ||
        method == 'session/cancel' ||
        method == 'session/rename' ||
        method == 'session/delete') {
      _invalidateCacheKey('workspace/follow');
      _invalidateCacheKey('session/list');
    }
    if (method.startsWith('settings/') && method != 'settings/describe') {
      _invalidateCacheKey('settings/describe');
      _invalidateCacheKey('llm/listProviders');
      _invalidateCacheKey('llm/listConfigurableProviders');
      _invalidateCacheKey('agentPresets/list');
      _invalidateCacheKey('permissionPresets/catalog');
    }
    if (method == 'permissionPresets/set') {
      _invalidateCacheKey('permissionPresets/catalog');
      _invalidateCacheKey('settings/describe');
    }
    if (method == 'session/selectModel' || method == 'session/create') {
      _invalidateCacheKey('settings/describe');
    }
    if (method == 'commands/execute') {
      _invalidateCacheKey('settings/describe');
      _invalidateCacheKey('permissionPresets/catalog');
      _invalidateCacheKey('session/modelCatalog');
      _invalidateCacheKey('session/list');
      _invalidateCacheKey('workspace/follow');
    }
    if ((method.startsWith('llm/') &&
            method != 'llm/listProviders' &&
            method != 'llm/listConfigurableProviders') ||
        method.startsWith('credentials/') ||
        method.startsWith('account/') ||
        method.startsWith('deepseek') ||
        method.startsWith('plugin') ||
        method == 'agentPresets/select') {
      _invalidateCacheKey('settings/describe');
      _invalidateCacheKey('llm/listProviders');
      _invalidateCacheKey('llm/listConfigurableProviders');
      _invalidateCacheKey('agentPresets/list');
      _invalidateCacheKey('permissionPresets/catalog');
    }
  }

  final Map<String, String> _terminalSessionMap = <String, String>{};
  final Map<String, String> _jobSessionMap = <String, String>{};
  final Set<String> _unsupportedDomains = <String>{};

  void _recordUnsupportedIfMissing(String method, Object error) {
    if (error is! GbridgeException) return;
    if (error.status != 404 && error.status != 501 && error.code != 'gbridge/endpoint_unsupported') {
      return;
    }
    if (method.startsWith('scheduler/') || method.startsWith('schedule/')) {
      _unsupportedDomains.add('schedule');
    } else if (method.startsWith('jobs/') || method.startsWith('backgroundJobs/')) {
      _unsupportedDomains.add('jobs');
    } else if (method.startsWith('plugin')) {
      _unsupportedDomains.add('plugins');
    } else if (method.startsWith('goal')) {
      _unsupportedDomains.add('goals');
    } else if (method.startsWith('subagent')) {
      _unsupportedDomains.add('subagents');
    }
  }

  /// Build synthetic [Capabilities] accurately reflecting direct native stock DSH support
  /// (explicitly excluding gbridge-only features like ZIP export, Office->PDF, and SDUI,
  /// and degrading any domain observed to return 404/501 on this stock host).
  Capabilities buildCapabilities() {
    final hostLabel = (hostName != null && hostName!.isNotEmpty)
        ? hostName!
        : (transport.endpoint.baseUri?.host ?? 'remote-dsh');
    DomainCapability cap(String domain, List<String> features) {
      if (_unsupportedDomains.contains(domain)) {
        return const DomainCapability(ok: false, reason: 'endpoint_unsupported');
      }
      return DomainCapability(ok: true, features: features);
    }

    final home = mux.hostHome ?? '';
    final inferredPlatform = RegExp(r'^[a-zA-Z]:[\\/]').hasMatch(home)
        ? 'win32'
        : (home.startsWith('/Users/')
            ? 'darwin'
            : (home.startsWith('/') ? 'linux' : 'remote'));

    return Capabilities(
      v: 1,
      bridgeVersion: 'direct',
      dshVersion: dshVersion,
      bootId: 'vanilla-$hostLabel',
      bridgeMode: 'direct',
      host: HostInfo(
        name: hostLabel,
        platform: inferredPlatform,
        arch: 'direct',
        isLocalAndroid: false,
        homeDir: mux.hostHome,
      ),
      transport: const TransportCapabilities(
        wsPath: '/api/remote.mux',
        coalesceMs: 16,
        replayCapacity: 0,
      ),
      domains: {
        'chat': const DomainCapability(
          ok: true,
          features: ['streaming', 'turns', 'search', 'fork', 'queue', 'export_markdown'],
        ),
        'interactions': const DomainCapability(ok: true, features: ['approval', 'user_questions']),
        'workspaces': const DomainCapability(ok: true, features: ['list', 'create', 'rename', 'delete', 'browse']),
        'files': const DomainCapability(ok: true, features: ['tree', 'read', 'changes']),
        'terminal': const DomainCapability(ok: true, features: ['pty', 'shells', 'multi_tab']),
        'settings': const DomainCapability(
          ok: true,
          features: ['schema', 'manifest', 'models', 'credentials', 'account', 'presets'],
        ),
        'plugins': cap('plugins', const ['bundles', 'entries', 'install', 'mcp']),
        'schedule': cap('schedule', const ['list', 'create', 'edit', 'run', 'history']),
        'jobs': cap('jobs', const ['list', 'follow', 'kill']),
        'goals': cap('goals', const ['get', 'mutate']),
        'subagents': cap('subagents', const ['prompt', 'interrupt']),
        'sdui': const DomainCapability(ok: false, reason: 'direct_mode'),
      },
      endpointsCount: 52,
    );
  }

  /// Invoke a stock DSH unary Typert RPC (`POST /api/<namespace>/<method>`).
  Future<dynamic> rpc(String method, [Map<String, dynamic> args = const {}]) async {
    _invalidateCachesForMutation(method);
    try {
      final res = await transport.requestJson(
        'POST',
        '/api/$method',
        body: {
          'type': 'client-request',
          'rpcId': 'gb-dir-${DateTime.now().microsecondsSinceEpoch}-${++_rpcSeq}',
          'method': method,
          'payload': {'args': args},
        },
      );
      final result = res['result'];
      if (result is Map<String, dynamic>) {
        if (result['ok'] == false) {
          final err = result['error'];
          final code = (err is Map ? err['code']?.toString() : null) ?? 'dsh/rpc_error';
          final msg = (err is Map ? err['message']?.toString() : err?.toString()) ?? 'RPC $method failed';
          final details = err is Map ? err['details'] : null;
          final ref = args['ref'];
          final id = ref is Map ? ref['id'] : null;
          final revision = ref is Map ? ref['revision'] : null;
          if (code == 'gateway/internal' &&
              _goalMutationMethods.contains(method) &&
              msg == 'no current goal' &&
              id is String && id.trim().isNotEmpty &&
              revision is int && revision > 0 && revision <= 9007199254740991) {
            // A 404 would disable the Goals domain as if its endpoint was absent.
            throw GbridgeException(
              status: 409,
              code: 'gbridge/goal_no_current',
              message: '当前没有目标。',
              details: {'endpoint': method, 'upstreamCode': code},
            );
          }
          if (code == 'gateway/internal' &&
              _goalMutationMethods.contains(method) &&
              _opaqueGoalStaleMessage.hasMatch(msg)) {
            // The stock RC3 carrier erases the typed Goal error. Only its
            // exact stale-reference form is terminal; never expose Goal IDs
            // from the message or from extensions to the opaque details.
            throw GbridgeException(
              status: 409,
              code: 'gbridge/goal_revision_conflict',
              message: '目标已变化，请确认当前目标后再操作。',
              details: {'endpoint': method, 'upstreamCode': code},
            );
          }
          final ex = GbridgeException(
            status: _mapCodeToStatus(code),
            code: code,
            message: msg,
            details: details,
          );
          _recordUnsupportedIfMissing(method, ex);
          throw ex;
        }
        return result['value'];
      }
      return res;
    } catch (e) {
      _recordUnsupportedIfMissing(method, e);
      rethrow;
    } finally {
      _invalidateCachesForMutation(method);
    }
  }

  static const _goalMutationMethods = {
    'goals/edit',
    'goals/pause',
    'goals/resume',
    'goals/complete',
    'goals/clear',
  };

  static final _opaqueGoalStaleMessage = RegExp(
    r'^stale goal ref "goal-[A-Za-z0-9_-]+" revision [1-9]\d*; current is "goal-[A-Za-z0-9_-]+" revision [1-9]\d*$',
  );

  static int _mapCodeToStatus(String code) {
    final lower = code.toLowerCase();
    if (lower == 'settings/rejected') return 422;
    if (lower == 'goal_stale_revision') return 409;
    if (lower == 'gateway/invocation-unavailable' || lower == 'gateway/method-unavailable') {
      return 404;
    }
    if (lower == 'gateway/bad-request' ||
        lower == 'gateway/input-invalid' ||
        lower == 'gateway/arguments-invalid') {
      return 400;
    }
    if (lower.contains('not-found') || lower.contains('not_found')) return 404;
    if (lower.contains('invalid') || lower.contains('arguments') || lower.contains('validation')) {
      return 400;
    }
    if (lower.contains('unauthorized') || lower.contains('auth')) return 401;
    if (lower.contains('forbidden') || lower.contains('denied')) return 403;
    if (lower.contains('conflict') || lower.contains('busy')) return 409;
    if (lower.contains('unavailable')) return 503;
    return 502;
  }

  static Map<String, dynamic> _asMap(Object? v) {
    if (v is Map<String, dynamic>) return v;
    if (v is Map) return v.map((k, val) => MapEntry(k.toString(), val));
    return const <String, dynamic>{};
  }

  static List<dynamic> _asList(Object? v) => v is List ? v : const <dynamic>[];

  // ---------------------------------------------------------------------------
  // Overview & Web Ticket
  // ---------------------------------------------------------------------------
  Future<OverviewSnapshot> getOverview() async {
    final caps = buildCapabilities();
    final results = await Future.wait([
      listSessions().catchError((_) => const <SessionSummary>[]),
      getAccount().catchError((_) => const <String, dynamic>{}),
    ]);
    final sessions = results[0] as List<SessionSummary>;
    final account = results[1] as Map<String, dynamic>;
    return OverviewSnapshot(
      v: 1,
      bootId: caps.bootId,
      bridgeVersion: caps.bridgeVersion,
      dshVersion: caps.dshVersion,
      host: caps.host,
      pendingInteractionsCount: mux.listPendingInteractions().length,
      activeStreamsCount: 1,
      account: account.isEmpty ? null : account,
      sessionsCount: sessions.length,
    );
  }

  Future<WebTicket> createWebTicket({
    String? sessionId,
    String? navKind,
    String? navTarget,
  }) async {
    final base = transport.endpoint.baseUri;
    final token = transport.endpoint.token;
    final sid = sessionId?.trim();
    final nk = navKind?.trim();
    final nt = navTarget?.trim() ?? '';
    String? fragment;
    if (nk != null && nk.isNotEmpty) {
      fragment = nt.isNotEmpty
          ? 'gb-nav=${Uri.encodeComponent(nk)}:${Uri.encodeComponent(nt)}'
          : 'gb-nav=${Uri.encodeComponent(nk)}';
    } else if (sid != null && sid.isNotEmpty) {
      fragment = '/sessions/${Uri.encodeComponent(sid)}';
    }
    final url = base == null
        ? '/'
        : base
            .replace(
              queryParameters: (token != null && token.isNotEmpty)
                  ? {'token': token}
                  : null,
              fragment: fragment,
            )
            .toString();
    return WebTicket(
      ticket: token ?? '',
      authenticatedUrl: url,
      expiresAt: DateTime.now().add(const Duration(days: 30)).millisecondsSinceEpoch,
      sessionId: sessionId,
    );
  }

  // ---------------------------------------------------------------------------
  // Sessions & Chat
  // ---------------------------------------------------------------------------
  Future<List<SessionSummary>> listSessions({
    String? workspaceId,
    bool includeArchived = false,
  }) async {
    // Run `session/list` (reusing probe cache when fresh!) and `workspace/follow` in parallel.
    final results = await Future.wait<dynamic>([
      _cachedRead<dynamic>(
        'session/list',
        () async {
          try {
            return await rpc('session/list', const {'_request': <String, dynamic>{}});
          } catch (err) {
            if (!_isSchemaMismatchError(err)) rethrow;
            return rpc('session/list', const <String, dynamic>{});
          }
        },
      ),
      _readWorkspaceSnapshot(),
    ]);
    final raw = results[0];
    final map = _asMap(raw);
    final rawItems = _asList(map['items'] ?? map['sessions'] ?? raw);

    final wsSnap = results[1] as ({
      List<Map<String, dynamic>> workspaces,
      Set<String> archivedIds,
      Set<String> pinnedIds,
    });
    final archivedSet = wsSnap.archivedIds;
    final pinnedSet = wsSnap.pinnedIds;
    final sessionToWs = <String, ({String id, String name})>{};
    for (final ws in wsSnap.workspaces) {
      final wid = ws['id']?.toString() ?? '';
      final wname = ws['name']?.toString() ?? '';
      for (final sid in _asList(ws['sessionIds'])) {
        sessionToWs[sid.toString()] = (id: wid, name: wname);
      }
    }

    final out = <SessionSummary>[];
    for (final item in rawItems) {
      if (item is! Map) continue;
      final m = Map<String, dynamic>.from(_asMap(item));
      final sid = (m['sessionId'] ?? m['id'] ?? '').toString();
      if (_isHiddenSessionId(sid)) continue;
      final isArchived = m['archived'] == true || archivedSet.contains(sid);
      if (!includeArchived && isArchived) continue;
      final mappedWs = sessionToWs[sid];
      if (mappedWs != null) {
        m['workspaceId'] ??= mappedWs.id;
        m['workspaceName'] ??= mappedWs.name;
      }
      if (workspaceId != null &&
          workspaceId.isNotEmpty &&
          m['workspaceId']?.toString() != workspaceId) {
        continue;
      }
      if (pinnedSet.contains(sid)) m['pinned'] = true;
      if (isArchived) m['archived'] = true;
      out.add(SessionSummary.fromJson(m));
    }
    return out;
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
  }) async {
    // DSH session/create rejects passing BOTH workspaceId and cwd simultaneously.
    // Client-side hiding or deleting later is not host-side isolation.
    if (ephemeral) throw GbridgeException.ephemeralUnsupported;
    var useWorkspaceId = workspaceId != null && workspaceId.isNotEmpty;
    final cleanPreset = (presetId != null && presetId.trim().isNotEmpty && presetId.trim() != 'default')
        ? presetId.trim()
        : null;
    var req = <String, dynamic>{
      if (useWorkspaceId) 'workspaceId': workspaceId,
      if (!useWorkspaceId && cwd != null && cwd.isNotEmpty) 'cwd': cwd,
      if (cleanPreset != null) 'agentPreset': cleanPreset,
    };
    final setupWarnings = <Map<String, String>>[];

    bool isPresetErr(Object e) {
      final s = e.toString();
      return RegExp(
        r'agent-preset/(not-found|invalid|broken)|unknown agent preset|preset .* not found',
        caseSensitive: false,
      ).hasMatch(s);
    }

    bool isWorkspaceErr(Object e) {
      final s = e.toString();
      return RegExp(
        r'workspace/(not-found|invalid)|ENOENT|EACCES|EROFS|EPERM|not a directory|directory .* does not exist',
        caseSensitive: false,
      ).hasMatch(s);
    }

    Future<String?> resolveLiveFallbackPreset(String? rejected) async {
      try {
        final rosterRaw = await rpc('agentPresets/list', const {});
        final rosterMap = _asMap(rosterRaw);
        final list = rosterRaw is List
            ? rosterRaw
            : (rosterMap['presets'] is List
                ? rosterMap['presets'] as List
                : (rosterMap['items'] is List ? rosterMap['items'] as List : const <dynamic>[]));
        final liveIds = <String>[];
        for (final item in list) {
          final im = _asMap(item);
          if (im['broken'] != null && im['broken'] != false) continue;
          final id = (im['id'] ?? im['agentPreset'] ?? '').toString().trim();
          if (id.isNotEmpty && id != rejected) liveIds.add(id);
        }
        if (liveIds.contains('standard')) return 'standard';
        if (liveIds.contains('minimal')) return 'minimal';
        if (liveIds.isNotEmpty) return liveIds.first;
      } catch (_) {}
      return null;
    }

    dynamic raw;
    String? effectiveWorkspaceId = useWorkspaceId ? workspaceId : null;
    String? effectiveCwd = (!useWorkspaceId) ? cwd : null;
    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        raw = await rpc('session/create', {'request': req});
        break;
      } catch (e) {
        if (attempt < 2 && (req.containsKey('workspaceId') || req.containsKey('cwd')) && isWorkspaceErr(e)) {
          setupWarnings.add({'step': 'workspace', 'message': e.toString()});
          req = <String, dynamic>{
            for (final entry in req.entries)
              if (entry.key != 'workspaceId' && entry.key != 'cwd') entry.key: entry.value,
          };
          useWorkspaceId = false;
          effectiveWorkspaceId = null;
          effectiveCwd = null;
          continue;
        }
        if (attempt < 2 && isPresetErr(e)) {
          final failedPreset = req['agentPreset']?.toString();
          final fbPreset = await resolveLiveFallbackPreset(failedPreset);
          setupWarnings.add({
            'step': 'preset',
            'message': e.toString(),
            if (fbPreset != null) 'fallback': fbPreset,
          });
          req = <String, dynamic>{
            for (final entry in req.entries)
              if (entry.key != 'agentPreset') entry.key: entry.value,
            if (fbPreset != null && fbPreset != failedPreset) 'agentPreset': fbPreset,
          };
          continue;
        }
        rethrow;
      }
    }

    final m = _asMap(raw);
    final sid = (m['sessionId'] ?? m['id'] ?? '').toString();
    if (sid.isNotEmpty) {
      final setupFutures = <Future<Object?>>[];
      if (title != null && title.trim().isNotEmpty) {
        setupFutures.add(
          rpc('session/rename', {
            'request': {'sessionId': sid, 'title': title.trim()},
          }).catchError((Object e) {
            setupWarnings.add({'step': 'title', 'message': e.toString()});
            return null;
          }),
        );
      }
      if (permission != null && permission.trim().isNotEmpty) {
        setupFutures.add(
          setSessionPermission(sid, permission.trim()).catchError((Object e) {
            setupWarnings.add({'step': 'permission', 'message': e.toString()});
            return const <String, dynamic>{};
          }),
        );
      }
      if (provider != null && provider.isNotEmpty && model != null && model.isNotEmpty) {
        setupFutures.add(
          (() async {
            try {
              return await selectModel(sid, {
                'provider': provider,
                'model': model,
                if (reasoningEffort != null && reasoningEffort.isNotEmpty)
                  'reasoningEffort': reasoningEffort,
              });
            } catch (firstErr) {
              if (reasoningEffort != null && reasoningEffort.isNotEmpty) {
                try {
                  return await selectModel(sid, {
                    'provider': provider,
                    'model': model,
                  });
                } catch (_) {}
              }
              try {
                final catRaw = await _readModelCatalog();
                final cat = _asMap(catRaw);
                final routable = _asList(cat['routableProviders']).map((e) => e.toString()).toSet();
                final groups = _asList(cat['groups']);
                bool isRoutable(String gid) => routable.isEmpty || routable.contains(gid);
                Map<String, String>? fb;
                for (final g in groups) {
                  final gm = _asMap(g);
                  final gid = (gm['id'] ?? '').toString();
                  if (gid.isEmpty || !isRoutable(gid)) continue;
                  for (final mod in _asList(gm['models'])) {
                    final mm = _asMap(mod);
                    if (mm['id']?.toString() == model) {
                      fb = {'provider': gid, 'model': model};
                      break;
                    }
                  }
                  if (fb != null) break;
                }
                if (fb == null) {
                  final def = _asMap(cat['default']);
                  final dp = (def['provider'] ?? '').toString();
                  final dm = (def['model'] ?? '').toString();
                  if (dp.isNotEmpty && dm.isNotEmpty && isRoutable(dp)) {
                    fb = {'provider': dp, 'model': dm};
                  }
                }
                if (fb == null) {
                  for (final g in groups) {
                    final gm = _asMap(g);
                    final gid = (gm['id'] ?? '').toString();
                    if (gid.isEmpty || !isRoutable(gid)) continue;
                    final mods = _asList(gm['models']);
                    if (mods.isNotEmpty) {
                      final mid = (_asMap(mods.first)['id'] ?? '').toString();
                      if (mid.isNotEmpty) {
                        fb = {'provider': gid, 'model': mid};
                        break;
                      }
                    }
                  }
                }
                if (fb != null && (fb['provider'] != provider || fb['model'] != model)) {
                  final res = await selectModel(sid, fb);
                  setupWarnings.add({
                    'step': 'model',
                    'fallback': '${fb['provider']}/${fb['model']}',
                    'message': firstErr.toString(),
                  });
                  return res;
                }
              } catch (_) {}
              setupWarnings.add({'step': 'model', 'message': firstErr.toString()});
              return const <String, dynamic>{};
            }
          })(),
        );
      }
      if (setupFutures.isNotEmpty) {
        await Future.wait<Object?>(setupFutures);
      }
    }
    return SessionSummary.fromJson({
      ...m,
      'sessionId': sid,
      if (title != null && title.isNotEmpty) 'title': title,
      if (effectiveWorkspaceId != null) 'workspaceId': effectiveWorkspaceId,
      if (effectiveCwd != null) 'cwd': effectiveCwd,
      if (setupWarnings.isNotEmpty) 'setupWarnings': setupWarnings,
    });
  }

  Future<List<Map<String, dynamic>>> searchSessions(String query, {int? limit}) async {
    final raw = await rpc('session/search', {
      'request': {
        'query': query,
      },
    });
    final m = _asMap(raw);
    final items = _asList(m['items'] ?? m['results'] ?? raw);
    final list = items
        .whereType<Map>()
        .map(_asMap)
        .where((it) => !_isHiddenSessionId((it['sessionId'] ?? it['id'] ?? '').toString()))
        .toList(growable: false);
    if (limit != null && limit > 0 && list.length > limit) {
      return list.sublist(0, limit);
    }
    return list;
  }

  Future<Map<String, dynamic>> patchSession(
    String sessionId, {
    String? title,
    bool? archived,
    bool? pinned,
  }) async {
    final results = <String, dynamic>{'v': 1, 'ok': true};
    if (title != null) {
      results['rename'] = await rpc('session/rename', {
        'request': {'sessionId': sessionId, 'title': title},
      });
    }
    if (pinned != null) {
      results['pin'] = await rpc(
        pinned ? 'workspace/pinSession' : 'workspace/unpinSession',
        {'request': {'sessionId': sessionId}},
      );
    }
    if (archived != null) {
      results['archive'] = await rpc(
        archived ? 'workspace/archiveSession' : 'workspace/unarchiveSession',
        {'request': {'sessionId': sessionId}},
      );
    }
    return results;
  }

  Future<Map<String, dynamic>> deleteSession(
    String sessionId, {
    bool ephemeral = false,
  }) async {
    final wasEphemeral = _ephemeralSessionIds.remove(sessionId) || ephemeral;
    void finalizeLocalDelete() {
      _rememberDeletedSessionId(sessionId);
      mux.purgeSession(sessionId);
      normalizer.purgeSession(sessionId);
      _terminalSessionMap.removeWhere((_, sid) => sid == sessionId);
      _jobSessionMap.removeWhere((_, sid) => sid == sessionId);
      _invalidateCacheKey('workspace/follow');
      _invalidateCacheKey('session/list');
    }

    if (wasEphemeral) {
      await cancelSession(sessionId, clearQueue: true).catchError((_) => const <String, dynamic>{});
    }
    try {
      final delRes = await rpc('session/delete', {
        'request': {'sessionId': sessionId},
      });
      await rpc('workspace/unpinSession', {
        'request': {'sessionId': sessionId},
      }).catchError((_) => null);
      finalizeLocalDelete();
      return {
        'v': 1,
        'ok': true,
        'deleted': true,
        if (wasEphemeral) 'ephemeral': true,
        if (delRes != null) 'result': delRes,
      };
    } on GbridgeException catch (e) {
      final unsupported = e.status == 404 ||
          e.status == 501 ||
          e.code == 'gbridge/endpoint_unsupported' ||
          e.code.toLowerCase().contains('not-found') ||
          e.code.toLowerCase().contains('unknown');
      if (!unsupported) rethrow;
    }

    // Stock `dsh web` (without `dsh-gbridge`) lacks `session/delete` and disk-shredding access:
    // stop activity & archive via `workspace/archiveSession` + `workspace/unpinSession` (do NOT
    // call `workspace/unarchiveSession`, which would immediately resurrect the session on stock
    // `dsh web`!), and record a local tombstone so `listSessions(includeArchived: true)` and
    // `searchSessions` also hide it permanently.
    final res = await rpc('workspace/archiveSession', {
      'request': {'sessionId': sessionId, 'stopActivity': true},
    });
    if (wasEphemeral) {
      // Ephemeral sessions are created outside any workspace; scrub the bare UUID from
      // `archivedSessionIds` in `workspaces.json` while `_deletedSessionIds` hides it locally.
      await rpc('workspace/unarchiveSession', {
        'request': {'sessionId': sessionId},
      }).catchError((_) => null);
    }
    await rpc('workspace/unpinSession', {
      'request': {'sessionId': sessionId},
    }).catchError((_) => null);
    finalizeLocalDelete();
    return {
      'v': 1,
      'ok': true,
      'archived': true,
      if (wasEphemeral) 'ephemeral': true,
      if (res != null) 'result': res,
    };
  }

  Future<TurnsPage> getSessionTurns(
    String sessionId, {
    int limit = 40,
    String? before,
    bool withProjections = true,
  }) async {
    final beforeSeq = before != null ? int.tryParse(before) : null;
    final req = <String, dynamic>{
      'address': {'kind': 'session', 'sessionId': sessionId},
      'maxMessages': limit,
      if (beforeSeq != null && beforeSeq > 0) 'beforeSeq': beforeSeq,
    };
    Future<Map<String, dynamic>> loadProjections() async {
      if (!withProjections) return const {};
      try {
        final projRaw = await rpc('session/projections', {
          'request': {'sessionId': sessionId},
        });
        return _asMap(projRaw);
      } catch (_) {
        return const {};
      }
    }

    final projectionsFuture = loadProjections();

    Future<dynamic> loadPage() async {
      try {
        return await rpc('session/page', {'request': req});
      } on GbridgeException catch (e) {
        if (e.code.contains('input-invalid') || e.code.contains('bad-request')) {
          final proj = await projectionsFuture;
          final asOfSeq = (proj['asOfSeq'] as num?)?.toInt() ?? -1;
          try {
            return await rpc('session/page', {
              'request': {
                ...req,
                'throughSeq': asOfSeq < -1 ? -1 : asOfSeq,
              },
            });
          } on GbridgeException catch (retryErr) {
            if (retryErr.status == 404 || retryErr.code.contains('arguments-invalid')) {
              return rpc('session/events', {'request': req});
            }
            rethrow;
          }
        }
        if (e.status == 404 || e.code.contains('arguments-invalid')) {
          return rpc('session/events', {'request': req});
        }
        rethrow;
      }
    }

    // Fetch turns page and projections concurrently (saves 1 full WAN RTT per session load!).
    final pageAndProj = await Future.wait<dynamic>([loadPage(), projectionsFuture]);
    final pageRaw = pageAndProj[0];
    final projections = pageAndProj[1] as Map<String, dynamic>;
    final pageMap = _asMap(pageRaw);
    final rawRecords = _asList(pageMap['records'] ?? pageMap['events'] ?? pageMap['items']);
    final normalizedJson = normalizer.normalizeEvents(sessionId, rawRecords);
    final turns = normalizedJson.map(NormalizedTurn.fromJson).toList(growable: false);

    int? oldestSeq;
    if (turns.isNotEmpty && turns.first.seqStart > 0) {
      oldestSeq = turns.first.seqStart;
    } else {
      for (final rec in rawRecords) {
        if (rec is Map) {
          final ev = rec['type'] == 'event' && rec['event'] is Map ? rec['event'] as Map : rec;
          final s = ev['seq'];
          if (s is num) {
            oldestSeq = s.toInt();
            break;
          }
        }
      }
    }
    final hasMore = pageMap['hasMore'] == true;
    final cursor = pageMap['cursor']?.toString() ??
        pageMap['nextCursor']?.toString() ??
        (hasMore && oldestSeq != null ? '$oldestSeq' : null);
    final projValues = projections['values'] is Map ? projections['values'] as Map : projections;
    var queue = VanillaInboxTracker.extractQueueFromInboxProjection(projValues['inbox']);
    if (queue == null && rawRecords.isNotEmpty) {
      final tracker = VanillaInboxTracker()..resetFromEvents(rawRecords);
      if (tracker.hasObservedInbox) {
        queue = tracker.getQueue();
      }
    }
    return TurnsPage(
      sessionId: sessionId,
      turns: turns,
      hasMore: hasMore,
      nextCursor: cursor,
      projections: projections,
      queue: queue,
    );
  }

  Future<Map<String, dynamic>> getToolOutput(
    String sessionId,
    String callId, {
    int? beforeSeq,
  }) async {
    var cached = normalizer.getToolOutput(sessionId, callId);
    if (cached == null) {
      try {
        await getSessionTurns(
          sessionId,
          limit: 160,
          before: (beforeSeq != null && beforeSeq > 0) ? '${beforeSeq + 5}' : null,
          withProjections: false,
        );
        cached = normalizer.getToolOutput(sessionId, callId);
      } catch (_) {}
    }
    if (cached != null) return {'v': 1, 'tool': cached, ...cached};
    return {'v': 1, 'callId': callId, 'output': null};
  }

  static Map<String, dynamic> _cleanAttachmentForWire(Map<String, dynamic> att) {
    final cleaned = <String, dynamic>{};
    for (final entry in att.entries) {
      if (entry.key == 'localBytes' ||
          entry.key == 'localPath' ||
          entry.key == 'preview' ||
          entry.key == 'bytes') {
        continue;
      }
      if (entry.value is Map) {
        cleaned[entry.key] = _cleanAttachmentForWire(Map<String, dynamic>.from(entry.value as Map));
      } else {
        cleaned[entry.key] = entry.value;
      }
    }
    return cleaned;
  }

  Future<List<Map<String, dynamic>>?> _fetchAuthoritativeQueue(String sessionId) async {
    try {
      final projRaw = await rpc('session/projections', {
        'request': {'sessionId': sessionId},
      });
      final projMap = _asMap(projRaw);
      final projValues = projMap['values'] is Map ? projMap['values'] as Map : projMap;
      return VanillaInboxTracker.extractQueueFromInboxProjection(projValues['inbox']);
    } catch (_) {
      return null;
    }
  }

  Future<({int removedCount, List<Map<String, dynamic>>? queue})> _drainPendingQueue(
    String sessionId,
  ) async {
    final pending = await _fetchAuthoritativeQueue(sessionId);
    var removedCount = 0;
    if (pending != null && pending.isNotEmpty) {
      for (final item in pending) {
        final itemId = item['id']?.toString() ?? '';
        if (itemId.isEmpty) continue;
        try {
          await rpc('session/updateQueue', {
            'request': {
              'sessionId': sessionId,
              'itemId': itemId,
              'action': const {'kind': 'remove'},
            },
          });
          removedCount += 1;
        } catch (_) {}
      }
    }
    final remaining = await _fetchAuthoritativeQueue(sessionId);
    return (removedCount: removedCount, queue: remaining);
  }

  Future<Map<String, dynamic>> sendMessage(
    String sessionId, {
    required String text,
    String mode = 'auto',
    List<Map<String, dynamic>>? attachments,
    List<Map<String, dynamic>>? references,
    String? clientRequestId,
    bool? clearQueue,
  }) async {
    final content = <Map<String, dynamic>>[];
    const allowedImageMimes = {'image/png', 'image/jpeg', 'image/webp', 'image/gif'};
    final attachmentNotes = <String>[];
    if (attachments != null) {
      for (final rawAtt in attachments) {
        final att = _cleanAttachmentForWire(rawAtt);
        var mime = (att['mediaType'] ?? att['mimeType'] ?? '').toString().toLowerCase();
        if (mime == 'image/jpg') mime = 'image/jpeg';
        final name = (att['name'] ?? att['filename'] ?? 'attachment').toString();
        final inlineData = att['data'] is String && (att['data'] as String).isNotEmpty
            ? att['data'] as String
            : null;
        final rawReceipt = att['receiptId']?.toString();
        final rawAttId = att['attachmentId']?.toString();
        final receiptId = (rawReceipt != null && rawReceipt.isNotEmpty)
            ? rawReceipt
            : (rawAttId != null && rawAttId.isNotEmpty && !rawAttId.startsWith('att-')
                ? rawAttId
                : null);
        if (inlineData != null && allowedImageMimes.contains(mime)) {
          content.add({
            'type': 'image',
            'mediaType': mime,
            'data': inlineData,
            'name': name,
          });
        } else if (receiptId != null) {
          content.add({
            'type': 'file',
            'receiptId': receiptId,
          });
        } else if (name.isNotEmpty) {
          attachmentNotes.add('[附件: $name${mime.isNotEmpty ? ' ($mime)' : ''}]');
        }
      }
    }
    final refLines = <String>[];
    if (references != null && references.isNotEmpty) {
      for (final ref in references) {
        final kind = (ref['kind'] ?? ref['type'] ?? 'file').toString();
        final rawPath = (ref['path'] ?? ref['relativePath'] ?? ref['sessionId'] ?? ref['id'] ?? '').toString().trim();
        if (rawPath.isEmpty) continue;
        final cleanRef = kind == 'session' ? rawPath.replaceFirst(RegExp(r'^session:'), '') : rawPath;
        final token = kind == 'session' ? '@session:$cleanRef' : '@$cleanRef';
        if (!text.contains(token) && !text.contains('@file:$cleanRef')) {
          refLines.add(kind == 'session' ? '@session:$cleanRef' : '@file:$cleanRef');
        }
      }
    }
    final parts = <String>[
      if (refLines.isNotEmpty) refLines.join('\n'),
      if (text.isNotEmpty) text,
      if (attachmentNotes.isNotEmpty) attachmentNotes.join('\n'),
    ];
    final combinedText = parts.join('\n\n');
    if (combinedText.isNotEmpty) {
      content.add({'type': 'text', 'text': combinedText});
    }
    if (mode == 'interrupt') {
      if (clearQueue != false) {
        await _drainPendingQueue(sessionId).catchError(
          (_) => (removedCount: 0, queue: null),
        );
      }
      await cancelSession(sessionId).catchError((_) => const <String, dynamic>{});
    }
    final deliveryMode = (mode == 'steer' || mode == 'interrupt') ? 'steer' : 'queue';
    final requestId = clientRequestId ?? 'gb-${DateTime.now().microsecondsSinceEpoch}';
    final res = await rpc('session/prompt', {
      'request': {
        'requestId': requestId,
        'sessionId': sessionId,
        'mode': deliveryMode,
        'content': content,
      },
    });
    List<Map<String, dynamic>>? queue;
    Map<String, dynamic>? matched;
    if (mode == 'steer' || mode == 'queue' || mode == 'interrupt') {
      queue = await _fetchAuthoritativeQueue(sessionId);
      if (queue != null) {
        for (final q in queue) {
          if (q['rpcId']?.toString() == requestId) {
            matched = q;
            break;
          }
        }
      }
    }
    return {
      'v': 1,
      'ok': true,
      'result': res,
      if (matched != null) 'itemId': matched['id'],
      if (matched != null) 'placement': matched['mode'],
      if (queue != null) 'queue': queue,
    };
  }

  Future<Map<String, dynamic>> cancelSession(String sessionId, {bool clearQueue = false}) async {
    List<Map<String, dynamic>>? clearedQueue;
    if (clearQueue) {
      final drained = await _drainPendingQueue(sessionId).catchError(
        (_) => (removedCount: 0, queue: null),
      );
      clearedQueue = drained.queue;
    }
    final res = await rpc('session/cancel', {
      'request': {'sessionId': sessionId},
    });
    return {
      'v': 1,
      'ok': true,
      'result': res,
      if (clearedQueue != null) 'queue': clearedQueue,
    };
  }

  Future<Map<String, dynamic>> updateQueue(String sessionId, Map<String, dynamic> body) async {
    final normalized = Map<String, dynamic>.from(body);
    final rawAction = normalized['action'];
    final rawKind = rawAction is String
        ? rawAction
        : (rawAction is Map ? rawAction['kind']?.toString() : null);
    if (rawKind == 'clear') {
      final drained = await _drainPendingQueue(sessionId);
      return {
        'v': 1,
        'result': {'accepted': true, 'removedCount': drained.removedCount},
        if (drained.queue != null) 'queue': drained.queue,
      };
    }
    final kind = switch (rawKind ?? '') {
      'promote' => 'steer',
      'delete' => 'remove',
      final k => k,
    };
    final itemId = (normalized['itemId'] ?? normalized['id'] ?? '').toString().trim();
    Map<String, dynamic> cleanAction;
    if (kind == 'edit') {
      final rawText = (normalized['text'] ??
              (rawAction is Map ? rawAction['text'] : null) ??
              (normalized['content'] is String ? normalized['content'] : null))
          ?.toString();
      final rawContent = rawAction is Map && rawAction['content'] is List
          ? rawAction['content'] as List
          : (normalized['content'] is List ? normalized['content'] as List : null);
      final contentList = <Map<String, dynamic>>[];
      if (rawContent != null) {
        for (final entry in rawContent) {
          if (entry is String && entry.isNotEmpty) {
            contentList.add({'type': 'text', 'text': entry});
          } else if (entry is Map) {
            final em = _asMap(entry);
            final t = em['type']?.toString() ?? 'text';
            if (t == 'text') {
              contentList.add({'type': 'text', 'text': (em['text'] ?? '').toString()});
            } else if (t == 'file' && em['receiptId'] != null) {
              contentList.add({'type': 'file', 'receiptId': em['receiptId'].toString()});
            } else if (t == 'image' && em['data'] != null && em['mediaType'] != null) {
              contentList.add({
                'type': 'image',
                'mediaType': em['mediaType'].toString(),
                'data': em['data'].toString(),
                if (em['name'] != null) 'name': em['name'].toString(),
              });
            }
          }
        }
      }
      if (contentList.isEmpty && rawText != null) {
        contentList.add({'type': 'text', 'text': rawText});
      }
      cleanAction = {'kind': 'edit', 'content': contentList};
    } else {
      cleanAction = {'kind': kind};
    }
    final res = await rpc('session/updateQueue', {
      'request': {
        'sessionId': sessionId,
        'itemId': itemId,
        'action': cleanAction,
      },
    });
    final queue = await _fetchAuthoritativeQueue(sessionId);
    return {
      'v': 1,
      'result': res,
      if (queue != null) 'queue': queue,
    };
  }

  Future<Map<String, dynamic>> forkSession(
    String sessionId, {
    String? turnId,
    int? atSeq,
    String? title,
    bool replaceEphemeral = false,
  }) async {
    final isEphem = _ephemeralSessionIds.contains(sessionId);
    if (isEphem && !replaceEphemeral) {
      throw const GbridgeException(
        status: 400,
        code: 'gbridge/ephemeral_unsupported',
        message: 'temporary chat sessions cannot be forked',
      );
    }
    final res = await rpc('session/fork', {
      'request': {
        'sessionId': sessionId,
        if (atSeq != null) 'atSeq': atSeq,
      },
    });
    final mapped = _asMap(res);
    final forkedId = (mapped['sessionId'] ?? mapped['id'])?.toString() ?? '';
    if (isEphem && replaceEphemeral && forkedId.isNotEmpty) {
      _ephemeralSessionIds.add(forkedId);
      await deleteSession(sessionId, ephemeral: true).catchError((_) => const <String, dynamic>{});
    } else if (title != null && title.trim().isNotEmpty && forkedId.isNotEmpty) {
      await rpc('session/rename', {
        'request': {'sessionId': forkedId, 'title': title.trim()},
      }).catchError((_) => null);
    }
    return {'v': 1, 'session': res, ...mapped};
  }

  Future<Map<String, dynamic>> getSessionProjections(String sessionId) async {
    final res = await rpc('session/projections', {
      'request': {'sessionId': sessionId},
    });
    return {'v': 1, 'projections': res, ..._asMap(res)};
  }

  Future<Map<String, dynamic>> getSessionReferences(String sessionId, {String query = ''}) async {
    final results = await Future.wait<dynamic>([
      rpc('fileReferences/list', {
        'agentId': sessionId,
        'query': query,
      }).catchError((_) => const <dynamic>[]),
      rpc('sessionReferenceResolver/candidates', {
        'agentId': sessionId,
        'query': query,
      }).catchError((_) => const <dynamic>[]),
    ]);
    final files = _asList(results[0]);
    final sessions = _asList(results[1]);
    return {
      'v': 1,
      'files': files,
      'sessions': sessions,
      'items': files,
      'candidates': files,
    };
  }

  Future<String?> _resolveFallbackSessionId(String? sessionId) async {
    if (sessionId != null && sessionId.isNotEmpty && !sessionId.startsWith('pending-session-')) {
      return sessionId;
    }
    try {
      final list = await listSessions();
      if (list.isNotEmpty && list.first.id.isNotEmpty) return list.first.id;
    } catch (_) {}
    return null;
  }

  Future<Map<String, dynamic>> listCommands({String? sessionId}) async {
    final sid = await _resolveFallbackSessionId(sessionId);
    if (sid == null || sid.isEmpty) return const {'v': 1, 'commands': []};
    final res = await rpc('commands/list', {'agentId': sid}).catchError((_) => const <dynamic>[]);
    return {'v': 1, 'commands': _asList(res)};
  }

  Future<Map<String, dynamic>> executeSlashCommand(
    String sessionId, {
    required String command,
    Map<String, dynamic>? args,
  }) async {
    final line = command.startsWith('/') ? command : '/$command';
    const allowedImageMimes = {'image/png', 'image/jpeg', 'image/webp', 'image/gif'};
    final submitted = <Map<String, dynamic>>[];
    final rawAtts = args?['submittedAttachments'] ?? args?['attachments'];
    if (rawAtts is List) {
      for (final raw in rawAtts) {
        if (raw is! Map) continue;
        final att = _cleanAttachmentForWire(_asMap(raw));
        var mime = (att['mediaType'] ?? att['mimeType'] ?? '').toString().toLowerCase();
        if (mime == 'image/jpg') mime = 'image/jpeg';
        final inlineData = att['data'] is String && (att['data'] as String).isNotEmpty
            ? att['data'] as String
            : null;
        final receiptId = att['receiptId']?.toString().trim();
        final name = (att['name'] ?? att['filename'] ?? '').toString().trim();
        if (inlineData != null && allowedImageMimes.contains(mime)) {
          submitted.add({
            'type': 'image',
            'mediaType': mime,
            'data': inlineData,
            if (name.isNotEmpty) 'name': name,
          });
        } else if (receiptId != null && receiptId.isNotEmpty) {
          submitted.add({'type': 'file', 'receiptId': receiptId});
        }
      }
    }
    final res = await rpc('commands/execute', {
      'agentId': sessionId,
      'line': line,
      'submittedAttachments': submitted,
    });
    if (res == null || (res is Map && res['matched'] == false)) {
      final cmdToken = line.trim().split(RegExp(r'\s+')).first;
      final msg = RegExp(r'^/plan(?:\s|$)', caseSensitive: false).hasMatch(line.trim())
          ? '当前角色预设未启用计划模式（/plan）组件，请切换到标准或编程预设后再开启'
          : '当前角色预设或主机不支持命令 $cmdToken';
      return {
        'v': 1,
        'ok': false,
        'kind': 'error',
        'unmatched': true,
        'text': msg,
        'result': null,
      };
    }
    final resMap = _asMap(res);
    final inner = resMap['result'] is Map ? _asMap(resMap['result']) : resMap;
    final kind = inner['kind']?.toString() ?? 'success';
    final text = (inner['text'] ?? resMap['text'] ?? inner['message'])?.toString() ?? '';
    return {
      'v': 1,
      'ok': kind != 'error',
      'kind': kind,
      'text': text,
      'result': res,
    };
  }

  Future<Map<String, dynamic>> setSessionPermission(String sessionId, String preset) async {
    final clean = preset.trim();
    if (clean.isEmpty) {
      throw const GbridgeException(
        status: 400,
        code: 'gbridge/validation_error',
        message: 'permission preset is required',
      );
    }
    try {
      final cmdRes = await executeSlashCommand(sessionId, command: '/permission $clean');
      if (cmdRes['unmatched'] != true) {
        if (cmdRes['ok'] == false || cmdRes['kind'] == 'error') {
          throw GbridgeException(
            status: 422,
            code: 'gbridge/permission_error',
            message: cmdRes['text']?.toString().trim().isNotEmpty == true
                ? cmdRes['text'].toString()
                : 'DSH 拒绝切换会话权限',
          );
        }
        return {
          'v': 1,
          'ok': true,
          'kind': 'success',
          'sessionId': sessionId,
          'preset': clean,
          'result': cmdRes['result'],
        };
      }
    } on GbridgeException catch (e) {
      if (!_isSchemaMismatchError(e)) rethrow;
    }
    final res = await rpc('permissionPresets/set', {
      'request': {'sessionId': sessionId, 'preset': clean},
    });
    final resMap = _asMap(res);
    final applied = resMap['currentValue']?.toString().trim();
    return {
      'v': 1,
      'ok': true,
      'kind': 'success',
      'sessionId': sessionId,
      'preset': (applied != null && applied.isNotEmpty) ? applied : clean,
      'result': res,
    };
  }

  Future<Map<String, dynamic>> listSkills({String? sessionId}) async {
    final sid = await _resolveFallbackSessionId(sessionId);
    if (sid == null || sid.isEmpty) return const {'v': 1, 'skills': []};
    final res = await rpc('skills/list', {
      'request': {'sessionId': sid},
    }).catchError((_) => const <String, dynamic>{});
    final m = _asMap(res);
    return {'v': 1, 'skills': _asList(m['skills'] ?? m['items'] ?? res)};
  }

  Future<Map<String, dynamic>> getSessionGoals(String sessionId) async {
    dynamic res;
    try {
      res = await rpc('goals/get', {'agentId': sessionId});
    } catch (_) {
      // Cold sessions reject `goals/get` with GOAL_AGENT_NOT_LIVE; read durable `values.goal` projection!
      dynamic proj;
      try {
        proj = await rpc('session/projections', {
          'request': {'sessionId': sessionId},
        });
      } catch (err) {
        if (_isSchemaMismatchError(err)) {
          proj = await rpc('session/projections', {'sessionId': sessionId}).catchError((_) => null);
        }
      }
      final projMap = _asMap(proj);
      final vals = projMap['values'] is Map ? _asMap(projMap['values']) : projMap;
      res = vals['goal'];
    }
    return {'v': 1, 'goal': res, 'goals': res == null ? const [] : [res]};
  }

  Future<Map<String, dynamic>> mutateSessionGoal(
    String sessionId, {
    required String action,
    Map<String, dynamic> payload = const {},
  }) async {
    Map<String, dynamic> requireGoalRef() {
      final raw = payload['ref'];
      final id = raw is Map ? raw['id'] : null;
      final revision = raw is Map ? raw['revision'] : null;
      if (id is! String || id.trim().isEmpty || revision is! int ||
          revision < 1 || revision > 9007199254740991 ||
          (payload.containsKey('goalId') && payload['goalId'] != id)) {
        throw const GbridgeException(
          status: 409,
          code: 'gbridge/goal_ref_required',
          message: '目标状态已变化或未取得版本，请刷新后再操作。',
        );
      }
      return {'id': id, 'revision': revision};
    }

    final ep = 'goals/$action';
    Map<String, dynamic> args;
    if (action == 'create') {
      final reqMap = payload['request'] is Map ? _asMap(payload['request']) : payload;
      final rawObj = (reqMap['objective'] ?? payload['objective'] ?? payload['title'] ?? '').toString().trim();
      final rawCriteria = (payload['criteria'] ?? '').toString().trim();
      final objective = rawCriteria.isNotEmpty && !rawObj.contains(rawCriteria)
          ? '$rawObj\n验收标准：$rawCriteria'
          : rawObj;
      final maxRoundsRaw = reqMap['maxGoalRounds'] ?? payload['maxGoalRounds'];
      final maxRounds = maxRoundsRaw is num && maxRoundsRaw > 0 ? maxRoundsRaw.toInt() : null;
      args = {
        'agentId': sessionId,
        'request': {
          'objective': objective,
          if (maxRounds != null) 'maxGoalRounds': maxRounds,
        },
      };
    } else if (action == 'edit') {
      final ref = requireGoalRef();
      final reqMap = payload['request'] is Map ? _asMap(payload['request']) : payload;
      final nextObj = (reqMap['objective'] ?? payload['objective'] ?? payload['title'] ?? '').toString().trim();
      final rawCriteria = (payload['criteria'] ?? '').toString().trim();
      final objective = rawCriteria.isNotEmpty && nextObj.isNotEmpty && !nextObj.contains(rawCriteria)
          ? '$nextObj\n验收标准：$rawCriteria'
          : nextObj;
      final maxRoundsRaw = reqMap['maxGoalRounds'] ?? payload['maxGoalRounds'];
      final maxRounds = maxRoundsRaw is num && maxRoundsRaw > 0 ? maxRoundsRaw.toInt() : null;
      args = {
        'agentId': sessionId,
        'ref': ref,
        'request': {
          if (objective.isNotEmpty) 'objective': objective,
          if (maxRounds != null) 'maxGoalRounds': maxRounds,
        },
      };
    } else {
      final ref = requireGoalRef();
      args = {
        'agentId': sessionId,
        'ref': ref,
      };
    }
    final res = await rpc(ep, args);
    return {'v': 1, 'result': res};
  }

  Future<Map<String, dynamic>> listMessageFeedback(String sessionId) async {
    final res = await rpc('messageFeedback/list', {
      'request': {'sessionId': sessionId},
    }).catchError((_) => const <String, dynamic>{});
    return {'v': 1, ..._asMap(res)};
  }

  Future<Map<String, dynamic>> putMessageFeedback(
    String sessionId, {
    required String messageId,
    required String rating,
    String? comment,
    String? ifVersion,
  }) async {
    String? resolvedVersion = ifVersion;
    if (resolvedVersion == null) {
      final list = await listMessageFeedback(sessionId);
      final items = _asList(list['items'] ?? list['records']);
      for (final it in items.whereType<Map>()) {
        if (it['messageId']?.toString() == messageId && it['version'] != null) {
          resolvedVersion = it['version'].toString();
          break;
        }
      }
    }
    final res = await rpc('messageFeedback/put', {
      'request': {
        'sessionId': sessionId,
        'messageId': messageId,
        'rating': rating == 'up' ? 'positive' : (rating == 'down' ? 'negative' : rating),
        if (comment != null) 'note': comment,
        'ifVersion': resolvedVersion,
      },
    });
    return {'v': 1, 'result': res};
  }

  Future<Map<String, dynamic>> deleteMessageFeedback(
    String sessionId, {
    required String messageId,
    String? ifVersion,
  }) async {
    String? resolvedVersion = ifVersion;
    if (resolvedVersion == null) {
      final list = await listMessageFeedback(sessionId);
      final items = _asList(list['items'] ?? list['records']);
      for (final it in items.whereType<Map>()) {
        if (it['messageId']?.toString() == messageId && it['version'] != null) {
          resolvedVersion = it['version'].toString();
          break;
        }
      }
      if (resolvedVersion == null) {
        return const {'v': 1, 'absent': true};
      }
    }
    final res = await rpc('messageFeedback/delete', {
      'request': {
        'sessionId': sessionId,
        'messageId': messageId,
        'ifVersion': resolvedVersion,
      },
    });
    return {'v': 1, 'result': res};
  }

  // ---------------------------------------------------------------------------
  // Interactions (`$events/result`)
  // ---------------------------------------------------------------------------
  List<PendingInteraction> listPendingInteractions() => mux.listPendingInteractions();

  Future<Map<String, dynamic>> respondInteraction(
    String interactionId, {
    Object? decision,
    Object? answers,
    Map<String, dynamic>? outcome,
    String? sessionId,
    String? callId,
  }) async {
    final pending = mux.takePendingInteraction(interactionId);
    if (pending == null) {
      final fallbackSid = (sessionId ??
              outcome?['sessionId']?.toString() ??
              (answers is Map ? answers['sessionId']?.toString() : null))
          ?.trim();
      final rawAns = answers ?? (outcome?['answers']);
      if (fallbackSid != null && fallbackSid.isNotEmpty && rawAns != null) {
        final Map<String, dynamic> answerPayload;
        if (rawAns is List) {
          answerPayload = {'answers': rawAns};
        } else if (rawAns is Map && rawAns['answers'] is List) {
          answerPayload = _asMap(rawAns);
        } else if (rawAns is Map) {
          answerPayload = {
            'answers': [
              for (final e in rawAns.entries)
                if (e.key.toString() != 'sessionId')
                  {
                    'id': e.key.toString(),
                    'selected': e.value is List
                        ? (e.value as List).map((x) => x.toString()).toList()
                        : [e.value.toString()],
                  },
            ],
          };
        } else {
          answerPayload = {'answers': const <dynamic>[]};
        }
        final res = await rpc('userQuestions/answer', {
          'agentId': fallbackSid,
          'callId': (callId != null && callId.isNotEmpty) ? callId : interactionId,
          'answer': answerPayload,
        });
        requireContinuedAnswerReceipt(res);
        return {'v': 1, 'ok': true, 'settled': true, 'continuedAnswer': true, 'result': res};
      }
      throw const GbridgeException(
        status: 404,
        code: 'interactions/not_found',
        message: 'Interaction not found or already settled',
      );
    }
    var resolved = false;
    try {
      if (pending.kind == 'cordis_run') {
        final d = decision?.toString().toLowerCase() ?? 'deny';
        final isAllow = d == 'allow' || d == 'approve' || d == 'allowed-once' || d == 'always';
        Map<String, dynamic> resolution;
        if (isAllow) {
          String? pluginRunId;
          String? hostHalfErrMsg;
          final p = pending.payload;
          if (p['pluginId'] != null && p['packageId'] != null) {
            final safeMode = p['mode']?.toString() == 'update' ? 'update' : 'run';
            final runRes = _asMap(await rpc('dynamicCordisRunner/runHostHalf', {
              'agentId': (pending.sessionId ?? p['agentId'] ?? '').toString(),
              'pluginId': p['pluginId'].toString(),
              'packageId': p['packageId'].toString(),
              'mode': safeMode,
              'requestId': interactionId,
              'approveFutureVersions': d == 'always',
            }));
            pluginRunId = (runRes['pluginRunId'] ?? runRes['id'])?.toString();
            if ((pluginRunId == null || pluginRunId.isEmpty) && runRes['message'] != null) {
              hostHalfErrMsg = runRes['message'].toString();
            }
          }
          resolution = (pluginRunId != null && pluginRunId.isNotEmpty)
              ? {'ok': true, 'pluginRunId': pluginRunId}
              : {
                  'ok': false,
                  'reason': 'host-half-failed',
                  if (hostHalfErrMsg != null && hostHalfErrMsg.isNotEmpty) 'message': hostHalfErrMsg,
                };
        } else {
          resolution = {'ok': false, 'reason': 'rejected'};
        }
        await rpc('dynamicCordisRunner/resolveRequestRun', {
          'requestId': interactionId,
          'resolution': resolution,
        });
        mux.markInteractionResolved(interactionId);
        resolved = true;
        return {'v': 1, 'ok': true};
      }

      final clientId = pending.clientId ?? mux.eventsClientId;
      if (clientId == null || clientId.isEmpty) {
        throw const GbridgeException(
          status: 409,
          code: 'dsh/events_not_ready',
          message: 'DSH host event stream clientId unavailable',
        );
      }

      var rememberAlways = false;
      Map<String, dynamic> effectiveOutcome;
      if (outcome != null) {
        effectiveOutcome = outcome;
      } else if (decision?.toString().trim().toLowerCase() == 'pass') {
        effectiveOutcome = const {'kind': 'next'};
      } else if (pending.kind == 'user_questions') {
        final qs = pending.payload['questions'] is List
            ? pending.payload['questions'] as List
            : const <dynamic>[];
        String resolveQId(int idx) {
          if (idx >= 0 && idx < qs.length && qs[idx] is Map) {
            final qm = qs[idx] as Map;
            final qid = (qm['id'] ?? qm['questionId'])?.toString().trim();
            if (qid != null && qid.isNotEmpty) return qid;
          }
          return 'q-$idx';
        }
        final dLow = decision?.toString().trim().toLowerCase() ?? '';
        if (answers == null && (dLow == 'cancel' || dLow == 'cancelled' || dLow == 'dismiss')) {
          effectiveOutcome = const {'kind': 'next'};
        } else if (answers == null && dLow == 'skip') {
          effectiveOutcome = {
            'kind': 'result',
            'value': {
              'answers': [
                for (var idx = 0; idx < qs.length; idx++)
                  {'id': resolveQId(idx), 'selected': const <String>[]},
              ],
            },
          };
        } else {
          final rawVal = answers ?? decision;
          final firstQId = resolveQId(0);
          var answerList = <Map<String, dynamic>>[];
          if (rawVal is List) {
            final structured = rawVal.every((a) => a is Map && a['id'] is String);
            answerList = structured
                ? rawVal.map((a) => _asMap(a)).toList()
                : [
                    {'id': firstQId, 'selected': rawVal.map((e) => e.toString()).toList()},
                  ];
          } else if (rawVal is String) {
            final firstQ = qs.isNotEmpty && qs.first is Map ? qs.first as Map : const <dynamic, dynamic>{};
            final rawOpts = firstQ['options'] is List
                ? firstQ['options'] as List
                : (firstQ['choices'] is List ? firstQ['choices'] as List : const <dynamic>[]);
            final optLabels = <String>{
              for (final o in rawOpts)
                (o is String
                        ? o
                        : (o is Map ? (o['label'] ?? o['value'] ?? o['title'] ?? '').toString() : ''))
                    .trim(),
            }..remove('');
            final isKnownOpt = optLabels.contains(rawVal);
            answerList = [
              {
                'id': firstQId,
                'selected': isKnownOpt ? <String>[rawVal] : const <String>[],
                if (!isKnownOpt) 'custom': rawVal,
              },
            ];
          } else if (rawVal is Map && rawVal['answers'] is List) {
            answerList = (rawVal['answers'] as List).whereType<Map>().map(_asMap).toList();
          } else if (rawVal is Map) {
            answerList = [
              for (final entry in rawVal.entries)
                {
                  'id': entry.key.toString(),
                  'selected': entry.value is List
                      ? (entry.value as List).map((e) => e.toString()).toList()
                      : [entry.value.toString()],
                },
            ];
          }
          if (qs.length > 1) {
            final covered = answerList.map((a) => a['id']?.toString() ?? '').toSet();
            for (var idx = 0; idx < qs.length; idx++) {
              final qid = resolveQId(idx);
              if (!covered.contains(qid)) {
                answerList.add({'id': qid, 'selected': const <String>[]});
              }
            }
          }
          effectiveOutcome = {
            'kind': 'result',
            'value': {'answers': answerList},
          };
        }
      } else if (pending.kind == 'approval') {
        final d = decision?.toString().toLowerCase() ?? 'deny';
        final mapped = (d == 'allow' || d == 'approve' || d == 'allowed-once' || d == 'always')
            ? 'allowed-once'
            : (d == 'cancel' || d == 'cancelled')
                ? 'cancelled'
                : 'rejected';
        rememberAlways = d == 'always';
        effectiveOutcome = {'kind': 'result', 'value': mapped};
      } else {
        effectiveOutcome = {'kind': 'result', 'value': decision ?? answers};
      }

      await rpc(r'$events/result', {
        'clientId': clientId,
        'eventId': pending.eventId,
        'outcome': effectiveOutcome,
      });
      if (rememberAlways) {
        mux.rememberSessionAlwaysAllowed(pending.sessionId, pending.payload);
      }
      mux.markInteractionResolved(interactionId);
      resolved = true;
      return {'v': 1, 'ok': true};
    } finally {
      if (!resolved) {
        mux.releasePendingInteraction(interactionId);
      }
    }
  }

  Future<Map<String, dynamic>> getPermissionsCatalog() async {
    final res = await _cachedRead<dynamic>(
      'permissionPresets/catalog',
      () => rpc('permissionPresets/catalog', const {}),
    ).catchError((_) => const <String, dynamic>{});
    return {'v': 1, 'catalog': res, ..._asMap(res)};
  }

  // ---------------------------------------------------------------------------
  // Workspaces, FS, Files, Diffs, Uploads
  // ---------------------------------------------------------------------------
  Future<({List<Map<String, dynamic>> workspaces, Set<String> archivedIds, Set<String> pinnedIds})>
      _readWorkspaceSnapshot() async {
    try {
      return await _cachedRead(
        'workspace/follow',
        () async {
          final frame = await mux.readFirstStreamItem('workspace/follow', const {});
          if (frame == null) {
            throw const GbridgeException(
              status: 0,
              code: 'gbridge/empty_workspace_snapshot',
              message: 'workspace/follow closed without snapshot',
            );
          }
          final m = _asMap(frame);
          final val = m['value'] is Map ? _asMap(m['value']) : m;
          final rawList = _asList(val['items'] ?? val['workspaces'] ?? m['items'] ?? frame);
          final workspaces = <Map<String, dynamic>>[];
          for (final raw in rawList) {
            if (raw is! Map) continue;
            final w = _asMap(raw);
            final id = (w['workspaceId'] ?? w['id'] ?? '').toString();
            final path = (w['path'] ?? w['rootPath'] ?? w['cwd'] ?? '').toString();
            if (id.isEmpty && path.isEmpty) continue;
            final sids = _asList(w['sessionIds']).map((e) => e.toString()).toList(growable: false);
            final trimmedPath = path.replaceAll(RegExp(r'[\\/]+$'), '');
            final leaf = trimmedPath.isEmpty ? '' : trimmedPath.split(RegExp(r'[\\/]+')).last;
            final name = (w['title'] ?? w['name'] ?? (leaf.isNotEmpty ? leaf : id)).toString();
            workspaces.add({
              'id': id.isNotEmpty ? id : path,
              if (id.isNotEmpty) 'workspaceId': id,
              'name': name,
              'title': name,
              'path': path,
              'rootPath': path,
              'sessionIds': sids,
              'sessionCount': sids.length,
              'explicit': true,
            });
          }
          final archived = _asList(val['archivedSessionIds']).map((e) => e.toString()).toSet();
          final pinned = _asList(val['pinnedSessionIds']).map((e) => e.toString()).toSet();
          return (workspaces: workspaces, archivedIds: archived, pinnedIds: pinned);
        },
      );
    } catch (_) {
      return (workspaces: const <Map<String, dynamic>>[], archivedIds: const <String>{}, pinnedIds: const <String>{});
    }
  }

  Future<Map<String, dynamic>> listWorkspaces() async {
    final snap = await _readWorkspaceSnapshot();
    return {
      'v': 1,
      'workspaces': snap.workspaces,
      'archivedSessionIds': snap.archivedIds.toList(growable: false),
      'pinnedSessionIds': snap.pinnedIds.toList(growable: false),
    };
  }

  Future<Map<String, dynamic>> createWorkspace({required String path, String? name}) async {
    final res = await rpc('workspace/create', {
      'request': {'path': path},
    });
    var wsMap = _asMap(res);
    final wsId = (wsMap['workspaceId'] ?? wsMap['id'] ?? '').toString().trim();
    final trimmedName = name?.trim();
    if (trimmedName != null && trimmedName.isNotEmpty && wsId.isNotEmpty) {
      try {
        final renamed = await rpc('workspace/rename', {
          'request': {'workspaceId': wsId, 'title': trimmedName},
        });
        final rm = _asMap(renamed);
        wsMap = {...wsMap, ...rm, 'title': trimmedName, 'name': trimmedName};
      } catch (_) {}
    }
    return {'v': 1, 'workspace': wsMap.isEmpty ? res : wsMap, ...wsMap};
  }

  Future<Map<String, dynamic>> patchWorkspace(
    String workspaceId, {
    String? name,
    String? beforeId,
  }) async {
    dynamic res;
    if (name != null) {
      res = await rpc('workspace/rename', {
        'request': {'workspaceId': workspaceId, 'title': name},
      });
    }
    if (beforeId != null) {
      res = await rpc('workspace/insertBefore', {
        'request': {'workspaceId': workspaceId, 'beforeWorkspaceId': beforeId},
      });
    }
    return {'v': 1, 'workspace': res, ..._asMap(res)};
  }

  Future<Map<String, dynamic>> deleteWorkspace(String workspaceId) async {
    final res = await rpc('workspace/delete', {
      'request': {'workspaceId': workspaceId},
    });
    return {'v': 1, 'result': res};
  }

  Future<Map<String, dynamic>> attachSessionToWorkspace(String workspaceId, String sessionId) async {
    final res = await rpc('workspace/insertSessionBefore', {
      'request': {'workspaceId': workspaceId, 'sessionId': sessionId},
    });
    return {'v': 1, 'result': res};
  }

  Future<Map<String, dynamic>> browseFs({String? path}) async {
    final res = await rpc('directoryPicker/list', {
      if (path != null && path.isNotEmpty) 'path': path,
    });
    final m = _asMap(res);
    return {'v': 1, ...m};
  }

  static bool _isFilesystemPath(String value) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) return false;
    return trimmed.startsWith('/') ||
        trimmed.startsWith('~') ||
        trimmed.startsWith(r'\\') ||
        RegExp(r'^[a-zA-Z]:[\\/]').hasMatch(trimmed);
  }

  static String _normFsCompare(String value) {
    final trimmed = value.trim().replaceAll('\\', '/').replaceAll(RegExp(r'/+$'), '');
    if (RegExp(r'^[a-zA-Z]:').hasMatch(trimmed)) {
      return trimmed.toLowerCase();
    }
    return trimmed;
  }

  static String _joinFsPath(String base, String rel) {
    final useBackslash = base.contains('\\') && !base.contains('/');
    final sep = useBackslash ? '\\' : '/';
    final cleanBase = base.replaceAll(RegExp(r'[\\/]+$'), '');
    final cleanRel = rel.replaceAll(RegExp(r'^[\\/]+'), '').replaceAll(useBackslash ? '/' : '\\', sep);
    return '$cleanBase$sep$cleanRel';
  }

  Future<Map<String, dynamic>> mkdirFs({required String path, String? name}) async {
    final child = name ?? 'new-folder';
    final res = await rpc('directoryPicker/createDirectory', {
      'path': path,
      'name': child,
    });
    final resolved = res is Map
        ? (_asMap(res)['path']?.toString() ?? _joinFsPath(path, child))
        : (res is String && res.trim().isNotEmpty ? res.trim() : _joinFsPath(path, child));
    return {'v': 1, 'path': resolved, 'result': res};
  }

  Future<String?> _resolveSessionIdForWorkspace(String workspaceId, String? sessionId) async {
    final cleanSid = (sessionId != null &&
            sessionId.isNotEmpty &&
            !sessionId.startsWith('pending-session-'))
        ? sessionId
        : null;
    if (workspaceId.startsWith('session-')) {
      return workspaceId;
    }
    if (workspaceId.isEmpty) {
      return cleanSid ?? await _resolveFallbackSessionId(null);
    }
    if (cleanSid != null && mux.phase != ConnectionPhase.connected) {
      return cleanSid;
    }
    final normTarget = _normFsCompare(workspaceId);
    String? matchedWsPath;
    String? matchedWsId;
    try {
      final snap = await _readWorkspaceSnapshot();
      for (final ws in snap.workspaces) {
        final id = (ws['workspaceId'] ?? ws['id'] ?? '').toString();
        final wsPath = (ws['path'] ?? ws['rootPath'] ?? '').toString();
        if (id == workspaceId || (wsPath.isNotEmpty && _normFsCompare(wsPath) == normTarget)) {
          matchedWsId = id;
          matchedWsPath = wsPath;
          final sids = _asList(ws['sessionIds'])
              .map((e) => e.toString())
              .where((s) => s.isNotEmpty && !s.startsWith('pending-session-'))
              .toList(growable: false);
          if (cleanSid != null && sids.contains(cleanSid)) return cleanSid;
          if (sids.isNotEmpty) return sids.last;
          break;
        }
      }
    } catch (_) {}

    try {
      final sessions = await listSessions();
      for (final s in sessions) {
        if (matchedWsId != null && matchedWsId.isNotEmpty && s.workspaceId == matchedWsId) {
          return s.id;
        }
        final sCwd = s.cwd;
        if (sCwd != null && sCwd.isNotEmpty) {
          final normCwd = _normFsCompare(sCwd);
          if ((matchedWsPath != null &&
                  matchedWsPath.isNotEmpty &&
                  normCwd == _normFsCompare(matchedWsPath)) ||
              (_isFilesystemPath(workspaceId) && normCwd == normTarget)) {
            return s.id;
          }
        }
      }
    } catch (_) {}

    // If a known workspace in `snap.workspaces` has 0 sessions, or no explicit `sessionId` was
    // supplied for a path/`ws-*` workspace, NEVER leak files from an unrelated workspace!
    if (matchedWsId != null) {
      return null;
    }
    if (cleanSid != null) {
      return cleanSid;
    }
    if (_isFilesystemPath(workspaceId) || workspaceId.startsWith('ws-')) {
      return null;
    }
    return _resolveFallbackSessionId(null);
  }

  static int _findBytePattern(Uint8List haystack, List<int> needle, int start) {
    final maxStart = haystack.length - needle.length;
    for (var i = start; i <= maxStart; i++) {
      var match = true;
      for (var j = 0; j < needle.length; j++) {
        if (haystack[i + j] != needle[j]) {
          match = false;
          break;
        }
      }
      if (match) return i;
    }
    return -1;
  }

  Uint8List? _parseTypertBinaryResponse(Uint8List rawBytes) {
    if (rawBytes.isEmpty) return null;
    var firstNonWs = 0;
    while (firstNonWs < rawBytes.length &&
        (rawBytes[firstNonWs] == 0x20 ||
            rawBytes[firstNonWs] == 0x09 ||
            rawBytes[firstNonWs] == 0x0A ||
            rawBytes[firstNonWs] == 0x0D)) {
      firstNonWs++;
    }
    if (firstNonWs >= rawBytes.length) return null;

    // 1) Pure JSON response (`application/json`).
    if (rawBytes[firstNonWs] == 0x7B /* '{' */) {
      final decoded = jsonDecode(utf8.decode(rawBytes, allowMalformed: true));
      final m = _asMap(decoded);
      final result = m['result'];
      if (result is Map) {
        if (result['ok'] == false) {
          final err = result['error'];
          final code = (err is Map ? err['code']?.toString() : null) ?? 'dsh/rpc_error';
          final msg = (err is Map ? err['message']?.toString() : err?.toString()) ?? 'readBytes failed';
          throw GbridgeException(status: _mapCodeToStatus(code), code: code, message: msg);
        }
        final val = _asMap(result['value']);
        final data = val['data'] ?? val['bytes'] ?? val['base64'];
        if (data is List) return Uint8List.fromList(data.whereType<int>().toList(growable: false));
        if (data is String && data.isNotEmpty) return base64Decode(data);
        if (val['bytesLength'] == 0) return Uint8List(0);
      }
      return null;
    }

    // 2) `multipart/form-data` Typert binary RPC response (`metadata` + `bytes-0`).
    if (firstNonWs + 2 < rawBytes.length &&
        rawBytes[firstNonWs] == 0x2D &&
        rawBytes[firstNonWs + 1] == 0x2D) {
      var lineEnd = firstNonWs;
      while (lineEnd < rawBytes.length && rawBytes[lineEnd] != 0x0D && rawBytes[lineEnd] != 0x0A) {
        lineEnd++;
      }
      if (lineEnd <= firstNonWs + 2) return null;
      final delim = rawBytes.sublist(firstNonWs, lineEnd);
      final crlfDelim = <int>[0x0D, 0x0A, ...delim];
      final lfDelim = <int>[0x0A, ...delim];

      Uint8List? binaryPart;
      var metadataOk = false;
      var metadataZeroLen = false;
      var pos = lineEnd;
      while (pos < rawBytes.length) {
        if (pos + 1 < rawBytes.length && rawBytes[pos] == 0x2D && rawBytes[pos + 1] == 0x2D) {
          break; // `--boundary--` closing marker
        }
        if (pos < rawBytes.length && rawBytes[pos] == 0x0D) pos++;
        if (pos < rawBytes.length && rawBytes[pos] == 0x0A) pos++;
        if (pos >= rawBytes.length) break;

        var hdrEnd = _findBytePattern(rawBytes, const [0x0D, 0x0A, 0x0D, 0x0A], pos);
        var hdrSepLen = 4;
        if (hdrEnd < 0) {
          hdrEnd = _findBytePattern(rawBytes, const [0x0A, 0x0A], pos);
          hdrSepLen = 2;
        }
        if (hdrEnd < 0) break;

        final headersText = utf8.decode(rawBytes.sublist(pos, hdrEnd), allowMalformed: true).toLowerCase();
        final bodyStart = hdrEnd + hdrSepLen;

        var nextBoundary = _findBytePattern(rawBytes, crlfDelim, bodyStart);
        var boundaryPrefixLen = 2;
        if (nextBoundary < 0) {
          nextBoundary = _findBytePattern(rawBytes, lfDelim, bodyStart);
          boundaryPrefixLen = 1;
        }
        if (nextBoundary < 0) break;

        final bodyEnd = nextBoundary;
        if (headersText.contains('name="metadata"') || headersText.contains("name='metadata'")) {
          final metaJson = jsonDecode(utf8.decode(rawBytes.sublist(bodyStart, bodyEnd), allowMalformed: true));
          final mm = _asMap(metaJson);
          final res = mm['result'];
          if (res is Map) {
            if (res['ok'] == false) {
              final err = res['error'];
              final code = (err is Map ? err['code']?.toString() : null) ?? 'dsh/rpc_error';
              final msg = (err is Map ? err['message']?.toString() : err?.toString()) ?? 'readBytes failed';
              throw GbridgeException(status: _mapCodeToStatus(code), code: code, message: msg);
            }
            metadataOk = res['ok'] == true;
            final val = _asMap(res['value']);
            if (val['bytesLength'] == 0) metadataZeroLen = true;
          }
        } else if (headersText.contains('name="bytes-0"') ||
            headersText.contains("name='bytes-0'") ||
            headersText.contains('name="bytes"')) {
          binaryPart = Uint8List.fromList(rawBytes.sublist(bodyStart, bodyEnd));
        }

        pos = nextBoundary + boundaryPrefixLen + delim.length;
      }
      if (binaryPart != null) return binaryPart;
      if (metadataOk && metadataZeroLen) return Uint8List(0);
    }
    return null;
  }

  Future<Map<String, dynamic>> getWorkspaceFileTree(
    String workspaceId, {
    String? path,
    String? sessionId,
  }) async {
    final scopeId = await _resolveSessionIdForWorkspace(workspaceId, sessionId);
    if (scopeId == null || scopeId.isEmpty) {
      return const {'v': 1, 'entries': <dynamic>[], 'files': <dynamic>[]};
    }
    final cleanPath = (path == null || path.trim().isEmpty) ? '.' : path.trim();
    final res = await rpc('workspaceFiles/list', {
      'workspaceFileScopeId': scopeId,
      'path': cleanPath,
    });
    if (res is List) {
      return {'v': 1, 'entries': res, 'files': res};
    }
    return {'v': 1, ..._asMap(res)};
  }

  Future<Map<String, dynamic>> readWorkspaceFile(
    String workspaceId,
    String path, {
    int? offset,
    int? limit,
    String? sessionId,
  }) async {
    final scopeId = await _resolveSessionIdForWorkspace(workspaceId, sessionId);
    if (scopeId == null || scopeId.isEmpty) {
      throw const GbridgeException(
        status: 400,
        code: 'gbridge/validation_error',
        message: 'A live session is required to read workspace files in direct mode',
      );
    }
    final res = await rpc('workspaceFiles/read', {
      'workspaceFileScopeId': scopeId,
      'path': path,
      'range': {
        'offset': offset ?? 1,
        'limit': limit ?? 400,
      },
    });
    return {'v': 1, 'file': res, ..._asMap(res)};
  }

  Future<Uint8List> readWorkspaceFileBytes(
    String workspaceId,
    String path, {
    String? sessionId,
  }) async {
    final scopeId = await _resolveSessionIdForWorkspace(workspaceId, sessionId);
    if (scopeId != null && scopeId.isNotEmpty) {
      try {
        final rawResp = await transport.requestBytes(
          'POST',
          '/api/workspaceFiles/readBytes',
          bodyBytes: Uint8List.fromList(
            utf8.encode(
              jsonEncode({
                'type': 'client-request',
                'rpcId': 'gb-dir-${DateTime.now().microsecondsSinceEpoch}-${++_rpcSeq}',
                'method': 'workspaceFiles/readBytes',
                'payload': {
                  'args': {
                    'workspaceFileScopeId': scopeId,
                    'path': path,
                    'options': const <String, dynamic>{},
                  },
                },
              }),
            ),
          ),
          contentType: 'application/json',
        );
        final parsed = _parseTypertBinaryResponse(rawResp);
        if (parsed != null) return parsed;
      } on GbridgeException catch (e) {
        if (!e.isUnsupported) rethrow;
      } catch (_) {}
    }
    var resolvedPath = path;
    if (!_isFilesystemPath(path) && _isFilesystemPath(workspaceId)) {
      resolvedPath = _joinFsPath(workspaceId, path);
    }
    return transport.requestBytes('GET', '/api/file', query: {'path': resolvedPath});
  }

  Future<Map<String, dynamic>> getWorkspaceFileChanges(
    String workspaceId, {
    String? sessionId,
    String? scope,
  }) async {
    final validScope = const {'uncommitted', 'unstaged', 'staged'}.contains(scope)
        ? scope!
        : 'uncommitted';
    final resolvedSid = await _resolveSessionIdForWorkspace(workspaceId, sessionId);
    if (resolvedSid != null && resolvedSid.isNotEmpty) {
      try {
        final diff = await rpc('forgePanel/localDiff', {
          'sessionId': resolvedSid,
          'scope': {'kind': validScope},
        });
        final m = _asMap(diff);
        if (m['files'] is List) {
          return {'v': 1, 'changes': m, ...m};
        }
      } catch (_) {}
    }
    return const {'v': 1, 'files': []};
  }

  Future<Uint8List> uploadBinary(
    Uint8List bytes, {
    required String filename,
    String? sessionId,
    String contentType = 'application/octet-stream',
  }) async {
    const inlineImageMimes = {'image/png', 'image/jpeg', 'image/webp', 'image/gif'};
    final normMime = contentType.toLowerCase() == 'image/jpg' ? 'image/jpeg' : contentType.toLowerCase();
    final isUploadableImage = inlineImageMimes.contains(normMime);
    return transport.requestBytes(
      'POST',
      '/api/session/uploadFileBinary',
      query: {
        if (sessionId != null && sessionId.isNotEmpty) 'sessionId': sessionId,
        'name': filename,
        // Stock DSH routes requests WITH `mediaType` exclusively to `uploadImageStream()` (which expects PNG/JPEG/WebP/GIF).
        if (isUploadableImage) 'mediaType': normMime,
      },
      bodyBytes: bytes,
      contentType: 'application/octet-stream',
    );
  }

  // ---------------------------------------------------------------------------
  // Terminals
  // ---------------------------------------------------------------------------
  Future<List<dynamic>> _listTerminalsForSession(String sid) async {
    dynamic res;
    try {
      res = await rpc('terminal/list', {'agentId': sid});
    } catch (err) {
      if (!_isSchemaMismatchError(err)) return const <dynamic>[];
      res = await rpc('terminal/list', {'sessionId': sid}).catchError((_) => const <dynamic>[]);
    }
    final list = _asList(res);
    return [
      for (final item in list)
        if (item is Map)
          () {
            final m = _asMap(item);
            final tid = (m['id'] ?? m['terminalId'] ?? '').toString();
            if (tid.isNotEmpty) _terminalSessionMap[tid] = sid;
            return <String, dynamic>{
              ...m,
              'agentId': m['agentId'] ?? sid,
              'sessionId': m['sessionId'] ?? sid,
            };
          }(),
    ];
  }

  Future<Map<String, dynamic>> listTerminals({String? sessionId}) async {
    if (sessionId != null && sessionId.isNotEmpty && !sessionId.startsWith('pending-session-')) {
      final items = await _listTerminalsForSession(sessionId);
      return {'v': 1, 'terminals': items};
    }
    final sessions = await listSessions().catchError((_) => const <SessionSummary>[]);
    if (sessions.isEmpty) return const {'v': 1, 'terminals': []};
    final probeIds = sessions.take(6).map((s) => s.id).where((id) => id.isNotEmpty).toList(growable: false);
    final batches = await Future.wait(probeIds.map(_listTerminalsForSession));
    final seen = <String>{};
    final merged = <Map<String, dynamic>>[];
    for (final batch in batches) {
      for (final item in batch) {
        if (item is Map<String, dynamic>) {
          final tid = (item['id'] ?? item['terminalId'] ?? '').toString();
          if (tid.isEmpty || seen.add(tid)) {
            merged.add(item);
          }
        }
      }
    }
    return {'v': 1, 'terminals': merged};
  }

  Future<Map<String, dynamic>> createTerminal({
    String? cwd,
    String? shell,
    String? sessionId,
    int? cols,
    int? rows,
  }) async {
    String? agentId;
    if ((sessionId == null || sessionId.isEmpty || sessionId.startsWith('pending-session-')) &&
        cwd != null &&
        cwd.trim().isNotEmpty) {
      final targetNorm = _normFsCompare(cwd);
      final sessions = await listSessions().catchError((_) => const <SessionSummary>[]);
      for (final s in sessions) {
        if (s.cwd != null && _normFsCompare(s.cwd!) == targetNorm) {
          agentId = s.id;
          break;
        }
      }
    }
    agentId ??= await _resolveFallbackSessionId(sessionId);
    if (agentId == null || agentId.isEmpty) {
      throw const GbridgeException(
        status: 400,
        code: 'gbridge/validation_error',
        message: 'sessionId is required to create a terminal when no session exists',
      );
    }
    final id = 'term-${DateTime.now().millisecondsSinceEpoch}';
    final res = await rpc('terminal/create', {
      'agentId': agentId,
      'request': {
        'id': id,
        'cols': cols ?? 80,
        'rows': rows ?? 24,
        if (shell != null && shell.isNotEmpty) 'shellPath': shell,
      },
    });
    final m = _asMap(res);
    final finalId = (m['id'] ?? id).toString();
    _terminalSessionMap[finalId] = agentId;
    return {
      'v': 1,
      'terminal': {
        ...m,
        'id': finalId,
        'agentId': agentId,
        'sessionId': agentId,
      },
      'id': finalId,
    };
  }

  Future<Map<String, dynamic>> closeTerminal(String terminalId, {String? sessionId}) async {
    final agentId = (sessionId != null && sessionId.isNotEmpty && !sessionId.startsWith('pending-session-'))
        ? sessionId
        : (_terminalSessionMap[terminalId] ?? await _resolveFallbackSessionId(null));
    _terminalSessionMap.remove(terminalId);
    await rpc('terminal/close', {
      if (agentId != null && agentId.isNotEmpty) 'agentId': agentId,
      'id': terminalId,
    });
    return const {'v': 1, 'ok': true};
  }

  Future<Map<String, dynamic>> patchTerminal(
    String terminalId, {
    String? sessionId,
    String? title,
    int? cols,
    int? rows,
    bool? retain,
  }) async {
    final agentId = (sessionId != null && sessionId.isNotEmpty && !sessionId.startsWith('pending-session-'))
        ? sessionId
        : (_terminalSessionMap[terminalId] ?? await _resolveFallbackSessionId(null));
    if (title != null && title.isNotEmpty && agentId != null && agentId.isNotEmpty) {
      await rpc('terminal/rename', {
        'agentId': agentId,
        'id': terminalId,
        'title': title,
      }).catchError((_) => null);
    }
    if (cols != null && rows != null && cols > 0 && rows > 0) {
      mux.sendTerminalResize(terminalId, cols, rows);
    }
    return const {'v': 1, 'ok': true};
  }

  Future<Map<String, dynamic>> listTerminalShells({String? sessionId}) async {
    final agentId = await _resolveFallbackSessionId(sessionId);
    if (agentId == null || agentId.isEmpty) return const {'v': 1, 'shells': []};
    final res = await rpc('terminal/shells', {'agentId': agentId}).catchError((_) => const <dynamic>[]);
    return {'v': 1, 'shells': _asList(res)};
  }

  // ---------------------------------------------------------------------------
  // Models, Providers, Presets, Settings, Credentials, Account
  // ---------------------------------------------------------------------------
  String? _knownModelCatalogEndpoint;

  Future<dynamic> _readModelCatalog() async {
    const modern = 'models/catalog';
    const legacy = 'session/modelCatalog';
    final preferred = _knownModelCatalogEndpoint ?? modern;
    try {
      final catalog = await rpc(preferred, const {});
      _knownModelCatalogEndpoint = preferred;
      return catalog;
    } on GbridgeException catch (e) {
      final unsupported = e.status == 404 || e.status == 501 ||
          e.code == 'gateway/method-unavailable' || e.code == 'gateway/lookup-not-found';
      if (!unsupported) rethrow;
      final alternate = preferred == modern ? legacy : modern;
      final catalog = await rpc(alternate, const {});
      _knownModelCatalogEndpoint = alternate;
      return catalog;
    }
  }

  Future<Map<String, dynamic>> getModels({String? sessionId}) async {
    final results = await Future.wait<dynamic>([
      _readModelCatalog(),
      _cachedRead<dynamic>('llm/listProviders', () => rpc('llm/listProviders', const {}))
          .catchError((_) => const <dynamic>[]),
      _cachedRead<dynamic>(
        'llm/listConfigurableProviders',
        () => rpc('llm/listConfigurableProviders', const {}),
      ).catchError((_) => const <dynamic>[]),
    ]);
    return {
      'v': 1,
      'catalog': _asMap(results[0]),
      'providers': _asList(results[1]),
      'configurable': _asList(results[2]),
    };
  }

  Future<Map<String, dynamic>> selectModel(String sessionId, Map<String, dynamic> body) async {
    final src = body['request'] is Map ? _asMap(body['request']) : body;
    final provider = (src['provider'] ?? src['providerId'] ?? '').toString().trim();
    final model = (src['model'] ?? src['modelId'] ?? '').toString().trim();
    final rawEffort = src['reasoningEffort'];
    final effort = rawEffort is String ? rawEffort.trim() : '';
    final res = await rpc('session/selectModel', {
      'request': {
        'sessionId': sessionId,
        'provider': provider,
        'model': model,
        if (effort.isNotEmpty) 'reasoningEffort': effort,
      },
    });
    return {'v': 1, 'result': res};
  }

  Future<Map<String, dynamic>> listProviders() async {
    final results = await Future.wait<dynamic>([
      _cachedRead<dynamic>('llm/listProviders', () => rpc('llm/listProviders', const {}))
          .catchError((_) => const <dynamic>[]),
      _cachedRead<dynamic>(
        'llm/listConfigurableProviders',
        () => rpc('llm/listConfigurableProviders', const {}),
      ).catchError((_) => const <dynamic>[]),
    ]);
    return {
      'v': 1,
      'providers': _asList(results[0]),
      'configurable': _asList(results[1]),
    };
  }

  Future<Map<String, dynamic>> discoverProviderModels(Map<String, dynamic> body) async {
    final settingsNs = (body['settingsNs'] ?? body['ns'] ?? 'llm-pi-ai').toString();
    final src = body['request'] is Map ? _asMap(body['request']) : body;
    final req = <String, dynamic>{
      for (final k in const ['provider', 'baseURL', 'api', 'apiKey'])
        if (src[k] != null && src[k].toString().isNotEmpty) k: src[k],
    };
    final res = await rpc('llm/discoverModels', {
      'settingsNs': settingsNs,
      'request': req,
    });
    return {'v': 1, 'models': _asList(res)};
  }

  Future<Map<String, dynamic>> listPresets() async {
    final results = await Future.wait<dynamic>([
      _cachedRead<dynamic>(
        'agentPresets/list',
        () => rpc('agentPresets/list', const {}),
      ).catchError((_) => const <dynamic>[]),
      _cachedRead<dynamic>(
        'settings/describe',
        () => rpc('settings/describe', const {}),
      ).catchError((_) => null),
    ]);
    final res = results[0];
    String? selectedDefault;
    final desc = _asMap(results[1]);
    for (final ns in _asList(desc['namespaces'])) {
      if (ns is Map && ns['ns']?.toString() == 'agent-preset-registry') {
        final val = _asMap(ns['value'])['selectedDefault']?.toString().trim();
        if (val != null && val.isNotEmpty) selectedDefault = val;
        break;
      }
    }
    final rawList = res is List ? res : _asList(_asMap(res)['presets']);
    if (selectedDefault == null || selectedDefault.isEmpty) {
      for (final item in rawList) {
        if (item is Map && item['isDefault'] == true && item['id'] != null) {
          selectedDefault = item['id'].toString().trim();
          break;
        }
      }
    }
    final normalized = [
      for (final item in rawList)
        if (item is Map)
          <String, dynamic>{
            ..._asMap(item),
            if (selectedDefault != null && selectedDefault.isNotEmpty)
              'isDefault': item['id']?.toString().trim() == selectedDefault,
          },
    ];
    return {
      'v': 1,
      'presets': normalized.isNotEmpty ? normalized : res,
      if (selectedDefault != null && selectedDefault.isNotEmpty) 'selectedDefault': selectedDefault,
    };
  }

  Future<Map<String, dynamic>> readPreset(String id) async {
    final res = await rpc('agentPresets/read', {'agentPreset': id});
    return {'v': 1, 'preset': res};
  }

  Future<Map<String, dynamic>> selectPreset(Map<String, dynamic> body) async {
    if (body['ephemeral'] == true || body['ephemeralLease'] != null) {
      throw const GbridgeException(
        status: 409,
        code: 'gbridge/ephemeral_preset_locked',
        message: '临时聊天只能在发送首条消息前选择角色，未更改默认角色。',
      );
    }
    final presetId = (body['agentPreset'] ?? body['preset'] ?? body['presetId'] ?? body['id'] ?? '')
        .toString()
        .trim();
    final sid = (body['agentId'] ?? body['sessionId'] ?? '').toString().trim();
    if (sid.isEmpty) {
      final res = await patchSettings({
        'ns': 'agent-preset-registry',
        'patch': {'selectedDefault': presetId},
      });
      _invalidateCacheKey('agentPresets/list');
      _invalidateCacheKey('settings/describe');
      return {'v': 1, 'scope': 'default', 'agentPreset': presetId, 'result': res['result'] ?? res};
    }
    try {
      final res = await rpc('agentPresets/select', {
        'agentId': sid,
        'agentPreset': presetId,
      });
      _invalidateCacheKey('agentPresets/list');
      return {'v': 1, 'scope': 'session', 'agentPreset': presetId, 'result': res};
    } on GbridgeException catch (e) {
      final lowerMsg = e.message.toLowerCase();
      if (e.code.contains('locked') ||
          lowerMsg.contains('locked') ||
          lowerMsg.contains('already started')) {
        final res = await patchSettings({
          'ns': 'agent-preset-registry',
          'patch': {'selectedDefault': presetId},
        });
        _invalidateCacheKey('agentPresets/list');
        _invalidateCacheKey('settings/describe');
        return {
          'v': 1,
          'scope': 'default',
          'lockedSession': true,
          'agentPreset': presetId,
          'result': res['result'] ?? res,
        };
      }
      rethrow;
    }
  }

  Future<Map<String, dynamic>> getSettingsSchema({bool forceFresh = false}) async {
    if (forceFresh) {
      _invalidateCacheKey('settings/describe');
      final gen = _cacheGen['settings/describe'] ?? 0;
      final desc = await rpc('settings/describe', const {});
      if ((_cacheGen['settings/describe'] ?? 0) == gen) {
        _readCache['settings/describe'] = (
          expiresAt: DateTime.now().add(_microCacheTtl),
          value: desc,
        );
      }
      return {'v': 1, 'description': desc};
    }
    final desc = await _cachedRead<dynamic>(
      'settings/describe',
      () => rpc('settings/describe', const {}),
    );
    return {'v': 1, 'description': desc};
  }

  Future<Map<String, dynamic>> getSettingsManifest() async {
    final results = await Future.wait<dynamic>([
      _cachedRead<dynamic>('settings/describe', () => rpc('settings/describe', const {}))
          .catchError((_) => null),
      rpc('web/listProviders', const {}).catchError((_) => null),
      _cachedRead<dynamic>('agentPresets/list', () => rpc('agentPresets/list', const {}))
          .catchError((_) => null),
      _cachedRead<dynamic>(
        'permissionPresets/catalog',
        () => rpc('permissionPresets/catalog', const {}),
      ).catchError((_) => null),
    ]);
    final desc = _asMap(results[0]);
    final namespaces = _asList(desc['namespaces']);
    final nsSet = <String>{
      for (final n in namespaces)
        if (n is Map && n['ns'] != null) n['ns'].toString(),
    };
    const generalKnown = [
      'ui-chat', 'ui-conversation', 'ui-theme', 'locale',
      'session-log-deepseek', 'permission', 'agent-preset-registry', 'ui-settings-account',
    ];
    const modelKnown = ['agent-default-model', 'llm-deepseek', 'llm-deepseek-account', 'llm-pi-ai'];
    const webKnown = ['web', 'web-deepseek-api', 'web-search-deepseek'];
    const agentKnown = ['subagent', 'subagent-model-selection-settings', 'agent-loop', 'bash-sandbox'];
    const mcpKnown = ['mcp-manager'];
    const knownAll = {...generalKnown, ...modelKnown, ...webKnown, ...agentKnown, ...mcpKnown, 'ui-settings', 'ui-settings-general'};

    final sections = <Map<String, dynamic>>[
      {
        'id': 'account',
        'group': 'dsh',
        'title': '账号与余额',
        'subtitle': 'DeepSeek 官方登录、额度与 API 凭据',
        'icon': 'person',
        'order': 10,
        'namespaces': [if (nsSet.contains('ui-settings-account')) 'ui-settings-account'],
      },
      {
        'id': 'general',
        'group': 'dsh',
        'title': '通用与对话',
        'subtitle': '对话展示密度、权限预设、角色与日志设置',
        'icon': 'chat',
        'order': 20,
        'namespaces': generalKnown.where(nsSet.contains).toList(),
      },
      {
        'id': 'models',
        'group': 'dsh',
        'title': '模型与渠道',
        'subtitle': '默认模型、推理深度、官方与自定义渠道配置',
        'icon': 'sparkles',
        'order': 30,
        'namespaces': [
          ...modelKnown.where(nsSet.contains),
          ...nsSet.where((n) => !knownAll.contains(n) && n.startsWith('llm-')),
        ],
      },
      if (webKnown.any(nsSet.contains) || results[1] != null)
        {
          'id': 'web-search',
          'group': 'dsh-capabilities',
          'title': '联网搜索与抓取',
          'subtitle': '搜索与网页抓取提供方设置',
          'icon': 'globe',
          'order': 40,
          'namespaces': [
            ...webKnown.where(nsSet.contains),
            ...nsSet.where((n) => !knownAll.contains(n) && n.startsWith('web-')),
          ],
        },
      if (agentKnown.any(nsSet.contains))
        {
          'id': 'agent-runtime',
          'group': 'dsh-capabilities',
          'title': '代理与沙箱运行',
          'subtitle': '子代理、执行循环与命令沙箱',
          'icon': 'cpu',
          'order': 50,
          'namespaces': agentKnown.where(nsSet.contains).toList(),
        },
      if (mcpKnown.any(nsSet.contains))
        {
          'id': 'mcp',
          'group': 'dsh-capabilities',
          'title': 'MCP 工具服务',
          'subtitle': '外部工具服务探测与管理',
          'icon': 'link',
          'order': 60,
          'namespaces': mcpKnown.where(nsSet.contains).toList(),
        },
    ];
    final extraNs = nsSet
        .where((n) => !knownAll.contains(n) && !n.startsWith('llm-') && !n.startsWith('web-'))
        .toList();
    if (extraNs.isNotEmpty) {
      sections.add({
        'id': 'plugins',
        'group': 'dsh-extensions',
        'title': '插件与扩展',
        'subtitle': '远程主机已加载扩展的动态参数',
        'icon': 'puzzle',
        'order': 70,
        'namespaces': extraNs,
      });
    }

    final webProv = _asMap(results[1]);
    final perms = _asMap(results[3]);
    final rawPresets = results[2] is List ? results[2] as List : _asList(_asMap(results[2])['presets']);

    final searchOpts = _normalizeWebOptions(_asList(webProv['search']));
    final fetchOpts = _normalizeWebOptions(_asList(webProv['fetch']));
    final permOpts = _asList(perms['options'])
        .whereType<Map>()
        .map((o) => {'value': '${o['value'] ?? ''}', 'label': '${o['name'] ?? o['value'] ?? ''}'})
        .where((o) => (o['value'] ?? '').isNotEmpty)
        .toList();
    final defaultPermOpts = _asList(perms['defaultOptions'] ?? perms['options'])
        .whereType<Map>()
        .map((o) => {'value': '${o['value'] ?? ''}', 'label': '${o['name'] ?? o['value'] ?? ''}'})
        .where((o) => (o['value'] ?? '').isNotEmpty && o['value'] != 'auto')
        .toList();
    final presetOpts = rawPresets
        .whereType<Map>()
        .map((p) => {
              'value': '${p['id'] ?? ''}',
              'label': '${p['title'] ?? p['name'] ?? p['id'] ?? ''}',
              'description': '${p['description'] ?? ''}',
            })
        .where((o) => (o['value'] ?? '').isNotEmpty)
        .toList();

    return {
      'v': 1,
      'sections': sections,
      'dynamicOptions': {
        'web.searchProvider': searchOpts,
        'web.fetchProvider': fetchOpts,
        'permission.defaultPreset': defaultPermOpts,
        'agent-preset-registry.selectedDefault': presetOpts,
        'searchProviders': searchOpts,
        'fetchProviders': fetchOpts,
        'permissionPresets': permOpts,
        'agentPresets': presetOpts,
      },
    };
  }

  static List<Map<String, String>> _normalizeWebOptions(List<dynamic> list) {
    return list
        .whereType<Map>()
        .map((p) {
          final id = (p['id'] ?? p['name'] ?? '').toString();
          final rawTitle = p['title'] ?? p['name'];
          final title = rawTitle is Map
              ? (rawTitle['zh'] ?? rawTitle['zh-CN'] ?? rawTitle['en'] ?? id).toString()
              : (rawTitle?.toString() ?? id);
          final rawDesc = p['description'];
          final desc = rawDesc is Map
              ? (rawDesc['zh'] ?? rawDesc['zh-CN'] ?? rawDesc['en'] ?? '').toString()
              : (rawDesc?.toString() ?? '');
          return {'value': id, 'label': title, 'description': desc};
        })
        .where((m) => (m['value'] ?? '').isNotEmpty)
        .toList();
  }

  bool _settingsUpdateUnavailable = false;

  static List<Map<String, dynamic>> _patchMapToMutateOps(Map<String, dynamic> patchMap) {
    return [
      for (final e in patchMap.entries)
        if (e.value == null)
          {'op': 'unset', 'path': [e.key]}
        else
          {'op': 'set', 'path': [e.key], 'value': e.value},
    ];
  }

  Future<dynamic> _writeSettingsPatchRpc(
    String ns,
    Map<String, dynamic> patchMap, {
    Object? expectedRev,
  }) async {
    if (!_settingsUpdateUnavailable) {
      try {
        return await rpc('settings/update', {
          'ns': ns,
          'patch': patchMap,
          if (expectedRev != null) 'expectedRevision': expectedRev,
        });
      } on GbridgeException catch (e) {
        if (!e.isNotFound && !e.isUnsupported && !_isSchemaMismatchError(e)) rethrow;
        _settingsUpdateUnavailable = true;
      }
    }
    return rpc('settings/mutate', {
      'ns': ns,
      'ops': _patchMapToMutateOps(patchMap),
      if (expectedRev != null) 'expectedRevision': expectedRev,
    });
  }

  Future<Map<String, dynamic>> patchSettings(Map<String, dynamic> patch) async {
    final ns = patch['ns']?.toString();
    if (ns != null && ns.isNotEmpty) {
      Future<Map<String, dynamic>> runOnce(Object? expectedRev) async {
        if (patch['section'] is Map) {
          final res = await rpc('settings/replace', {
            'ns': ns,
            'section': _asMap(patch['section']),
            if (expectedRev != null) 'expectedRevision': expectedRev,
          });
          return {'v': 1, 'result': res};
        }
        if (patch['ops'] is List) {
          final res = await rpc('settings/mutate', {
            'ns': ns,
            'ops': patch['ops'],
            if (expectedRev != null) 'expectedRevision': expectedRev,
          });
          return {'v': 1, 'result': res};
        }
        final res = await _writeSettingsPatchRpc(
          ns,
          _asMap(patch['patch'] ?? patch['value']),
          expectedRev: expectedRev,
        );
        return {'v': 1, 'result': res};
      }

      try {
        return await runOnce(patch['expectedRevision']);
      } on GbridgeException catch (e) {
        final isConflict = e.status == 409 ||
            e.code.contains('conflict') ||
            e.message.toLowerCase().contains('changed since it was read');
        // Never silently clobber full-section `settings/replace` 409 conflicts with a stale payload;
        // only auto-retry partial `settings/mutate` and `settings/update` operations.
        if (!isConflict || patch['expectedRevision'] == null || patch['section'] is Map) rethrow;
        _invalidateCacheKey('settings/describe');
        int? latestRev;
        try {
          final desc = _asMap(await rpc('settings/describe', const {}));
          for (final item in _asList(desc['namespaces'])) {
            if (item is Map && item['ns']?.toString() == ns && item['revision'] is num) {
              latestRev = (item['revision'] as num).toInt();
              break;
            }
          }
        } catch (_) {}
        return await runOnce(latestRev);
      }
    }
    // Flat `{ namespace: patchMap }` map.
    final results = <String, dynamic>{};
    for (final entry in patch.entries) {
      if (entry.value is Map) {
        results[entry.key] = await _writeSettingsPatchRpc(entry.key, _asMap(entry.value));
      }
    }
    return {'v': 1, 'results': results};
  }

  Future<Map<String, dynamic>> getCredentials({List<String>? refs}) async {
    final refSet = <String>{
      'DEEPSEEK_API_KEY',
      'OPENAI_API_KEY',
      'ANTHROPIC_API_KEY',
      'GEMINI_API_KEY',
      'OPENROUTER_API_KEY',
      'GOOGLE_API_KEY',
      'TAVILY_API_KEY',
      'EXA_API_KEY',
      if (refs != null) ...refs,
    };
    final validRe = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$');
    try {
      final configurable = _asList(
        await _cachedRead<dynamic>(
          'llm/listConfigurableProviders',
          () => rpc('llm/listConfigurableProviders', const {}),
        ).catchError((_) => const <dynamic>[]),
      );
      for (final p in configurable) {
        if (p is! Map) continue;
        for (final key in const ['apiKeyEnv', 'defaultApiKeyEnv', 'envKey', 'env']) {
          final envVal = p[key]?.toString().trim();
          if (envVal != null && validRe.hasMatch(envVal)) refSet.add(envVal);
        }
      }
    } catch (_) {}
    try {
      final desc = _asMap(
        await _cachedRead<dynamic>(
          'settings/describe',
          () => rpc('settings/describe', const {}),
        ),
      );
      for (final ns in _asList(desc['namespaces'])) {
        if (ns is! Map) continue;
        for (final sec in _asList(ns['secrets'])) {
          final r = sec is String ? sec : (sec is Map ? (sec['ref'] ?? sec['name'])?.toString() : null);
          if (r != null && validRe.hasMatch(r.trim())) refSet.add(r.trim());
        }
        for (final rootObj in [ns['value'], ns['user']]) {
          if (rootObj is! Map) continue;
          final directEnv = rootObj['apiKeyEnv']?.toString().trim();
          if (directEnv != null && validRe.hasMatch(directEnv)) refSet.add(directEnv);
          if (rootObj['providers'] is Map) {
            for (final cfg in (rootObj['providers'] as Map).values) {
              final r = cfg is Map ? cfg['apiKeyEnv']?.toString().trim() : null;
              if (r != null && validRe.hasMatch(r)) refSet.add(r);
            }
          }
          final custom = rootObj['customProviders'];
          if (custom is Map) {
            for (final cfg in custom.values) {
              final r = cfg is Map ? cfg['apiKeyEnv']?.toString().trim() : null;
              if (r != null && validRe.hasMatch(r)) refSet.add(r);
            }
          } else if (custom is List) {
            for (final cfg in custom) {
              final r = cfg is Map ? cfg['apiKeyEnv']?.toString().trim() : null;
              if (r != null && validRe.hasMatch(r)) refSet.add(r);
            }
          }
        }
      }
    } catch (_) {}
    final allRefs = refSet.where(validRe.hasMatch).toList();
    if (allRefs.length <= 64) {
      final creds = await rpc('credentials/describe', {'refs': allRefs});
      return {'v': 1, 'credentials': creds};
    }
    final merged = <String, dynamic>{};
    for (var i = 0; i < allRefs.length; i += 64) {
      final chunk = allRefs.sublist(i, (i + 64) > allRefs.length ? allRefs.length : (i + 64));
      final batch = await rpc('credentials/describe', {'refs': chunk});
      if (batch is Map) {
        final entries = batch['entries'] ?? batch['credentials'] ?? batch['items'];
        if (entries is List) {
          for (final item in entries.whereType<Map>()) {
            final k = (item['ref'] ?? item['name'] ?? item['key'])?.toString();
            if (k != null && k.isNotEmpty) merged[k] = _asMap(item);
          }
        } else {
          for (final e in batch.entries) {
            if (e.key != 'v') merged[e.key.toString()] = e.value;
          }
        }
      } else if (batch is List) {
        for (final item in batch.whereType<Map>()) {
          final k = (item['ref'] ?? item['name'] ?? item['key'])?.toString();
          if (k != null && k.isNotEmpty) merged[k] = _asMap(item);
        }
      }
    }
    return {'v': 1, 'credentials': merged};
  }

  Future<Map<String, dynamic>> setCredential(Map<String, dynamic> body) async {
    final res = await rpc('credentials/set', {
      'ref': (body['ref'] ?? body['name'] ?? '').toString(),
      'value': (body['value'] ?? '').toString(),
    });
    return {'v': 1, 'result': res};
  }

  Future<Map<String, dynamic>> unsetCredential(Map<String, dynamic> body) async {
    final res = await rpc('credentials/unset', {
      'ref': (body['ref'] ?? body['name'] ?? '').toString(),
    });
    return {'v': 1, 'result': res};
  }

  static Map<String, dynamic> _accountClientMeta([Map<String, dynamic>? input]) => {
        'version': (input?['version'] ?? '0.1.0').toString(),
        'locale': (input?['locale'] ?? 'zh-CN').toString(),
        'timezoneOffsetSeconds': input?['timezoneOffsetSeconds'] ??
            DateTime.now().timeZoneOffset.inSeconds,
      };

  Future<Map<String, dynamic>> getAccount({bool fast = false}) async {
    if (fast) {
      final state = await rpc('account/getState', const {}).catchError((_) => null);
      return {
        'v': 1,
        'fast': true,
        'state': state,
        'profile': null,
        'balance': null,
      };
    }
    final meta = _accountClientMeta();
    final results = await Future.wait<dynamic>([
      rpc('account/getState', const {}).catchError((_) => null),
      rpc('account/getProfile', {'client': meta}).catchError((_) => null),
      rpc('account/getBalance', {'client': meta}).catchError((_) => null),
    ]);
    return {
      'v': 1,
      'state': results[0],
      'profile': results[1],
      'balance': results[2],
    };
  }

  Future<Map<String, dynamic>> accountAction(String action, [Map<String, dynamic> body = const {}]) async {
    final meta = _accountClientMeta(body['client'] is Map ? _asMap(body['client']) : null);
    Map<String, dynamic> payload;
    if (action == 'cancelSignIn') {
      payload = {'attemptId': body['attemptId']};
    } else if (action == 'startSignIn') {
      final base = transport.endpoint.baseUri;
      final isLoopback = base != null &&
          (base.host == '127.0.0.1' || base.host == 'localhost' || base.host == '::1');
      final port = base != null && base.hasPort ? base.port : 3080;
      // DSH's dsh-deepseek-account strictly requires an HTTP loopback callbackOrigin.
      final defaultOrigin = isLoopback
          ? 'http://${base.host == '::1' ? '[::1]' : base.host}:$port'
          : 'http://127.0.0.1:$port';
      payload = {
        'client': meta,
        'callbackOrigin': body['callbackOrigin']?.toString() ?? defaultOrigin,
        'loginSource': body['loginSource'] == 'desktop' ? 'desktop' : 'web',
      };
    } else {
      payload = {'client': meta};
    }
    final res = await rpc('account/$action', payload);
    if (action == 'startSignIn') {
      var resMap = _asMap(res);
      var authorizeUrl = resMap['authorizeUrl']?.toString();
      if (authorizeUrl == null || authorizeUrl.isEmpty) {
        // Poll account/getState briefly until authorizeUrl is ready (mirrors dsh-gbridge system.js).
        for (var i = 0; i < 8; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 220));
          final st = _asMap(await rpc('account/getState', const {}).catchError((_) => null));
          final pending = _asMap(st['attempt'] ?? st['pendingSignIn'] ?? st['signIn'] ?? st);
          final phase = pending['phase']?.toString().toLowerCase() ?? '';
          final url = pending['authorizeUrl']?.toString();
          if (url != null && url.isNotEmpty) {
            authorizeUrl = url;
            resMap = {...resMap, ...pending, 'authorizeUrl': url};
            break;
          }
          if (phase == 'failed' || phase == 'error' || phase == 'cancelled' || phase == 'expired') {
            resMap = {...resMap, ...pending};
            break;
          }
        }
      }
      return {'v': 1, 'result': resMap.isEmpty ? res : resMap};
    }
    return {'v': 1, 'result': res};
  }

  static final RegExp _asciiControlChars = RegExp(r'[\x00-\x1F\x7F]');

  static String _normalizeHost(String host) {
    var normalized = host.trim().toLowerCase();
    if (normalized.startsWith('[') &&
        normalized.endsWith(']') &&
        normalized.length >= 2) {
      normalized = normalized.substring(1, normalized.length - 1);
    }
    return normalized;
  }

  Future<Map<String, dynamic>> completeAccountSignInCallback(String callbackUrl) async {
    if (_asciiControlChars.hasMatch(callbackUrl)) {
      throw const GbridgeException(
        status: 400,
        code: 'gbridge/validation_error',
        message: 'Invalid DeepSeek sign-in callback URL',
      );
    }
    final trimmed = callbackUrl.trim();
    if (trimmed.isEmpty) {
      throw const GbridgeException(
        status: 400,
        code: 'gbridge/validation_error',
        message: 'Invalid DeepSeek sign-in callback URL',
      );
    }
    final parsed = Uri.tryParse(trimmed);
    if (parsed == null ||
        (parsed.scheme != 'http' && parsed.scheme != 'https') ||
        parsed.host.isEmpty) {
      throw const GbridgeException(
        status: 400,
        code: 'gbridge/validation_error',
        message: 'Invalid DeepSeek sign-in callback URL',
      );
    }
    if (parsed.userInfo.isNotEmpty) {
      throw const GbridgeException(
        status: 400,
        code: 'gbridge/validation_error',
        message: 'DeepSeek sign-in callback URL must not include userinfo',
      );
    }
    if (_asciiControlChars.hasMatch(parsed.path) ||
        _asciiControlChars.hasMatch(parsed.query)) {
      throw const GbridgeException(
        status: 400,
        code: 'gbridge/validation_error',
        message: 'DeepSeek sign-in callback URL contains invalid control characters',
      );
    }
    final normalizedHost = _normalizeHost(parsed.host);
    final endpointHost = transport.endpoint.baseUri == null
        ? ''
        : _normalizeHost(transport.endpoint.baseUri!.host);
    final isAllowedHost = normalizedHost == '127.0.0.1' ||
        normalizedHost == 'localhost' ||
        normalizedHost == '::1' ||
        (endpointHost.isNotEmpty && normalizedHost == endpointHost);
    if (!isAllowedHost) {
      throw const GbridgeException(
        status: 400,
        code: 'gbridge/validation_error',
        message: 'DeepSeek sign-in callback URL host is not allowed',
      );
    }
    final pathAndAuthority = trimmed.split(RegExp(r'[?#]')).first;
    final schemeEnd = pathAndAuthority.indexOf('://');
    final pathStart =
        schemeEnd >= 0 ? pathAndAuthority.indexOf('/', schemeEnd + 3) : -1;
    final rawPath =
        pathStart >= 0 ? pathAndAuthority.substring(pathStart) : '/';
    final targetPath = parsed.path.isEmpty ? '/' : parsed.path;
    final String rawDecodedPath;
    final String decodedPath;
    try {
      rawDecodedPath = Uri.decodeComponent(rawPath);
      decodedPath = Uri.decodeComponent(targetPath);
    } catch (_) {
      throw const GbridgeException(
        status: 400,
        code: 'gbridge/validation_error',
        message: 'DeepSeek sign-in callback URL path contains invalid percent-encoding',
      );
    }
    final isAllowedCallbackPath =
        !pathAndAuthority.contains('\\') &&
        !rawDecodedPath.contains('..') &&
        !rawDecodedPath.contains('\\') &&
        !rawDecodedPath.contains('\u0000') &&
        !rawDecodedPath.contains('//') &&
        !_asciiControlChars.hasMatch(rawDecodedPath) &&
        !decodedPath.contains('..') &&
        !decodedPath.contains('\\') &&
        !decodedPath.contains('\u0000') &&
        !decodedPath.contains('//') &&
        !_asciiControlChars.hasMatch(decodedPath) &&
        (decodedPath == '/callback' ||
            decodedPath.startsWith('/callback/') ||
            decodedPath.startsWith('/oauth/') ||
            decodedPath.startsWith('/auth/') ||
            decodedPath.startsWith('/api/oauth/') ||
            decodedPath.startsWith('/api/auth/') ||
            decodedPath.startsWith('/api/account/'));
    if (!isAllowedCallbackPath) {
      throw GbridgeException(
        status: 403,
        code: 'gbridge/callback_path_forbidden',
        message: 'Callback URL path "$targetPath" is not an allowed OAuth callback path',
      );
    }
    final res = await transport.requestPreview(
      'GET',
      targetPath,
      rawQuery: parsed.hasQuery ? parsed.query : null,
    );
    _readCache.clear();
    var account = await getAccount();
    for (var i = 0; i < 10; i++) {
      final st = _asMap(account['state']);
      final signedIn = st['status'] == 'signed-in' ||
          st['status'] == 'signed_in' ||
          st['signedIn'] == true ||
          st['authenticated'] == true;
      if (signedIn) break;
      await Future<void>.delayed(const Duration(milliseconds: 220));
      account = await getAccount();
    }
    return {
      'v': 1,
      'ok': res.statusCode >= 200 && res.statusCode < 400,
      'httpStatus': res.statusCode,
      'account': account,
    };
  }

  Future<Map<String, dynamic>> listSubscriptions() async {
    final res = await rpc('appAuth/list', const {}).catchError((_) => const <dynamic>[]);
    return {'v': 1, 'subscriptions': _asList(res)};
  }

  Future<Map<String, dynamic>> subscriptionAction(
    String action,
    Map<String, dynamic> body,
  ) async {
    const allowed = {'begin', 'answer', 'poll', 'cancel', 'signOut'};
    if (!allowed.contains(action)) {
      throw GbridgeException(
        status: 400,
        code: 'gbridge/validation_error',
        message: 'Unsupported subscription action "$action"',
      );
    }
    final res = await rpc('appAuth/$action', body);
    return {'v': 1, 'result': res};
  }

  Future<Map<String, dynamic>> getAuthUsage() async {
    try {
      final usage = await rpc('appAuth/usage', const {});
      return {'v': 1, 'usage': usage};
    } catch (_) {
      final balance = await rpc('account/getBalance', {'client': _accountClientMeta()})
          .catchError((_) => null);
      return {'v': 1, 'usage': balance};
    }
  }

  // ---------------------------------------------------------------------------
  // Plugins, MCP, Jobs, Schedules, Subagents
  // ---------------------------------------------------------------------------
  Future<Map<String, dynamic>> listPluginBundles() async {
    final res = await rpc('pluginManager/listBundles', const {}).catchError((_) => const <dynamic>[]);
    return {'v': 1, 'bundles': _asList(res)};
  }

  Future<Map<String, dynamic>> listPluginEntries() async {
    final res = await rpc('pluginManager/listPlugins', const {}).catchError((_) => const <dynamic>[]);
    return {'v': 1, 'entries': _asList(res)};
  }

  Future<Map<String, dynamic>> listPluginInventory() async {
    final res = await rpc('pluginInventory/list', const {}).catchError((_) => const <String, dynamic>{});
    return {'v': 1, 'inventory': res};
  }

  Future<Map<String, dynamic>> listPluginRegistries() async {
    final res = await rpc('pluginManager/registries', const {}).catchError((_) => const <String, dynamic>{});
    return {'v': 1, 'registries': res};
  }

  Future<Map<String, dynamic>> inspectPlugin(Map<String, dynamic> body) async {
    final res = await rpc('pluginManager/inspect', body);
    return {'v': 1, 'inspection': res};
  }

  Future<Map<String, dynamic>> installPlugin(Map<String, dynamic> body) async {
    final res = await rpc('pluginManager/installBundle', body);
    return {'v': 1, 'result': res};
  }

  Future<Map<String, dynamic>> cancelPluginInstall(String requestId) async {
    final res = await rpc('pluginManager/cancelInstall', {'requestId': requestId});
    return {'v': 1, 'result': res};
  }

  Future<Map<String, dynamic>> setPluginBundleEnabled(String name, bool enabled) async {
    final res = await rpc('pluginManager/setBundleEnabled', {'name': name, 'enabled': enabled});
    return {'v': 1, 'result': res};
  }

  Future<Map<String, dynamic>> setPluginEntryEnabled(String id, bool enabled) async {
    final res = await rpc('pluginManager/setPluginEnabled', {'id': id, 'enabled': enabled});
    return {'v': 1, 'result': res};
  }

  Future<Map<String, dynamic>> removePluginBundle(String name) async {
    final res = await rpc('pluginManager/removeBundle', {'name': name});
    return {'v': 1, 'result': res};
  }

  Future<Map<String, dynamic>> updatePluginBundle(
    String name, {
    String version = 'latest',
    Map<String, dynamic>? options,
  }) async {
    var targetVersion = version;
    if (targetVersion == 'latest' || targetVersion.isEmpty) {
      try {
        final raw = await rpc('pluginManager/listVersions', {'name': name});
        final rawMap = _asMap(raw);
        final installedVer = rawMap['installed']?.toString() ?? '';
        final installedIsPre = installedVer.contains('-');
        final versions = raw is List ? raw : _asList(rawMap['versions']);
        for (final v in versions) {
          if (v is String && v.isNotEmpty) {
            if (installedIsPre || !v.contains('-')) {
              targetVersion = v;
              break;
            }
          } else if (v is Map) {
            if (v['bundle'] == false || v['incompatible'] != null || v['deprecated'] != null) {
              continue;
            }
            if (v['prerelease'] == true && !installedIsPre) continue;
            final vs = v['version']?.toString().trim();
            if (vs != null && vs.isNotEmpty) {
              targetVersion = vs;
              break;
            }
          }
        }
        if ((targetVersion == 'latest' || targetVersion.isEmpty) && versions.isNotEmpty) {
          final first = versions.first;
          final vs = first is String ? first : (first is Map ? first['version']?.toString() : null);
          if (vs != null && vs.isNotEmpty) targetVersion = vs;
        }
      } catch (_) {}
    }
    final res = await rpc('pluginManager/updateBundle', {
      'name': name,
      'version': targetVersion,
      if (options != null && options.isNotEmpty) 'options': options,
    });
    return {'v': 1, 'result': res};
  }

  bool _autoUpdatePluginsPref = true;

  static int _comparePluginSemver(String aRaw, String bRaw) {
    final re = RegExp(r'^v?(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?');
    final ma = re.firstMatch(aRaw.trim());
    final mb = re.firstMatch(bRaw.trim());
    if (ma == null && mb == null) return 0;
    if (ma != null && mb == null) return 1;
    if (ma == null && mb != null) return -1;
    for (var i = 1; i <= 3; i++) {
      final na = int.parse(ma!.group(i)!);
      final nb = int.parse(mb!.group(i)!);
      if (na != nb) return na.compareTo(nb);
    }
    final pa = ma!.group(4);
    final pb = mb!.group(4);
    if (pa == null && pb == null) return 0;
    if (pa == null) return 1;
    if (pb == null) return -1;
    return pa.compareTo(pb);
  }

  String? _pickNewestSafeVersion(Object? raw, String installedVer) {
    final rawMap = _asMap(raw);
    final installedIsPre = installedVer.contains('-');
    final versions = raw is List ? raw : _asList(rawMap['versions']);
    String? best;
    for (final v in versions) {
      String? cand;
      if (v is String && v.trim().isNotEmpty) {
        if (!installedIsPre && v.contains('-')) continue;
        cand = v.trim();
      } else if (v is Map) {
        if (v['bundle'] == false || v['incompatible'] != null || v['deprecated'] != null) {
          continue;
        }
        final vs = v['version']?.toString().trim();
        if (vs == null || vs.isEmpty) continue;
        final isPre = v['prerelease'] == true || vs.contains('-');
        if (isPre && !installedIsPre) continue;
        cand = vs;
      }
      if (cand != null && (best == null || _comparePluginSemver(cand, best) > 0)) {
        best = cand;
      }
    }
    return best;
  }

  Future<Map<String, dynamic>> getPluginAutoUpdateStatus({bool check = false}) async {
    final pluginUpdates = <Map<String, dynamic>>[];
    if (check) {
      try {
        final bundlesResp = await listPluginBundles();
        final bundles = _asList(bundlesResp['bundles']);
        for (final item in bundles) {
          if (item is! Map) continue;
          final name = item['name']?.toString().trim() ?? '';
          if (name.isEmpty || name == 'dsh-gbridge') continue;
          if (item['installed'] == false) continue;
          final avail = item['availability']?.toString();
          if (avail != null && avail != 'profile') continue;
          if (item['updateRefusal'] != null) continue;
          final updateKind = item['update']?.toString();
          if (updateKind != null && updateKind != 'registry') continue;
          final curVer = item['version']?.toString().trim() ?? '';
          try {
            final versRaw = await rpc('pluginManager/listVersions', {'name': name});
            final versMap = _asMap(versRaw);
            final installedVer = versMap['installed']?.toString().trim().isNotEmpty == true
                ? versMap['installed'].toString().trim()
                : curVer;
            final latestVer = _pickNewestSafeVersion(versRaw, installedVer) ?? installedVer;
            final hasUp = latestVer.isNotEmpty &&
                installedVer.isNotEmpty &&
                _comparePluginSemver(latestVer, installedVer) > 0;
            pluginUpdates.add({
              'name': name,
              'currentVersion': installedVer,
              'latestVersion': latestVer,
              'updateAvailable': hasUp,
              'enabled': item['enabled'] != false,
            });
          } catch (_) {}
        }
      } catch (_) {}
    }
    final updatableCount = pluginUpdates.where((p) => p['updateAvailable'] == true).length;
    return {
      'v': 1,
      'phase': 'idle',
      'autoUpdateBridge': false,
      'autoUpdatePlugins': _autoUpdatePluginsPref,
      'selfUpdateSupported': false,
      'selfUpdateUnsupportedReason': 'direct-mode',
      'registryUpdateSupported': true,
      'hostIdle': true,
      'bridgeUpdate': null,
      'pluginUpdates': pluginUpdates,
      'totalUpdatesAvailable': updatableCount,
    };
  }

  Future<Map<String, dynamic>> setPluginAutoUpdateConfig({
    bool? autoUpdateBridge,
    bool? autoUpdatePlugins,
  }) async {
    if (autoUpdatePlugins != null) _autoUpdatePluginsPref = autoUpdatePlugins;
    return getPluginAutoUpdateStatus(check: false);
  }

  Future<Map<String, dynamic>> applyPluginAutoUpdates({
    String target = 'all',
    List<String>? names,
    bool force = false,
  }) async {
    final status = await getPluginAutoUpdateStatus(check: true);
    final rawList = _asList(status['pluginUpdates']);
    final filter = (names != null && names.isNotEmpty) ? names.toSet() : null;
    final updated = <Map<String, dynamic>>[];
    if (target == 'all' || target == 'plugins') {
      for (final item in rawList) {
        if (item is! Map || item['updateAvailable'] != true) continue;
        final name = item['name']?.toString() ?? '';
        if (name.isEmpty || (filter != null && !filter.contains(name))) continue;
        final fromVer = item['currentVersion']?.toString() ?? '';
        final toVer = item['latestVersion']?.toString() ?? 'latest';
        try {
          final res = await updatePluginBundle(name, version: toVer);
          final inner = _asMap(res['result']);
          final app = inner['application']?.toString() ?? 'applied';
          final ok = app != 'failed' && app != 'cancelled';
          updated.add({
            'name': name,
            'fromVersion': fromVer,
            'toVersion': toVer,
            'ok': ok,
            'application': app,
          });
        } catch (e) {
          updated.add({
            'name': name,
            'fromVersion': fromVer,
            'toVersion': toVer,
            'ok': false,
            'error': e.toString(),
          });
        }
      }
    }
    return {
      'v': 1,
      'ok': true,
      'bridge': null,
      'plugins': updated,
      'status': await getPluginAutoUpdateStatus(check: false),
    };
  }

  Future<Map<String, dynamic>> readPluginBundleDetail(
    String name, {
    String language = 'zh-CN',
    bool refresh = false,
  }) async {
    final cacheKey = 'pluginManager/readBundleDetail:$name:$language';
    if (refresh) _invalidateCacheKey(cacheKey);
    final res = await _cachedRead<dynamic>(
      cacheKey,
      () => rpc('pluginManager/readBundleDetail', {
        'name': name,
        'language': language,
      }),
    ).catchError((_) => const <String, dynamic>{'status': 'none'});
    return {'v': 1, 'name': name, 'detail': res};
  }

  Future<Map<String, dynamic>> listPluginVersions(String name, {String? registry}) async {
    final res = await rpc('pluginManager/listVersions', {
      'name': name,
      if (registry != null && registry.isNotEmpty) 'options': {'registry': registry},
    }).catchError((_) => const <dynamic>[]);
    final versions = res is List ? res : _asList(_asMap(res)['versions']);
    return {'v': 1, 'name': name, 'versions': versions, 'raw': res};
  }

  Future<Map<String, dynamic>> probeFastestPluginRegistry() async {
    try {
      final fastest = await rpc('pluginRegistryProbe/fastest', const {});
      return {'v': 1, 'fastest': fastest};
    } catch (_) {
      final regs = await listPluginRegistries();
      final list = _asList(regs['registries']);
      return {'v': 1, 'fastest': list.isNotEmpty ? list.first : null, 'registries': list};
    }
  }

  Future<Map<String, dynamic>> listPluginMarketIndexes() async {
    final res = await rpc('pluginMarket/listIndexes', const {}).catchError((_) => const <dynamic>[]);
    return {'v': 1, 'indexes': _asList(res)};
  }

  Future<Map<String, dynamic>> setPluginMarketIndexes(List<String> urls) async {
    final res = await rpc('pluginMarket/setIndexes', {'urls': urls});
    return {'v': 1, 'result': res};
  }

  Future<Map<String, dynamic>> searchPluginMarket(Map<String, dynamic> body) async {
    var url = (body['url'] ?? '').toString().trim();
    if (url.isEmpty) {
      final indexesRes = await listPluginMarketIndexes();
      final list = _asList(indexesRes['indexes']);
      if (list.isNotEmpty) {
        final first = list.first;
        url = first is Map ? (first['url'] ?? '').toString().trim() : first.toString().trim();
      }
    }
    if (url.isEmpty) {
      return const {'v': 1, 'result': {'entries': <dynamic>[], 'items': <dynamic>[]}};
    }
    final rawQ = body['query'];
    final Map<String, dynamic> queryObj;
    if (rawQ is Map) {
      queryObj = Map<String, dynamic>.from(rawQ);
    } else {
      final text = (rawQ ?? body['q'] ?? '').toString().trim();
      final limit = body['limit'] is num ? (body['limit'] as num).toInt() : 20;
      final offset = body['offset'] is num ? (body['offset'] as num).toInt() : 0;
      queryObj = {
        'sort': body['sort'] ?? {'kind': text.isNotEmpty ? 'relevance' : 'index'},
        'offset': offset,
        'limit': limit,
        if (text.isNotEmpty) 'text': text,
        if (body['category'] != null && body['category'].toString().trim().isNotEmpty)
          'category': body['category'].toString().trim(),
        if (body['labels'] is List && (body['labels'] as List).isNotEmpty)
          'labels': body['labels'],
      };
    }
    final res = await rpc('pluginMarket/search', {'url': url, 'query': queryObj});
    return {'v': 1, 'result': res};
  }

  Future<Map<String, dynamic>> readPluginMarketDetail(Map<String, dynamic> body) async {
    final name = (body['name'] ?? '').toString().trim();
    var url = (body['url'] ?? '').toString().trim();
    if (url.isEmpty) {
      final indexesRes = await listPluginMarketIndexes();
      final list = _asList(indexesRes['indexes']);
      if (list.isNotEmpty) {
        final first = list.first;
        url = first is Map ? (first['url'] ?? '').toString().trim() : first.toString().trim();
      }
    }
    if (url.isEmpty || name.isEmpty) {
      return {'v': 1, 'name': name, 'detail': const {'status': 'none'}};
    }
    var version = body['version']?.toString().trim() ?? '';
    Map<String, dynamic>? entry;
    try {
      final searched = await searchPluginMarket({'url': url, 'q': name, 'limit': 10});
      final resMap = _asMap(searched['result']);
      final items = _asList(resMap['entries'] ?? resMap['items'] ?? searched['result']);
      for (final raw in items) {
        if (raw is! Map) continue;
        final m = _asMap(raw);
        if ((m['name'] ?? '').toString().trim() == name) {
          entry = m;
          if (version.isEmpty) {
            version = (m['version'] ?? m['latestVersion'] ?? '').toString().trim();
          }
          break;
        }
      }
    } catch (_) {}
    if (version.isEmpty) {
      return {
        'v': 1,
        'url': url,
        'name': name,
        'entry': entry,
        'detail': const {'status': 'none'},
      };
    }
    final detail = await rpc('pluginMarket/readEntryDetail', {
      'url': url,
      'name': name,
      'version': version,
      'language': (body['language'] ?? 'zh-CN').toString(),
    }).catchError((_) => const <String, dynamic>{'status': 'none'});
    return {'v': 1, 'url': url, 'name': name, 'entry': entry, 'detail': detail};
  }

  Future<Map<String, dynamic>> listMcpServers() async {
    try {
      final res = await mux.readFirstStreamItem('mcpManager/watch', const {});
      return {'v': 1, 'servers': _asList(res)};
    } catch (_) {
      return const {'v': 1, 'servers': []};
    }
  }

  Future<Map<String, dynamic>> mcpAction(String name, String action) async {
    final res = await rpc('mcpManager/$action', {'name': name});
    return {'v': 1, 'result': res};
  }

  Future<Map<String, dynamic>> listWebProviders() async {
    final res = await rpc('web/listProviders', const {}).catchError((_) => const <String, dynamic>{});
    return {'v': 1, 'providers': res};
  }

  Future<List<Map<String, dynamic>>> _listJobsForSession(String sid) async {
    try {
      final res = await mux.readFirstStreamItem('job/list', {
        'request': {'sessionId': sid},
      });
      final m = _asMap(res);
      final rawList = _asList(m['jobs'] ?? m['items'] ?? res);
      return [
        for (final item in rawList)
          if (item is Map)
            () {
              final jm = _asMap(item);
              final jid = (jm['jobId'] ?? jm['id'] ?? '').toString();
              if (jid.isNotEmpty) _jobSessionMap[jid] = sid;
              return <String, dynamic>{
                ...jm,
                'sessionId': jm['sessionId'] ?? sid,
              };
            }(),
      ];
    } catch (_) {
      return const <Map<String, dynamic>>[];
    }
  }

  Future<Map<String, dynamic>> listJobs({String? sessionId}) async {
    if (sessionId != null && sessionId.isNotEmpty && !sessionId.startsWith('pending-session-')) {
      final jobs = await _listJobsForSession(sessionId);
      return {'v': 1, 'jobs': jobs};
    }
    final sessions = await listSessions().catchError((_) => const <SessionSummary>[]);
    if (sessions.isEmpty) return const {'v': 1, 'jobs': []};
    final runningFirst = <SessionSummary>[
      ...sessions.where((s) => s.running),
      ...sessions.where((s) => !s.running),
    ];
    final probeIds = runningFirst
        .take(6)
        .map((s) => s.id)
        .where((id) => id.isNotEmpty)
        .toList(growable: false);
    final batches = await Future.wait(probeIds.map(_listJobsForSession));
    final seen = <String>{};
    final merged = <Map<String, dynamic>>[];
    for (final batch in batches) {
      for (final jm in batch) {
        final jid = (jm['jobId'] ?? jm['id'] ?? '').toString();
        if (jid.isEmpty || seen.add(jid)) {
          merged.add(jm);
        }
      }
    }
    return {'v': 1, 'jobs': merged};
  }

  Future<Map<String, dynamic>> killJob(String jobId, {String? sessionId}) async {
    final resolvedSid = (sessionId != null && sessionId.isNotEmpty && !sessionId.startsWith('pending-session-'))
        ? sessionId
        : (_jobSessionMap[jobId] ?? await _resolveFallbackSessionId(null));
    final res = await rpc('job/kill', {
      'request': {
        'jobId': jobId,
        if (resolvedSid != null && resolvedSid.isNotEmpty) 'sessionId': resolvedSid,
      },
    });
    return {'v': 1, 'result': res};
  }

  Future<Map<String, dynamic>> listSchedules() async {
    dynamic res;
    try {
      res = await rpc('schedule/catalog', const {});
    } catch (err) {
      if (_isSchemaMismatchError(err)) {
        res = await rpc('schedule/list', const {'request': <String, dynamic>{}}).catchError((_) => const <dynamic>[]);
      } else {
        res = const <dynamic>[];
      }
    }
    final list = res is List ? res : _asList(_asMap(res)['items'] ?? _asMap(res)['schedules']);
    return {'v': 1, 'schedules': list};
  }

  Map<String, dynamic>? _resolveScheduleTiming(Map<String, dynamic> body) {
    if (body['timing'] is Map) {
      return Map<String, dynamic>.from(body['timing'] as Map);
    }
    final tz = (body['timeZone'] ?? body['timezone'] ?? 'Asia/Shanghai').toString().trim();
    final effectiveTz = tz.isEmpty ? 'Asia/Shanghai' : tz;
    final everySec = body['everySeconds'] ?? body['every_seconds'];
    if (everySec is num && everySec > 0) {
      final clamped = everySec.toInt() < 60 ? 60 : everySec.toInt();
      return {'kind': 'every', 'every_seconds': clamped};
    }
    final afterSec = body['afterSeconds'] ?? body['after_seconds'];
    if (afterSec is num && afterSec > 0) {
      final clamped = afterSec.toInt() < 10 ? 10 : afterSec.toInt();
      return {'kind': 'after', 'after_seconds': clamped};
    }
    final dailyTime = body['dailyTime']?.toString().trim();
    if (dailyTime != null && dailyTime.isNotEmpty) {
      return {
        'kind': 'daily',
        'daily': {'time': dailyTime, 'time_zone': effectiveTz},
      };
    }
    final cron = (body['cronExpr'] ?? body['cron'] ?? body['expression'])?.toString().trim();
    if (cron != null && cron.isNotEmpty) {
      return {
        'kind': 'cron',
        'cron': {'expression': cron, 'time_zone': effectiveTz},
      };
    }
    return null;
  }

  Map<String, dynamic> _resolveScheduleTarget(Map<String, dynamic> body) {
    if (body['target'] is Map) {
      return Map<String, dynamic>.from(body['target'] as Map);
    }
    final sid = body['sessionId']?.toString().trim();
    if (sid != null && sid.isNotEmpty) {
      return {'kind': 'session', 'sessionId': sid};
    }
    final cwd = body['cwd']?.toString().trim();
    return {
      'kind': 'new_once',
      'create': {
        if (cwd != null && cwd.isNotEmpty) 'cwd': cwd,
      },
    };
  }

  Future<Map<String, dynamic>> createSchedule(Map<String, dynamic> body) async {
    final title = (body['title'] ?? body['name'] ?? '').toString().trim();
    final prompt = (body['prompt'] ?? body['command'] ?? '').toString().trim();
    final timing = _resolveScheduleTiming(body);
    final req = <String, dynamic>{
      'title': title.length > 120 ? title.substring(0, 120) : title,
      'prompt': prompt,
      if (timing != null) 'timing': timing,
      'target': _resolveScheduleTarget(body),
    };
    final res = await rpc('schedule/create', {'request': req});
    return {'v': 1, 'schedule': res, ..._asMap(res)};
  }

  Future<Map<String, dynamic>> patchSchedule(String scheduleId, Map<String, dynamic> body) async {
    if (body['action'] == 'delete') {
      final res = await rpc('schedule/edit', {
        'request': {'id': scheduleId, 'action': 'delete'},
      });
      return {'v': 1, 'result': res};
    }
    final src = body['patch'] is Map ? _asMap(body['patch']) : body;
    final patch = <String, dynamic>{};
    final title = (src['title'] ?? src['name'])?.toString().trim();
    if (title != null && title.isNotEmpty) {
      patch['title'] = title.length > 120 ? title.substring(0, 120) : title;
    }
    final prompt = (src['prompt'] ?? src['command'])?.toString().trim();
    if (prompt != null && prompt.isNotEmpty) {
      patch['prompt'] = prompt;
    }
    final timing = _resolveScheduleTiming(src);
    if (timing != null) {
      patch['timing'] = timing;
    }
    if (src['target'] is Map) {
      patch['target'] = Map<String, dynamic>.from(src['target'] as Map);
    }
    if (src.containsKey('active') && src['active'] is bool) {
      patch['active'] = src['active'];
    } else if (src.containsKey('enabled') && src['enabled'] is bool) {
      patch['active'] = src['enabled'];
    }
    final res = await rpc('schedule/edit', {
      'request': {
        'id': scheduleId,
        'action': 'update',
        'patch': patch,
      },
    });
    return {'v': 1, 'result': res};
  }

  Future<Map<String, dynamic>> deleteSchedule(String scheduleId) async {
    try {
      final res = await rpc('schedule/delete', {
        'request': {'id': scheduleId},
      });
      return {'v': 1, 'ok': true, 'result': res};
    } catch (err) {
      if (!_isSchemaMismatchError(err)) rethrow;
      final res = await rpc('schedule/edit', {
        'request': {'id': scheduleId, 'action': 'delete'},
      });
      return {'v': 1, 'ok': true, 'result': res};
    }
  }

  Future<Map<String, dynamic>> runScheduleNow(String scheduleId) async {
    final res = await rpc('schedule/run', {
      'request': {'id': scheduleId},
    });
    return {'v': 1, 'result': res};
  }

  Future<Map<String, dynamic>> getScheduleHistory(String scheduleId, {int limit = 20}) async {
    final res = await rpc('schedule/history', {
      'request': {'id': scheduleId, 'limit': limit},
    });
    return {'v': 1, 'history': res};
  }

  Future<Map<String, dynamic>> pruneInactiveSchedules() async {
    final res = await rpc('schedule/deleteInactive', const {});
    return {'v': 1, 'result': res};
  }

  Future<Map<String, dynamic>> promptSubagent(
    String subagentId, {
    required String text,
    String? parentSessionId,
    String delivery = 'steer',
  }) async {
    final safeDelivery = delivery == 'next_turn' || delivery == 'queue' ? 'next_turn' : 'steer';
    final res = await rpc('subagents/prompt', {
      'request': {
        'requestId': 'gb-sub-${DateTime.now().microsecondsSinceEpoch}',
        'childSessionId': subagentId,
        'content': [
          {'type': 'text', 'text': text},
        ],
        'delivery': safeDelivery,
      },
    });
    return {'v': 1, 'result': res};
  }

  Future<Map<String, dynamic>> interruptSubagent(String subagentId, {String? parentSessionId}) async {
    try {
      final res = await rpc('subagents/interruptByUser', {
        'childSessionId': subagentId,
      });
      return {'v': 1, 'result': res};
    } catch (err) {
      if (!_isSchemaMismatchError(err)) rethrow;
    }
    if (parentSessionId != null && parentSessionId.isNotEmpty) {
      try {
        final res = await rpc('subagents/interruptByParent', {
          'childSessionId': subagentId,
          'parentSessionId': parentSessionId,
          'mode': 'continuable',
        });
        return {'v': 1, 'result': res};
      } catch (_) {}
    }
    final res = await rpc('session/cancel', {
      'request': {'sessionId': subagentId},
    });
    return {'v': 1, 'result': res};
  }

  Future<Map<String, dynamic>> setTeamMode(String sessionId, bool enabled) async {
    final res = await rpc('agentTeams/setEnabled', {'agentId': sessionId, 'enabled': enabled});
    return {'v': 1, 'result': res};
  }

  Future<Map<String, dynamic>> listDynamicCordis() async {
    final res = await rpc('dynamicCordisRunner/inventory', const {}).catchError((_) => const <dynamic>[]);
    return {'v': 1, 'inventory': _asList(res)};
  }

  Future<Map<String, dynamic>> dynamicCordisAction(String id, String action, {String? agentId}) async {
    final normalized = action.trim().toLowerCase();
    if (normalized == 'run' || normalized == 'start') {
      String? resolvedAgentId = agentId;
      String? packageId;
      var mode = 'run';
      final inv = await listDynamicCordis();
      for (final raw in _asList(inv['inventory'])) {
        if (raw is! Map) continue;
        final item = _asMap(raw);
        final pid = (item['pluginId'] ?? item['id'] ?? '').toString();
        if (pid == id) {
          resolvedAgentId ??= (item['agentId'] ?? item['sessionId'])?.toString();
          packageId = (item['packageId'] ?? item['latestPackageId'])?.toString();
          if (item['mode']?.toString() == 'update') mode = 'update';
          break;
        }
      }
      resolvedAgentId ??= await _resolveFallbackSessionId(null);
      final res = await rpc('dynamicCordisRunner/runHostHalf', {
        'agentId': resolvedAgentId ?? '',
        'pluginId': id,
        'packageId': packageId ?? id,
        'mode': mode,
        'requestId': null,
        'approveFutureVersions': false,
      });
      return {'v': 1, 'result': res};
    }
    final ep = switch (normalized) {
      'stop' => 'dynamicCordisRunner/stopFromPanel',
      'undefine' => 'dynamicCordisRunner/undefineFromPanel',
      _ => throw GbridgeException(
          status: 400,
          code: 'gbridge/validation_error',
          message: 'Unsupported dynamic Cordis action "$action"',
        ),
    };
    final resolvedAgentId = agentId ?? await _resolveFallbackSessionId(null);
    final res = await rpc(ep, {
      'pluginId': id,
      if (resolvedAgentId != null && resolvedAgentId.isNotEmpty) 'agentId': resolvedAgentId,
    });
    return {'v': 1, 'result': res};
  }

  Future<Map<String, dynamic>> getSpeechConfig() async {
    try {
      final catalogRaw = await rpc('speech/catalog');
      final catalog = _asMap(catalogRaw);
      final selection = _asMap(catalog['selection']);
      final selectedId = selection['providerId']?.toString() ?? '';
      final providers = _asList(catalog['providers']);
      final configured = catalog['configured'] == true ||
          (selectedId.isNotEmpty &&
              providers.any((p) {
                final pm = _asMap(p);
                final prep = _asMap(pm['preparation']);
                return pm['id']?.toString() == selectedId &&
                    (prep['phase'] == 'ready' || pm['ready'] == true);
              }));
      return {'v': 1, 'available': catalog.isNotEmpty, 'configured': configured, 'catalog': catalog};
    } catch (_) {
      return const {'v': 1, 'available': false, 'configured': false, 'catalog': null};
    }
  }

  Future<Map<String, dynamic>> updateSpeechConfig(Map<String, dynamic> body) async {
    final patch = body['patch'] is Map ? _asMap(body['patch']) : body;
    final result = await rpc('speech/configure', {'patch': patch});
    return {'v': 1, 'result': result};
  }

  Future<Map<String, dynamic>> transcribeSpeech(Map<String, dynamic> body) async {
    final src = body['request'] is Map ? _asMap(body['request']) : body;
    final req = <String, dynamic>{
      'audioBase64': (src['audioBase64'] ?? src['audio'] ?? src['data'] ?? '').toString(),
      if (src['providerId'] != null && src['providerId'].toString().trim().isNotEmpty)
        'providerId': src['providerId'].toString().trim(),
      if (src['language'] != null && src['language'].toString().trim().isNotEmpty)
        'language': src['language'].toString().trim(),
    };
    final result = await rpc('speech/transcribe', {'request': req});
    return {'v': 1, 'result': result};
  }

  Future<Map<String, dynamic>> translateCot(String text, {String targetLang = 'zh-CN'}) async {
    final result = await rpc('cotTranslation/translate', {
      'request': {
        'text': text,
        'targetLanguage': targetLang,
      },
    }).catchError(
      (_) => rpc('cotTranslation/translate', {
        'text': text,
        'targetLanguage': targetLang,
      }),
    );
    return {'v': 1, 'result': result};
  }

  Future<Map<String, dynamic>> exportSessionMarkdown(String sessionId) async {
    final page = await getSessionTurns(sessionId, limit: 200, withProjections: false);
    final buf = StringBuffer('# Session $sessionId\n\n');
    for (final turn in page.turns) {
      if (turn.userMessage != null && turn.userMessage!.text.isNotEmpty) {
        buf.writeln('## User\n\n${turn.userMessage!.text}\n');
      }
      final stepLines = <String>[];
      for (final step in turn.steps) {
        if (step is ReasoningStep) {
          if (step.isIntermediateProse) {
            if (step.text.trim().isNotEmpty) {
              stepLines.add('${step.text.trim()}\n');
            }
          } else if (step.text.trim().isNotEmpty) {
            stepLines.add('<details><summary>Thinking</summary>\n\n${step.text.trim()}\n\n</details>\n');
          }
        } else if (step is ToolStep) {
          final sum = step.summary.isNotEmpty ? ' — ${step.summary}' : '';
          stepLines.add('- **Tool** `${step.title}` (${step.status})$sum');
        } else if (step is NoticeStep && step.text.isNotEmpty) {
          stepLines.add('> [${step.level}] ${step.text}');
        }
      }
      if (stepLines.isNotEmpty || turn.assistantText.isNotEmpty) {
        buf.writeln('## Assistant\n');
        for (final line in stepLines) {
          buf.writeln(line);
        }
        if (turn.assistantText.isNotEmpty) {
          buf.writeln('\n${turn.assistantText}\n');
        }
      }
    }
    return {'v': 1, 'markdown': buf.toString()};
  }

  Future<Uint8List> downloadAttachment(
    String attachmentId, {
    String? sessionId,
    String? mediaType,
    int? bytes,
    int? width,
    int? height,
  }) async {
    const allowedImageMimes = {'image/png', 'image/jpeg', 'image/webp', 'image/gif'};
    var normMime = (mediaType ?? '').split(';').first.trim().toLowerCase();
    if (normMime == 'image/jpg') normMime = 'image/jpeg';

    var rawFound = <String, dynamic>{
      'attachmentId': attachmentId,
      if (normMime.isNotEmpty) 'mediaType': normMime,
      if (bytes != null && bytes > 0) 'bytes': bytes,
      if (width != null && width > 0) 'width': width,
      if (height != null && height > 0) 'height': height,
    };

    final resolvedSid = (sessionId != null && sessionId.isNotEmpty && !sessionId.startsWith('pending-session-'))
        ? sessionId
        : await _resolveFallbackSessionId(null);

    final needsLookup = bytes == null ||
        bytes <= 0 ||
        width == null ||
        width <= 0 ||
        height == null ||
        height <= 0 ||
        !allowedImageMimes.contains(normMime);

    if (resolvedSid != null && resolvedSid.isNotEmpty && needsLookup) {
      try {
        final page = await rpc('session/page', {
          'request': {
            'address': {'kind': 'session', 'sessionId': resolvedSid},
            'maxMessages': 240,
          },
        });
        final records = page is List ? page : _asList(_asMap(page)['records'] ?? _asMap(page)['events']);
        var matched = false;
        for (final raw in records) {
          if (matched) break;
          final rec = _asMap(raw);
          final ev = rec['type'] == 'event' && rec['event'] is Map ? _asMap(rec['event']) : rec;
          final data = _asMap(ev['data']);
          final candidateLists = <Object?>[
            data['content'],
            _asMap(data['message'])['content'],
            ev['content'],
            data['output'],
            _asMap(data['result'])['content'],
            data['result'],
          ];
          for (final parts in candidateLists) {
            if (parts is! List) continue;
            for (final p in parts) {
              final pm = _asMap(p);
              final att = pm['attachment'] is Map
                  ? _asMap(pm['attachment'])
                  : (pm['attachmentId'] != null ? pm : null);
              if (att != null && att['attachmentId']?.toString() == attachmentId) {
                rawFound = {...rawFound, ...att};
                matched = true;
                break;
              }
            }
            if (matched) break;
          }
        }
      } catch (_) {}
    }

    var finalMime = (rawFound['mediaType'] ?? normMime).toString().toLowerCase();
    if (finalMime == 'image/jpg') finalMime = 'image/jpeg';
    if (!allowedImageMimes.contains(finalMime)) finalMime = 'image/png';
    final rawBytesNum = rawFound['bytes'];
    final rawWidthNum = rawFound['width'];
    final rawHeightNum = rawFound['height'];
    final cleanAttachment = <String, dynamic>{
      'attachmentId': (rawFound['attachmentId'] ?? attachmentId).toString(),
      'mediaType': finalMime,
      'bytes': (rawBytesNum is num && rawBytesNum > 0) ? rawBytesNum.toInt() : 1,
      'width': (rawWidthNum is num && rawWidthNum > 0) ? rawWidthNum.toInt() : 1,
      'height': (rawHeightNum is num && rawHeightNum > 0) ? rawHeightNum.toInt() : 1,
      if (rawFound['name'] is String && (rawFound['name'] as String).isNotEmpty)
        'name': rawFound['name'],
    };
    final effectiveSid = (resolvedSid != null && resolvedSid.isNotEmpty)
        ? resolvedSid
        : 'session-00000000-0000-4000-8000-000000000000';

    dynamic res;
    try {
      res = await rpc('session/attachment', {
        'request': {
          'sessionId': effectiveSid,
          'attachment': cleanAttachment,
        },
      });
    } on GbridgeException catch (e) {
      if (e.code.contains('input-invalid') || e.code.contains('arguments-invalid')) {
        res = await rpc('session/attachment', {
          'request': {
            'sessionId': effectiveSid,
            'attachmentId': cleanAttachment['attachmentId'],
          },
        });
      } else {
        rethrow;
      }
    }
    final m = _asMap(res);
    final data = m['data'];
    if (data is String && data.isNotEmpty) {
      var clean = data.trim();
      final commaIdx = clean.indexOf(',');
      if (clean.startsWith('data:') && commaIdx > 0) {
        clean = clean.substring(commaIdx + 1);
      }
      clean = clean.replaceAll(RegExp(r'\s+'), '');
      if (clean.isNotEmpty) {
        try {
          return base64Decode(base64.normalize(clean));
        } on FormatException {
          return Uint8List(0);
        }
      }
    }
    return Uint8List(0);
  }
}
