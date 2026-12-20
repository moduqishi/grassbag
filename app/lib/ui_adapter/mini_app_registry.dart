import 'dart:convert';
import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../data/grassbag_storage.dart';
import '../services/native_bridge.dart';
import 'mini_app_flagship_templates.dart';
import 'mini_app_home.dart';
import 'mini_app_import_plan.dart';
import 'mini_app_io.dart';
import 'mini_app_permissions.dart';
import 'scripting_package_importer.dart';
import 'ui_protocol.dart';

export 'mini_app_flagship_templates.dart';

/// Persistent registry managing GrassBag's built-in showcase Mini-Apps and user-authored
/// custom native apps built on top of `GbUiProtocol v1` & the UI Adapter Layer.
class GbMiniAppRegistry extends ChangeNotifier {
  GbMiniAppRegistry._();

  static final GbMiniAppRegistry instance = GbMiniAppRegistry._();

  static const String _kPinnedMiniAppIdsKey = 'gb_miniapp_pinned_ids_v1';
  static const String _kLastOpenedAtMsKey = 'gb_miniapp_last_opened_ms_v1';

  bool _loaded = false;
  List<GbMiniAppPackage> _customApps = const [];
  final Set<String> _pinnedMiniAppIds = <String>{};
  final Map<String, int> _lastOpenedAtMs = <String, int>{};

  bool get loaded => _loaded;
  List<GbMiniAppPackage> get customApps => List<GbMiniAppPackage>.unmodifiable(_customApps);
  List<GbMiniAppPackage> get builtInApps => kBuiltInMiniApps;
  List<GbMiniAppPackage> get flagshipApps => kFlagshipMiniApps;
  Set<String> get pinnedMiniAppIds => Set<String>.unmodifiable(_pinnedMiniAppIds);
  Map<String, int> get lastOpenedAtMs => Map<String, int>.unmodifiable(_lastOpenedAtMs);

  bool isPinned(String appId) => _pinnedMiniAppIds.contains(appId);
  int lastOpenedAt(String appId) => _lastOpenedAtMs[appId] ?? 0;

  /// All installed apps: user custom apps first, followed by built-in apps not overridden by id.
  List<GbMiniAppPackage> get allApps {
    final customIds = {for (final a in _customApps) a.id};
    return <GbMiniAppPackage>[
      ..._customApps,
      for (final b in kBuiltInMiniApps)
        if (!customIds.contains(b.id)) b,
    ];
  }

  GbMiniAppPackage? findById(String id) {
    for (final a in _customApps) {
      if (a.id == id) return a;
    }
    for (final b in kBuiltInMiniApps) {
      if (b.id == id) return b;
    }
    return null;
  }

  Future<({Set<String> pinned, Map<String, int> lastOpened})> _readUsagePrefs() async {
    final pinned = <String>{};
    final lastOpened = <String, int>{};
    try {
      final prefs = await SharedPreferences.getInstance();
      final rawPinned = prefs.getStringList(_kPinnedMiniAppIdsKey);
      if (rawPinned != null) {
        for (final id in rawPinned) {
          final trimmed = id.trim();
          if (trimmed.isNotEmpty) pinned.add(trimmed);
        }
      }
      final rawOpened = prefs.getString(_kLastOpenedAtMsKey);
      if (rawOpened != null && rawOpened.isNotEmpty) {
        final decoded = jsonDecode(rawOpened);
        if (decoded is Map) {
          for (final entry in decoded.entries) {
            final key = entry.key.toString().trim();
            final val = entry.value;
            if (key.isEmpty) continue;
            if (val is int && val > 0) {
              lastOpened[key] = val;
            } else if (val is num && val > 0) {
              lastOpened[key] = val.toInt();
            }
          }
        }
      }
    } catch (_) {}
    return (pinned: pinned, lastOpened: lastOpened);
  }

  void _applyLoadedApps(
    List<Map<String, dynamic>> rawList, {
    Set<String>? pinnedIds,
    Map<String, int>? lastOpenedMap,
  }) {
    final parsed = <GbMiniAppPackage>[];
    for (final map in rawList) {
      try {
        final pkg = GbMiniAppPackage.fromJson(map);
        if (pkg.id.isNotEmpty && (pkg.pages.isNotEmpty || pkg.isScripting)) {
          parsed.add(pkg);
        }
      } catch (_) {}
    }
    _customApps = parsed;
    if (pinnedIds != null) {
      _pinnedMiniAppIds
        ..clear()
        ..addAll(pinnedIds);
    }
    if (lastOpenedMap != null) {
      _lastOpenedAtMs
        ..clear()
        ..addAll(lastOpenedMap);
    }
    _loaded = true;
    notifyListeners();
  }

  Future<void> ensureLoaded({bool force = false}) async {
    if (_loaded && !force) return;
    if (force) {
      // Wait for all pending/in-flight writes so a forced reload never reads
      // stale storage and clobbers a newly saved custom mini-app.
      while (true) {
        while (_writes != null || _prefsWrites != null) {
          if (_writes != null) await _writes;
          if (_prefsWrites != null) await _prefsWrites;
        }
        final writeEpoch = _writeSeq;
        final rawList = await GrassBagStorage.instance.loadCustomMiniApps();
        final usage = await _readUsagePrefs();
        if (_writes == null && _prefsWrites == null && _writeSeq == writeEpoch) {
          _applyLoadedApps(
            rawList,
            pinnedIds: usage.pinned,
            lastOpenedMap: usage.lastOpened,
          );
          return;
        }
      }
    }
    final rawList = await GrassBagStorage.instance.loadCustomMiniApps();
    final usage = await _readUsagePrefs();
    if (_loaded) return;
    _applyLoadedApps(
      rawList,
      pinnedIds: usage.pinned,
      lastOpenedMap: usage.lastOpened,
    );
  }

  // Serialize read-modify-write across incoming files, the IDE and AI RPCs.
  // Do not mutate the in-memory catalog until storage acknowledged the batch.
  Future<void>? _writes;
  Future<void>? _prefsWrites;
  int _writeSeq = 0;
  final _previous = <String, ({GbMiniAppPackage package, int units})>{};

  Future<T> _serializePrefsWrite<T>(Future<T> Function() body) async {
    final pending = _prefsWrites;
    final done = Completer<void>();
    _prefsWrites = done.future;
    _writeSeq++;
    try {
      if (pending != null) await pending;
      await ensureLoaded();
      return await body();
    } finally {
      _writeSeq++;
      if (identical(_prefsWrites, done.future)) _prefsWrites = null;
      done.complete();
    }
  }

  Future<void> _persistUsagePrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(
        _kPinnedMiniAppIdsKey,
        _pinnedMiniAppIds.toList(growable: false),
      );
      await prefs.setString(
        _kLastOpenedAtMsKey,
        jsonEncode(_lastOpenedAtMs),
      );
    } catch (_) {}
  }

  /// Toggles in-app pinned state for [appId] and persists it across restarts.
  /// Returns `true` if [appId] is now pinned, `false` otherwise.
  Future<bool> togglePin(String appId) => _serializePrefsWrite<bool>(() async {
        final id = appId.trim();
        if (id.isEmpty) return false;
        final bool nowPinned;
        if (_pinnedMiniAppIds.contains(id)) {
          _pinnedMiniAppIds.remove(id);
          nowPinned = false;
        } else {
          _pinnedMiniAppIds.add(id);
          nowPinned = true;
        }
        await _persistUsagePrefs();
        notifyListeners();
        return nowPinned;
      });

  /// Records that [appId] was opened at [timestampMs] (defaults to current time)
  /// and persists the updated `lastOpenedAtMs` map.
  Future<int> recordOpened(String appId, {int? timestampMs}) =>
      _serializePrefsWrite<int>(() async {
        final id = appId.trim();
        if (id.isEmpty) return 0;
        final prev = _lastOpenedAtMs[id] ?? 0;
        final ts = timestampMs ?? max(DateTime.now().millisecondsSinceEpoch, prev + 1);
        _lastOpenedAtMs[id] = ts;
        await _persistUsagePrefs();
        notifyListeners();
        return ts;
      });

  /// Stable sort helper: pinned apps first, then by `lastOpenedAtMs` descending,
  /// preserving original relative order on ties.
  List<GbMiniAppPackage> sortByPinAndRecent(Iterable<GbMiniAppPackage> apps) {
    final indexed = <({GbMiniAppPackage pkg, int index})>[];
    var i = 0;
    for (final pkg in apps) {
      indexed.add((pkg: pkg, index: i++));
    }
    indexed.sort((a, b) {
      final aPinned = _pinnedMiniAppIds.contains(a.pkg.id);
      final bPinned = _pinnedMiniAppIds.contains(b.pkg.id);
      if (aPinned != bPinned) return aPinned ? -1 : 1;
      final aOpened = _lastOpenedAtMs[a.pkg.id] ?? 0;
      final bOpened = _lastOpenedAtMs[b.pkg.id] ?? 0;
      if (aOpened != bOpened) return bOpened.compareTo(aOpened);
      return a.index.compareTo(b.index);
    });
    return <GbMiniAppPackage>[for (final entry in indexed) entry.pkg];
  }

  /// Returns pinned or recently opened apps from [candidates] in stable
  /// pinned-first / most-recently-opened order (capped at [limit]).
  List<GbMiniAppPackage> quickLaunchApps(
    Iterable<GbMiniAppPackage> candidates, {
    int limit = 10,
  }) {
    final eligible = <GbMiniAppPackage>[];
    final seen = <String>{};
    for (final pkg in candidates) {
      if (!seen.add(pkg.id)) continue;
      if (_pinnedMiniAppIds.contains(pkg.id) || (_lastOpenedAtMs[pkg.id] ?? 0) > 0) {
        eligible.add(pkg);
      }
    }
    final sorted = sortByPinAndRecent(eligible);
    if (limit > 0 && sorted.length > limit) {
      return sorted.sublist(0, limit);
    }
    return sorted;
  }

  /// Extracts normalized searchable tags/keywords for [pkg].
  static List<String> extractSearchTags(GbMiniAppPackage pkg) {
    final tags = <String>[];
    void addRaw(Object? raw) {
      if (raw is String) {
        final trimmed = raw.trim();
        if (trimmed.isNotEmpty) tags.add(trimmed);
      } else if (raw is Iterable) {
        for (final item in raw) {
          addRaw(item);
        }
      } else if (raw is Map) {
        for (final value in raw.values) {
          addRaw(value);
        }
      }
    }

    addRaw(pkg.scriptingMeta['tags']);
    addRaw(pkg.scriptingMeta['keywords']);
    addRaw(pkg.scriptingMeta['category']);
    addRaw(pkg.scriptingMeta['localizedNames']);
    addRaw(pkg.permissions);
    final flagshipMeta = flagshipMiniAppMetaForId(pkg.id);
    if (flagshipMeta != null) {
      tags.add(flagshipMeta.presetLabel);
    }
    tags.add(pkg.isScripting ? 'Scripting TSX' : '声明式 JSON');
    return tags;
  }

  /// Returns `true` if [pkg] matches [query] across name, subtitle, ID,
  /// author, and tags using multi-token substring + fuzzy subsequence matching.
  static bool matchesSearchQuery(GbMiniAppPackage pkg, String query) {
    final normalized = query.trim().toLowerCase();
    if (normalized.isEmpty) return true;
    final tokens = normalized
        .split(RegExp(r'\s+'))
        .where((token) => token.isNotEmpty)
        .toList(growable: false);
    if (tokens.isEmpty) return true;

    final fields = <String>[
      pkg.name.toLowerCase(),
      pkg.subtitle.toLowerCase(),
      pkg.id.toLowerCase(),
      pkg.author.toLowerCase(),
      for (final tag in extractSearchTags(pkg)) tag.toLowerCase(),
    ];

    for (final token in tokens) {
      final matched = fields.any(
        (field) =>
            field.contains(token) ||
            (token.length >= 2 && _isSubsequence(token, field)),
      );
      if (!matched) return false;
    }
    return true;
  }

  static bool _isSubsequence(String needle, String haystack) {
    if (needle.isEmpty) return true;
    if (needle.length > haystack.length) return false;
    var ni = 0;
    for (var hi = 0; hi < haystack.length && ni < needle.length; hi++) {
      if (haystack.codeUnitAt(hi) == needle.codeUnitAt(ni)) {
        ni++;
      }
    }
    return ni == needle.length;
  }

  Future<T> _write<T>(Future<T> Function() body) async {
    final pending = _writes;
    final done = Completer<void>();
    _writes = done.future;
    _writeSeq++;
    try {
      if (pending != null) await pending;
      await ensureLoaded();
      return await body();
    } finally {
      _writeSeq++;
      if (identical(_writes, done.future)) _writes = null;
      done.complete();
    }
  }

  Future<void> _persistUpsert(
    GbMiniAppPackage changed,
    Map<String, dynamic> changedJson,
    List<GbMiniAppPackage> next,
  ) async {
    await GrassBagStorage.instance.upsertCustomMiniAppShards(
      changedAppsJson: <String, Map<String, dynamic>>{changed.id: changedJson},
      orderedIds: <String>[for (final app in next) app.id],
      fallbackAllAppsJson: () => <Map<String, dynamic>>[
        for (final app in next) app.id == changed.id ? changedJson : app.toJson(),
      ],
    );
    _customApps = next;
  }

  Future<void> _persistBatch(
    List<GbMiniAppPackage> added,
    List<GbMiniAppPackage> next,
  ) async {
    final addedJson = <String, Map<String, dynamic>>{
      for (final app in added) app.id: app.toJson(),
    };
    await GrassBagStorage.instance.upsertCustomMiniAppShards(
      changedAppsJson: addedJson,
      orderedIds: <String>[for (final app in next) app.id],
      fallbackAllAppsJson: () => <Map<String, dynamic>>[
        for (final app in next) addedJson[app.id] ?? app.toJson(),
      ],
    );
    _customApps = next;
  }

  Future<void> _persistDelete(String deletedId, List<GbMiniAppPackage> next) async {
    await GrassBagStorage.instance.deleteCustomMiniAppShard(
      appId: deletedId,
      orderedIds: <String>[for (final app in next) app.id],
      fallbackAllAppsJson: () => <Map<String, dynamic>>[
        for (final app in next) app.toJson(),
      ],
    );
    _customApps = next;
  }

  Future<void> _safeCleanup(Future<void> Function() step) async {
    try {
      await step();
    } catch (_) {}
  }

  static const importPrefix = 'gb-import-';
  static bool isExternal(GbMiniAppPackage pkg) => pkg.importedCopy;
  static bool skillsRequireConsent(GbMiniAppPackage pkg) => pkg.requiresSkillConsent;

  GbMiniAppPackage? previousVersion(String id) => _previous[id]?.package;

  // Compare what is actually saved, independent of object key order. In
  // declarative projects, schema.json is compiled into pages and defaults,
  // so a files-only comparison can silently skip an entire revision.
  static bool _sameContent(Object? a, Object? b) {
    if (identical(a, b)) return true;
    if (a is Map && b is Map) {
      return a.length == b.length &&
          a.entries.every((e) => b.containsKey(e.key) && _sameContent(e.value, b[e.key]));
    }
    if (a is List && b is List) {
      if (a.length != b.length) return false;
      for (var i = 0; i < a.length; i++) {
        if (!_sameContent(a[i], b[i])) return false;
      }
      return true;
    }
    return a.runtimeType == b.runtimeType && a == b;
  }

  static bool _samePackageContent(Map<String, dynamic> a, Map<String, dynamic> b) {
    final aLen = a.length - (a.containsKey('updatedAtMs') ? 1 : 0);
    final bLen = b.length - (b.containsKey('updatedAtMs') ? 1 : 0);
    if (aLen != bLen) return false;
    for (final entry in a.entries) {
      if (entry.key == 'updatedAtMs') continue;
      if (!b.containsKey(entry.key) || !_sameContent(entry.value, b[entry.key])) {
        return false;
      }
    }
    return true;
  }

  static int _estimateJsonUnits(Object? value) {
    if (value == null) return 4;
    if (value is String) return value.length + 2;
    if (value is num) return value.toString().length;
    if (value is bool) return value ? 4 : 5;
    if (value is Map) {
      var units = 2;
      for (final entry in value.entries) {
        units += entry.key.toString().length + 4 + _estimateJsonUnits(entry.value);
      }
      return units;
    }
    if (value is Iterable) {
      var units = 2;
      for (final item in value) {
        units += 1 + _estimateJsonUnits(item);
      }
      return units;
    }
    return 8;
  }

  /// One in-memory source revision per project. The entire snapshot (even
  /// declarative pages with no files) counts toward the 8 Mi code-unit limit.
  /// This does not snapshot runtime state or permission grants.
  void _remember(GbMiniAppPackage pkg, int units) {
    _previous.remove(pkg.id);
    const limit = 8 * 1024 * 1024;
    if (units > limit) return; // Never offer an older, non-adjacent revision.
    _previous[pkg.id] = (package: pkg, units: units);
    while (_previous.length > 5 || _previous.values.fold(0, (n, v) => n + v.units) > limit) {
      _previous.remove(_previous.keys.first);
    }
  }

  Future<void> _replace(
    GbMiniAppPackage package, {
    bool keepUnchangedHomeRevision = false,
  }) async {
    final old = findById(package.id);
    final stamped = package.copyWith(
      builtIn: false,
      updatedAtMs: max(DateTime.now().millisecondsSinceEpoch, (old?.updatedAtMs ?? 0) + 1),
      scriptingMeta: old != null && old.scriptingMeta['_gbAiReview'] == true
          ? {...package.scriptingMeta, '_gbAiReview': true}
          : package.scriptingMeta,
    );
    final stampedJson = stamped.toJson();
    final oldJson = old == null || old.builtIn ? null : old.toJson();
    final changed = oldJson != null && !_samePackageContent(oldJson, stampedJson);
    // A desktop entry authorizes one exact installed revision. A user saving
    // without any content change has not created a new revision or approved a
    // new program. Keep the current object and its existing tickets untouched.
    if (keepUnchangedHomeRevision && !changed && old != null && MiniAppHome.eligible(old)) return;
    final snapshotUnits = changed ? _estimateJsonUnits(oldJson) : null;
    final next = <GbMiniAppPackage>[
      stamped,
      for (final a in _customApps)
        if (a.id != stamped.id) a,
    ];
    await _persistUpsert(stamped, stampedJson, next);
    if (old != null && old.isScripting && !old.builtIn && !old.importedCopy) {
      unawaited(GrassBagNativeBridge.instance.retireMiniAppHome(MiniAppHome.prefix(old.id)));
    }
    if (old != null && snapshotUnits != null) _remember(old, snapshotUnits);
    notifyListeners();
  }

  Future<void> upsertCustomApp(GbMiniAppPackage package) => _write(() => _replace(package));

  /// The revision is checked under the same lock as the eventual write.
  Future<bool> saveIfCurrent(GbMiniAppPackage package,
          {required int? revision, bool Function()? stillCurrent}) =>
      _write(() async {
        final current = findById(package.id);
        if (stillCurrent?.call() == false ||
            current?.builtIn == true ||
            current?.updatedAtMs != revision) {
          return false;
        }
        await _replace(package, keepUnchangedHomeRevision: true);
        return true;
      });

  Future<bool> restorePrevious(String id, {required int revision}) => _write(() async {
        final older = previousVersion(id);
        if (older == null || findById(id)?.updatedAtMs != revision) return false;
        await _replace(older);
        return true;
      });

  Future<void> deleteCustomApp(String id) => _write(() async {
        final next = _customApps.where((a) => a.id != id).toList(growable: false);
        if (next.length == _customApps.length) return;
        await _persistDelete(id, next);
        _previous.remove(id);
        if (findById(id) == null) {
          final removedPin = _pinnedMiniAppIds.remove(id);
          final removedOpen = _lastOpenedAtMs.remove(id) != null;
          if (removedPin || removedOpen) {
            await _safeCleanup(_persistUsagePrefs);
          }
        }
        await _safeCleanup(
          () => GrassBagNativeBridge.instance.retireMiniAppHome(MiniAppHome.prefix(id)),
        );
        await _safeCleanup(() => GrassBagStorage.instance.clearMiniAppState(id));
        await _safeCleanup(() => GrassBagStorage.instance.clearMiniAppKv(id));
        await _safeCleanup(() => GbMiniAppPermissionManager.instance.revokeAll(id));
        await _safeCleanup(() async {
          final kcKey = 'gb_miniapp_kc_$id';
          final native = GrassBagNativeBridge.instance;
          if (!native.hasNativeChannel ||
              native.isPluginVerified ||
              GrassBagStorage.isLiveNativeRuntime) {
            await native.deleteSecret(kcKey);
          } else {
            await GrassBagStorage.instance.deleteWebSecret(kcKey);
          }
        });
        await _safeCleanup(() => MiniAppFileSandbox(id).purgeSandbox());
        notifyListeners();
      });

  /// Review is read-only. In particular, a copied URL is not a download grant.
  Future<GbMiniAppValidationResult> importFromJson(String rawJson) async =>
      GbMiniAppValidationResult.parseAndValidateJson(rawJson);

  Future<ScriptingImportResult> reviewText(String text, {String? suggestedName}) =>
      text.length < 64 * 1024
          ? Future.value(_parseText((text, suggestedName)))
          : compute(_parseText, (text, suggestedName));
  static ScriptingImportResult _parseText((String, String?) input) =>
      ScriptingPackageImporter.importFromText(input.$1, suggestedName: input.$2);

  Future<ScriptingImportResult> reviewBytes(Uint8List bytes, {String? fileName}) =>
      compute(_parseBytes, (bytes, fileName));
  static ScriptingImportResult _parseBytes((Uint8List, String?) input) =>
      ScriptingPackageImporter.importFromArchiveBytes(input.$1, fileName: input.$2);

  // New copies must not inherit a deleted project's storage or grants.
  // Keep imported copies in their restricted namespace, including copies
  // of copies. Names and source ids are not an identity or trust boundary.
  static String _freshId(Set<String> ids, Random random, String prefix) {
    String id;
    do {
      id = prefix +
          List.generate(16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
    } while (!ids.add(id));
    return id;
  }

  /// Installs only vetted copies, never updates a project by an untrusted id.
  /// Fresh opaque ids isolate storage, permission overrides and enabled skills
  /// even after an old project has been removed.
  Future<List<GbMiniAppPackage>> installReviewed(Iterable<GbMiniAppPackage> selection) =>
      _write(() => _installCopies(MiniAppImportPlan(allApps, selection.toList()).items));

  /// Only the rows and local names the user saw can be committed. Never
  /// silently recalculate the alias or install over a stale source comparison.
  Future<List<GbMiniAppPackage>?> installSelection(MiniAppImportPlan plan, Set<int> selected,
      {required bool Function() stillCurrent}) async {
    if (selected.isEmpty) {
      throw ArgumentError.value(selected, 'selected', '至少需要选择一个有效导入项');
    }
    final count = plan.items.length;
    final rows = <MiniAppImportItem>[];
    for (final i in selected) {
      if (i < 0 || i >= count) {
        throw RangeError.index(i, plan.items, 'selected', '导入选择下标越界');
      }
      rows.add(plan.items[i]);
    }
    return _write<List<GbMiniAppPackage>?>(() async {
      if (!stillCurrent() || !plan.matches(allApps)) return null;
      return _installCopies(rows);
    });
  }

  Future<List<GbMiniAppPackage>> _installCopies(List<MiniAppImportItem> rows) async {
    if (rows.isEmpty || rows.length > 64) throw ArgumentError('无效的项目数量');
    final random = Random.secure();
    final ids = allApps.map((a) => a.id).toSet();
    final installed = <GbMiniAppPackage>[];
    for (final row in rows) {
      final id = _freshId(ids, random, importPrefix);
      installed.add(row.source.copyWith(
        id: id,
        name: row.localName,
        builtIn: false,
        updatedAtMs: DateTime.now().millisecondsSinceEpoch,
      ));
    }
    await _persistBatch(installed, [...installed, ..._customApps]);
    notifyListeners();
    return installed;
  }

  /// Allocate and insert inside the same transaction as edits and imports.
  /// Never call upsertCustomApp from within the queue; that would deadlock.
  Future<GbMiniAppPackage> duplicateApp(GbMiniAppPackage source) => _write(() async {
        final installed = allApps;
        final id = _freshId(
          {for (final app in installed) app.id},
          Random.secure(),
          source.importedCopy ? importPrefix : 'gb-copy-',
        );
        final names = {for (final app in installed) app.name};
        var name = '${source.name}（副本）';
        for (var index = 2; names.contains(name); index++) {
          name = '${source.name}（副本 $index）';
        }
        final copy = source.copyWith(
          id: id,
          name: name,
          author: '我',
          builtIn: false,
          files: Map<String, String>.of(source.files),
          updatedAtMs: DateTime.now().millisecondsSinceEpoch,
        );
        await _persistUpsert(copy, copy.toJson(), [copy, ..._customApps]);
        notifyListeners();
        return copy;
      });

  /// Discovers all standard Scripting multi-entry files (`index.tsx`, `widget.tsx`,
  /// `intent.tsx`/`app_intents.tsx`, `assistant_tool.tsx`, `live_activity.tsx`,
  /// `control_widget.tsx`) for the installed app with [appId].
  List<MiniAppEntrypointDescriptor> discoverEntrypointsForApp(
    String appId, {
    Map<String, String>? overrideFiles,
  }) {
    final pkg = findById(appId);
    if (pkg == null) return const <MiniAppEntrypointDescriptor>[];
    return MiniAppEntrypointRegistry.discoverEntrypoints(pkg, overrideFiles: overrideFiles);
  }

  /// Builds an index mapping each installed app's ID to its discovered entrypoints.
  Map<String, List<MiniAppEntrypointDescriptor>> buildEntrypointIndex() {
    final index = <String, List<MiniAppEntrypointDescriptor>>{};
    for (final pkg in allApps) {
      final entries = MiniAppEntrypointRegistry.discoverEntrypoints(pkg);
      if (entries.isNotEmpty) {
        index[pkg.id] = entries;
      }
    }
    return index;
  }

  /// Returns all discovered entrypoints of [kind] across all installed apps.
  List<MiniAppEntrypointDescriptor> findAppsWithEntrypoint(MiniAppEntrypointKind kind) {
    final out = <MiniAppEntrypointDescriptor>[];
    for (final pkg in allApps) {
      for (final ep in MiniAppEntrypointRegistry.discoverEntrypoints(pkg)) {
        if (ep.kind == kind) out.add(ep);
      }
    }
    return out;
  }

  /// Reads normalized `remoteResource` metadata from `script.json` or `scriptingMeta`
  /// for the installed app with [appId].
  MiniAppRemoteResourceSpec? remoteResourceForApp(
    String appId, {
    Map<String, String>? overrideFiles,
  }) {
    final pkg = findById(appId);
    if (pkg == null) return null;
    return MiniAppEntrypointRegistry.readRemoteResource(pkg, overrideFiles: overrideFiles);
  }

  /// Lists all statically discovered `AssistantTool` definitions across all installed apps.
  List<MiniAppAssistantToolDescriptor> listAllAssistantTools() {
    final out = <MiniAppAssistantToolDescriptor>[];
    for (final pkg in allApps) {
      out.addAll(MiniAppEntrypointRegistry.discoverAssistantTools(pkg));
    }
    return out;
  }

  /// Resets in-memory cache for unit/widget tests.
  void resetForTest() {
    _loaded = false;
    _writes = null;
    _prefsWrites = null;
    _writeSeq = 0;
    _previous.clear();
    _customApps = const [];
    _pinnedMiniAppIds.clear();
    _lastOpenedAtMs.clear();
  }

  /// Generates a concise, protocol-accurate prompt so users can ask GrassBag AI
  /// to author a brand-new native Mini-App (either iOS Scripting TSX or GbUiProtocol JSON)
  /// ready for 1-tap import.
  static String buildAiMiniAppGeneratorPrompt(
    String userIdea, {
    bool preferScripting = true,
  }) {
    final idea = userIdea.trim().isEmpty ? '一个番茄钟与每日习惯追踪小程序' : userIdea.trim();
    if (preferScripting) {
      return '''请为我编写一个可直接导入 GrassBag 原生小程序引擎（兼容 iOS Scripting TSX 语法 + GrassBag 超级能力）的 TypeScript JSX 小程序，只输出一个 ```tsx 代码块，不要夹杂多余解释。

需求：$idea

规范与可用能力（全部原生支持）：
1. 顶部注释元信息（自动解析名称与图标）：
   // @name 中文小程序名称
   // @description 一句话简介
   // @icon sparkles
   // @color indigo
2. 入口与 Hooks / 语言特性：
   - 完整支持 ES2022 + TS（`class`/`extends`/`super`/`static`/`get`/`set`、`URL`/`URLSearchParams`/`Map`/`Set`/`Uint8Array`/`TextEncoder`/`Intl`/`RegExp`/`Promise`）。
   - import { Navigation, NavigationStack, List, Section, VStack, HStack, ZStack, GeometryReader, GlassEffectContainer, LabeledContent, Text, TimerText, Button, ShareLink, Toggle, Slider, Stepper, Picker, DatePicker, ColorPicker, RatingStars, TextField, Gauge, Chart, BarMark, LineMark, AreaMark, SectorMark, PointMark, RuleMark, Canvas, Table, LinearGradient, RadialGradient, LiveActivityUI, WidgetPreview, Sparkline, Timeline, QrCode, CodeBlock, HeroCard, MetricCard, Badge, DisclosureGroup, TabView, Tab, Storage, Database, Zip, Network, Calendar, Reminder, LiveActivity, Assistant, Dialog, Crypto, FileManager, Pasteboard, Speech, Notification, Device, HapticFeedback, fetch, useState, useEffect, useMemo, useDismiss, useWindowDimensions, GrassBag } from "scripting"
   - 修饰器支持：`padding`、`frame`、`background`（颜色/渐变/glass材质/VNode）、`overlay`、`glassEffect`、`cornerRadius`、`clipShape`、`border`、`shadow`、`opacity`、`blur`、`scaleEffect`、`rotationEffect`、`offset`、`aspectRatio`、`badge`、`swipeActions`、`contextMenu`、`onTapGesture`、`onLongPressGesture`、`refreshable`、`searchable`、`sheet`、`alert`。
   - 使用 `Navigation.present(<App />)` 或 `export default function App()` 均可。
3. 标准 Scripting API：
   - Storage、Database/SQLite（表级持久化 CRUD）、FileManager、Zip（archive/extract/list）、Network、Calendar、Reminder、LiveActivity、Widget、Assistant、fetch、Pasteboard、HapticFeedback、Notification、Dialog、Crypto、Speech/AudioPlayer、ShareSheet、Safari、Device。
4. GrassBag 专属扩展能力（超越 iOS Scripting）：
   - await GrassBag.ai.sendToChat(prompt)：只发送普通消息；仅主机确认接收或排队才返回 true，不代表任务已完成。false 时保留输入，先核对对话；不要自动补发或复制。另有 activeModel() / listSessions()。
   - GrassBag.workspace.current() / listFiles() / getDiffs()
   - GrassBag.host.active() / list()
   - GrassBag.phone.getPermissions() / getAdbStatus()
   - GrassBag.ui.toast(msg, "ok"|"info"|"warn"|"error")
   - GrassBag.permissions.list() / openManager()
5. 设计要求：界面使用 HeroCard / Section / MetricCard / Chart / Gauge / Toggle / Stepper 等原生 Liquid Glass 组件分组美观，状态持久化到 Storage，并保证在 iPhone / iPad / macOS / Android 上零挤压、不溢出。''';
    }
    return '''请为我设计一个可直接导入 GrassBag 原生小程序引擎（GbUiProtocol v2）的 JSON 配置，只输出一个 ```grassbag-miniapp 代码块，不要夹杂多余解释。

需求：$idea

协议规范（严格遵守）：
1. 顶层字段：
   - "schemaVersion": 2
   - "id": 唯一英文 kebab-case 标识（如 "habit-tracker"）
   - "name": 中文名称
   - "subtitle": 一句话简介
   - "icon": 图标名（可选 sparkles / bolt / clock / check / list / folder / doc / terminal / chart / gauge / desktop / globe / gear / flame / star / heart / cube / chat）
   - "initialPage": 首页 ID（如 "home"）
   - "initialState": 初始状态 JSON 对象
   - "pages": { "<pageId>": { "title": "...", "subtitle": "...", "body": { ... } } }
2. 可用节点 type：
   - 布局：column / row / wrap / grid / zstack / scroll_view / disclosure / spacer / divider / if / for_each
   - 展示：hero / card / section / tabs / list_tile / text / markdown / metric / kv_list / progress / gauge / sparkline / chart / timeline / avatar / qr_code / code_block / mermaid / svg / tts_bar / webview / badge / alert / empty_state
   - 交互：button / actions / switch / slider / stepper / picker / date_picker / color_picker / segmented / text_field / secure_field / text_editor / search_bar / chips
3. 表达式绑定：支持 {{state.xxx}}、{{host.name}}、{{host.connected}}、{{host.model}}、{{host.workspace}}、{{item.xxx}}、{{index}}、三元运算、加减乘除与比较、list.length。
4. 可用 action.type：
   - set_state / toggle_state / increment / append_item（payload.clearKey 可清空输入框）/ toggle_item（payload.field 默认 "done"）/ remove_item / reset_state
   - navigate / pop / toast / copy / open_url / dsh_prompt（发送指令到 GrassBag 对话）/ batch（steps 数组）
5. 设计要求：结构清晰、卡片分组美观、至少包含可交互的本地状态更新与有实用价值的按钮或工作流，保证在 iPhone / iPad / macOS / Android 上不挤压、不溢出。''';
  }
}

/// Starter multi-file Scripting TSX template (100% compatible with iOS Scripting + GrassBag SDK).
GbMiniAppPackage createBlankScriptingTemplate() {
  final ts = DateTime.now().microsecondsSinceEpoch;
  const indexTsx = '''// @name 我的 Scripting TSX 小程序
// @description 支持 React Hooks、SwiftUI 组件与 GrassBag 原生超级能力
// @icon sparkles
// @color indigo
import {
  Navigation,
  NavigationStack,
  List,
  Section,
  VStack,
  HStack,
  Text,
  Button,
  Toggle,
  Stepper,
  HeroCard,
  MetricCard,
  MetricGrid,
  Storage,
  Dialog,
  HapticFeedback,
  Device,
  GrassBag,
  useState,
} from "scripting";
import { formatScore } from "./utils";

function App() {
  const [count, setCount] = useState<number>(() => Storage.get("demo_count") ?? 3);
  const [focusMode, setFocusMode] = useState<boolean>(true);
  const host = GrassBag.host.active();

  const updateCount = (next: number) => {
    setCount(next);
    Storage.set("demo_count", next);
    HapticFeedback.selection();
  };

  return (
    <NavigationStack>
      <HeroCard
        icon="sparkles"
        title="你好，Scripting TSX"
        subtitle={`平台：\${Device.systemName} · 主机：\${host.name}（\${host.status}）`}
        badge={formatScore(count)}
        tone="accent"
      />
      <MetricGrid columns={2}>
        <MetricCard label="当前计数" value={String(count)} delta="自动持久化到 Storage" tone="accent" />
        <MetricCard label="运行模式" value={focusMode ? "高性能" : "节能"} delta={Device.colorScheme} tone="ok" />
      </MetricGrid>
      <List>
        <Section header="交互控制">
          <Stepper
            title="计数器（Storage 持久化）"
            value={count}
            min={0}
            max={99}
            onChanged={updateCount}
          />
          <Toggle
            title="高性能渲染模式"
            subtitle="实时驱动 GrassBag Impeller 原生组件"
            value={focusMode}
            onChanged={(v: boolean) => setFocusMode(v)}
          />
        </Section>
        <Section header="快捷能力演示">
          <HStack spacing={8}>
            <Button
              title="弹窗问候"
              systemImage="bell"
              buttonStyle="borderedProminent"
              flex={1}
              action={async () => {
                const name = await Dialog.prompt({
                  title: "输入你的名字",
                  placeholder: "例如：GrassBag 开发者",
                });
                if (name) {
                  GrassBag.ui.toast(`你好，\${name}！当前计数 \${count}`, "ok");
                }
              }}
            />
            <Button
              title="发送到 AI"
              systemImage="paperplane.fill"
              flex={1}
              action={async () => {
                await GrassBag.ai.sendToChat(`请基于 Scripting TSX 帮我继续扩展这个小程序（当前计数 \${count}）。`);
              }}
            />
          </HStack>
        </Section>
      </List>
    </NavigationStack>
  );
}

Navigation.present(<App />);
''';

  const utilsTs = '''export function formatScore(n: number): string {
  return n >= 10 ? `满分达人 · \${n}` : `进度 \${n}/10`;
}
''';

  const skillsTs = '''import { Storage } from "scripting";

export async function addCounter(args: { delta?: number }) {
  const delta = typeof args?.delta === "number" ? args.delta : 1;
  const prev = Number(Storage.get("starter_count") ?? 1);
  const next = Math.max(0, prev + delta);
  Storage.set("starter_count", next);
  return {
    ok: true,
    count: next,
    summary: `已更新计数为 \${next}（变动 \${delta >= 0 ? "+" : ""}\${delta}）`,
  };
}

export async function getCounter() {
  const count = Number(Storage.get("starter_count") ?? 1);
  return { ok: true, count, summary: `当前计数为 \${count}` };
}
''';

  final pkg = GbMiniAppPackage(
    id: 'my-scripting-$ts',
    name: '我的 Scripting TSX 小程序',
    subtitle: '支持 React Hooks、SwiftUI 组件与 AI 技能注册',
    icon: 'sparkles',
    accent: 'indigo',
    version: '1.0.0',
    author: '我',
    initialPage: 'home',
    pages: const <String, GbMiniAppPageSpec>{},
    runtimeKind: GbMiniAppRuntimeKind.scripting,
    entryFile: 'index.tsx',
    files: const <String, String>{
      'index.tsx': indexTsx,
      'utils.ts': utilsTs,
      'skills.ts': skillsTs,
    },
    scriptingMeta: const <String, dynamic>{
      'skills': [
        {
          'id': 'add_counter',
          'name': '增减计数',
          'description': '调整小程序计数器并持久化到 Storage',
          'entry': 'skills.ts',
          'handler': 'addCounter',
          'mode': 'headless',
          'parameters': {
            'delta': {'type': 'number', 'description': '变化量（默认 +1）'},
          },
          'examples': ['把我的小程序计数加 2'],
        },
        {
          'id': 'get_counter',
          'name': '查询当前计数',
          'description': '读取当前小程序保存的计数值',
          'entry': 'skills.ts',
          'handler': 'getCounter',
          'mode': 'headless',
          'examples': ['查询我的小程序当前计数'],
        },
      ],
    },
    permissions: const <String>['storage', 'haptics', 'device', 'ai', 'host_rpc'],
  );
  final scriptJson = const JsonEncoder.withIndent('  ')
      .convert(ScriptingPackageImporter.buildScriptJson(pkg));
  return pkg.copyWith(
    files: <String, String>{
      'index.tsx': indexTsx,
      'utils.ts': utilsTs,
      'skills.ts': skillsTs,
      'script.json': scriptJson,
    },
  );
}

/// Starter template used when creating a blank Mini-App in the Studio Editor.
GbMiniAppPackage createBlankMiniAppTemplate() {
  final ts = DateTime.now().microsecondsSinceEpoch;
  return GbMiniAppPackage(
    id: 'my-miniapp-$ts',
    name: '我的原生小程序',
    subtitle: '由 GrassBag UI 转接层驱动的自定义原生应用',
    icon: 'cube',
    author: '我',
    initialPage: 'home',
    initialState: const <String, dynamic>{
      'count': 1,
      'proMode': true,
      'draft': '',
      'tabIndex': 0,
    },
    pages: <String, GbMiniAppPageSpec>{
      'home': GbMiniAppPageSpec(
        id: 'home',
        title: '我的原生小程序',
        subtitle: '实时编辑 · 原生 Impeller 渲染',
        body: const <String, dynamic>{
          'type': 'column',
          'spacing': 12,
          'children': [
            {
              'type': 'hero',
              'icon': 'cube',
              'title': '你好，{{host.name}}',
              'subtitle': '当前运行平台：{{host.platform}} · 状态：{{host.status}}',
              'badge': '计数 {{state.count}}',
              'tone': 'accent',
            },
            {
              'type': 'card',
              'title': '交互演示',
              'subtitle': '所有控件均走 GrassBag 自研 UI 转接层，无 PlatformView 裁切错位',
              'children': [
                {
                  'type': 'segmented',
                  'bind': 'tabIndex',
                  'options': ['概览', '高级', '提示词'],
                },
                {'type': 'spacer', 'height': 10},
                {
                  'type': 'list_tile',
                  'title': '专业模式',
                  'subtitle': '切换本地响应式状态',
                  'trailing': {
                    'type': 'switch',
                    'bind': 'proMode',
                  },
                },
                {'type': 'divider'},
                {
                  'type': 'text_field',
                  'bind': 'draft',
                  'label': '快速备忘或指令',
                  'placeholder': '输入内容，点击下方按钮发送到对话或弹窗提示...',
                },
                {'type': 'spacer', 'height': 10},
                {
                  'type': 'row',
                  'spacing': 8,
                  'children': [
                    {
                      'type': 'button',
                      'label': '+1 计数',
                      'variant': 'primary',
                      'icon': 'plus',
                      'flex': 1,
                      'action': {'type': 'increment', 'target': 'count', 'value': 1},
                    },
                    {
                      'type': 'button',
                      'label': '发送给 AI',
                      'variant': 'secondary',
                      'icon': 'send',
                      'flex': 1,
                      'action': {
                        'type': 'dsh_prompt',
                        'value': '{{state.draft || "请帮我检查当前工作区项目状态"}}',
                      },
                    },
                  ],
                },
              ],
            },
          ],
        },
      ),
    },
  );
}

/// Built-in showcase native Mini-Apps proving GrassBag's UI Adapter across offline state,
/// multi-page navigation, forms, sliders, switches, segmented filters, and DSH AI dispatch.
final List<GbMiniAppPackage> kBuiltInMiniApps = <GbMiniAppPackage>[
  // 0. Phase 3 M3-D Official Flagship Standalone-App Showcases (澄息 / 拾页 / 脉搏)
  ...kFlagshipMiniApps,

  // 0A. Flagship Scripting TSX Showcase: Full SwiftUI/Scripting + GrassBag Rich Components Gallery!
  GbMiniAppPackage(
    id: 'scripting-showcase-studio',
    name: 'Scripting TSX 全组件体验馆',
    subtitle: '用 Scripting TSX 和 React Hooks 搭建仪表盘与交互控件',
    icon: 'sparkles',
    accent: 'indigo',
    version: '2.0.0',
    author: 'GrassBag 官方示例',
    builtIn: true,
    initialPage: 'home',
    pages: const <String, GbMiniAppPageSpec>{},
    runtimeKind: GbMiniAppRuntimeKind.scripting,
    entryFile: 'index.tsx',
    permissions: const <String>['storage', 'haptics', 'device'],
    scriptingMeta: const <String, dynamic>{
      'skills': [
        {
          'id': 'get_sprint_summary',
          'name': '获取周冲刺评分汇总',
          'description': '计算并返回 Scripting 全组件体验馆的本周冲刺平均分与最高分',
          'entry': 'skills.ts',
          'handler': 'getSprintSummary',
          'mode': 'headless',
          'examples': ['查一下体验馆本周冲刺平均分'],
        },
        {
          'id': 'record_sprint_note',
          'name': '记录冲刺备忘',
          'description': '向体验馆 Storage 保存一条冲刺备忘笔记',
          'entry': 'skills.ts',
          'handler': 'recordSprintNote',
          'mode': 'headless',
          'parameters': {
            'note': {'type': 'string', 'description': '要记录的备忘内容', 'required': true},
          },
          'examples': ['给体验馆记一条备忘：今晚优化动画'],
        },
      ],
    },
    files: const <String, String>{
      'skills.ts': '''import { Storage } from "scripting";
import { WEEKLY_DATA, computeAvg } from "./metrics";

export async function getSprintSummary() {
  const avg = computeAvg(WEEKLY_DATA);
  const top = WEEKLY_DATA.reduce((a, b) => (b.score > a.score ? b : a), WEEKLY_DATA[0]);
  const notes = Storage.get("sprint_notes") ?? [];
  return {
    ok: true,
    averageScore: avg,
    bestDay: top.day,
    bestScore: top.score,
    noteCount: Array.isArray(notes) ? notes.length : 0,
    summary: `本周平均分 \${avg}，最高分 \${top.day}（\${top.score} 分），已保存 \${Array.isArray(notes) ? notes.length : 0} 条备忘`,
  };
}

export async function recordSprintNote(args: { note?: string }) {
  const text = String(args?.note ?? "").trim();
  if (!text) return { ok: false, summary: "请提供 note 内容" };
  const prev = Storage.get("sprint_notes");
  const list = Array.isArray(prev) ? prev : [];
  const next = [{ text, createdAt: Date.now() }, ...list];
  Storage.set("sprint_notes", next);
  return {
    ok: true,
    note: text,
    totalNotes: next.length,
    summary: `已记录冲刺备忘：「\${text}」（共 \${next.length} 条）`,
  };
}
''',
      'metrics.ts': '''export interface SprintDay {
  day: string;
  score: number;
}

export const WEEKLY_DATA: SprintDay[] = [
  { day: "周一", score: 62 },
  { day: "周二", score: 78 },
  { day: "周三", score: 71 },
  { day: "周四", score: 92 },
  { day: "周五", score: 86 },
  { day: "周六", score: 95 },
];

export function computeAvg(items: SprintDay[]): number {
  if (items.length === 0) return 0;
  let total = 0;
  for (const item of items) {
    total += item.score;
  }
  return Math.round(total / items.length);
}
''',
      'index.tsx': '''import {
  Navigation,
  NavigationStack,
  NavigationLink,
  TabView,
  Tab,
  List,
  Section,
  VStack,
  HStack,
  Text,
  Button,
  Toggle,
  Slider,
  Stepper,
  Picker,
  DatePicker,
  ColorPicker,
  Gauge,
  Chart,
  BarMark,
  RuleMark,
  Canvas,
  Table,
  LinearGradient,
  GlassEffectContainer,
  LabeledContent,
  LiveActivityUI,
  RatingStars,
  ShareLink,
  Sparkline,
  Timeline,
  DisclosureGroup,
  HeroCard,
  MetricCard,
  MetricGrid,
  Badge,
  Storage,
  Dialog,
  Device,
  HapticFeedback,
  GrassBag,
  useState,
  useMemo,
} from "scripting";
import { WEEKLY_DATA, computeAvg } from "./metrics";

function DetailInspector({ level, color }: { level: number; color: string }) {
  return (
    <VStack spacing={12}>
      <HeroCard
        icon="gauge"
        title="二级页面导航（NavigationLink）"
        subtitle={`从主界面实时传递的状态参数：能量 \${level}% · 主题色 \${color}`}
        badge="TSX 子视图"
        tone="ok"
      />
      <Section header="进度与趋势">
        <Gauge value={level} min={0} max={100} label="能量指数" currentValueLabel={`\${level}%`} color={color} />
        <Sparkline values={[42, 58, 51, 74, 68, level]} color={color} />
      </Section>
    </VStack>
  );
}

function ShowcaseApp() {
  const [energy, setEnergy] = useState<number>(() => Storage.get("sc_energy") ?? 82);
  const [steps, setSteps] = useState<number>(6);
  const [turbo, setTurbo] = useState<boolean>(true);
  const [chartKind, setChartKind] = useState<string>("bar");
  const [accentHex, setAccentHex] = useState<string>("#5856D6");
  const [deadline, setDeadline] = useState<string>("2026-12-31T09:00:00.000Z");
  const [rating, setRating] = useState<number>(5);

  const avgScore = useMemo(() => computeAvg(WEEKLY_DATA), []);

  const onEnergyChange = (v: number) => {
    const rounded = Math.round(v);
    setEnergy(rounded);
    Storage.set("sc_energy", rounded);
  };

  return (
    <NavigationStack>
      <HeroCard
        icon="sparkles"
        title="Scripting TSX 原生引擎"
        subtitle={`纯 Dart AST 解释器 · 多文件模块 import · \${Device.systemName} Impeller 渲染`}
        badge={`均值 \${avgScore}`}
        tone="accent"
      />

      <TabView>
        <Tab title="控件全览">
          <VStack spacing={12}>
            <MetricGrid columns={2}>
              <MetricCard label="当前能量" value={`\${energy}%`} delta="已持久化到 Storage" tone="accent" />
              <MetricCard label="冲刺组数" value={`\${steps} 组`} delta={turbo ? "Turbo 已开启" : "标准节能"} tone="ok" />
            </MetricGrid>

            <Section header="原生 Apple HIG 交互组件">
              <Toggle
                title="Turbo 极速引擎"
                subtitle="支持 useState / useMemo / useEffect"
                value={turbo}
                tint={accentHex}
                onChanged={(v: boolean) => {
                  setTurbo(v);
                  HapticFeedback.selection();
                }}
              />
              <Slider
                label="能量阈值滑块"
                value={energy}
                min={10}
                max={100}
                step={2}
                unit="%"
                tint={accentHex}
                onChanged={onEnergyChange}
              />
              <Stepper
                title="每日冲刺步进器"
                value={steps}
                min={1}
                max={20}
                unit=" 组"
                onChanged={(n: number) => {
                  setSteps(n);
                  HapticFeedback.lightImpact();
                }}
              />
              <Picker
                title="图表视图风格"
                selection={chartKind}
                pickerStyle="segmented"
                onChanged={(v: string) => setChartKind(String(v))}
              >
                <Text tag="bar">柱状图</Text>
                <Text tag="line">折线图</Text>
                <Text tag="area">面积图</Text>
                <Text tag="donut">环形图</Text>
              </Picker>
              <ColorPicker
                title="动态组件主题色"
                value={accentHex}
                onChanged={(hex: string) => setAccentHex(hex)}
              />
              <DatePicker
                title="目标里程碑日期"
                value={deadline}
                displayedComponents="date"
                onChanged={(iso: string) => setDeadline(iso)}
              />
            </Section>

            <Section header="导航与弹窗演示">
              <NavigationLink
                title="打开子页面（NavigationLink）"
                subtitle="携带实时状态进入二级 TSX 视图"
                systemImage="arrow.right.circle.fill"
                destination={<DetailInspector level={energy} color={accentHex} />}
              />
              <HStack spacing={8}>
                <Button
                  title="Dialog.prompt"
                  systemImage="pencil"
                  buttonStyle="borderedProminent"
                  flex={1}
                  action={async () => {
                    const note = await Dialog.prompt({
                      title: "写一条今日备注",
                      placeholder: "输入内容后会立即弹 Toast 反馈…",
                    });
                    if (note) {
                      GrassBag.ui.toast(`已记录：\${note}`, "ok");
                    }
                  }}
                />
                <Button
                  title="确认弹窗"
                  systemImage="checkmark.seal"
                  flex={1}
                  action={async () => {
                    const ok = await Dialog.confirm({
                      title: "重置能量滑块？",
                      message: "将把能量值恢复为默认 82%。",
                    });
                    if (ok) {
                      onEnergyChange(82);
                      GrassBag.ui.toast("已恢复 82%", "info");
                    }
                  }}
                />
              </HStack>
            </Section>
          </VStack>
        </Tab>

        <Tab title="图表与时间线">
          <VStack spacing={12}>
            <Section header="SwiftUI Charts / Mark 交互图表（点击柱子/数据点查看详情）">
              <Chart title="本周专注效率趋势（目标线 80）" kind={chartKind} tint={accentHex}>
                {WEEKLY_DATA.map((d) => (
                  <BarMark x={d.day} y={d.score} />
                ))}
                <RuleMark y={80} label="目标 80" />
              </Chart>
            </Section>

            <Section header="仪表盘与迷你趋势图">
              <HStack spacing={14}>
                <Gauge
                  value={energy}
                  min={0}
                  max={100}
                  label="实时能量"
                  currentValueLabel={`\${energy}%`}
                  color={accentHex}
                />
                <VStack spacing={6} flex={1}>
                  <Text font="headline">Impeller 原生矢量绘制</Text>
                  <Text font="caption" foregroundStyle="secondary">
                    零 WebView 开销，120Hz 顺滑跟手
                  </Text>
                  <Sparkline values={[48, 66, 61, 84, 79, energy]} color={accentHex} />
                </VStack>
              </HStack>
            </Section>

            <DisclosureGroup title="里程碑时间线（点击展开）" systemImage="clock.fill" isExpanded={true}>
              <Timeline
                entries={[
                  { title: "完成 TSX / TypeScript 语法解析器", subtitle: "支持 class/extends、泛型、解构、JSX、Hooks", timestamp: "阶段 1", completed: true },
                  { title: "接入全量 Scripting API 与权限管理", subtitle: "Storage / Database / Zip / FileManager / Crypto / fetch", timestamp: "阶段 2", completed: true },
                  { title: "融合 GrassBag AI 与本机设备超级能力", subtitle: "GrassBag.ai / workspace / host / phone", timestamp: "阶段 3", completed: true },
                ]}
              />
            </DisclosureGroup>
          </VStack>
        </Tab>

        <Tab title="画布与高级视图">
          <VStack spacing={12}>
            <LiveActivityUI
              title="GrassBag 灵动岛实时活动"
              subtitle="LiveActivityUI + Liquid Glass 原生渲染"
              trailing={`\${energy}%`}
              progress={energy / 100}
              icon="bolt.fill"
              tint={accentHex}
            />

            <Section header="2D 矢量画布（Canvas）">
              <Canvas
                height={124}
                draw={(ctx, size) => {
                  ctx.setFill(accentHex);
                  ctx.fillRoundedRect(14, 18, Math.max(40, (size.width - 28) * (energy / 100)), 22, 11);
                  ctx.setStroke("#14B8A6");
                  ctx.setLineWidth(2.5);
                  ctx.beginPath();
                  ctx.moveTo(14, 88);
                  ctx.quadTo(size.width * 0.35, 42, size.width * 0.65, 84);
                  ctx.lineTo(size.width - 18, 56);
                  ctx.strokePath();
                  ctx.fillCircle(size.width - 18, 56, 5.5, "#14B8A6");
                  ctx.drawText(`实时画布能量：\${energy}% · 宽度 \${Math.round(size.width)}pt`, 14, 98, 12);
                }}
              />
            </Section>

            <Section header="可排序数据表（Table，点击表头排序）">
              <Table
                columns={[
                  { key: "day", title: "日期" },
                  { key: "score", title: "效率分", align: "right" },
                  { key: "tier", title: "评级", align: "right" },
                ]}
                rows={WEEKLY_DATA.map((d) => ({
                  day: d.day,
                  score: d.score,
                  tier: d.score >= 85 ? "极佳" : (d.score >= 75 ? "良好" : "稳健"),
                }))}
                onRowTap={(row) => GrassBag.ui.toast(`\${row.day}：\${row.score} 分（\${row.tier}）`, "info")}
              />
            </Section>

            <GlassEffectContainer spacing={10} tint={accentHex}>
              <LinearGradient
                colors={[accentHex, "#14B8A6"]}
                height={42}
                cornerRadius={12}
              >
                <Text font="subheadline" bold foregroundStyle="white" padding={10}>
                  LinearGradient + GlassEffectContainer 液态玻璃
                </Text>
              </LinearGradient>
              <LabeledContent title="运行平台" value={Device.systemName} systemImage="desktopcomputer" />
              <LabeledContent title="组件打分" systemImage="star.fill">
                <RatingStars value={rating} onChanged={(v: number) => setRating(v)} />
              </LabeledContent>
              <HStack spacing={8}>
                <ShareLink
                  title="分享当前指标"
                  item={`GrassBag Scripting 均值 \${avgScore} · 能量 \${energy}% · 评分 \${rating}★`}
                />
                <Badge label={`\${rating}★ 好评`} tone="ok" />
              </HStack>
            </GlassEffectContainer>
          </VStack>
        </Tab>
      </TabView>
    </NavigationStack>
  );
}

Navigation.present(<ShowcaseApp />);
''',
    },
  ),

  // 1. Standalone offline native app: Focus & Todo Studio (multi-page + persistent local state!)
  GbMiniAppPackage(
    id: 'focus-todo-studio',
    name: '原生待办与专注看板',
    subtitle: '离线可用的多页原生任务与专注时长管理小程序',
    icon: 'check',
    accent: 'teal',
    version: '1.0.0',
    author: 'GrassBag 官方示例',
    builtIn: true,
    initialPage: 'home',
    initialState: const <String, dynamic>{
      'filterIndex': 0,
      'newTask': '',
      'focusMinutes': 25,
      'deepFocus': true,
      'tasks': [
        {'title': '验证 macOS / iOS UI 转接层零挤压布局', 'done': true},
        {'title': '连接本机桌面主控端并测试会话流', 'done': false},
        {'title': '用 AI 生成我的第一个自定义原生小程序', 'done': false},
      ],
    },
    pages: <String, GbMiniAppPageSpec>{
      'home': GbMiniAppPageSpec(
        id: 'home',
        title: '原生待办与专注看板',
        subtitle: '本地持久化 · 多页面导航',
        body: const <String, dynamic>{
          'type': 'column',
          'spacing': 12,
          'children': [
            {
              'type': 'hero',
              'icon': 'check',
              'title': '今日专注工作台',
              'subtitle': '纯 GrassBag UI 转接层声明式构建，支持 iPhone / iPad / macOS / Android',
              'badge': '{{state.tasks.length}} 项任务',
              'tone': 'accent',
            },
            {
              'type': 'grid',
              'columns': 2,
              'spacing': 10,
              'children': [
                {
                  'type': 'metric',
                  'label': '总任务数',
                  'value': '{{state.tasks.length}}',
                  'hint': '自动持久化保存',
                  'tone': 'accent',
                },
                {
                  'type': 'metric',
                  'label': '专注番茄时长',
                  'value': '{{state.focusMinutes}} 分钟',
                  'hint': '{{state.deepFocus ? "深度免打扰已开" : "标准模式"}}',
                  'tone': 'ok',
                },
              ],
            },
            {
              'type': 'card',
              'title': '快速新增任务',
              'children': [
                {
                  'type': 'text_field',
                  'bind': 'newTask',
                  'placeholder': '输入待办事项，例如：整理发版清单...',
                },
                {'type': 'spacer', 'height': 10},
                {
                  'type': 'row',
                  'spacing': 8,
                  'children': [
                    {
                      'type': 'button',
                      'label': '添加任务',
                      'icon': 'plus',
                      'variant': 'primary',
                      'flex': 2,
                      'action': {
                        'type': 'append_item',
                        'target': 'tasks',
                        'value': {'title': '{{state.newTask}}', 'done': false},
                        'payload': {
                          'clearKey': 'newTask',
                          'emptyMessage': '请先输入任务内容',
                        },
                      },
                    },
                    {
                      'type': 'button',
                      'label': '专注设置',
                      'icon': 'clock',
                      'variant': 'secondary',
                      'flex': 1,
                      'action': {'type': 'navigate', 'target': 'settings'},
                    },
                  ],
                },
              ],
            },
            {
              'type': 'card',
              'title': '任务清单',
              'trailing': {
                'type': 'badge',
                'label': '{{state.filterIndex == 0 ? "全部" : (state.filterIndex == 1 ? "待办" : "已完成")}}',
                'tone': 'accent',
              },
              'children': [
                {
                  'type': 'segmented',
                  'bind': 'filterIndex',
                  'options': ['全部', '待办', '已完成'],
                },
                {'type': 'spacer', 'height': 10},
                {
                  'type': 'for_each',
                  'items': '{{state.tasks}}',
                  'spacing': 6,
                  'emptyText': '还没有任务，点击上方「添加任务」开始吧！',
                  'itemTemplate': {
                    'type': 'if',
                    'when': '{{state.filterIndex == 0 || (state.filterIndex == 1 && !item.done) || (state.filterIndex == 2 && item.done)}}',
                    'then': {
                      'type': 'list_tile',
                      'icon': '{{item.done ? "check" : "list"}}',
                      'tone': '{{item.done ? "ok" : "accent"}}',
                      'title': '{{item.title}}',
                      'subtitle': '{{item.done ? "已完成 · 点击切换状态" : "进行中 · 点击标记完成"}}',
                      'onTap': {
                        'type': 'toggle_item',
                        'target': 'tasks',
                        'value': '{{index}}',
                        'payload': {'field': 'done'},
                      },
                      'trailing': {
                        'type': 'button',
                        'label': '删除',
                        'variant': 'ghost',
                        'height': 32,
                        'action': {
                          'type': 'remove_item',
                          'target': 'tasks',
                          'value': '{{index}}',
                        },
                      },
                    },
                  },
                },
              ],
            },
          ],
        },
      ),
      'settings': GbMiniAppPageSpec(
        id: 'settings',
        title: '专注节奏设置',
        subtitle: '多页面二级配置示例',
        body: const <String, dynamic>{
          'type': 'column',
          'spacing': 12,
          'children': [
            {
              'type': 'card',
              'title': '专注参数',
              'subtitle': '拖动滑块与切换开关实时更新首页指标',
              'children': [
                {
                  'type': 'slider',
                  'bind': 'focusMinutes',
                  'label': '单轮专注时长（分钟）',
                  'min': 10,
                  'max': 90,
                  'divisions': 16,
                  'unit': ' 分钟',
                },
                {'type': 'divider'},
                {
                  'type': 'list_tile',
                  'title': '深度免打扰模式',
                  'subtitle': '专注期间减少额外提示干扰',
                  'trailing': {
                    'type': 'switch',
                    'bind': 'deepFocus',
                  },
                },
              ],
            },
            {
              'type': 'button',
              'label': '让 AI 为我排一份 {{state.focusMinutes}} 分钟专注计划',
              'icon': 'sparkles',
              'variant': 'primary',
              'expanded': true,
              'action': {
                'type': 'dsh_prompt',
                'value': '请帮我制定一个单轮 {{state.focusMinutes}} 分钟的高效专注冲刺计划，当前我有 {{state.tasks.length}} 个待办任务，请给出节奏建议与休息安排。',
              },
            },
            {
              'type': 'button',
              'label': '返回任务清单',
              'variant': 'secondary',
              'expanded': true,
              'action': {'type': 'pop'},
            },
          ],
        },
      ),
    },
  ),

  // 1B. Flagship Scripting Utility App: Crypto + QR + FileManager + Speech + Notification Toolkit!
  GbMiniAppPackage(
    id: 'scripting-toolkit-pro',
    name: 'Scripting 加密·二维码·沙盒百宝箱',
    subtitle: '纯原生 SHA-256 / HMAC / UUID、实时二维码生成、沙盒文件读写、语音朗读与系统通知',
    icon: 'qrcode',
    accent: 'emerald',
    version: '2.0.0',
    author: 'GrassBag 官方示例',
    builtIn: true,
    initialPage: 'home',
    pages: const <String, GbMiniAppPageSpec>{},
    runtimeKind: GbMiniAppRuntimeKind.scripting,
    entryFile: 'index.tsx',
    permissions: const <String>['storage', 'clipboard', 'files', 'speech', 'notifications', 'haptics'],
    files: const <String, String>{
      'index.tsx': '''import {
  Navigation,
  NavigationStack,
  Section,
  VStack,
  HStack,
  Text,
  TextField,
  Button,
  HeroCard,
  QrCode,
  CodeBlock,
  KvList,
  TtsBar,
  Crypto,
  FileManager,
  Pasteboard,
  Notification,
  Speech,
  HapticFeedback,
  GrassBag,
  useState,
  useMemo,
} from "scripting";

function ToolkitPro() {
  const [input, setInput] = useState<string>("https://grassbag.dev/scripting");
  const [uuid, setUuid] = useState<string>(() => Crypto.randomUUID());
  const [sandboxLog, setSandboxLog] = useState<string>("尚未读写沙盒文件");

  const digests = useMemo(() => {
    const src = input || "";
    return {
      sha256: Crypto.sha256(src),
      md5: Crypto.md5(src),
      b64: Crypto.base64Encode(src),
    };
  }, [input]);

  return (
    <NavigationStack>
      <HeroCard
        icon="qrcode"
        title="原生安全与工具百宝箱"
        subtitle="离线零依赖计算 SHA-256 / MD5 / Base64，生成原生矢量二维码并体验沙盒文件系统"
        badge="全权限演示"
        tone="ok"
      />

      <Section header="输入文本或链接">
        <TextField
          label="待编码 / 哈希内容"
          placeholder="输入任意文本、URL 或 JSON…"
          value={input}
          onChanged={(v: string) => setInput(v)}
        />
        <HStack spacing={8}>
          <Button
            title="复制 SHA-256"
            systemImage="doc.on.doc"
            buttonStyle="borderedProminent"
            flex={1}
            action={async () => {
              await Pasteboard.setString(digests.sha256);
              HapticFeedback.notificationSuccess();
              GrassBag.ui.toast("SHA-256 已写入剪贴板", "ok");
            }}
          />
          <Button
            title="生成新 UUID"
            systemImage="sparkles"
            flex={1}
            action={() => {
              setUuid(Crypto.randomUUID());
              HapticFeedback.lightImpact();
            }}
          />
        </HStack>
      </Section>

      <Section header="实时 ISO 二维码（纯 Impeller 矢量渲染）">
        <VStack alignment="center" spacing={8}>
          <QrCode data={input || "GrassBag"} size={172} caption={input || "GrassBag"} />
        </VStack>
      </Section>

      <Section header="实时摘要与编码">
        <KvList
          items={[
            { key: "UUID v4", value: uuid },
            { key: "MD5", value: digests.md5 },
            { key: "Base64", value: digests.b64 },
          ]}
        />
        <CodeBlock language="sha256" code={digests.sha256} />
      </Section>

      <Section header="沙盒文件 · 语音朗读 · 系统通知">
        <Text font="caption" foregroundStyle="secondary">{sandboxLog}</Text>
        <HStack spacing={8}>
          <Button
            title="写入并回读沙盒文件"
            systemImage="folder.fill"
            flex={1}
            action={async () => {
              const target = FileManager.joinPath(FileManager.documentsDirectory, "note.txt");
              await FileManager.writeAsString(target, `Saved: \${input} | \${uuid}`);
              const content = await FileManager.readAsString(target);
              const list = await FileManager.listContents(FileManager.documentsDirectory);
              setSandboxLog(`读取成功：\${content}（目录共 \${list.length} 项）`);
              GrassBag.ui.toast("沙盒文件读写成功", "ok");
            }}
          />
          <Button
            title="发送本地通知"
            systemImage="bell.fill"
            flex={1}
            action={async () => {
              await Notification.schedule({
                title: "GrassBag Scripting 提醒",
                body: `当前内容 SHA-256 前 12 位：\${digests.sha256.slice(0, 12)}`,
              });
              GrassBag.ui.toast("通知已触发", "info");
            }}
          />
        </HStack>
        <TtsBar title="原生语音朗读当前内容" text={input || "欢迎使用 GrassBag 原生小程序"} />
      </Section>
    </NavigationStack>
  );
}

Navigation.present(<ToolkitPro />);
''',
    },
  ),

  // 1C. GrassBag Exclusive Superpowers Hub (Beyond iOS Scripting!)
  GbMiniAppPackage(
    id: 'grassbag-super-agent-hub',
    name: 'GrassBag AI & 全权限超级控制台',
    subtitle: '超越 iOS Scripting：直连 AI 服务核心、工作区文件与 Diff、主机遥测、系统权限与架构图渲染',
    icon: 'cpu',
    accent: 'amber',
    version: '2.0.0',
    author: 'GrassBag 官方示例',
    builtIn: true,
    initialPage: 'home',
    pages: const <String, GbMiniAppPageSpec>{},
    runtimeKind: GbMiniAppRuntimeKind.scripting,
    entryFile: 'index.tsx',
    permissions: const <String>['ai', 'workspace', 'host_rpc', 'automation', 'phone_control'],
    files: const <String, String>{
      'index.tsx': '''import {
  Navigation,
  NavigationStack,
  Section,
  VStack,
  HStack,
  Text,
  TextField,
  Button,
  HeroCard,
  MetricCard,
  MetricGrid,
  KvList,
  Avatar,
  Badge,
  AlertBanner,
  CodeBlock,
  Mermaid,
  GrassBag,
  useState,
} from "scripting";

function SuperAgentHub() {
  const host = GrassBag.host.active();
  const model = GrassBag.ai.activeModel();
  const ws = GrassBag.workspace.current();
  const perms = GrassBag.permissions.list();

  const [prompt, setPrompt] = useState<string>("请审查当前工作区最近修改的文件，并总结潜在性能与边界风险。");
  const [inspectOutput, setInspectOutput] = useState<string>("点击下方按钮读取实时工作区变更、会话清单或设备权限状态。");

  const grantedCount = Object.values(perms).filter((v) => v === "granted").length;

  return (
    <NavigationStack>
      <HeroCard
        icon="cpu"
        title="GrassBag 超级能力控制台"
        subtitle={`当前主机：\${host.name}（\${host.status}）· 模型：\${model.name}`}
        badge={`\${grantedCount} 项已授权`}
        tone={host.connected ? "ok" : "warn"}
      />

      <MetricGrid columns={2}>
        <MetricCard label="当前工作区" value={ws.name || "默认工作区"} delta={`\${ws.fileCount} 文件 · \${ws.diffCount} 变更`} tone="accent" />
        <MetricCard label="连接协议" value={host.bridgeMode} delta={host.address || "本机直连"} tone="ok" />
      </MetricGrid>

      <Section header="1. 一键调度 GrassBag AI">
        <TextField
          label="AI 工程指令"
          value={prompt}
          maxLines={3}
          onChanged={(v: string) => setPrompt(v)}
        />
        <HStack spacing={8}>
          <Button
            title="发送至 AI 对话"
            systemImage="paperplane.fill"
            buttonStyle="borderedProminent"
            flex={1}
            action={async () => {
              await GrassBag.ai.sendToChat(prompt);
            }}
          />
          <Button
            title="权限中心"
            systemImage="lock.shield"
            flex={1}
            action={async () => {
              await GrassBag.permissions.openManager();
            }}
          />
        </HStack>
      </Section>

      <Section header="2. 实时系统与工作区探针">
        <HStack spacing={8}>
          <Button
            title="读取会话"
            systemImage="bubble.left.and.bubble.right"
            flex={1}
            action={async () => {
              const list = await GrassBag.ai.listSessions();
              setInspectOutput(`共 \${list.length} 个会话：\\n` + list.slice(0, 5).map((s: any, i: number) => `\${i + 1}. \${s.title}`).join("\\n"));
            }}
          />
          <Button
            title="查看 Diff"
            systemImage="doc.text.magnifyingglass"
            flex={1}
            action={async () => {
              const diffs = await GrassBag.workspace.getDiffs();
              setInspectOutput(diffs.length === 0 ? "当前工作区暂无未提交 Git 变更。" : diffs.slice(0, 8).map((d: any) => `+\${d.added} -\${d.removed} \${d.path}`).join("\\n"));
            }}
          />
          <Button
            title="设备权限"
            systemImage="shield"
            flex={1}
            action={async () => {
              const st = await GrassBag.phone.getPermissions();
              setInspectOutput(JSON.stringify(st, null, 2));
            }}
          />
        </HStack>
        <CodeBlock language="json" code={inspectOutput} />
      </Section>

      <Section header="3. 原生架构图渲染（Mermaid）">
        <Mermaid
          height={210}
          source={`flowchart LR
  TSX["Scripting TSX / .scripting"] --> AST["GrassBag AST & Hooks 引擎"]
  AST --> UI["Impeller Liquid Glass 转接层"]
  AST --> SDK["GrassBag AI / 工作区 / 全权限桥"]`}
        />
      </Section>
    </NavigationStack>
  );
}

Navigation.present(<SuperAgentHub />);
''',
    },
  ),

  // 2. AI Workflow Launcher: Compose structured engineering prompts & dispatch straight into DSH chat!
  GbMiniAppPackage(
    id: 'ai-workflow-launcher',
    name: 'AI 工程工作流启动器',
    subtitle: '可视化组装代码审查、架构设计与排障指令，一键派发给主控端',
    icon: 'bolt',
    accent: 'indigo',
    version: '1.0.0',
    author: 'GrassBag 官方示例',
    builtIn: true,
    initialPage: 'home',
    initialState: const <String, dynamic>{
      'modeIndex': 0,
      'targetScope': '',
      'includeTests': true,
      'strictRiskAudit': true,
      'detailLevel': 2,
    },
    pages: <String, GbMiniAppPageSpec>{
      'home': GbMiniAppPageSpec(
        id: 'home',
        title: 'AI 工程工作流启动器',
        subtitle: '当前主机：{{host.name}} · {{host.model}}',
        body: const <String, dynamic>{
          'type': 'column',
          'spacing': 12,
          'children': [
            {
              'type': 'hero',
              'icon': 'bolt',
              'title': '结构化工程任务派发',
              'subtitle': '工作区：{{host.workspace}} · 状态：{{host.status}}',
              'badge': '{{host.connected ? "可直发对话" : "离线可复制"}}',
              'tone': '{{host.connected ? "ok" : "warn"}}',
            },
            {
              'type': 'card',
              'title': '1. 选择工作流模板',
              'children': [
                {
                  'type': 'segmented',
                  'bind': 'modeIndex',
                  'options': ['代码审查', '架构设计', '缺陷排查', '文档整理'],
                },
                {'type': 'spacer', 'height': 12},
                {
                  'type': 'text_field',
                  'bind': 'targetScope',
                  'label': '目标模块 / 文件 / 问题描述',
                  'placeholder': '例如：检查 macOS 窗口标题栏与 LAN 自动连接逻辑...',
                  'maxLines': 3,
                },
              ],
            },
            {
              'type': 'card',
              'title': '2. 输出质量选项',
              'children': [
                {
                  'type': 'list_tile',
                  'title': '附带自动化测试方案',
                  'subtitle': '要求输出关键边界用例与回归验证命令',
                  'trailing': {'type': 'switch', 'bind': 'includeTests'},
                },
                {'type': 'divider'},
                {
                  'type': 'list_tile',
                  'title': '严格风险与兼容性审计',
                  'subtitle': '重点排查跨平台回归、并发竞争与安全边界',
                  'trailing': {'type': 'switch', 'bind': 'strictRiskAudit'},
                },
                {'type': 'divider'},
                {
                  'type': 'slider',
                  'bind': 'detailLevel',
                  'label': '分析详尽度（1 精简 · 2 标准 · 3 深度）',
                  'min': 1,
                  'max': 3,
                  'divisions': 2,
                },
              ],
            },
            {
              'type': 'row',
              'spacing': 10,
              'children': [
                {
                  'type': 'button',
                  'label': '一键派发给主控端',
                  'icon': 'send',
                  'variant': 'primary',
                  'flex': 2,
                  'action': {
                    'type': 'dsh_prompt',
                    'value': '请执行【{{state.modeIndex == 0 ? "代码审查" : (state.modeIndex == 1 ? "架构设计" : (state.modeIndex == 2 ? "缺陷排查" : "文档整理"))}}】任务。\n目标范围：{{state.targetScope || "当前工作区最新改动"}}\n分析深度：{{state.detailLevel}}/3\n附加要求：{{state.includeTests ? "包含自动化验证测试方案；" : ""}}{{state.strictRiskAudit ? "严格审计跨平台兼容性与边界风险。" : "保持简洁直接。"}}',
                  },
                },
                {
                  'type': 'button',
                  'label': '复制提示词',
                  'icon': 'copy',
                  'variant': 'secondary',
                  'flex': 1,
                  'action': {
                    'type': 'copy',
                    'value': '请执行【{{state.modeIndex == 0 ? "代码审查" : (state.modeIndex == 1 ? "架构设计" : (state.modeIndex == 2 ? "缺陷排查" : "文档整理"))}}】任务。目标范围：{{state.targetScope || "当前工作区最新改动"}}；分析深度：{{state.detailLevel}}/3。',
                    'payload': {'toast': '结构化提示词已复制'},
                  },
                },
              ],
            },
          ],
        },
      ),
    },
  ),

  // 3. Host Control Deck: Live telemetry & quick actions bound to active GrassBag host!
  GbMiniAppPackage(
    id: 'host-control-deck',
    name: '主机与工作台速控面板',
    subtitle: '实时查看当前主控端主机状态、工作区信息与一键健康巡检',
    icon: 'desktop',
    accent: 'emerald',
    version: '1.0.0',
    author: 'GrassBag 官方示例',
    builtIn: true,
    initialPage: 'home',
    initialState: const <String, dynamic>{
      'selectedAction': 0,
    },
    pages: <String, GbMiniAppPageSpec>{
      'home': GbMiniAppPageSpec(
        id: 'home',
        title: '主机与工作台速控面板',
        subtitle: '实时绑定 GrassBag 运行态上下文',
        body: const <String, dynamic>{
          'type': 'column',
          'spacing': 12,
          'children': [
            {
              'type': 'hero',
              'icon': 'desktop',
              'title': '{{host.name}}',
              'subtitle': '{{host.address}}',
              'badge': '{{host.status}}',
              'tone': '{{host.connected ? "ok" : "warn"}}',
            },
            {
              'type': 'grid',
              'columns': 2,
              'spacing': 10,
              'children': [
                {
                  'type': 'metric',
                  'label': '当前模型',
                  'value': '{{host.model}}',
                  'hint': '协议模式：{{host.bridgeMode}}',
                  'tone': 'accent',
                },
                {
                  'type': 'metric',
                  'label': '会话与审批',
                  'value': '{{host.sessionCount}} 会话',
                  'hint': '{{host.pendingApprovals}} 条待处理审批',
                  'tone': '{{host.pendingApprovals > 0 ? "warn" : "ok"}}',
                },
              ],
            },
            {
              'type': 'card',
              'title': '运行环境详情',
              'children': [
                {
                  'type': 'kv_list',
                  'items': [
                    {'key': '当前工作区', 'value': '{{host.workspace}}'},
                    {'key': '客户端平台', 'value': '{{host.platform}}'},
                    {'key': '连接协议', 'value': '{{host.bridgeMode}}'},
                    {'key': '连接地址', 'value': '{{host.address}}'},
                  ],
                },
              ],
            },
            {
              'type': 'card',
              'title': '一键快捷运维指令',
              'children': [
                {
                  'type': 'row',
                  'spacing': 8,
                  'children': [
                    {
                      'type': 'button',
                      'label': '仓库状态速览',
                      'icon': 'terminal',
                      'variant': 'primary',
                      'flex': 1,
                      'action': {
                        'type': 'dsh_prompt',
                        'value': '请帮我快速检查当前工作区的 git status、最近 5 条提交记录以及是否存在未解决的构建错误。',
                      },
                    },
                    {
                      'type': 'button',
                      'label': '主机连接设置',
                      'icon': 'gear',
                      'variant': 'secondary',
                      'flex': 1,
                      'action': {'type': 'open_host_settings'},
                    },
                  ],
                },
              ],
            },
          ],
        },
      ),
    },
  ),
];

// =============================================================================
// Phase 3-C: Multi-Entrypoint Registry & Remote Resource Metadata Helpers
// =============================================================================

/// Standard iOS Scripting / WidgetKit widget families supported by `widget.tsx`.
const List<String> kScriptingWidgetFamilies = <String>[
  'systemSmall',
  'systemMedium',
  'systemLarge',
  'accessoryCircular',
  'accessoryRectangular',
  'accessoryInline',
];

/// Canonical logical display dimensions (pt) for each supported Widget family.
const Map<String, Map<String, double>> kScriptingWidgetFamilySizes = <String, Map<String, double>>{
  'systemSmall': <String, double>{'width': 170.0, 'height': 170.0},
  'systemMedium': <String, double>{'width': 364.0, 'height': 170.0},
  'systemLarge': <String, double>{'width': 364.0, 'height': 382.0},
  'systemExtraLarge': <String, double>{'width': 716.0, 'height': 382.0},
  'accessoryCircular': <String, double>{'width': 76.0, 'height': 76.0},
  'accessoryRectangular': <String, double>{'width': 172.0, 'height': 76.0},
  'accessoryInline': <String, double>{'width': 257.0, 'height': 26.0},
};

/// Standard entrypoint categories inside a `.scripting` Mini-App package.
enum MiniAppEntrypointKind {
  main,
  widget,
  intent,
  assistantTool,
  liveActivity,
  controlWidget,
}

/// Standardized descriptor for an AI-callable tool exposed by `assistant_tool.tsx`.
@immutable
class MiniAppAssistantToolDescriptor {
  const MiniAppAssistantToolDescriptor({
    required this.appId,
    required this.appName,
    required this.entryFile,
    required this.name,
    this.description = '',
    this.parametersSchema = const <String, dynamic>{},
    this.requiresApproval = false,
    this.exportName,
  });

  final String appId;
  final String appName;
  final String entryFile;
  final String name;
  final String description;
  final Map<String, dynamic> parametersSchema;
  final bool requiresApproval;
  final String? exportName;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'appId': appId,
        'appName': appName,
        'entryFile': entryFile,
        'name': name,
        if (description.isNotEmpty) 'description': description,
        'parameters': parametersSchema,
        'requiresApproval': requiresApproval,
        if (exportName != null && exportName!.isNotEmpty) 'exportName': exportName,
      };
}

/// Standardized descriptor for any discovered entrypoint in a `.scripting` package.
@immutable
class MiniAppEntrypointDescriptor {
  const MiniAppEntrypointDescriptor({
    required this.appId,
    required this.appName,
    required this.kind,
    required this.filePath,
    required this.label,
    this.supportedWidgetFamilies = const <String>[],
    this.intentInputTypes = const <String>[],
    this.assistantTools = const <MiniAppAssistantToolDescriptor>[],
    this.runInBackground = false,
    this.metadata = const <String, dynamic>{},
  });

  final String appId;
  final String appName;
  final MiniAppEntrypointKind kind;
  final String filePath;
  final String label;
  final List<String> supportedWidgetFamilies;
  final List<String> intentInputTypes;
  final List<MiniAppAssistantToolDescriptor> assistantTools;
  final bool runInBackground;
  final Map<String, dynamic> metadata;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'appId': appId,
        'appName': appName,
        'kind': kind.name,
        'filePath': filePath,
        'label': label,
        if (supportedWidgetFamilies.isNotEmpty)
          'supportedWidgetFamilies': supportedWidgetFamilies,
        if (intentInputTypes.isNotEmpty) 'intentInputTypes': intentInputTypes,
        if (assistantTools.isNotEmpty)
          'assistantTools': [for (final t in assistantTools) t.toJson()],
        'runInBackground': runInBackground,
        if (metadata.isNotEmpty) 'metadata': metadata,
      };
}

/// Normalized `remoteResource` metadata read from `script.json` or `scriptingMeta`.
@immutable
class MiniAppRemoteResourceSpec {
  const MiniAppRemoteResourceSpec({
    required this.url,
    this.autoUpdateInterval,
    this.version,
    this.hash,
    this.etag,
    this.extra = const <String, dynamic>{},
  });

  final String url;
  final num? autoUpdateInterval;
  final String? version;
  final String? hash;
  final String? etag;
  final Map<String, dynamic> extra;

  Map<String, dynamic> toJson() => <String, dynamic>{
        ...extra,
        'url': url,
        if (autoUpdateInterval != null) 'autoUpdateInterval': autoUpdateInterval,
        if (version != null) 'version': version,
        if (hash != null) 'hash': hash,
        if (etag != null) 'etag': etag,
      };
}

/// Multi-entrypoint discovery, `AssistantTool` metadata extraction, and `remoteResource`
/// URL/SSRF validation helpers for `.scripting` Mini-App packages.
abstract final class MiniAppEntrypointRegistry {
  static const List<String> _codeExts = <String>['tsx', 'ts', 'jsx', 'js', 'mjs', 'cjs'];

  static String _normalizePath(String path) =>
      path.trim().replaceAll('\\', '/').replaceFirst(RegExp(r'^\./'), '');

  static Map<String, dynamic> _parseScriptJson(
    GbMiniAppPackage pkg,
    Map<String, String> files,
  ) {
    final raw = files['script.json'];
    if (raw != null && raw.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          return Map<String, dynamic>.from(decoded);
        }
      } catch (_) {}
    }
    return Map<String, dynamic>.from(pkg.scriptingMeta);
  }

  static String? _findFileByStems(Map<String, String> files, List<String> stems) {
    for (final stem in stems) {
      for (final ext in _codeExts) {
        final target = '$stem.$ext';
        for (final entry in files.entries) {
          if (_normalizePath(entry.key).toLowerCase() == target &&
              entry.value.trim().isNotEmpty) {
            return entry.key;
          }
        }
      }
    }
    return null;
  }

  static List<String> _findAllFilesByStems(Map<String, String> files, List<String> stems) {
    final found = <String>[];
    final seen = <String>{};
    for (final stem in stems) {
      for (final ext in _codeExts) {
        final target = '$stem.$ext';
        for (final entry in files.entries) {
          final norm = _normalizePath(entry.key).toLowerCase();
          if (norm == target && entry.value.trim().isNotEmpty && seen.add(norm)) {
            found.add(entry.key);
          }
        }
      }
    }
    return found;
  }

  /// Scans [pkg] (or [overrideFiles]) for all standard `.scripting` entrypoints:
  /// `index.tsx`/`index.ts`, `widget.tsx`, `intent.tsx`/`app_intents.tsx`,
  /// `assistant_tool.tsx`, `live_activity.tsx`, and `control_widget.tsx`.
  static List<MiniAppEntrypointDescriptor> discoverEntrypoints(
    GbMiniAppPackage pkg, {
    Map<String, String>? overrideFiles,
  }) {
    final files = overrideFiles ?? pkg.files;
    if (files.isEmpty) return const <MiniAppEntrypointDescriptor>[];

    final manifest = _parseScriptJson(pkg, files);
    final runInBackground = manifest['runInBackground'] == true;
    final rawIntentTypes = manifest['intentInputTypes'];
    final intentInputTypes = <String>[
      if (rawIntentTypes is List)
        for (final item in rawIntentTypes)
          if (item.toString().trim().isNotEmpty) item.toString().trim(),
    ];

    final results = <MiniAppEntrypointDescriptor>[];
    final seenNormalized = <String>{};

    // 1. Main app entrypoint (`index.tsx` / `index.ts` / `main.*` / declared non-extension entryFile)
    String? mainFile = _findFileByStems(files, const <String>['index', 'main', 'app']);
    if (mainFile == null &&
        pkg.entryFile.trim().isNotEmpty &&
        !ScriptingPackageImporter.isExtensionOnly(pkg.entryFile) &&
        !_normalizePath(pkg.entryFile).toLowerCase().startsWith('widget.') &&
        files[pkg.entryFile]?.trim().isNotEmpty == true) {
      mainFile = pkg.entryFile;
    }
    if (mainFile != null && seenNormalized.add(_normalizePath(mainFile).toLowerCase())) {
      results.add(
        MiniAppEntrypointDescriptor(
          appId: pkg.id,
          appName: pkg.name,
          kind: MiniAppEntrypointKind.main,
          filePath: mainFile,
          label: '主应用入口',
          runInBackground: runInBackground,
        ),
      );
    }

    // 2. Home Screen Widget entrypoint (`widget.tsx` / `widget.ts` / `pkg.widgetFile`)
    String? widgetFile = _findFileByStems(files, const <String>['widget']);
    if (widgetFile == null &&
        pkg.widgetFile != null &&
        files[pkg.widgetFile!]?.trim().isNotEmpty == true) {
      widgetFile = pkg.widgetFile;
    }
    if (widgetFile != null && seenNormalized.add(_normalizePath(widgetFile).toLowerCase())) {
      final declaredFamilies = _parseWidgetFamilies(manifest, files[widgetFile] ?? '');
      results.add(
        MiniAppEntrypointDescriptor(
          appId: pkg.id,
          appName: pkg.name,
          kind: MiniAppEntrypointKind.widget,
          filePath: widgetFile,
          label: '桌面小组件',
          supportedWidgetFamilies: declaredFamilies,
          runInBackground: true,
        ),
      );
    }

    // 3. Headless Shortcuts / App Intents (`intent.tsx` / `app_intents.tsx`)
    final intentFiles = _findAllFilesByStems(files, const <String>['intent', 'app_intents']);
    for (final intentFile in intentFiles) {
      if (!seenNormalized.add(_normalizePath(intentFile).toLowerCase())) continue;
      final isAppIntents = _normalizePath(intentFile).toLowerCase().startsWith('app_intents.');
      results.add(
        MiniAppEntrypointDescriptor(
          appId: pkg.id,
          appName: pkg.name,
          kind: MiniAppEntrypointKind.intent,
          filePath: intentFile,
          label: isAppIntents ? 'App Intents 快捷指令' : '无头快捷指令',
          intentInputTypes: intentInputTypes,
          runInBackground: true,
        ),
      );
    }

    // 4. AI Assistant Tool (`assistant_tool.tsx` / `assistant_tool.ts`)
    final toolFile = _findFileByStems(files, const <String>['assistant_tool']);
    if (toolFile != null && seenNormalized.add(_normalizePath(toolFile).toLowerCase())) {
      final tools = _extractAssistantToolsFromSource(
        appId: pkg.id,
        appName: pkg.name,
        entryFile: toolFile,
        source: files[toolFile] ?? '',
        manifest: manifest,
      );
      results.add(
        MiniAppEntrypointDescriptor(
          appId: pkg.id,
          appName: pkg.name,
          kind: MiniAppEntrypointKind.assistantTool,
          filePath: toolFile,
          label: 'AI 助手工具',
          assistantTools: tools,
          runInBackground: true,
        ),
      );
    }

    // 5. Live Activity (`live_activity.tsx` / `alarm_live_activity.tsx`)
    final liveFiles =
        _findAllFilesByStems(files, const <String>['live_activity', 'alarm_live_activity']);
    for (final liveFile in liveFiles) {
      if (!seenNormalized.add(_normalizePath(liveFile).toLowerCase())) continue;
      results.add(
        MiniAppEntrypointDescriptor(
          appId: pkg.id,
          appName: pkg.name,
          kind: MiniAppEntrypointKind.liveActivity,
          filePath: liveFile,
          label: '实时活动',
          runInBackground: true,
        ),
      );
    }

    // 6. Control Center Widget (`control_widget.tsx` / `control_widget_toggle.tsx` / `control_widget_button.tsx`)
    final controlFiles = _findAllFilesByStems(
      files,
      const <String>['control_widget', 'control_widget_toggle', 'control_widget_button'],
    );
    for (final controlFile in controlFiles) {
      if (!seenNormalized.add(_normalizePath(controlFile).toLowerCase())) continue;
      results.add(
        MiniAppEntrypointDescriptor(
          appId: pkg.id,
          appName: pkg.name,
          kind: MiniAppEntrypointKind.controlWidget,
          filePath: controlFile,
          label: '控制中心组件',
          runInBackground: true,
        ),
      );
    }

    return results;
  }

  static List<String> _parseWidgetFamilies(Map<String, dynamic> manifest, String source) {
    final out = <String>[];
    final raw = manifest['widgetFamilies'] ?? manifest['supportedFamilies'];
    if (raw is List) {
      for (final item in raw) {
        final fam = item.toString().trim();
        if (kScriptingWidgetFamilySizes.containsKey(fam) && !out.contains(fam)) {
          out.add(fam);
        }
      }
    }
    if (out.isEmpty) {
      final headerMatch = RegExp(r'@widgetFamilies\s+([^\r\n]+)').firstMatch(source);
      if (headerMatch != null) {
        for (final part in headerMatch.group(1)!.split(RegExp(r'[,\s]+'))) {
          final fam = part.trim();
          if (kScriptingWidgetFamilySizes.containsKey(fam) && !out.contains(fam)) {
            out.add(fam);
          }
        }
      }
    }
    return out.isNotEmpty ? out : kScriptingWidgetFamilies;
  }

  /// Extracts statically declared `AssistantTool` descriptors from [pkg].
  static List<MiniAppAssistantToolDescriptor> discoverAssistantTools(
    GbMiniAppPackage pkg, {
    Map<String, String>? overrideFiles,
  }) {
    final out = <MiniAppAssistantToolDescriptor>[];
    for (final ep in discoverEntrypoints(pkg, overrideFiles: overrideFiles)) {
      if (ep.kind == MiniAppEntrypointKind.assistantTool) {
        out.addAll(ep.assistantTools);
      }
    }
    return out;
  }

  static List<MiniAppAssistantToolDescriptor> _extractAssistantToolsFromSource({
    required String appId,
    required String appName,
    required String entryFile,
    required String source,
    required Map<String, dynamic> manifest,
  }) {
    final byName = <String, MiniAppAssistantToolDescriptor>{};

    // 1. Optional manifest declarations in `script.json` -> `assistantTools`
    final rawManifestTools = manifest['assistantTools'];
    if (rawManifestTools is List) {
      for (final item in rawManifestTools) {
        if (item is! Map) continue;
        final name = (item['name'] ?? item['id'] ?? '').toString().trim();
        if (name.isEmpty) continue;
        final desc = (item['description'] ?? '').toString().trim();
        final params = item['parameters'] is Map
            ? Map<String, dynamic>.from(item['parameters'] as Map)
            : const <String, dynamic>{};
        byName[name] = MiniAppAssistantToolDescriptor(
          appId: appId,
          appName: appName,
          entryFile: entryFile,
          name: name,
          description: desc,
          parametersSchema: params,
          requiresApproval: item['requiresApproval'] == true || item['approval'] == true,
          exportName: item['exportName']?.toString().trim(),
        );
      }
    }

    // 2. `AssistantTool.registerExecuteTool("toolName", ...)` / `registerExecuteToolWithApproval(...)`
    final regStringRe = RegExp(
      r'AssistantTool\.(registerExecuteTool(?:WithApproval)?)\s*\(\s*(?:"([^"]+)"|'
      "'"
      r"([^']+)'"
      r')',
      multiLine: true,
    );
    for (final m in regStringRe.allMatches(source)) {
      final method = m.group(1) ?? '';
      final name = (m.group(2) ?? m.group(3) ?? '').trim();
      if (name.isEmpty) continue;
      final requiresApproval = method.endsWith('WithApproval');
      byName.putIfAbsent(
        name,
        () => MiniAppAssistantToolDescriptor(
          appId: appId,
          appName: appName,
          entryFile: entryFile,
          name: name,
          requiresApproval: requiresApproval,
        ),
      );
    }

    // 3. Object-style `AssistantTool.registerExecuteTool({ name: "...", description: "...", ... })`
    final regObjRe = RegExp(
      r'AssistantTool\.(registerExecuteTool(?:WithApproval)?)\s*\(\s*\{([\s\S]{1,1600}?)\}',
      multiLine: true,
    );
    for (final m in regObjRe.allMatches(source)) {
      final method = m.group(1) ?? '';
      final body = m.group(2) ?? '';
      final name = _extractJsStringProp(body, 'name') ?? _extractJsStringProp(body, 'id');
      if (name == null || name.isEmpty) continue;
      final desc = _extractJsStringProp(body, 'description') ?? '';
      final requiresApproval =
          method.endsWith('WithApproval') || RegExp(r'requiresApproval\s*:\s*true').hasMatch(body);
      byName[name] = MiniAppAssistantToolDescriptor(
        appId: appId,
        appName: appName,
        entryFile: entryFile,
        name: name,
        description: desc,
        requiresApproval: requiresApproval,
      );
    }

    // 4. Named exported functions `export [async] function toolName(...)`
    final exportFnRe = RegExp(
      r'export\s+(?:async\s+)?function\s+([A-Za-z_$][A-Za-z0-9_$]*)\s*\(',
      multiLine: true,
    );
    for (final m in exportFnRe.allMatches(source)) {
      final fnName = m.group(1)!.trim();
      if (fnName == 'default') continue;
      byName.putIfAbsent(
        fnName,
        () => MiniAppAssistantToolDescriptor(
          appId: appId,
          appName: appName,
          entryFile: entryFile,
          name: fnName,
          exportName: fnName,
        ),
      );
    }

    return byName.values.toList(growable: false);
  }

  static String? _extractJsStringProp(String objectBody, String propName) {
    final re = RegExp(
      '(?:["\']?)$propName(?:["\']?)\\s*:\\s*(?:"([^"\\\\]*(?:\\\\.[^"\\\\]*)*)"|\'([^\'\\\\]*(?:\\\\.[^\'\\\\]*)*)\')',
    );
    final m = re.firstMatch(objectBody);
    if (m == null) return null;
    final raw = m.group(1) ?? m.group(2);
    return raw?.replaceAll(r'\"', '"').replaceAll(r"\'", "'").trim();
  }

  /// Reads `remoteResource` metadata (`url`, `autoUpdateInterval`, `version`, `hash`, `etag`)
  /// from `script.json` (highest priority) or `pkg.scriptingMeta['remoteResource']`.
  static MiniAppRemoteResourceSpec? readRemoteResource(
    GbMiniAppPackage pkg, {
    Map<String, String>? overrideFiles,
  }) {
    final files = overrideFiles ?? pkg.files;
    final manifest = _parseScriptJson(pkg, files);
    final raw = manifest['remoteResource'] ?? pkg.scriptingMeta['remoteResource'];
    final parsed = ScriptingRemoteResource.tryParse(raw);
    if (parsed == null) return null;

    final rawMap = raw is Map ? Map<String, dynamic>.from(raw) : const <String, dynamic>{};
    final remoteVersion = rawMap['version']?.toString().trim();
    final manifestVersion = manifest['version']?.toString().trim();
    final effectiveVersion = (remoteVersion != null && remoteVersion.isNotEmpty)
        ? remoteVersion
        : (manifestVersion != null && manifestVersion.isNotEmpty)
            ? manifestVersion
            : (pkg.version.trim().isNotEmpty ? pkg.version.trim() : null);
    final etag = rawMap['etag']?.toString().trim();
    return MiniAppRemoteResourceSpec(
      url: parsed.url,
      autoUpdateInterval: parsed.autoUpdateInterval,
      version: effectiveVersion,
      hash: parsed.hash,
      etag: (etag != null && etag.isNotEmpty) ? etag : null,
      extra: parsed.extra,
    );
  }

  /// Validates that [rawUrl] is a strict `https://` public URL and rejects all
  /// loopback, RFC1918 private, CGNAT, link-local, metadata, and internal hosts.
  ///
  /// Throws [StateError] when blocked by SSRF policy, or [ArgumentError] on malformed URLs.
  static Uri validateRemoteResourceUrl(String rawUrl) {
    final trimmed = rawUrl.trim();
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasScheme) {
      throw ArgumentError('无效的 remoteResource.url：$rawUrl');
    }
    if (uri.scheme.toLowerCase() != 'https') {
      throw StateError('安全策略拦截：remoteResource.url 必须使用 HTTPS 协议（收到 ${uri.scheme}://）');
    }
    if (uri.host.trim().isEmpty) {
      throw ArgumentError('无效的 remoteResource.url：$rawUrl');
    }
    if (uri.userInfo.isNotEmpty) {
      throw StateError('安全策略拦截：remoteResource.url 禁止包含内嵌认证信息');
    }
    if (isPrivateOrLoopbackHost(uri.host)) {
      throw StateError('安全策略拦截：禁止 remoteResource 访问环回、内网或链路本地地址 (${uri.host})');
    }
    return uri;
  }

  /// Returns `true` if [rawHost] identifies a loopback, RFC1918 private, CGNAT,
  /// link-local, cloud metadata, multicast, ULA, or internal hostname.
  static bool isPrivateOrLoopbackHost(String rawHost) {
    var host = rawHost.trim().toLowerCase();
    if (host.startsWith('[') && host.endsWith(']') && host.length >= 2) {
      host = host.substring(1, host.length - 1);
    }
    final zoneIdx = host.indexOf('%');
    if (zoneIdx >= 0) {
      host = host.substring(0, zoneIdx);
    }
    while (host.endsWith('.')) {
      host = host.substring(0, host.length - 1);
    }
    if (host.isEmpty) return true;

    const blockedNames = <String>{
      'localhost',
      'ip6-localhost',
      'ip6-loopback',
      'broadcasthost',
      'metadata',
      'metadata.google.internal',
      'metadata.goog',
    };
    if (blockedNames.contains(host)) return true;
    if (host.endsWith('.localhost') ||
        host.endsWith('.local') ||
        host.endsWith('.internal') ||
        host.endsWith('.lan') ||
        host.endsWith('.home.arpa') ||
        host.endsWith('.localdomain')) {
      return true;
    }

    final ipv4 = _tryParseIpv4Bytes(host);
    if (ipv4 != null) {
      return _isBlockedIpv4(ipv4);
    }

    if (host.contains(':')) {
      try {
        final v6 = Uri.parseIPv6Address(host);
        return _isBlockedIpv6(v6);
      } catch (_) {
        return true;
      }
    }

    return false;
  }

  static List<int>? _tryParseIpv4Bytes(String host) {
    // Handle standard dotted-quad IPv4 (including leading-zero/octal/hex segments).
    final parts = host.split('.');
    if (parts.length == 4) {
      final out = <int>[];
      for (final p in parts) {
        if (p.isEmpty) return null;
        final val = _parseIpv4Segment(p);
        if (val == null || val < 0 || val > 255) return null;
        out.add(val);
      }
      return out;
    }
    // Handle single integer / hex IPv4 literal (e.g. `2130706433` or `0x7f000001`).
    if (parts.length == 1 && RegExp(r'^(?:0x[0-9a-f]+|\d+)$').hasMatch(host)) {
      final val = host.startsWith('0x')
          ? int.tryParse(host.substring(2), radix: 16)
          : int.tryParse(host);
      if (val != null && val >= 0 && val <= 0xFFFFFFFF) {
        return <int>[
          (val >> 24) & 0xFF,
          (val >> 16) & 0xFF,
          (val >> 8) & 0xFF,
          val & 0xFF,
        ];
      }
    }
    return null;
  }

  static int? _parseIpv4Segment(String segment) {
    if (segment.startsWith('0x')) {
      return int.tryParse(segment.substring(2), radix: 16);
    }
    if (segment.length > 1 && segment.startsWith('0') && RegExp(r'^[0-7]+$').hasMatch(segment)) {
      return int.tryParse(segment, radix: 8);
    }
    return int.tryParse(segment);
  }

  static bool _isBlockedIpv4(List<int> b) {
    final a = b[0];
    final c = b[1];
    if (a == 0) return true; // 0.0.0.0/8 unspecified
    if (a == 10) return true; // 10.0.0.0/8 RFC1918 private
    if (a == 100 && c >= 64 && c <= 127) return true; // 100.64.0.0/10 CGNAT
    if (a == 127) return true; // 127.0.0.0/8 loopback
    if (a == 169 && c == 254) return true; // 169.254.0.0/16 link-local / cloud metadata
    if (a == 172 && c >= 16 && c <= 31) return true; // 172.16.0.0/12 RFC1918 private
    if (a == 192 && c == 168) return true; // 192.168.0.0/16 RFC1918 private
    if (a == 192 && c == 0 && b[2] == 0) return true; // 192.0.0.0/24 IETF protocol assignments
    if (a == 198 && (c == 18 || c == 19)) return true; // 198.18.0.0/15 benchmark private
    if (a >= 224) return true; // 224.0.0.0/4 multicast + 240.0.0.0/4 reserved/broadcast
    return false;
  }

  static bool _isBlockedIpv6(List<int> b) {
    if (b.length != 16) return true;
    final allZero = b.every((x) => x == 0);
    if (allZero) return true; // ::
    final isLoopback = b[15] == 1 && b.sublist(0, 15).every((x) => x == 0);
    if (isLoopback) return true; // ::1
    if ((b[0] & 0xFE) == 0xFC) return true; // fc00::/7 ULA private
    if (b[0] == 0xFE && (b[1] & 0xC0) == 0x80) return true; // fe80::/10 link-local
    if (b[0] == 0xFF) return true; // ff00::/8 multicast
    // IPv4-mapped IPv6 `::ffff:a.b.c.d`
    final isV4Mapped =
        b.sublist(0, 10).every((x) => x == 0) && b[10] == 0xFF && b[11] == 0xFF;
    if (isV4Mapped) {
      return _isBlockedIpv4(b.sublist(12, 16));
    }
    // IPv4-compatible `::a.b.c.d`
    final isV4Compat = b.sublist(0, 12).every((x) => x == 0);
    if (isV4Compat) {
      return _isBlockedIpv4(b.sublist(12, 16));
    }
    // NAT64 well-known prefix `64:ff9b::/96`
    final isNat64 = b[0] == 0x00 &&
        b[1] == 0x64 &&
        b[2] == 0xFF &&
        b[3] == 0x9B &&
        b.sublist(4, 12).every((x) => x == 0);
    if (isNat64) {
      return _isBlockedIpv4(b.sublist(12, 16));
    }
    return false;
  }

  /// Converts any [List<int>] into a [Uint8List] without copying when already typed.
  static Uint8List toUint8List(List<int> bytes) =>
      bytes is Uint8List ? bytes : Uint8List.fromList(bytes);

  /// Fetches a validated HTTPS `remoteResource` URL through GrassBag's SSRF-hardened
  /// [miniAppHttpFetch] transport, re-validating the final post-redirect URL as well.
  static Future<MiniAppHttpResponse> fetchRemoteResourceBytes(
    String url, {
    Map<String, String> headers = const <String, String>{},
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final validated = validateRemoteResourceUrl(url);
    final resp = await miniAppHttpFetch(
      validated.toString(),
      method: 'GET',
      scriptImport: true,
      headers: headers,
      timeout: timeout,
    );
    if (resp.url.trim().isNotEmpty) {
      validateRemoteResourceUrl(resp.url);
    }
    return resp;
  }
}
