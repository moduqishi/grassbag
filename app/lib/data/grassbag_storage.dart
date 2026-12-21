import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../services/native_bridge.dart';

enum MiniAppStateWrite { saved, failed, retired, conflict }

/// Lightweight user-customizable terminal command snippet persisted in
/// `GrassBagStorage` under `grassbag_terminal_snippets_v1`.
class TerminalCommandSnippet {
  const TerminalCommandSnippet({
    required this.id,
    required this.label,
    required this.command,
    this.autoSubmit = true,
  });

  final String id;
  final String label;
  final String command;
  final bool autoSubmit;

  String get displayLabel => label.trim().isNotEmpty ? label.trim() : command.trim();

  TerminalCommandSnippet copyWith({
    String? id,
    String? label,
    String? command,
    bool? autoSubmit,
  }) {
    return TerminalCommandSnippet(
      id: id ?? this.id,
      label: label ?? this.label,
      command: command ?? this.command,
      autoSubmit: autoSubmit ?? this.autoSubmit,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'label': label,
        'command': command,
        'autoSubmit': autoSubmit,
      };

  static TerminalCommandSnippet? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final cmd = raw['command']?.toString().trim() ?? '';
    if (cmd.isEmpty) return null;
    final rawId = raw['id']?.toString().trim() ?? '';
    final rawLabel = raw['label']?.toString().trim() ?? '';
    final autoSubmit = raw['autoSubmit'] is bool ? raw['autoSubmit'] as bool : true;
    return TerminalCommandSnippet(
      id: rawId.isNotEmpty ? rawId : 'snip_${cmd.hashCode.abs()}',
      label: rawLabel,
      command: cmd,
      autoSubmit: autoSubmit,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is TerminalCommandSnippet &&
        other.id == id &&
        other.label == label &&
        other.command == command &&
        other.autoSubmit == autoSubmit;
  }

  @override
  int get hashCode => Object.hash(id, label, command, autoSubmit);
}

const List<TerminalCommandSnippet> kDefaultTerminalCommandSnippets = <TerminalCommandSnippet>[
  TerminalCommandSnippet(
    id: 'builtin_git_status',
    label: 'git status',
    command: 'git status',
  ),
  TerminalCommandSnippet(
    id: 'builtin_git_diff_stat',
    label: 'git diff --stat',
    command: 'git diff --stat',
  ),
  TerminalCommandSnippet(
    id: 'builtin_git_log',
    label: 'git log -n 10',
    command: 'git log -n 10 --oneline',
  ),
  TerminalCommandSnippet(
    id: 'builtin_ls_la',
    label: 'ls -la',
    command: 'ls -la',
  ),
  TerminalCommandSnippet(
    id: 'builtin_clear',
    label: 'clear',
    command: 'clear',
  ),
];

enum _NativeJsonWriteOutcome { saved, failed, unimplemented }

const MethodChannel _kNativeStorageChannel = MethodChannel('dev.grassbag/native');

const int kLargeJsonIsolateThresholdBytes = 32 * 1024;
const int kWebCacheMaxBytes = 384 * 1024;

Object? _decodeJsonTopLevel(String raw) => jsonDecode(raw);

String _encodeJsonTopLevel(Object? value) => jsonEncode(value);

Object? _cloneJsonForIsolate(Object? value) {
  if (value == null || value is String || value is num || value is bool) {
    return value;
  }
  if (value is List) {
    final len = value.length;
    if (len == 0) return const <dynamic>[];
    final out = List<dynamic>.filled(len, null);
    for (var i = 0; i < len; i++) {
      final item = value[i];
      out[i] = (item == null || item is String || item is num || item is bool)
          ? item
          : _cloneJsonForIsolate(item);
    }
    return out;
  }
  if (value is Map) {
    if (value.isEmpty) return const <String, dynamic>{};
    final out = <String, dynamic>{};
    value.forEach((k, v) {
      out[k is String ? k : k.toString()] =
          (v == null || v is String || v is num || v is bool)
              ? v
              : _cloneJsonForIsolate(v);
    });
    return out;
  }
  if (value is Set) {
    if (value.isEmpty) return const <dynamic>[];
    return <dynamic>[
      for (final item in value) _cloneJsonForIsolate(item),
    ];
  }
  return value;
}

Map<String, dynamic> _cloneJsonMapForIsolate(Map<String, dynamic> source) {
  if (source.isEmpty) return <String, dynamic>{};
  final copy = <String, dynamic>{};
  source.forEach((k, v) {
    copy[k] = (v == null || v is String || v is num || v is bool)
        ? v
        : _cloneJsonForIsolate(v);
  });
  return copy;
}

Object? _deepCopyMutableJsonValue(Object? value) {
  if (value == null || value is num || value is bool || value is String) {
    return value;
  }
  if (value is Map) {
    final copy = <String, dynamic>{};
    for (final entry in value.entries) {
      copy[entry.key.toString()] = _deepCopyMutableJsonValue(entry.value);
    }
    return copy;
  }
  if (value is List) {
    return <dynamic>[
      for (final item in value) _deepCopyMutableJsonValue(item),
    ];
  }
  if (value is Set) {
    return <dynamic>[
      for (final item in value) _deepCopyMutableJsonValue(item),
    ];
  }
  return value;
}

Map<String, dynamic> _deepCopyMutableJsonMap(Map<String, dynamic> source) {
  final copy = <String, dynamic>{};
  for (final entry in source.entries) {
    copy[entry.key] = _deepCopyMutableJsonValue(entry.value);
  }
  return copy;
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

int _estimateJsonSerializedSize(Object? value, {int stopAt = kLargeJsonIsolateThresholdBytes + 1}) {
  var total = 0;
  void walk(Object? node) {
    if (total >= stopAt) return;
    if (node == null) {
      total += 4;
      return;
    }
    if (node is String) {
      total += node.length + 2;
      return;
    }
    if (node is num) {
      total += 8;
      return;
    }
    if (node is bool) {
      total += 5;
      return;
    }
    if (node is Map) {
      total += 2;
      for (final entry in node.entries) {
        total += entry.key.toString().length + 4;
        walk(entry.value);
        if (total >= stopAt) return;
      }
      return;
    }
    if (node is Iterable) {
      total += 2;
      for (final item in node) {
        total += 1;
        walk(item);
        if (total >= stopAt) return;
      }
      return;
    }
    total += 8;
  }

  walk(value);
  return total;
}

bool _isLiveNativeBinding() {
  if (kIsWeb) return false;
  try {
    final binding = WidgetsBinding.instance;
    if (binding is! WidgetsFlutterBinding) return false;
    // Never treat `TestWidgetsFlutterBinding` / `AutomatedTestWidgetsFlutterBinding` as live native.
    return !binding.runtimeType.toString().contains('Test');
  } catch (_) {
    return false;
  }
}

bool _canOffloadJsonToIsolate() => _isLiveNativeBinding();

Future<Object?> _decodeJsonOffUiIfLarge(String raw) async {
  // Offload >32 KiB JSON cache parsing (e.g. multi-MB offline_history_v1.json or large mini-apps)
  // onto a background isolate on real native runtimes so Flutter Frame 0/1 stays locked at 120fps!
  if (raw.length > kLargeJsonIsolateThresholdBytes && _canOffloadJsonToIsolate()) {
    return compute(_decodeJsonTopLevel, raw);
  }
  return jsonDecode(raw);
}

Future<String> _encodeJsonOffUiIfLarge(Map<String, dynamic> value) async {
  // Offload large offline history & startup snapshot serialization off the UI isolate
  // so post-turn persistence never drops 120Hz scroll/animation frames.
  if (_canOffloadJsonToIsolate() &&
      (_estimateNestedComplexity(value) >= 24 ||
          _estimateJsonSerializedSize(value) > kLargeJsonIsolateThresholdBytes)) {
    return compute(_encodeJsonTopLevel, value);
  }
  return jsonEncode(value);
}

Future<String> _encodeJsonValueOffUiIfLarge(Object? value) async {
  if (_canOffloadJsonToIsolate() &&
      _estimateJsonSerializedSize(value) > kLargeJsonIsolateThresholdBytes) {
    return compute(_encodeJsonTopLevel, value);
  }
  return jsonEncode(value);
}

/// Deterministic 64-bit hex fingerprint using two JS-safe 32-bit FNV-1a passes.
String _fingerprint64Hex(String input) {
  final bytes = utf8.encode(input);
  var h1 = 0x811c9dc5;
  var h2 = 0x9e3779b9;
  for (var i = 0; i < bytes.length; i++) {
    final b = bytes[i];
    h1 ^= b;
    h1 = (h1 * 0x01000193) & 0xffffffff;
    h2 ^= b ^ ((i * 31) & 0xff);
    h2 = (h2 * 0x01000193) & 0xffffffff;
  }
  return '${h1.toRadixString(16).padLeft(8, '0')}${h2.toRadixString(16).padLeft(8, '0')}';
}

int _timestampOf(Object? node, List<String> keys, int fallback) {
  if (node is Map) {
    for (final k in keys) {
      final v = node[k];
      if (v is num) return v.toInt();
      if (v is String) {
        final parsed = int.tryParse(v);
        if (parsed != null) return parsed;
      }
    }
  }
  return fallback;
}

int _utf8Len(String s) => utf8.encode(s).length;

void _shrinkOversizedStringsInPlace(Object? node, int maxStringChars) {
  if (node is Map) {
    final keys = node.keys.toList(growable: false);
    for (final k in keys) {
      final v = node[k];
      if (v is String && v.length > maxStringChars) {
        node[k] = v.substring(0, maxStringChars);
      } else if (v is Map || v is List) {
        _shrinkOversizedStringsInPlace(v, maxStringChars);
      }
    }
  } else if (node is List) {
    for (var i = 0; i < node.length; i++) {
      final v = node[i];
      if (v is String && v.length > maxStringChars) {
        node[i] = v.substring(0, maxStringChars);
      } else if (v is Map || v is List) {
        _shrinkOversizedStringsInPlace(v, maxStringChars);
      }
    }
  }
}

/// Safely trims `offline_history` to `<= maxBytes` UTF-8 bytes without ever
/// breaking JSON syntax, keeping the newest host(s), session(s), and turn(s).
String _trimOfflineHistoryToBudget(Map<String, dynamic> source, String initialEncoded, int maxBytes) {
  if (_utf8Len(initialEncoded) <= maxBytes) return initialEncoded;
  final copy = _deepCopyMutableJsonMap(source);

  String encodeNow() => jsonEncode(copy);
  var encoded = initialEncoded;
  if (_utf8Len(encoded) <= maxBytes) return encoded;

  // 1) Drop oldest host buckets while more than 1 host exists.
  if (copy.length > 1) {
    final hostKeys = copy.keys.toList();
    final ordered = List<String>.generate(hostKeys.length, (i) => hostKeys[i]);
    ordered.sort((a, b) {
      final ta = _timestampOf(copy[a], const ['savedAt', 'updatedAtMs', 'updatedAt'], hostKeys.indexOf(a));
      final tb = _timestampOf(copy[b], const ['savedAt', 'updatedAtMs', 'updatedAt'], hostKeys.indexOf(b));
      return ta.compareTo(tb);
    });
    for (var i = 0; i < ordered.length - 1; i++) {
      copy.remove(ordered[i]);
      encoded = encodeNow();
      if (_utf8Len(encoded) <= maxBytes) return encoded;
    }
  }

  // 2) Drop oldest sessions across remaining host(s), keeping at least the newest session.
  for (final hostVal in copy.values) {
    if (hostVal is! Map) continue;
    final sessions = hostVal['sessions'];
    if (sessions is! Map || sessions.length <= 1) continue;
    final sessKeys = sessions.keys.map((k) => k.toString()).toList();
    final ordered = List<String>.from(sessKeys);
    ordered.sort((a, b) {
      final ta = _timestampOf(sessions[a], const ['updatedAt', 'updatedAtMs', 'savedAt'], sessKeys.indexOf(a));
      final tb = _timestampOf(sessions[b], const ['updatedAt', 'updatedAtMs', 'savedAt'], sessKeys.indexOf(b));
      return ta.compareTo(tb);
    });
    for (var i = 0; i < ordered.length - 1; i++) {
      sessions.remove(ordered[i]);
      encoded = encodeNow();
      if (_utf8Len(encoded) <= maxBytes) return encoded;
    }
  }

  // 3) Drop oldest turns from remaining session(s), keeping newest turns.
  for (final hostVal in copy.values) {
    if (hostVal is! Map) continue;
    final sessions = hostVal['sessions'];
    if (sessions is! Map) continue;
    for (final sessVal in sessions.values) {
      if (sessVal is! Map) continue;
      final turns = sessVal['turns'];
      if (turns is! List || turns.length <= 1) continue;
      while (turns.length > 1 && _utf8Len(encoded) > maxBytes) {
        final drop = turns.length > 8 ? turns.length ~/ 2 : 1;
        turns.removeRange(0, drop.clamp(1, turns.length - 1));
        encoded = encodeNow();
      }
      if (_utf8Len(encoded) <= maxBytes) return encoded;
    }
  }

  // 4) Progressively shorten oversized string payloads (e.g. a single huge turn or custom blob).
  for (final cap in const <int>[64 * 1024, 16 * 1024, 4 * 1024, 1024, 256, 64]) {
    _shrinkOversizedStringsInPlace(copy, cap);
    encoded = encodeNow();
    if (_utf8Len(encoded) <= maxBytes) return encoded;
  }

  // 5) Drop oldest top-level keys if still over budget.
  while (copy.isNotEmpty && _utf8Len(encoded) > maxBytes) {
    copy.remove(copy.keys.first);
    encoded = encodeNow();
  }
  return _utf8Len(encoded) <= maxBytes ? encoded : '{}';
}

/// Safely trims `startup_snapshot` to `<= maxBytes` UTF-8 bytes without ever
/// breaking JSON syntax, keeping the newest host(s) and newest sessions.
String _trimStartupSnapshotToBudget(Map<String, dynamic> source, String initialEncoded, int maxBytes) {
  if (_utf8Len(initialEncoded) <= maxBytes) return initialEncoded;
  final copy = _deepCopyMutableJsonMap(source);

  String encodeNow() => jsonEncode(copy);
  var encoded = initialEncoded;
  if (_utf8Len(encoded) <= maxBytes) return encoded;

  // 1) Drop oldest hosts while more than 1 host exists.
  if (copy.length > 1) {
    final hostKeys = copy.keys.toList();
    final ordered = List<String>.generate(hostKeys.length, (i) => hostKeys[i]);
    ordered.sort((a, b) {
      final ta = _timestampOf(copy[a], const ['updatedAtMs', 'updatedAt', 'savedAt'], hostKeys.indexOf(a));
      final tb = _timestampOf(copy[b], const ['updatedAtMs', 'updatedAt', 'savedAt'], hostKeys.indexOf(b));
      return ta.compareTo(tb);
    });
    for (var i = 0; i < ordered.length - 1; i++) {
      copy.remove(ordered[i]);
      encoded = encodeNow();
      if (_utf8Len(encoded) <= maxBytes) return encoded;
    }
  }

  // 2) Trim non-essential large catalog lists (`modelGroups`, then oldest `sessions`, then `workspaces`).
  for (final hostVal in copy.values) {
    if (hostVal is! Map) continue;
    final groups = hostVal['modelGroups'];
    if (groups is List && groups.isNotEmpty) {
      while (groups.isNotEmpty && _utf8Len(encoded) > maxBytes) {
        groups.removeLast();
        encoded = encodeNow();
      }
      if (_utf8Len(encoded) <= maxBytes) return encoded;
    }

    final sessions = hostVal['sessions'];
    if (sessions is List && sessions.length > 1) {
      while (sessions.length > 1 && _utf8Len(encoded) > maxBytes) {
        // Prefer removing the item with the oldest timestamp (if present); otherwise drop tail.
        var oldestIdx = sessions.length - 1;
        var hasTimestamp = false;
        int? oldestTs;
        for (var i = 0; i < sessions.length; i++) {
          final item = sessions[i];
          if (item is Map && (item.containsKey('updatedAt') || item.containsKey('updatedAtMs'))) {
            hasTimestamp = true;
            final ts = _timestampOf(item, const ['updatedAt', 'updatedAtMs'], i);
            if (oldestTs == null || ts < oldestTs) {
              oldestTs = ts;
              oldestIdx = i;
            }
          }
        }
        if (hasTimestamp) {
          sessions.removeAt(oldestIdx);
        } else {
          final keep = (sessions.length / 2).ceil().clamp(1, sessions.length - 1);
          sessions.removeRange(keep, sessions.length);
        }
        encoded = encodeNow();
      }
      if (_utf8Len(encoded) <= maxBytes) return encoded;
    }

    final workspaces = hostVal['workspaces'];
    if (workspaces is List && workspaces.length > 1) {
      while (workspaces.length > 1 && _utf8Len(encoded) > maxBytes) {
        workspaces.removeLast();
        encoded = encodeNow();
      }
      if (_utf8Len(encoded) <= maxBytes) return encoded;
    }

    final presets = hostVal['presets'];
    if (presets is List && presets.length > 1) {
      final activePresetId = hostVal['activePresetId']?.toString().trim() ?? '';
      while (presets.length > 1 && _utf8Len(encoded) > maxBytes) {
        var dropIdx = presets.length - 1;
        for (var i = presets.length - 1; i >= 0; i--) {
          final item = presets[i];
          final id = item is Map ? (item['id']?.toString().trim() ?? '') : '';
          final isDef = item is Map && item['isDefault'] == true;
          if (id != activePresetId && !isDef) {
            dropIdx = i;
            break;
          }
        }
        presets.removeAt(dropIdx);
        encoded = encodeNow();
      }
      if (_utf8Len(encoded) <= maxBytes) return encoded;
    }
  }

  // 3) Progressively shorten oversized string values.
  for (final cap in const <int>[64 * 1024, 16 * 1024, 4 * 1024, 1024, 256, 64]) {
    _shrinkOversizedStringsInPlace(copy, cap);
    encoded = encodeNow();
    if (_utf8Len(encoded) <= maxBytes) return encoded;
  }

  // 4) Drop oldest top-level keys if still over budget.
  while (copy.isNotEmpty && _utf8Len(encoded) > maxBytes) {
    copy.remove(copy.keys.first);
    encoded = encodeNow();
  }
  return _utf8Len(encoded) <= maxBytes ? encoded : '{}';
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
  static const _kTerminalSnippetsKey = 'grassbag_terminal_snippets_v1';

  static const _kOfflineHistoryFile = 'offline_history_v1.json';
  static const _kStartupSnapshotFile = 'startup_snapshot_v1.json';
  static const _kMiniAppsIndexFile = 'miniapps_index_v1.json';
  static const List<String> _kQuotaEvictionOrder = <String>[
    _kOfflineHistoryKey,
    _kStartupSnapshotKey,
    _kDomainKey,
  ];

  /// Builds a deterministic, collision-resistant shard filename `miniapp_<safeId>.json`
  /// guaranteed to satisfy Android (`^[A-Za-z0-9._-]+\.json$`, <= 64 chars, no `..`),
  /// iOS, and macOS native JSON cache filename validation.
  @visibleForTesting
  static String miniAppShardFileName(String appId) {
    final hash16 = _fingerprint64Hex(appId);
    var safe = appId
        .replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_')
        .replaceAll(RegExp(r'_+'), '_')
        .replaceAll(RegExp(r'^_+|_+$'), '');
    if (safe.isEmpty) safe = 'app';
    // 'miniapp_' (8) + prefix (<=34) + '_' (1) + hash16 (16) + '.json' (5) = <=64 chars.
    if (safe.length > 34) {
      safe = safe.substring(0, 34).replaceAll(RegExp(r'_+$'), '');
      if (safe.isEmpty) safe = 'app';
    }
    return 'miniapp_${safe}_$hash16.json';
  }

  /// Whether the app is currently running on a real native Flutter binding (not Web or widget tests).
  static bool get isLiveNativeRuntime => _isLiveNativeBinding();

  /// Exposes whether a payload exceeds the 32 KiB isolate-offload threshold for tests.
  @visibleForTesting
  static bool exceedsIsolateJsonThreshold(Object? value) {
    if (value is String) return value.length > kLargeJsonIsolateThresholdBytes;
    return _estimateJsonSerializedSize(value) > kLargeJsonIsolateThresholdBytes;
  }

  SharedPreferences? _cachedPrefs;
  Future<SharedPreferences?>? _prefsInFlight;
  int _resetEpoch = 0;

  Future<SharedPreferences?> _prefs() async {
    final cached = _cachedPrefs;
    if (cached != null) return cached;
    final inFlight = _prefsInFlight;
    if (inFlight != null) return inFlight;
    final epoch = _resetEpoch;
    final future = () async {
      try {
        final instance = await SharedPreferences.getInstance();
        if (epoch == _resetEpoch) {
          _cachedPrefs = instance;
        }
        return instance;
      } catch (_) {
        return null;
      } finally {
        if (epoch == _resetEpoch) {
          _prefsInFlight = null;
        }
      }
    }();
    _prefsInFlight = future;
    return future;
  }

  /// Preloads all lightweight Frame-0 startup metadata in one parallel pass so
  /// `GrassBagController._initialState()` starts with exact theme, glass tier,
  /// active host, host contexts, and warm startup snapshot before the first frame.
  ///
  /// The optional [snapshotTimeout] guarantees a slow/corrupted disk cache never
  /// stalls Frame 0; if it times out, `_hydrateFromStorageAndNative()` completes
  /// snapshot loading asynchronously behind the splash.
  Future<({
    Map<String, dynamic>? prefs,
    List<Map<String, dynamic>>? savedHosts,
    Map<String, Map<String, dynamic>>? hostContexts,
    Map<String, dynamic>? startupSnapshot,
  })> preloadStartupBundle({
    Duration snapshotTimeout = const Duration(milliseconds: 220),
    Duration overallTimeout = const Duration(milliseconds: 360),
  }) async {
    try {
      final snapshotFuture = Future<Map<String, dynamic>>.sync(loadStartupSnapshot)
          .timeout(snapshotTimeout, onTimeout: () => const <String, dynamic>{})
          .catchError((_) => const <String, dynamic>{});
      final allFuture = Future.wait<Object?>([
        Future<Map<String, dynamic>?>.sync(loadPrefs).catchError((_) => null),
        Future<List<Map<String, dynamic>>?>.sync(loadSavedHosts).catchError((_) => null),
        Future<Map<String, Map<String, dynamic>>?>.sync(tryLoadHostContexts)
            .catchError((_) => null),
        snapshotFuture,
      ]);
      final results = await allFuture.timeout(
        overallTimeout,
        onTimeout: () => const <Object?>[null, null, null, <String, dynamic>{}],
      );
      final rawPrefs = results[0];
      final rawHosts = results[1];
      final rawContexts = results[2];
      final snap = results[3];
      return (
        prefs: rawPrefs is Map<String, dynamic> ? rawPrefs : null,
        savedHosts: rawHosts is List<Map<String, dynamic>> ? rawHosts : null,
        hostContexts: rawContexts is Map<String, Map<String, dynamic>> ? rawContexts : null,
        startupSnapshot:
            (snap is Map<String, dynamic> && snap.isNotEmpty) ? snap : null,
      );
    } catch (_) {
      return (
        prefs: null,
        savedHosts: null,
        hostContexts: null,
        startupSnapshot: null,
      );
    }
  }

  /// Writes a critical key (prefs / hosts / web secrets / mini-apps) to `SharedPreferences`.
  /// When browser `localStorage` is full (`QuotaExceededError` or `false`), progressively evicts
  /// non-critical large caches (`offline_history`, `startup_snapshot`, `domain_cache`) and retries.
  Future<bool> _setCriticalStringWithQuotaRecovery(
    SharedPreferences prefs,
    String key,
    String value,
  ) async {
    try {
      final ok = await prefs.setString(key, value);
      if (ok) return true;
    } catch (_) {
      // Fall through to cache eviction + retry.
    }
    for (final cacheKey in _kQuotaEvictionOrder) {
      if (cacheKey == key) continue;
      if (!prefs.containsKey(cacheKey)) continue;
      try {
        await prefs.remove(cacheKey);
      } catch (_) {}
      try {
        final ok = await prefs.setString(key, value);
        if (ok) return true;
      } catch (_) {
        // Continue evicting remaining non-critical caches.
      }
    }
    return false;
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
      await _setCriticalStringWithQuotaRecovery(p, _kPrefsKey, jsonEncode(data));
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
      await _setCriticalStringWithQuotaRecovery(p, _kHostsKey, jsonEncode(hosts));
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
        await _setCriticalStringWithQuotaRecovery(p, _kWebSecretsKey, jsonEncode(map));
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
            await _setCriticalStringWithQuotaRecovery(p, _kWebSecretsKey, jsonEncode(map));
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
  ({int len, String hash})? _lastPersistedOfflineHistorySig;
  ({int len, String hash})? _lastPersistedStartupSnapshotSig;
  int _debugOfflineHistoryWriteCount = 0;
  int _debugStartupSnapshotWriteCount = 0;

  @visibleForTesting
  int get debugOfflineHistoryWriteCountForTest => _debugOfflineHistoryWriteCount;

  @visibleForTesting
  int get debugStartupSnapshotWriteCountForTest => _debugStartupSnapshotWriteCount;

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
    final snapshotCopy = _cloneJsonMapForIsolate(history);
    return _serializeOfflineHistoryWrite(() async {
      if (myEpoch != _resetEpoch) return;
      final encoded = await _encodeJsonOffUiIfLarge(snapshotCopy);
      if (myEpoch != _resetEpoch) return;
      final sig = (len: encoded.length, hash: _fingerprint64Hex(encoded));
      if (_lastPersistedOfflineHistorySig == sig) return;
      final native = GrassBagNativeBridge.instance;
      if (native.hasNativeChannel) {
        final ok = await native.writeCacheJson(_kOfflineHistoryFile, encoded);
        if (ok) {
          if (myEpoch == _resetEpoch) {
            _lastPersistedOfflineHistorySig = sig;
            _debugOfflineHistoryWriteCount++;
          }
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
        final bounded = _trimOfflineHistoryToBudget(snapshotCopy, encoded, kWebCacheMaxBytes);
        final ok = await p.setString(_kOfflineHistoryKey, bounded);
        if (ok && myEpoch == _resetEpoch) {
          _lastPersistedOfflineHistorySig = sig;
          _debugOfflineHistoryWriteCount++;
        }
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
    final snapshotCopy = _cloneJsonMapForIsolate(snapshot);
    return _serializeStartupSnapshotWrite(() async {
      if (myEpoch != _resetEpoch) return;
      final encoded = await _encodeJsonOffUiIfLarge(snapshotCopy);
      if (myEpoch != _resetEpoch) return;
      final sig = (len: encoded.length, hash: _fingerprint64Hex(encoded));
      if (_lastPersistedStartupSnapshotSig == sig) return;
      final native = GrassBagNativeBridge.instance;
      if (native.hasNativeChannel) {
        final ok = await native.writeCacheJson(_kStartupSnapshotFile, encoded);
        if (ok) {
          if (myEpoch == _resetEpoch) {
            _lastPersistedStartupSnapshotSig = sig;
            _debugStartupSnapshotWriteCount++;
          }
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
        final bounded = _trimStartupSnapshotToBudget(snapshotCopy, encoded, kWebCacheMaxBytes);
        final ok = await p.setString(_kStartupSnapshotKey, bounded);
        if (ok && myEpoch == _resetEpoch) {
          _lastPersistedStartupSnapshotSig = sig;
          _debugStartupSnapshotWriteCount++;
        }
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

  static Future<void> _miniAppsLock = Future<void>.value();
  static Zone? _miniAppsLockZone;

  static Future<T> _serializeMiniAppsOp<T>(Future<T> Function() op) {
    if (!identical(_miniAppsLockZone, Zone.current)) {
      _miniAppsLockZone = Zone.current;
      _miniAppsLock = Future<void>.value();
    }
    final completer = Completer<T>();
    _miniAppsLock = _miniAppsLock.then((_) async {
      try {
        completer.complete(await op());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  // Tracks shards already persisted on native disk so single-app updates only rewrite
  // the touched shard + lightweight index instead of re-serializing all 20+ installed apps.
  final Map<String, ({String file, int len, String hash})> _persistedMiniAppShards = {};
  // Tracks index-registered shard IDs that failed transiently during `loadCustomMiniApps()`
  // (returned `null` or threw an unexpected I/O error) so mutations to *other* mini-apps
  // never silently erase temporarily unreadable shards from the index or disk.
  final Map<String, String> _transientMissingMiniAppShards = <String, String>{};
  bool _nativeMiniAppsIndexExists = false;

  @visibleForTesting
  Set<String> get transientMissingMiniAppShardIdsForTest =>
      Set<String>.unmodifiable(_transientMissingMiniAppShards.keys);

  bool _useNativeMiniAppStore(GrassBagNativeBridge native) =>
      native.hasNativeChannel && (native.isPluginVerified || _isLiveNativeBinding());

  Future<({String? data, Object? error})> _readNativeCacheJsonDetailed(
    GrassBagNativeBridge native,
    String name,
  ) async {
    try {
      final res = await _kNativeStorageChannel.invokeMethod<String>(
        'storage.readJson',
        <String, dynamic>{'name': name},
      );
      return (data: res, error: null);
    } on MissingPluginException {
      return (data: await native.readCacheJson(name), error: null);
    } catch (e) {
      return (data: null, error: e);
    }
  }

  Future<_NativeJsonWriteOutcome> _writeNativeCacheJsonDetailed(
    GrassBagNativeBridge native,
    String name,
    String data,
  ) async {
    if (_isLiveNativeBinding()) {
      final ok = await native.writeCacheJson(name, data);
      return ok ? _NativeJsonWriteOutcome.saved : _NativeJsonWriteOutcome.failed;
    }
    try {
      final res = await _kNativeStorageChannel.invokeMethod<bool>(
        'storage.writeJson',
        <String, dynamic>{'name': name, 'data': data},
      );
      if (res == true) return _NativeJsonWriteOutcome.saved;
      if (res == false) return _NativeJsonWriteOutcome.failed;
      // Headless widget tests that mock unrelated native methods (e.g. `miniapp.pinHome`)
      // return `null` for unmocked `storage.writeJson`; treat as unimplemented so they
      // cleanly stay on SharedPreferences without false failures.
      return _NativeJsonWriteOutcome.unimplemented;
    } on MissingPluginException {
      return _NativeJsonWriteOutcome.unimplemented;
    } on PlatformException {
      return _NativeJsonWriteOutcome.failed;
    } catch (_) {
      return _NativeJsonWriteOutcome.failed;
    }
  }

  Future<void> _scrubLegacyMiniAppsPrefIfPresent(int epoch) async {
    if (epoch != _resetEpoch) return;
    final p = await _prefs();
    if (epoch == _resetEpoch && p != null && p.containsKey(_kMiniAppsKey)) {
      try {
        await p.remove(_kMiniAppsKey);
      } catch (_) {}
    }
  }

  Future<void> _saveCustomMiniAppsToPrefs(List<Map<String, dynamic>> apps) async {
    final p = await _prefs();
    if (p == null) throw StateError('无法打开项目存储');
    if (apps.isEmpty) {
      final ok = await p.remove(_kMiniAppsKey);
      if (!ok) throw StateError('项目保存失败，请检查可用空间');
      return;
    }
    final encoded = await _encodeJsonValueOffUiIfLarge(apps);
    final ok = await _setCriticalStringWithQuotaRecovery(p, _kMiniAppsKey, encoded);
    if (!ok) throw StateError('项目保存失败，请检查可用空间');
  }

  Future<List<Map<String, dynamic>>> loadCustomMiniApps() {
    final myEpoch = _resetEpoch;
    return _serializeMiniAppsOp(() async {
      if (myEpoch != _resetEpoch) return const <Map<String, dynamic>>[];
      final native = GrassBagNativeBridge.instance;
      if (_useNativeMiniAppStore(native)) {
        final indexRaw = await native.readCacheJson(_kMiniAppsIndexFile);
        if (myEpoch != _resetEpoch) return const <Map<String, dynamic>>[];
        if (indexRaw != null) {
          _nativeMiniAppsIndexExists = true;
          if (indexRaw.trim().isEmpty) return const <Map<String, dynamic>>[];
          try {
            final decodedIndex = await _decodeJsonOffUiIfLarge(indexRaw);
            if (myEpoch != _resetEpoch) return const <Map<String, dynamic>>[];
            if (decodedIndex is! Map) return const <Map<String, dynamic>>[];
            final rawIds = decodedIndex['ids'];
            if (rawIds is! List) return const <Map<String, dynamic>>[];
            final rawFiles = decodedIndex['files'] is Map
                ? Map<String, dynamic>.from(decodedIndex['files'] as Map)
                : const <String, dynamic>{};

            final orderedIds = <String>[];
            final seen = <String>{};
            for (final item in rawIds) {
              final id = item?.toString().trim() ?? '';
              if (id.isNotEmpty && seen.add(id)) orderedIds.add(id);
            }
            if (orderedIds.isEmpty) {
              _persistedMiniAppShards.clear();
              _transientMissingMiniAppShards.clear();
              await _scrubLegacyMiniAppsPrefIfPresent(myEpoch);
              return const <Map<String, dynamic>>[];
            }

            final shardFiles = <String>[
              for (final id in orderedIds)
                (rawFiles[id]?.toString().trim().isNotEmpty == true)
                    ? rawFiles[id].toString().trim()
                    : miniAppShardFileName(id),
            ];
            final rawShards = await Future.wait<({String? data, Object? error})>(
              shardFiles.map((file) => _readNativeCacheJsonDetailed(native, file)),
            );
            if (myEpoch != _resetEpoch) return const <Map<String, dynamic>>[];

            final parsedApps = <Map<String, dynamic>>[];
            final nextShards = <String, ({String file, int len, String hash})>{};
            final nextTransientMissing = <String, String>{};
            for (var i = 0; i < orderedIds.length; i++) {
              final id = orderedIds[i];
              final shardFile = shardFiles[i];
              final readResult = rawShards[i];
              final rawShard = readResult.data;
              if (readResult.error != null || rawShard == null) {
                debugPrint(
                  '[GrassBagStorage] transient shard read failure for mini-app "$id" '
                  '($shardFile): ${readResult.error ?? 'null payload'}; '
                  'preserving index entry to avoid silent data loss',
                );
                nextTransientMissing[id] = shardFile;
                continue;
              }
              if (rawShard.trim().isEmpty) {
                debugPrint(
                  '[GrassBagStorage] empty shard payload for mini-app "$id" ($shardFile); '
                  'skipping corrupted entry for recovery',
                );
                continue;
              }
              try {
                final decodedShard = await _decodeJsonOffUiIfLarge(rawShard);
                if (myEpoch != _resetEpoch) return const <Map<String, dynamic>>[];
                if (decodedShard is Map) {
                  final appMap = Map<String, dynamic>.from(decodedShard);
                  parsedApps.add(appMap);
                  nextShards[id] = (
                    file: shardFile,
                    len: rawShard.length,
                    hash: _fingerprint64Hex(rawShard),
                  );
                } else {
                  debugPrint(
                    '[GrassBagStorage] invalid non-object JSON in mini-app shard "$id" '
                    '($shardFile); skipping corrupted entry for recovery',
                  );
                }
              } on FormatException catch (e) {
                debugPrint(
                  '[GrassBagStorage] corrupt JSON in mini-app shard "$id" ($shardFile): $e; '
                  'skipping corrupted entry for recovery',
                );
              } catch (e) {
                debugPrint(
                  '[GrassBagStorage] unexpected error decoding mini-app shard "$id" '
                  '($shardFile): $e; preserving index entry to avoid silent data loss',
                );
                nextTransientMissing[id] = shardFile;
              }
            }
            _persistedMiniAppShards
              ..clear()
              ..addAll(nextShards);
            _transientMissingMiniAppShards
              ..clear()
              ..addAll(nextTransientMissing);
            if (nextTransientMissing.isEmpty) {
              await _scrubLegacyMiniAppsPrefIfPresent(myEpoch);
            }
            return parsedApps;
          } catch (_) {
            // Verified-native guard: when the native index exists but fails to parse,
            // never fall back to potentially stale SharedPreferences data.
            return const <Map<String, dynamic>>[];
          }
        }

        // If native sharded storage was already established in this process and the read
        // returned null (e.g. transient native read error), never fall back to stale prefs.
        if (_nativeMiniAppsIndexExists) {
          return const <Map<String, dynamic>>[];
        }

        // One-time transparent migration from legacy single-key `grassbag_mini_apps_v1`.
        final p = await _prefs();
        final legacyRaw = p?.getString(_kMiniAppsKey);
        if (legacyRaw == null || legacyRaw.isEmpty) return const <Map<String, dynamic>>[];
        try {
          final decoded = await _decodeJsonOffUiIfLarge(legacyRaw);
          if (myEpoch != _resetEpoch) return const <Map<String, dynamic>>[];
          if (decoded is! List) return const <Map<String, dynamic>>[];
          final legacyApps = decoded
              .whereType<Map>()
              .map((m) => Map<String, dynamic>.from(m))
              .toList(growable: false);
          if (legacyApps.isEmpty) {
            await _scrubLegacyMiniAppsPrefIfPresent(myEpoch);
            return const <Map<String, dynamic>>[];
          }

          final ids = <String>[];
          final filesMap = <String, String>{};
          final nextShards = <String, ({String file, int len, String hash})>{};
          final seen = <String>{};
          var allShardsOk = true;
          for (final app in legacyApps) {
            final id = app['id']?.toString().trim() ?? '';
            if (id.isEmpty || !seen.add(id)) continue;
            final shardFile = miniAppShardFileName(id);
            final shardJson = await _encodeJsonValueOffUiIfLarge(app);
            if (myEpoch != _resetEpoch) return const <Map<String, dynamic>>[];
            final writeOutcome = await _writeNativeCacheJsonDetailed(native, shardFile, shardJson);
            if (writeOutcome != _NativeJsonWriteOutcome.saved) {
              allShardsOk = false;
              break;
            }
            ids.add(id);
            filesMap[id] = shardFile;
            nextShards[id] = (
              file: shardFile,
              len: shardJson.length,
              hash: _fingerprint64Hex(shardJson),
            );
          }

          if (allShardsOk && myEpoch == _resetEpoch) {
            final indexJson = jsonEncode(<String, dynamic>{
              'v': 1,
              'ids': ids,
              'files': filesMap,
            });
            final indexOutcome =
                await _writeNativeCacheJsonDetailed(native, _kMiniAppsIndexFile, indexJson);
            if (indexOutcome == _NativeJsonWriteOutcome.saved && myEpoch == _resetEpoch) {
              _persistedMiniAppShards
                ..clear()
                ..addAll(nextShards);
              _transientMissingMiniAppShards.clear();
              _nativeMiniAppsIndexExists = true;
              await _scrubLegacyMiniAppsPrefIfPresent(myEpoch);
            }
          }
          return legacyApps;
        } catch (_) {
          return const <Map<String, dynamic>>[];
        }
      }

      final p = await _prefs();
      final raw = p?.getString(_kMiniAppsKey);
      if (raw == null || raw.isEmpty) return const <Map<String, dynamic>>[];
      try {
        final decoded = await _decodeJsonOffUiIfLarge(raw);
        if (decoded is List) {
          return decoded
              .whereType<Map>()
              .map((m) => Map<String, dynamic>.from(m))
              .toList(growable: false);
        }
        return const <Map<String, dynamic>>[];
      } catch (_) {
        return const <Map<String, dynamic>>[];
      }
    });
  }

  Future<void> saveCustomMiniApps(List<Map<String, dynamic>> apps) {
    final myEpoch = _resetEpoch;
    return _serializeMiniAppsOp(() async {
      if (myEpoch != _resetEpoch) return;
      final native = GrassBagNativeBridge.instance;
      if (_useNativeMiniAppStore(native)) {
        final orderedIds = <String>[];
        final filesMap = <String, String>{};
        final nextShards = <String, ({String file, int len, String hash})>{};
        final seen = <String>{};

        for (final app in apps) {
          final id = app['id']?.toString().trim() ?? '';
          if (id.isEmpty || !seen.add(id)) continue;
          final shardFile = miniAppShardFileName(id);
          final encoded = await _encodeJsonValueOffUiIfLarge(app);
          if (myEpoch != _resetEpoch) return;
          final hash = _fingerprint64Hex(encoded);
          final prev = _persistedMiniAppShards[id];
          if (prev == null ||
              prev.file != shardFile ||
              prev.len != encoded.length ||
              prev.hash != hash) {
            final outcome = await _writeNativeCacheJsonDetailed(native, shardFile, encoded);
            if (outcome == _NativeJsonWriteOutcome.unimplemented) {
              await _saveCustomMiniAppsToPrefs(apps);
              return;
            }
            if (outcome != _NativeJsonWriteOutcome.saved) {
              throw StateError('项目保存失败，请检查可用空间');
            }
          }
          orderedIds.add(id);
          filesMap[id] = shardFile;
          nextShards[id] = (file: shardFile, len: encoded.length, hash: hash);
        }

        for (final entry in _transientMissingMiniAppShards.entries) {
          final preservedId = entry.key;
          if (!seen.add(preservedId)) continue;
          orderedIds.add(preservedId);
          filesMap[preservedId] = entry.value;
        }

        final indexJson = jsonEncode(<String, dynamic>{
          'v': 1,
          'ids': orderedIds,
          'files': filesMap,
        });
        final indexOutcome =
            await _writeNativeCacheJsonDetailed(native, _kMiniAppsIndexFile, indexJson);
        if (indexOutcome == _NativeJsonWriteOutcome.unimplemented) {
          await _saveCustomMiniAppsToPrefs(apps);
          return;
        }
        if (indexOutcome != _NativeJsonWriteOutcome.saved) {
          throw StateError('项目保存失败，请检查可用空间');
        }

        for (final id in nextShards.keys) {
          _transientMissingMiniAppShards.remove(id);
        }
        final removedFiles = <String>[
          for (final entry in _persistedMiniAppShards.entries)
            if (!seen.contains(entry.key)) entry.value.file,
        ];
        _persistedMiniAppShards
          ..clear()
          ..addAll(nextShards);
        _nativeMiniAppsIndexExists = true;
        for (final staleFile in removedFiles) {
          try {
            await native.deleteCacheJson(staleFile);
          } catch (_) {}
        }
        if (_transientMissingMiniAppShards.isEmpty) {
          await _scrubLegacyMiniAppsPrefIfPresent(myEpoch);
        }
        return;
      }

      await _saveCustomMiniAppsToPrefs(apps);
    });
  }

  /// Incrementally persists one or more updated/inserted custom mini-apps.
  /// On native runtimes, ONLY the modified shard(s) and the lightweight index file
  /// are serialized and written — untouched apps never invoke `toJson()` or `jsonEncode()`.
  Future<void> upsertCustomMiniAppShards({
    required Map<String, Map<String, dynamic>> changedAppsJson,
    required List<String> orderedIds,
    required List<Map<String, dynamic>> Function() fallbackAllAppsJson,
  }) {
    final myEpoch = _resetEpoch;
    return _serializeMiniAppsOp(() async {
      if (myEpoch != _resetEpoch) return;
      final native = GrassBagNativeBridge.instance;
      if (!_useNativeMiniAppStore(native)) {
        await _saveCustomMiniAppsToPrefs(fallbackAllAppsJson());
        return;
      }

      final toWrite = <String, Map<String, dynamic>>{
        for (final entry in changedAppsJson.entries)
          if (entry.key.trim().isNotEmpty) entry.key.trim(): entry.value,
      };
      final missingIds = <String>[];
      final missingSeen = <String>{};
      for (final rawId in orderedIds) {
        final id = rawId.trim();
        if (id.isEmpty || !missingSeen.add(id)) continue;
        if (!toWrite.containsKey(id) &&
            !_persistedMiniAppShards.containsKey(id) &&
            !_transientMissingMiniAppShards.containsKey(id)) {
          missingIds.add(id);
        }
      }
      if (missingIds.isNotEmpty) {
        final missingSet = missingIds.toSet();
        for (final app in fallbackAllAppsJson()) {
          final id = app['id']?.toString().trim() ?? '';
          if (id.isNotEmpty && missingSet.contains(id)) {
            toWrite[id] = app;
          }
        }
        for (final id in missingIds) {
          if (!toWrite.containsKey(id)) {
            throw StateError('项目保存失败，缺少待补写小程序分片数据');
          }
        }
      }

      final updatedShards = Map<String, ({String file, int len, String hash})>.of(
        _persistedMiniAppShards,
      );
      for (final entry in toWrite.entries) {
        final id = entry.key.trim();
        if (id.isEmpty) continue;
        final shardFile = miniAppShardFileName(id);
        final encoded = await _encodeJsonValueOffUiIfLarge(entry.value);
        if (myEpoch != _resetEpoch) return;
        final hash = _fingerprint64Hex(encoded);
        final outcome = await _writeNativeCacheJsonDetailed(native, shardFile, encoded);
        if (outcome == _NativeJsonWriteOutcome.unimplemented) {
          await _saveCustomMiniAppsToPrefs(fallbackAllAppsJson());
          return;
        }
        if (outcome != _NativeJsonWriteOutcome.saved) {
          throw StateError('项目保存失败，请检查可用空间');
        }
        updatedShards[id] = (file: shardFile, len: encoded.length, hash: hash);
      }

      final cleanIds = <String>[];
      final seen = <String>{};
      final filesMap = <String, String>{};
      for (final rawId in orderedIds) {
        final id = rawId.trim();
        if (id.isEmpty || !seen.add(id)) continue;
        cleanIds.add(id);
        filesMap[id] = updatedShards[id]?.file ??
            _transientMissingMiniAppShards[id] ??
            miniAppShardFileName(id);
      }
      for (final entry in _transientMissingMiniAppShards.entries) {
        final preservedId = entry.key;
        if (!seen.add(preservedId)) continue;
        cleanIds.add(preservedId);
        filesMap[preservedId] = entry.value;
      }

      final indexJson = jsonEncode(<String, dynamic>{
        'v': 1,
        'ids': cleanIds,
        'files': filesMap,
      });
      final indexOutcome =
          await _writeNativeCacheJsonDetailed(native, _kMiniAppsIndexFile, indexJson);
      if (indexOutcome == _NativeJsonWriteOutcome.unimplemented) {
        await _saveCustomMiniAppsToPrefs(fallbackAllAppsJson());
        return;
      }
      if (indexOutcome != _NativeJsonWriteOutcome.saved) {
        throw StateError('项目保存失败，请检查可用空间');
      }

      for (final id in toWrite.keys) {
        _transientMissingMiniAppShards.remove(id);
      }
      final removedFiles = <String>[
        for (final entry in _persistedMiniAppShards.entries)
          if (!seen.contains(entry.key)) entry.value.file,
      ];
      _persistedMiniAppShards
        ..clear()
        ..addEntries(
          updatedShards.entries.where((e) => seen.contains(e.key)),
        );
      _nativeMiniAppsIndexExists = true;
      for (final staleFile in removedFiles) {
        try {
          await native.deleteCacheJson(staleFile);
        } catch (_) {}
      }
      if (_transientMissingMiniAppShards.isEmpty) {
        await _scrubLegacyMiniAppsPrefIfPresent(myEpoch);
      }
    });
  }

  /// Incrementally removes one custom mini-app shard and updates the lightweight index.
  Future<void> deleteCustomMiniAppShard({
    required String appId,
    required List<String> orderedIds,
    required List<Map<String, dynamic>> Function() fallbackAllAppsJson,
  }) {
    final myEpoch = _resetEpoch;
    return _serializeMiniAppsOp(() async {
      if (myEpoch != _resetEpoch) return;
      final native = GrassBagNativeBridge.instance;
      if (!_useNativeMiniAppStore(native)) {
        await _saveCustomMiniAppsToPrefs(fallbackAllAppsJson());
        return;
      }

      final targetId = appId.trim();
      final cleanIds = <String>[];
      final seen = <String>{};
      for (final rawId in orderedIds) {
        final id = rawId.trim();
        if (id.isEmpty || id == targetId || !seen.add(id)) continue;
        cleanIds.add(id);
      }

      // Backfill any remaining apps whose shards have not yet been persisted on native disk
      // (for example, after an interrupted legacy single-key migration) BEFORE writing the new
      // index or scrubbing the legacy SharedPreferences key.
      final missingIds = <String>[
        for (final id in cleanIds)
          if (!_persistedMiniAppShards.containsKey(id) &&
              !_transientMissingMiniAppShards.containsKey(id))
            id,
      ];
      final updatedShards = Map<String, ({String file, int len, String hash})>.of(
        _persistedMiniAppShards,
      );
      if (missingIds.isNotEmpty) {
        final fallbackById = <String, Map<String, dynamic>>{};
        for (final app in fallbackAllAppsJson()) {
          final id = app['id']?.toString().trim() ?? '';
          if (id.isNotEmpty) {
            fallbackById[id] = app;
          }
        }
        for (final id in missingIds) {
          final appJson = fallbackById[id];
          if (appJson == null) {
            throw StateError('项目保存失败，缺少待补写小程序分片数据');
          }
          final shardFile = miniAppShardFileName(id);
          final encoded = await _encodeJsonValueOffUiIfLarge(appJson);
          if (myEpoch != _resetEpoch) return;
          final hash = _fingerprint64Hex(encoded);
          final outcome = await _writeNativeCacheJsonDetailed(native, shardFile, encoded);
          if (outcome == _NativeJsonWriteOutcome.unimplemented) {
            await _saveCustomMiniAppsToPrefs(fallbackAllAppsJson());
            return;
          }
          if (outcome != _NativeJsonWriteOutcome.saved) {
            throw StateError('项目保存失败，请检查可用空间');
          }
          updatedShards[id] = (file: shardFile, len: encoded.length, hash: hash);
        }
      }

      final filesMap = <String, String>{};
      for (final id in cleanIds) {
        filesMap[id] = updatedShards[id]?.file ??
            _transientMissingMiniAppShards[id] ??
            miniAppShardFileName(id);
      }
      for (final entry in _transientMissingMiniAppShards.entries) {
        final preservedId = entry.key;
        if (preservedId == targetId || !seen.add(preservedId)) continue;
        cleanIds.add(preservedId);
        filesMap[preservedId] = entry.value;
      }

      final indexJson = jsonEncode(<String, dynamic>{
        'v': 1,
        'ids': cleanIds,
        'files': filesMap,
      });
      final indexOutcome =
          await _writeNativeCacheJsonDetailed(native, _kMiniAppsIndexFile, indexJson);
      if (indexOutcome == _NativeJsonWriteOutcome.unimplemented) {
        await _saveCustomMiniAppsToPrefs(fallbackAllAppsJson());
        return;
      }
      if (indexOutcome != _NativeJsonWriteOutcome.saved) {
        throw StateError('项目保存失败，请检查可用空间');
      }

      final removedTransientFile = _transientMissingMiniAppShards.remove(targetId);
      final targetFile = updatedShards.remove(targetId)?.file ??
          removedTransientFile ??
          miniAppShardFileName(targetId);
      _persistedMiniAppShards
        ..clear()
        ..addEntries(
          updatedShards.entries.where((e) => seen.contains(e.key)),
        );
      _nativeMiniAppsIndexExists = true;
      try {
        await native.deleteCacheJson(targetFile);
      } catch (_) {}
      if (_transientMissingMiniAppShards.isEmpty) {
        await _scrubLegacyMiniAppsPrefIfPresent(myEpoch);
      }
    });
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

  /// Loads user-customizable terminal quick command snippets.
  /// Returns [kDefaultTerminalCommandSnippets] when no custom list has been saved yet.
  Future<List<TerminalCommandSnippet>> loadTerminalSnippets() async {
    final p = await _prefs();
    final raw = p?.getString(_kTerminalSnippetsKey);
    if (raw == null) {
      return List<TerminalCommandSnippet>.of(kDefaultTerminalCommandSnippets);
    }
    if (raw.isEmpty) return <TerminalCommandSnippet>[];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) {
        return List<TerminalCommandSnippet>.of(kDefaultTerminalCommandSnippets);
      }
      final parsed = <TerminalCommandSnippet>[];
      for (final item in decoded) {
        final snippet = TerminalCommandSnippet.fromJson(item);
        if (snippet != null) parsed.add(snippet);
      }
      return parsed;
    } catch (_) {
      return List<TerminalCommandSnippet>.of(kDefaultTerminalCommandSnippets);
    }
  }

  /// Persists the ordered list of terminal quick command snippets.
  Future<void> saveTerminalSnippets(List<TerminalCommandSnippet> snippets) async {
    final p = await _prefs();
    if (p == null) return;
    try {
      final payload = snippets.map((s) => s.toJson()).toList(growable: false);
      await _setCriticalStringWithQuotaRecovery(
        p,
        _kTerminalSnippetsKey,
        jsonEncode(payload),
      );
    } catch (_) {}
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
    _prefsInFlight = null;
    _webSecretLock = Future<void>.value();
    _webSecretLockZone = null;
    _offlineHistoryLock = Future<void>.value();
    _offlineLockZone = null;
    _activeOfflineOps = 0;
    _startupSnapshotLock = Future<void>.value();
    _startupLockZone = null;
    _activeStartupOps = 0;
    _lastPersistedOfflineHistorySig = null;
    _lastPersistedStartupSnapshotSig = null;
    _debugOfflineHistoryWriteCount = 0;
    _debugStartupSnapshotWriteCount = 0;
    _miniAppsLock = Future<void>.value();
    _miniAppsLockZone = null;
    _persistedMiniAppShards.clear();
    _transientMissingMiniAppShards.clear();
    _nativeMiniAppsIndexExists = false;
  }
}
