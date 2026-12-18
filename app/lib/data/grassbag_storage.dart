import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../services/native_bridge.dart';

enum MiniAppStateWrite { saved, failed, retired, conflict }

Object? _decodeJsonTopLevel(String raw) => jsonDecode(raw);

String _encodeJsonTopLevel(Object? value) => jsonEncode(value);

Object? _deepCopyJsonValue(Object? value) {
  if (value == null || value is num || value is bool || value is String) {
    return value;
  }
  if (value is Map) {
    final copy = <String, dynamic>{};
    for (final entry in value.entries) {
      copy[entry.key.toString()] = _deepCopyJsonValue(entry.value);
    }
    return Map<String, dynamic>.unmodifiable(copy);
  }
  if (value is List) {
    return List<dynamic>.unmodifiable(
      value.map<Object?>(_deepCopyJsonValue),
    );
  }
  if (value is Set) {
    return List<dynamic>.unmodifiable(
      value.map<Object?>(_deepCopyJsonValue),
    );
  }
  return value;
}

Map<String, dynamic> _deepCopyJsonMap(Map<String, dynamic> source) {
  final copy = <String, dynamic>{};
  for (final entry in source.entries) {
    copy[entry.key] = _deepCopyJsonValue(entry.value);
  }
  return Map<String, dynamic>.unmodifiable(copy);
}

int _estimateNestedComplexity(Map<String, dynamic> map) {
  var score = map.length;
  for (final v in map.values) {
    if (v is Map) {
      score += v.length * 6;
    } else if (v is List) {
      score += v.length * 3;
    }
    if (score >= 24) return score;
  }
  return score;
}

bool _canOffloadJsonToIsolate() {
  if (kIsWeb) return false;
  final binding = WidgetsBinding.instance;
  if (binding is! WidgetsFlutterBinding) return false;
  // Never spawn out-of-band isolates under `TestWidgetsFlutterBinding` / `AutomatedTestWidgetsFlutterBinding`.
  return !binding.runtimeType.toString().contains('Test');
}

Future<Object?> _decodeJsonOffUiIfLarge(String raw) async {
  // Offload multi-tens-of-KB JSON cache parsing (e.g. multi-MB offline_history_v1.json)
  // onto a background isolate on real native runtimes so Flutter Frame 0/1 stays locked at 120fps!
  if (raw.length > 32 * 1024 && _canOffloadJsonToIsolate()) {
    return compute(_decodeJsonTopLevel, raw);
  }
  return jsonDecode(raw);
}

Future<String> _encodeJsonOffUiIfLarge(Map<String, dynamic> value) async {
  // Offload large offline history & startup snapshot serialization off the UI isolate
  // so post-turn persistence never drops 120Hz scroll/animation frames.
  if (_estimateNestedComplexity(value) >= 24 && _canOffloadJsonToIsolate()) {
    return compute(_encodeJsonTopLevel, value);
  }
  return jsonEncode(value);
}

/// Persistent local store backed by `SharedPreferences` for tiny cold-start prefs/hosts
/// and dedicated Android file storage (`filesDir/gb_cache/*.json`) for large caches
/// (offline history & startup UI snapshot) so `FlutterSharedPreferences.xml` stays < 3 KB!
/// All calls are guarded so headless widget tests without platform channels never throw.
class GrassBagStorage {
  GrassBagStorage._();
  static final GrassBagStorage instance = GrassBagStorage._();

  static const _kPrefsKey = 'grassbag_app_prefs_v2';
  static const _kHostsKey = 'grassbag_saved_hosts_v2';
  static const _kDomainKey = 'grassbag_domain_cache_v2';
  static const _kHostContextsKey = 'grassbag_host_contexts_v1';
  static const _kWebSecretsKey = 'grassbag_web_secrets_v1';
  static const _kOfflineHistoryKey = 'grassbag_offline_history_v1';
  static const _kStartupSnapshotKey = 'grassbag_startup_snapshot_v1';
  static const _kPendingOutboxKey = 'grassbag_pending_outbox_v1';
  static const _kMiniAppsKey = 'grassbag_mini_apps_v1';
  static const _kMiniAppStatesKey = 'grassbag_mini_app_states_v1';
  static const _kMiniAppPermissionsKey = 'grassbag_mini_app_perms_v1';
  static const _kMiniAppKvKey = 'grassbag_mini_app_kv_v1';

  static const _kOfflineHistoryFile = 'offline_history_v1.json';
  static const _kStartupSnapshotFile = 'startup_snapshot_v1.json';

  SharedPreferences? _cachedPrefs;
  int _resetEpoch = 0;

  Future<SharedPreferences?> _prefs() async {
    if (_cachedPrefs != null) return _cachedPrefs;
    try {
      return _cachedPrefs = await SharedPreferences.getInstance();
    } catch (_) {
      return null;
    }
  }

  Future<Map<String, dynamic>?> loadPrefs() async {
    final p = await _prefs();
    final raw = p?.getString(_kPrefsKey);
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      return decoded is Map<String, dynamic> ? decoded : null;
    } catch (_) {
      return null;
    }
  }

  Future<void> savePrefs(Map<String, dynamic> data) async {
    final p = await _prefs();
    if (p == null) return;
    try {
      await p.setString(_kPrefsKey, jsonEncode(data));
    } catch (_) {}
  }

  Future<List<Map<String, dynamic>>?> loadSavedHosts() async {
    final p = await _prefs();
    final raw = p?.getString(_kHostsKey);
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return decoded
            .whereType<Map>()
            .map((m) => Map<String, dynamic>.from(m))
            .toList(growable: false);
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  Future<void> saveHosts(List<Map<String, dynamic>> hosts) async {
    final p = await _prefs();
    if (p == null) return;
    try {
      await p.setString(_kHostsKey, jsonEncode(hosts));
    } catch (_) {}
  }

  Future<Map<String, dynamic>?> loadDomainCache() async {
    final p = await _prefs();
    final raw = p?.getString(_kDomainKey);
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      return decoded is Map<String, dynamic> ? decoded : null;
    } catch (_) {
      return null;
    }
  }

  Future<void> saveDomainCache(Map<String, dynamic> cache) async {
    final p = await _prefs();
    if (p == null) return;
    try {
      await p.setString(_kDomainKey, jsonEncode(cache));
    } catch (_) {}
  }

  Future<void>? _contextsTail;
  // The legacy plugin mutates its in-memory cache *before* setString returns.
  // On a rejected write, a getString cache hit must not become an acknowledgement.
  ({SharedPreferences owner, String? previous})? _rejectedContexts;

  Future<Map<String, Map<String, dynamic>>> loadHostContexts() async =>
      await tryLoadHostContexts() ?? const {};

  /// Null means unavailable, not an empty store. Don't replace other hosts'
  /// drafts with a partial snapshot when early hydration cannot read them.
  Future<Map<String, Map<String, dynamic>>?> tryLoadHostContexts() async {
    final p = await _prefs();
    if (p == null) return null;
    // A newer flush may have joined the queue during hydration. Do not read
    // the plugin's optimistic cache while any write is still unacknowledged.
    while (true) {
      final pending = _contextsTail;
      if (pending == null) break;
      await pending;
    }
    try {
      final raw = _confirmedContexts(p);
      if (raw == null || raw.isEmpty) return const {};
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final out = <String, Map<String, dynamic>>{};
      for (final entry in decoded.entries) {
        if (entry.value is! Map) return null;
        out[entry.key.toString()] = Map<String, dynamic>.from(entry.value as Map);
      }
      return out;
    } catch (_) {
      return null;
    }
  }

  String? _confirmedContexts(SharedPreferences prefs) {
    final rejected = _rejectedContexts;
    if (rejected != null && identical(rejected.owner, prefs)) return rejected.previous;
    return prefs.getString(_kHostContextsKey);
  }

  /// Freeze the snapshot before waiting. Lifecycle flushes and debounced saves
  /// share one ordered writer; a slow old write cannot land after a newer one.
  Future<bool> saveHostContexts(Map<String, Map<String, dynamic>> contexts) {
    final String encoded;
    try {
      encoded = jsonEncode(contexts);
    } catch (_) {
      return Future.value(false);
    }
    final epoch = _resetEpoch;
    final pending = _contextsTail;
    Future<bool> write() async {
      if (pending != null) await pending;
      final p = await _prefs();
      if (p == null || epoch != _resetEpoch) return false;
      final String? previous;
      try {
        previous = _confirmedContexts(p);
      } catch (_) {
        return false;
      }
      var saved = false;
      try {
        saved = await p.setString(_kHostContextsKey, encoded);
      } catch (_) {
        // Platform errors can contain request data. Never log or display them.
      }
      if (epoch != _resetEpoch) return false;
      _rejectedContexts = saved ? null : (owner: p, previous: previous);
      return saved;
    }

    final result = write();
    late final Future<void> tail;
    tail = result.then((_) {
      if (identical(_contextsTail, tail)) _contextsTail = null;
    });
    _contextsTail = tail;
    return result;
  }

  Future<Map<String, String>> _loadWebSecretsMap() async {
    final p = await _prefs();
    final raw = p?.getString(_kWebSecretsKey);
    if (raw == null || raw.isEmpty) return <String, String>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return <String, String>{};
      final out = <String, String>{};
      for (final entry in decoded.entries) {
        final v = entry.value?.toString();
        if (v != null && v.isNotEmpty) {
          out[entry.key.toString()] = v;
        }
      }
      return out;
    } catch (_) {
      return <String, String>{};
    }
  }

  static Future<void> _webSecretLock = Future<void>.value();
  static Zone? _webSecretLockZone;

  static Future<T> _serializeWebSecretOp<T>(Future<T> Function() op) {
    if (!identical(_webSecretLockZone, Zone.current)) {
      _webSecretLockZone = Zone.current;
      _webSecretLock = Future<void>.value();
    }
    final completer = Completer<T>();
    _webSecretLock = _webSecretLock.then((_) async {
      try {
        completer.complete(await op());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  Future<String?> loadWebSecret(String key) async {
    if (identical(_webSecretLockZone, Zone.current)) {
      await _webSecretLock;
    }
    final map = await _loadWebSecretsMap();
    return map[key];
  }

  Future<Map<String, String?>> loadWebSecretsBatch(List<String> keys) async {
    if (keys.isEmpty) return const {};
    if (identical(_webSecretLockZone, Zone.current)) {
      await _webSecretLock;
    }
    final map = await _loadWebSecretsMap();
    return <String, String?>{for (final k in keys) k: map[k]};
  }

  Future<void> saveWebSecret(String key, String value) {
    return _serializeWebSecretOp(() async {
      final p = await _prefs();
      if (p == null) return;
      try {
        final map = await _loadWebSecretsMap();
        map[key] = value;
        await p.setString(_kWebSecretsKey, jsonEncode(map));
      } catch (_) {}
    });
  }

  Future<void> deleteWebSecret(String key) {
    return _serializeWebSecretOp(() async {
      final p = await _prefs();
      if (p == null) return;
      try {
        final map = await _loadWebSecretsMap();
        if (map.remove(key) != null) {
          if (map.isEmpty) {
            await p.remove(_kWebSecretsKey);
          } else {
            await p.setString(_kWebSecretsKey, jsonEncode(map));
          }
        }
      } catch (_) {}
    });
  }

  static Future<void> _offlineHistoryLock = Future<void>.value();
  static Zone? _offlineLockZone;
  static int _activeOfflineOps = 0;
  static Future<void> _startupSnapshotLock = Future<void>.value();
  static Zone? _startupLockZone;
  static int _activeStartupOps = 0;

  static Future<T> _serializeOfflineHistoryWrite<T>(Future<T> Function() op) {
    if (!identical(_offlineLockZone, Zone.current)) {
      _offlineLockZone = Zone.current;
      _offlineHistoryLock = Future<void>.value();
      _activeOfflineOps = 0;
    }
    _activeOfflineOps++;
    final completer = Completer<T>();
    _offlineHistoryLock = _offlineHistoryLock.then((_) async {
      try {
        completer.complete(await op());
      } catch (e, st) {
        completer.completeError(e, st);
      } finally {
        if (_activeOfflineOps > 0) _activeOfflineOps--;
      }
    });
    return completer.future;
  }

  static Future<T> _serializeStartupSnapshotWrite<T>(Future<T> Function() op) {
    if (!identical(_startupLockZone, Zone.current)) {
      _startupLockZone = Zone.current;
      _startupSnapshotLock = Future<void>.value();
      _activeStartupOps = 0;
    }
    _activeStartupOps++;
    final completer = Completer<T>();
    _startupSnapshotLock = _startupSnapshotLock.then((_) async {
      try {
        completer.complete(await op());
      } catch (e, st) {
        completer.completeError(e, st);
      } finally {
        if (_activeStartupOps > 0) _activeStartupOps--;
      }
    });
    return completer.future;
  }

  Future<Map<String, dynamic>> loadOfflineHistory() async {
    if (_activeOfflineOps > 0 && identical(_offlineLockZone, Zone.current)) {
      await _offlineHistoryLock;
    }
    final native = GrassBagNativeBridge.instance;
    if (native.hasNativeChannel) {
      final fileRaw = await native.readCacheJson(_kOfflineHistoryFile);
      if (fileRaw != null && fileRaw.isNotEmpty) {
        try {
          final decoded = await _decodeJsonOffUiIfLarge(fileRaw);
          if (decoded is Map<String, dynamic>) return decoded;
        } catch (_) {}
      }
      // One-time transparent migration out of `FlutterSharedPreferences.xml` so future cold starts
      // never XML-parse megabytes of cached turns before Frame 0!
      final p = await _prefs();
      final legacyRaw = p?.getString(_kOfflineHistoryKey);
      if (p != null && p.containsKey(_kDomainKey)) {
        unawaited(p.remove(_kDomainKey));
      }
      if (legacyRaw == null || legacyRaw.isEmpty) return <String, dynamic>{};
      try {
        final decoded = await _decodeJsonOffUiIfLarge(legacyRaw);
        if (decoded is Map<String, dynamic>) {
          final myEpoch = _resetEpoch;
          unawaited(
            _serializeOfflineHistoryWrite(() async {
              if (myEpoch != _resetEpoch) return;
              final existing = await native.readCacheJson(_kOfflineHistoryFile);
              if (existing != null && existing.isNotEmpty) {
                await p?.remove(_kOfflineHistoryKey);
                return;
              }
              final moved = await native.writeCacheJson(_kOfflineHistoryFile, legacyRaw);
              if (moved && myEpoch == _resetEpoch) {
                await p?.remove(_kOfflineHistoryKey);
              }
            }),
          );
          return decoded;
        }
      } catch (_) {}
      return <String, dynamic>{};
    }
    final p = await _prefs();
    final raw = p?.getString(_kOfflineHistoryKey);
    if (raw == null || raw.isEmpty) return <String, dynamic>{};
    try {
      final decoded = await _decodeJsonOffUiIfLarge(raw);
      return decoded is Map<String, dynamic> ? decoded : <String, dynamic>{};
    } catch (_) {
      return <String, dynamic>{};
    }
  }

  Future<void> saveOfflineHistory(Map<String, dynamic> history) {
    final myEpoch = _resetEpoch;
    final snapshotCopy = _deepCopyJsonMap(history);
    return _serializeOfflineHistoryWrite(() async {
      if (myEpoch != _resetEpoch) return;
      final encoded = await _encodeJsonOffUiIfLarge(snapshotCopy);
      if (myEpoch != _resetEpoch) return;
      final native = GrassBagNativeBridge.instance;
      if (native.hasNativeChannel) {
        final ok = await native.writeCacheJson(_kOfflineHistoryFile, encoded);
        if (ok) {
          final p = await _prefs();
          if (myEpoch == _resetEpoch && p != null && p.containsKey(_kOfflineHistoryKey)) {
            await p.remove(_kOfflineHistoryKey);
          }
          return;
        }
        if (native.isPluginVerified) {
          debugPrint(
            '[GrassBagStorage] native writeCacheJson($_kOfflineHistoryFile) failed; skipping SharedPreferences fallback',
          );
          return;
        }
      }
      final p = await _prefs();
      if (p == null || myEpoch != _resetEpoch) return;
      try {
        await p.setString(_kOfflineHistoryKey, encoded);
      } catch (_) {}
    });
  }

  Future<Map<String, dynamic>> loadStartupSnapshot() async {
    if (_activeStartupOps > 0 && identical(_startupLockZone, Zone.current)) {
      await _startupSnapshotLock;
    }
    final native = GrassBagNativeBridge.instance;
    if (native.hasNativeChannel) {
      final raw = await native.readCacheJson(_kStartupSnapshotFile);
      if (raw != null && raw.isNotEmpty) {
        try {
          final decoded = await _decodeJsonOffUiIfLarge(raw);
          if (decoded is Map<String, dynamic>) {
            // Scrub any legacy SharedPreferences copy so `FlutterSharedPreferences.xml` stays tiny!
            unawaited(() async {
              final p = await _prefs();
              if (p != null && p.containsKey(_kStartupSnapshotKey)) {
                await p.remove(_kStartupSnapshotKey);
              }
            }());
            return decoded;
          }
        } catch (_) {}
      }
    }
    final p = await _prefs();
    final raw = p?.getString(_kStartupSnapshotKey);
    if (raw == null || raw.isEmpty) return <String, dynamic>{};
    try {
      final decoded = await _decodeJsonOffUiIfLarge(raw);
      if (decoded is Map<String, dynamic>) {
        if (native.hasNativeChannel) {
          final myEpoch = _resetEpoch;
          unawaited(
            _serializeStartupSnapshotWrite(() async {
              if (myEpoch != _resetEpoch) return;
              final existing = await native.readCacheJson(_kStartupSnapshotFile);
              if (existing != null && existing.isNotEmpty) {
                await p?.remove(_kStartupSnapshotKey);
                return;
              }
              final moved = await native.writeCacheJson(_kStartupSnapshotFile, raw);
              if (moved && myEpoch == _resetEpoch) {
                await p?.remove(_kStartupSnapshotKey);
              }
            }),
          );
        }
        return decoded;
      }
      return <String, dynamic>{};
    } catch (_) {
      return <String, dynamic>{};
    }
  }

  Future<void> saveStartupSnapshot(Map<String, dynamic> snapshot) {
    final myEpoch = _resetEpoch;
    final snapshotCopy = _deepCopyJsonMap(snapshot);
    return _serializeStartupSnapshotWrite(() async {
      if (myEpoch != _resetEpoch) return;
      final encoded = await _encodeJsonOffUiIfLarge(snapshotCopy);
      if (myEpoch != _resetEpoch) return;
      final native = GrassBagNativeBridge.instance;
      if (native.hasNativeChannel) {
        final ok = await native.writeCacheJson(_kStartupSnapshotFile, encoded);
        if (ok) {
          final p = await _prefs();
          if (myEpoch == _resetEpoch && p != null && p.containsKey(_kStartupSnapshotKey)) {
            await p.remove(_kStartupSnapshotKey);
          }
          return;
        }
        if (native.isPluginVerified) {
          debugPrint(
            '[GrassBagStorage] native writeCacheJson($_kStartupSnapshotFile) failed; skipping SharedPreferences fallback',
          );
          return;
        }
      }
      final p = await _prefs();
      if (p == null || myEpoch != _resetEpoch) return;
      try {
        await p.setString(_kStartupSnapshotKey, encoded);
      } catch (_) {}
    });
  }

  Future<void>? _outboxTail;

  Future<List<Map<String, dynamic>>> loadPendingOutbox() async {
    final pending = _outboxTail;
    if (pending != null) await pending;
    final p = await _prefs();
    final raw = p?.getString(_kPendingOutboxKey);
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return decoded.whereType<Map<String, dynamic>>().toList(growable: false);
      }
      return const [];
    } catch (_) {
      return const [];
    }
  }

  /// A late 'sending' write must never resurrect an acknowledged message.
  /// Serialize complete snapshots including removal, and surface failed writes.
  Future<bool> savePendingOutbox(List<Map<String, dynamic>> entries) {
    final epoch = _resetEpoch;
    final pending = _outboxTail;
    Future<bool> write() async {
      try {
        if (pending != null) await pending;
        final p = await _prefs();
        if (p == null || epoch != _resetEpoch) return false;
        return entries.isEmpty
            ? await p.remove(_kPendingOutboxKey)
            : await p.setString(_kPendingOutboxKey, jsonEncode(entries));
      } catch (_) {
        return false;
      }
    }
    final result = write();
    late final Future<void> tail;
    tail = result.then((_) {
      if (identical(_outboxTail, tail)) _outboxTail = null;
    });
    _outboxTail = tail;
    return result;
  }

  Future<List<Map<String, dynamic>>> loadCustomMiniApps() async {
    final p = await _prefs();
    final raw = p?.getString(_kMiniAppsKey);
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return decoded
            .whereType<Map>()
            .map((m) => Map<String, dynamic>.from(m))
            .toList(growable: false);
      }
      return const [];
    } catch (_) {
      return const [];
    }
  }

  Future<void> saveCustomMiniApps(List<Map<String, dynamic>> apps) async {
    final p = await _prefs();
    if (p == null) throw StateError('无法打开项目存储');
    final ok = apps.isEmpty
        ? await p.remove(_kMiniAppsKey)
        : await p.setString(_kMiniAppsKey, jsonEncode(apps));
    if (!ok) throw StateError('项目保存失败，请检查可用空间');
  }

  // All declarative apps share one preferences key. Serialize the complete
  // read-modify-write sequence, not just each native setString call. Legacy
  // SharedPreferences updates its process cache even on false or exception.
  Future<void>? _formTail;
  ({SharedPreferences owner, String? previous})? _rejectedForms;

  String? _confirmedForms(SharedPreferences prefs) {
    final rejected = _rejectedForms;
    return rejected != null && identical(rejected.owner, prefs)
        ? rejected.previous
        : prefs.getString(_kMiniAppStatesKey);
  }

  Future<Map<String, dynamic>?> loadMiniAppState(String appId) async {
    if (appId.trim().isEmpty) return null;
    final prefs = await _prefs();
    if (prefs == null) return null;
    while (_formTail != null) {
      await _formTail;
    }
    try {
      final raw = _confirmedForms(prefs);
      if (raw == null || raw.isEmpty) return null;
      final decoded = jsonDecode(raw);
      if (decoded is Map && decoded[appId] is Map) {
        return Map<String, dynamic>.from(decoded[appId] as Map);
      }
    } catch (_) {}
    return null;
  }

  /// Writes exactly one project snapshot. A null value means an explicit
  /// clear, not a fallback for invalid input. Recheck ownership after waiting
  /// for any older writers, before touching the shared key.
  Future<MiniAppStateWrite> commitMiniAppState(
    String appId,
    Map<String, dynamic>? snapshot, {
    bool Function()? stillCurrent,
    String? Function()? expectedJson,
  }) {
    if (appId.trim().isEmpty) return Future.value(MiniAppStateWrite.failed);
    final epoch = _resetEpoch;
    final previousWrite = _formTail;
    final String? frozen;
    try {
      frozen = snapshot == null ? null : jsonEncode(snapshot);
    } catch (_) {
      return Future.value(MiniAppStateWrite.failed);
    }

    Future<MiniAppStateWrite> write() async {
      if (previousWrite != null) await previousWrite;
      final prefs = await _prefs();
      if (prefs == null) return MiniAppStateWrite.failed;
      final String? before;
      final String encoded;
      try {
        if (epoch != _resetEpoch || stillCurrent?.call() == false) return MiniAppStateWrite.retired;
        before = _confirmedForms(prefs);
        final all = before == null || before.isEmpty
            ? <String, dynamic>{} : jsonDecode(before) as Map<String, dynamic>;
        final expected = expectedJson?.call();
        if (expected != null && jsonEncode(all[appId]) != expected) return MiniAppStateWrite.conflict;
        if (frozen == null) {
          if (!all.containsKey(appId)) return MiniAppStateWrite.saved;
          all.remove(appId);
        } else {
          all[appId] = jsonDecode(frozen);
        }
        encoded = jsonEncode(all);
      } catch (_) {
        return MiniAppStateWrite.failed;
      }
      var saved = false;
      try {
        saved = await prefs.setString(_kMiniAppStatesKey, encoded);
      } catch (_) {}
      if (epoch != _resetEpoch) return MiniAppStateWrite.retired;
      _rejectedForms = saved ? null : (owner: prefs, previous: before);
      return saved ? MiniAppStateWrite.saved : MiniAppStateWrite.failed;
    }

    final result = write();
    late final Future<void> tail;
    tail = result.then((_) {
      if (identical(_formTail, tail)) _formTail = null;
    });
    _formTail = tail;
    return result;
  }

  Future<void> saveMiniAppState(String appId, Map<String, dynamic> state) async {
    await commitMiniAppState(appId, state);
  }

  Future<void> clearMiniAppState(String appId) async {
    await commitMiniAppState(appId, null);
  }

  Future<void>? _permsTail;
  ({SharedPreferences owner, String? previous})? _rejectedPerms;

  String? _confirmedPerms(SharedPreferences prefs) {
    final rejected = _rejectedPerms;
    return rejected != null && identical(rejected.owner, prefs)
        ? rejected.previous
        : prefs.getString(_kMiniAppPermissionsKey);
  }

  Future<Map<String, String>> loadMiniAppPermissions(String appId) async {
    if (appId.trim().isEmpty) return const {};
    final p = await _prefs();
    if (p == null) return const {};
    while (_permsTail != null) {
      await _permsTail;
    }
    final raw = _confirmedPerms(p);
    if (raw == null || raw.isEmpty) return const {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map && decoded[appId] is Map) {
        return (decoded[appId] as Map).map(
          (k, v) => MapEntry(k.toString(), v?.toString() ?? 'ask'),
        );
      }
      return const {};
    } catch (_) {
      return const {};
    }
  }

  Future<Map<String, Map<String, String>>> loadAllMiniAppPermissions() async {
    final p = await _prefs();
    if (p == null) return const {};
    while (_permsTail != null) {
      await _permsTail;
    }
    final raw = _confirmedPerms(p);
    if (raw == null || raw.isEmpty) return const {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return const {};
      final out = <String, Map<String, String>>{};
      for (final entry in decoded.entries) {
        if (entry.value is Map) {
          out[entry.key.toString()] = (entry.value as Map).map(
            (k, v) => MapEntry(k.toString(), v?.toString() ?? 'ask'),
          );
        }
      }
      return out;
    } catch (_) {
      return const {};
    }
  }

  Future<void> saveMiniAppPermissions(
    String appId,
    Map<String, String> grants,
  ) {
    if (appId.trim().isEmpty) return Future<void>.value();
    final epoch = _resetEpoch;
    final prior = _permsTail;
    final snapshot = Map<String, String>.from(grants);

    Future<void> write() async {
      if (prior != null) await prior;
      final p = await _prefs();
      if (p == null || epoch != _resetEpoch) return;
      final String? previous;
      final String encoded;
      try {
        previous = _confirmedPerms(p);
        final existing = <String, dynamic>{};
        if (previous != null && previous.isNotEmpty) {
          final decoded = jsonDecode(previous);
          if (decoded is Map) {
            existing.addAll(Map<String, dynamic>.from(decoded));
          }
        }
        if (snapshot.isEmpty) {
          existing.remove(appId);
        } else {
          existing[appId] = snapshot;
        }
        encoded = jsonEncode(existing);
      } catch (_) {
        return;
      }
      var saved = false;
      try {
        saved = await p.setString(_kMiniAppPermissionsKey, encoded);
      } catch (_) {}
      if (epoch != _resetEpoch) return;
      _rejectedPerms = saved ? null : (owner: p, previous: previous);
    }

    final result = write();
    late final Future<void> tail;
    tail = result.then((_) {
      if (identical(_permsTail, tail)) _permsTail = null;
    });
    _permsTail = tail;
    return result;
  }

  Future<void> clearMiniAppPermissions(String appId) async {
    await saveMiniAppPermissions(appId, const {});
  }

  Future<void>? _kvTail;
  ({SharedPreferences owner, String? previous})? _rejectedKv;

  // The legacy plugin updates its cache before native acknowledgement. A
  // rejected progress write must never reach the launcher or a second app's save.
  String? _confirmedKv(SharedPreferences prefs) {
    final rejected = _rejectedKv;
    return rejected != null && identical(rejected.owner, prefs)
        ? rejected.previous
        : prefs.getString(_kMiniAppKvKey);
  }

  Future<Map<String, dynamic>> loadMiniAppKv(String appId) async {
    if (appId.trim().isEmpty) return {};
    final p = await _prefs();
    if (p == null) return {};
    while (_kvTail != null) {
      await _kvTail;
    }
    try {
      final raw = _confirmedKv(p);
      if (raw == null || raw.isEmpty) return {};
      final decoded = jsonDecode(raw);
      if (decoded is Map && decoded[appId] is Map) {
        return Map<String, dynamic>.from(decoded[appId] as Map);
      }
    } catch (_) {}
    return {};
  }

  Future<void> saveMiniAppKv(String appId, Map<String, dynamic> kv) async {
    await saveMiniAppKvConfirmed(appId, kv);
  }

  Future<bool> saveMiniAppKvConfirmed(String appId, Map<String, dynamic> kv) {
    if (appId.trim().isEmpty) return Future.value(false);
    final epoch = _resetEpoch;
    final prior = _kvTail;
    // Callers supply a copy of their top-level map. Freeze nested values too
    // when this save must wait for an older write to the shared storage key.
    final String? queued;
    try {
      queued = prior == null || kv.isEmpty ? null : jsonEncode(kv);
    } catch (_) {
      return Future.value(false);
    }
    Future<bool> write() async {
      if (prior != null) await prior;
      final p = await _prefs();
      if (p == null || epoch != _resetEpoch) return false;
      final String? previous;
      final String encoded;
      try {
        previous = _confirmedKv(p);
        final existing = previous == null || previous.isEmpty
            ? <String, dynamic>{} : jsonDecode(previous) as Map<String, dynamic>;
        if (queued != null) {
          existing[appId] = jsonDecode(queued);
        } else if (kv.isEmpty) {
          existing.remove(appId);
        } else {
          existing[appId] = kv;
        }
        encoded = jsonEncode(existing);
      } catch (_) {
        return false;
      }
      var saved = false;
      try {
        saved = await p.setString(_kMiniAppKvKey, encoded);
      } catch (_) {}
      if (epoch != _resetEpoch) return false;
      _rejectedKv = saved ? null : (owner: p, previous: previous);
      return saved;
    }

    final result = write();
    late final Future<void> tail;
    tail = result.then((_) {
      if (identical(_kvTail, tail)) _kvTail = null;
    });
    _kvTail = tail;
    return result;
  }

  Future<void> clearMiniAppKv(String appId) async {
    await saveMiniAppKv(appId, const {});
  }

  void resetCacheForTest() {
    _resetEpoch++;
    _contextsTail = null;
    _rejectedContexts = null;
    _formTail = null;
    _rejectedForms = null;
    _permsTail = null;
    _rejectedPerms = null;
    _kvTail = null;
    _rejectedKv = null;
    _outboxTail = null;
    _cachedPrefs = null;
    _webSecretLock = Future<void>.value();
    _webSecretLockZone = null;
    _offlineHistoryLock = Future<void>.value();
    _offlineLockZone = null;
    _activeOfflineOps = 0;
    _startupSnapshotLock = Future<void>.value();
    _startupLockZone = null;
    _activeStartupOps = 0;
  }
}
