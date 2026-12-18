import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/services/native_bridge.dart';
import 'package:grassbag/ui_adapter/mini_app_import_plan.dart';
import 'package:grassbag/ui_adapter/mini_app_io.dart';
import 'package:grassbag/ui_adapter/mini_app_permissions.dart';
import 'package:grassbag/ui_adapter/mini_app_registry.dart';
import 'package:grassbag/ui_adapter/ui_protocol.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

const _kNativeChannel = MethodChannel('dev.grassbag/native');

/// Simulates browser `localStorage` with a strict UTF-8 byte quota that throws
/// `QuotaExceededError` whenever a write would push total stored bytes over [maxBytes].
class _QuotaBoundPreferencesStore extends InMemorySharedPreferencesStore {
  _QuotaBoundPreferencesStore({required this.maxBytes}) : super.empty();

  int maxBytes;
  final Map<String, Object> _backing = <String, Object>{};
  int quotaFailures = 0;

  int get totalStoredBytes {
    var sum = 0;
    for (final entry in _backing.entries) {
      sum += utf8.encode(entry.key).length;
      sum += utf8.encode(entry.value.toString()).length;
    }
    return sum;
  }

  bool containsRawKey(String key) => _backing.containsKey(key);

  @override
  Future<Map<String, Object>> getAll() async => Map<String, Object>.from(_backing);

  @override
  Future<bool> remove(String key) async {
    _backing.remove(key);
    return super.remove(key);
  }

  @override
  Future<bool> clear() async {
    _backing.clear();
    return super.clear();
  }

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    final prevVal = _backing[key];
    final prevBytes =
        prevVal == null ? 0 : utf8.encode(key).length + utf8.encode(prevVal.toString()).length;
    final nextBytes = utf8.encode(key).length + utf8.encode(value.toString()).length;
    final projected = totalStoredBytes - prevBytes + nextBytes;
    if (projected > maxBytes) {
      quotaFailures++;
      throw PlatformException(
        code: 'QuotaExceededError',
        message: 'Setting the value of "$key" exceeded the quota ($projected > $maxBytes).',
      );
    }
    _backing[key] = value;
    return super.setValue(valueType, key, value);
  }
}

GbMiniAppPackage _makeScriptingApp(
  String id, {
  String? name,
  String version = '1.0.0',
  int extraPayloadChars = 0,
}) {
  final padding = extraPayloadChars > 0 ? '// ${'P' * extraPayloadChars}\n' : '';
  return GbMiniAppPackage(
    id: id,
    name: name ?? '小程序 $id',
    subtitle: '版本 $version',
    version: version,
    runtimeKind: GbMiniAppRuntimeKind.scripting,
    initialPage: 'home',
    pages: const <String, GbMiniAppPageSpec>{},
    files: <String, String>{
      'index.tsx':
          '${padding}import { Text } from "scripting";\nexport default function App() { return <Text>$id-$version</Text>; }\n',
    },
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final storage = GrassBagStorage.instance;
  final registry = GbMiniAppRegistry.instance;
  final permissions = GbMiniAppPermissionManager.instance;

  group('MINI-1: Native per-appId sharding, 20+ incremental updates & filename safety', () {
    late Map<String, String> diskFiles;
    late List<String> writtenFiles;
    late List<String> deletedFiles;

    setUp(() {
      diskFiles = <String, String>{};
      writtenFiles = <String>[];
      deletedFiles = <String>[];
      SharedPreferences.setMockInitialValues(<String, Object>{});
      storage.resetCacheForTest();
      registry.resetForTest();
      permissions.resetForTest();
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      GrassBagNativeBridge.instance.setPluginVerifiedForTest(true);
      messenger.setMockMethodCallHandler(_kNativeChannel, (call) async {
        final args = call.arguments is Map
            ? Map<Object?, Object?>.from(call.arguments as Map)
            : const <Object?, Object?>{};
        switch (call.method) {
          case 'storage.readJson':
            return diskFiles[args['name']?.toString() ?? ''];
          case 'storage.writeJson':
            final name = args['name']?.toString() ?? '';
            final data = args['data']?.toString() ?? '';
            writtenFiles.add(name);
            diskFiles[name] = data;
            return true;
          case 'storage.deleteJson':
            final name = args['name']?.toString() ?? '';
            deletedFiles.add(name);
            diskFiles.remove(name);
            return true;
          case 'miniapp.retireHome':
          case 'vault.delete':
            return true;
        }
        return null;
      });
    });

    tearDown(() {
      messenger.setMockMethodCallHandler(_kNativeChannel, null);
      debugDefaultTargetPlatformOverride = null;
      GrassBagNativeBridge.instance.setPluginVerifiedForTest(false);
      storage.resetCacheForTest();
      registry.resetForTest();
      permissions.resetForTest();
    });

    test('miniAppShardFileName is deterministic, collision-free, and valid on Android/iOS/macOS',
        () {
      final androidSafeRe = RegExp(r'^[A-Za-z0-9._-]+\.json$');
      final samples = <String>[
        'simple-app-1',
        'gb-import-0123456789abcdef0123456789abcdef',
        'very-long-app-id-${'a' * 120}',
        '../../etc/passwd',
        'foo/bar',
        'foo_bar',
        '我的中文小程序_🚀',
        '....hidden',
        '',
      ];
      final names = <String>{};
      for (final id in samples) {
        final file = GrassBagStorage.miniAppShardFileName(id);
        expect(file.startsWith('miniapp_'), isTrue, reason: '$id -> $file');
        expect(file.endsWith('.json'), isTrue, reason: '$id -> $file');
        expect(file.length, lessThanOrEqualTo(64), reason: '$id -> $file');
        expect(androidSafeRe.hasMatch(file), isTrue, reason: '$id -> $file');
        expect(file.contains('..'), isFalse, reason: '$id -> $file');
        expect(file.startsWith('.'), isFalse, reason: '$id -> $file');
        expect(names.add(file), isTrue, reason: 'Collision detected for $id -> $file');
      }
      // Deterministic across repeated calls.
      expect(
        GrassBagStorage.miniAppShardFileName('foo/bar'),
        GrassBagStorage.miniAppShardFileName('foo/bar'),
      );
    });

    test('25 custom mini-apps persist to shards; single-app update rewrites only 1 shard + index',
        () async {
      // Install 25 apps (including large >32 KiB payloads).
      for (var i = 0; i < 25; i++) {
        await registry.upsertCustomApp(
          _makeScriptingApp(
            'app-$i',
            extraPayloadChars: i % 5 == 0 ? 40 * 1024 : 256,
          ),
        );
      }

      // 25 shard files + 1 index file on native disk, and ZERO SharedPreferences bloat!
      expect(diskFiles.containsKey('miniapps_index_v1.json'), isTrue);
      expect(diskFiles.length, 26);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.containsKey('grassbag_mini_apps_v1'), isFalse);

      // Verify 32 KiB isolate threshold estimator on large vs small payloads.
      expect(
        GrassBagStorage.exceedsIsolateJsonThreshold(registry.findById('app-0')!.toJson()),
        isTrue,
      );
      expect(
        GrassBagStorage.exceedsIsolateJsonThreshold(registry.findById('app-1')!.toJson()),
        isFalse,
      );

      // Now update ONLY 1 app ('app-7') and verify strictly 2 writes (1 shard + 1 index).
      writtenFiles.clear();
      await registry.upsertCustomApp(
        _makeScriptingApp('app-7', version: '2.0.0', extraPayloadChars: 40 * 1024),
      );
      expect(writtenFiles, <String>[
        GrassBagStorage.miniAppShardFileName('app-7'),
        'miniapps_index_v1.json',
      ]);

      // Cold restart reload: verify all 25 apps restore in exact order with updated 'app-7' first.
      storage.resetCacheForTest();
      registry.resetForTest();
      await registry.ensureLoaded();
      expect(registry.customApps, hasLength(25));
      expect(registry.customApps.first.id, 'app-7');
      expect(registry.customApps.first.version, '2.0.0');
      expect(registry.findById('app-0')?.files['index.tsx'], contains('P' * 1024));
      expect(registry.findById('app-24')?.version, '1.0.0');

      // Direct saveCustomMiniApps diffing also skips unchanged shards.
      writtenFiles.clear();
      final allJson = [for (final a in registry.customApps) a.toJson()];
      allJson[3] = <String, dynamic>{...allJson[3], 'version': '3.0.0'};
      final changedId = allJson[3]['id'] as String;
      await storage.saveCustomMiniApps(allJson);
      expect(writtenFiles, <String>[
        GrassBagStorage.miniAppShardFileName(changedId),
        'miniapps_index_v1.json',
      ]);
    });

    test('verified native write failure throws StateError and never falls back to SharedPreferences',
        () async {
      messenger.setMockMethodCallHandler(_kNativeChannel, (call) async {
        if (call.method == 'storage.writeJson') {
          return false;
        }
        return null;
      });

      await expectLater(
        registry.upsertCustomApp(_makeScriptingApp('fail-app')),
        throwsStateError,
      );
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.containsKey('grassbag_mini_apps_v1'), isFalse);
      expect(registry.findById('fail-app'), isNull);
    });
  });

  group('MINI-1: Legacy single-key migration & verified-native read guard', () {
    late Map<String, String> diskFiles;

    setUp(() {
      diskFiles = <String, String>{};
      SharedPreferences.setMockInitialValues(<String, Object>{});
      storage.resetCacheForTest();
      registry.resetForTest();
      permissions.resetForTest();
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      GrassBagNativeBridge.instance.setPluginVerifiedForTest(true);
      messenger.setMockMethodCallHandler(_kNativeChannel, (call) async {
        final args = call.arguments is Map
            ? Map<Object?, Object?>.from(call.arguments as Map)
            : const <Object?, Object?>{};
        switch (call.method) {
          case 'storage.readJson':
            return diskFiles[args['name']?.toString() ?? ''];
          case 'storage.writeJson':
            diskFiles[args['name']?.toString() ?? ''] = args['data']?.toString() ?? '';
            return true;
          case 'storage.deleteJson':
            diskFiles.remove(args['name']?.toString() ?? '');
            return true;
        }
        return null;
      });
    });

    tearDown(() {
      messenger.setMockMethodCallHandler(_kNativeChannel, null);
      debugDefaultTargetPlatformOverride = null;
      GrassBagNativeBridge.instance.setPluginVerifiedForTest(false);
      storage.resetCacheForTest();
      registry.resetForTest();
      permissions.resetForTest();
    });

    test('migrates 22 legacy SharedPreferences mini-apps to shards and cleans up legacy key',
        () async {
      final legacyApps = [
        for (var i = 0; i < 22; i++) _makeScriptingApp('legacy-$i', version: '1.$i.0').toJson(),
      ];
      SharedPreferences.setMockInitialValues(<String, Object>{
        'grassbag_mini_apps_v1': jsonEncode(legacyApps),
      });
      storage.resetCacheForTest();

      await registry.ensureLoaded();
      expect(registry.customApps, hasLength(22));
      expect(registry.customApps.first.id, 'legacy-0');
      expect(registry.customApps.last.id, 'legacy-21');

      // Shards and index are populated, and legacy SharedPreferences key is removed!
      expect(diskFiles.containsKey('miniapps_index_v1.json'), isTrue);
      expect(diskFiles.length, 23);
      for (var i = 0; i < 22; i++) {
        expect(diskFiles.containsKey(GrassBagStorage.miniAppShardFileName('legacy-$i')), isTrue);
      }
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.containsKey('grassbag_mini_apps_v1'), isFalse);

      // Cold reload reads cleanly from shards alone.
      storage.resetCacheForTest();
      registry.resetForTest();
      await registry.ensureLoaded();
      expect(registry.customApps, hasLength(22));
      expect(registry.findById('legacy-15')?.version, '1.15.0');
    });

    test('migration write failure preserves legacy key so zero data is lost', () async {
      final legacyApps = [_makeScriptingApp('keep-safe').toJson()];
      SharedPreferences.setMockInitialValues(<String, Object>{
        'grassbag_mini_apps_v1': jsonEncode(legacyApps),
      });
      storage.resetCacheForTest();

      messenger.setMockMethodCallHandler(_kNativeChannel, (call) async {
        if (call.method == 'storage.readJson') return null;
        if (call.method == 'storage.writeJson') return false;
        return null;
      });

      final loaded = await storage.loadCustomMiniApps();
      expect(loaded, hasLength(1));
      expect(loaded.single['id'], 'keep-safe');
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.containsKey('grassbag_mini_apps_v1'), isTrue);
    });

    test('verified-native read failure / corrupt index never falls back to stale SharedPreferences',
        () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'grassbag_mini_apps_v1': jsonEncode([_makeScriptingApp('stale-zombie').toJson()]),
      });
      storage.resetCacheForTest();

      // Case 1: Native index exists but is corrupt JSON.
      diskFiles['miniapps_index_v1.json'] = '{corrupted-json';
      expect(await storage.loadCustomMiniApps(), isEmpty);

      // Case 2: Native index exists with empty ids (all apps deleted).
      diskFiles['miniapps_index_v1.json'] = jsonEncode({'v': 1, 'ids': <String>[], 'files': {}});
      expect(await storage.loadCustomMiniApps(), isEmpty);
    });
  });

  group('WEB-5: Web/non-native 384 KiB cache caps & critical-write quota eviction retry', () {
    late SharedPreferencesStorePlatform originalStore;
    late _QuotaBoundPreferencesStore quotaStore;

    setUp(() {
      originalStore = SharedPreferencesStorePlatform.instance;
      // Non-native platform (`hasNativeChannel == false`) exercises the exact Web storage path.
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      GrassBagNativeBridge.instance.setPluginVerifiedForTest(false);
      SharedPreferences.setMockInitialValues(<String, Object>{});
      quotaStore = _QuotaBoundPreferencesStore(maxBytes: 2 * 1024 * 1024);
      SharedPreferencesStorePlatform.instance = quotaStore;
      storage.resetCacheForTest();
    });

    tearDown(() {
      SharedPreferencesStorePlatform.instance = originalStore;
      debugDefaultTargetPlatformOverride = null;
      storage.resetCacheForTest();
    });

    test('offline_history trims safely to <= 384 KiB valid JSON keeping newest host/session/turns',
        () async {
      final largeHistory = <String, dynamic>{
        'old-host': <String, dynamic>{
          'savedAt': 1000,
          'sessions': <String, dynamic>{
            'old-sess': <String, dynamic>{
              'id': 'old-sess',
              'title': '旧主机对话',
              'updatedAt': 1000,
              'turns': [
                {'id': 't-old', 'assistantText': 'O' * (260 * 1024)},
              ],
            },
          },
        },
        'new-host': <String, dynamic>{
          'savedAt': 2000,
          'sessions': <String, dynamic>{
            'sess-older': <String, dynamic>{
              'id': 'sess-older',
              'title': '较旧会话',
              'updatedAt': 1500,
              'turns': [
                {'id': 't-1', 'assistantText': 'A' * (200 * 1024)},
              ],
            },
            'sess-newest': <String, dynamic>{
              'id': 'sess-newest',
              'title': '最新会话',
              'updatedAt': 2500,
              'turns': [
                for (var i = 0; i < 12; i++)
                  {
                    'id': 'turn-$i',
                    'assistantText': 'turn-$i:${'Z' * (40 * 1024)}',
                  },
              ],
            },
          },
        },
      };

      await storage.saveOfflineHistory(largeHistory);
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('grassbag_offline_history_v1');
      expect(raw, isNotNull);
      expect(utf8.encode(raw!).length, lessThanOrEqualTo(kWebCacheMaxBytes));

      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      expect(decoded.containsKey('new-host'), isTrue);
      expect(decoded.containsKey('old-host'), isFalse);
      final newSessions = (decoded['new-host'] as Map)['sessions'] as Map;
      expect(newSessions.containsKey('sess-newest'), isTrue);
      final turns = (newSessions['sess-newest'] as Map)['turns'] as List;
      expect(turns, isNotEmpty);
      expect((turns.last as Map)['id'], 'turn-11');
    });

    test('startup_snapshot trims safely to <= 384 KiB valid JSON keeping newest host & sessions',
        () async {
      final largeSnapshot = <String, dynamic>{
        'old-host': <String, dynamic>{
          'v': 2,
          'updatedAtMs': 1000,
          'activeModelId': 'old-model',
          'sessions': [
            for (var i = 0; i < 40; i++)
              {'id': 'old-$i', 'title': 'Old ${'X' * 6000}', 'updatedAt': 100 + i},
          ],
        },
        'new-host': <String, dynamic>{
          'v': 2,
          'updatedAtMs': 9000,
          'activeModelId': 'deepseek-chat',
          'modelGroups': [
            for (var g = 0; g < 10; g++)
              {
                'id': 'group-$g',
                'models': [
                  {'id': 'm-$g', 'description': 'D' * (30 * 1024)},
                ],
              },
          ],
          'sessions': [
            for (var i = 0; i < 30; i++)
              {
                'id': 'new-s-$i',
                'title': '会话 $i ${'Y' * (12 * 1024)}',
                'updatedAt': 9000 - i * 10,
              },
          ],
        },
      };

      await storage.saveStartupSnapshot(largeSnapshot);
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('grassbag_startup_snapshot_v1');
      expect(raw, isNotNull);
      expect(utf8.encode(raw!).length, lessThanOrEqualTo(kWebCacheMaxBytes));

      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      expect(decoded.containsKey('new-host'), isTrue);
      expect(decoded.containsKey('old-host'), isFalse);
      final newHost = decoded['new-host'] as Map<String, dynamic>;
      expect(newHost['activeModelId'], 'deepseek-chat');
      final keptSessions = newHost['sessions'] as List;
      expect(keptSessions, isNotEmpty);
      expect((keptSessions.first as Map)['id'], 'new-s-0');
    });

    test(
        'startup_snapshot oldest-entry eviction handles unordered, max-safe-int, tie, and timestamp-less boundaries',
        () async {
      // 1) Unordered sessions including JS max safe int (2^53 - 1 = 9007199254740991)
      //    and oldest item in the middle: oldest entries must be evicted first.
      const maxSafeJsInt = 0x1fffffffffffff; // 9007199254740991
      // Each session is ~150 KiB so 4 -> 600 KiB, 3 -> 450 KiB (> 384 KiB), 2 -> 300 KiB (<= 384 KiB).
      final blob = 'B' * (150 * 1024);
      final unorderedSnapshot = <String, dynamic>{
        'host-boundary': <String, dynamic>{
          'v': 2,
          'updatedAtMs': maxSafeJsInt,
          'sessions': [
            {'id': 'mid-ts', 'title': 'Mid $blob', 'updatedAtMs': maxSafeJsInt - 10},
            {'id': 'oldest-mid-index', 'title': 'Oldest $blob', 'updatedAtMs': -5},
            {'id': 'newest-max-safe', 'title': 'Newest $blob', 'updatedAtMs': maxSafeJsInt},
            {'id': 'second-oldest', 'title': 'Older $blob', 'updatedAt': 100},
          ],
        },
      };

      await storage.saveStartupSnapshot(unorderedSnapshot);
      final prefs = await SharedPreferences.getInstance();
      final rawUnordered = prefs.getString('grassbag_startup_snapshot_v1');
      expect(rawUnordered, isNotNull);
      expect(utf8.encode(rawUnordered!).length, lessThanOrEqualTo(kWebCacheMaxBytes));
      final keptUnordered =
          ((jsonDecode(rawUnordered) as Map<String, dynamic>)['host-boundary'] as Map)['sessions']
              as List;
      final keptIds = [for (final s in keptUnordered) (s as Map)['id']];
      expect(keptIds, contains('newest-max-safe'));
      expect(keptIds, isNot(contains('oldest-mid-index')));
      expect(keptIds, isNot(contains('second-oldest')));

      // 2) All timestamps tied at maxSafeJsInt: nullable oldestTs still picks an index and converges.
      final tiedSnapshot = <String, dynamic>{
        'host-tie': <String, dynamic>{
          'v': 2,
          'updatedAtMs': maxSafeJsInt,
          'sessions': [
            for (var i = 0; i < 5; i++)
              {'id': 'tie-$i', 'title': 'Tie $i $blob', 'updatedAtMs': maxSafeJsInt},
          ],
        },
      };
      await storage.saveStartupSnapshot(tiedSnapshot);
      final rawTied = prefs.getString('grassbag_startup_snapshot_v1');
      expect(rawTied, isNotNull);
      expect(utf8.encode(rawTied!).length, lessThanOrEqualTo(kWebCacheMaxBytes));
      final keptTied =
          ((jsonDecode(rawTied) as Map<String, dynamic>)['host-tie'] as Map)['sessions'] as List;
      expect(keptTied, isNotEmpty);
      expect((keptTied.last as Map)['id'], 'tie-4');

      // 3) Sessions with no updatedAt/updatedAtMs fall back to tail truncation keeping head entries.
      final noTsSnapshot = <String, dynamic>{
        'host-nots': <String, dynamic>{
          'v': 2,
          'sessions': [
            for (var i = 0; i < 6; i++) {'id': 'nots-$i', 'title': 'NoTs $i $blob'},
          ],
        },
      };
      await storage.saveStartupSnapshot(noTsSnapshot);
      final rawNoTs = prefs.getString('grassbag_startup_snapshot_v1');
      expect(rawNoTs, isNotNull);
      expect(utf8.encode(rawNoTs!).length, lessThanOrEqualTo(kWebCacheMaxBytes));
      final keptNoTs =
          ((jsonDecode(rawNoTs) as Map<String, dynamic>)['host-nots'] as Map)['sessions'] as List;
      expect(keptNoTs, isNotEmpty);
      expect((keptNoTs.first as Map)['id'], 'nots-0');
    });

    test('storage and mini-app registry contain no JS-unsafe (>53-bit) integer literals', () {
      final maxJsSafe = BigInt.parse('9007199254740991'); // 0x1fffffffffffff
      final hexRe = RegExp(r'\b0[xX][0-9a-fA-F_]+\b');
      final decRe = RegExp(r'(?<![.\w])\d{15,}(?![.\w])');
      const relativePaths = <String>[
        'lib/data/grassbag_storage.dart',
        'lib/ui_adapter/mini_app_registry.dart',
        'lib/ui_adapter/mini_app_io_io.dart',
        'lib/ui_adapter/mini_app_io_web.dart',
        'lib/ui_adapter/mini_app_io_stub.dart',
      ];

      for (final rel in relativePaths) {
        final file = File(rel).existsSync() ? File(rel) : File('app/$rel');
        expect(file.existsSync(), isTrue, reason: 'Expected source file to exist: $rel');
        final lines = file.readAsLinesSync();
        for (var i = 0; i < lines.length; i++) {
          final line = lines[i];
          for (final match in hexRe.allMatches(line)) {
            final raw = match.group(0)!;
            final value = BigInt.parse(raw.substring(2).replaceAll('_', ''), radix: 16);
            expect(
              value <= maxJsSafe,
              isTrue,
              reason: '$rel:${i + 1} contains JS-unsafe hex literal $raw (> 0x1fffffffffffff)',
            );
          }
          for (final match in decRe.allMatches(line)) {
            final raw = match.group(0)!;
            final value = BigInt.parse(raw);
            expect(
              value <= maxJsSafe,
              isTrue,
              reason: '$rel:${i + 1} contains JS-unsafe decimal literal $raw (> 9007199254740991)',
            );
          }
        }
      }
    });

    test('quota exhaustion auto-evicts caches to preserve savePrefs, saveHosts, and saveWebSecret',
        () async {
      // Seed non-critical caches and lock the quota right at current usage so any new write fails.
      Future<void> fillQuotaWithCaches() async {
        quotaStore.maxBytes = 2 * 1024 * 1024;
        await storage.saveOfflineHistory({
          'h': {'blob': 'H' * 8000},
        });
        await storage.saveStartupSnapshot({
          'h': {'blob': 'S' * 8000},
        });
        await storage.saveDomainCache({'blob': 'D' * 4000});
        // Set quota cap to current usage + 20 bytes so critical writes MUST evict caches first.
        quotaStore.maxBytes = quotaStore.totalStoredBytes + 20;
      }

      // 1) savePrefs survives QuotaExceededError by evicting offline_history.
      await fillQuotaWithCaches();
      final beforePrefsFailures = quotaStore.quotaFailures;
      await storage.savePrefs(<String, dynamic>{'themeMode': 'dark', 'fontScale': 1.1});
      expect(quotaStore.quotaFailures, greaterThan(beforePrefsFailures));
      expect(quotaStore.containsRawKey('flutter.grassbag_offline_history_v1'), isFalse);
      expect(await storage.loadPrefs(), <String, dynamic>{'themeMode': 'dark', 'fontScale': 1.1});

      // 2) saveHosts survives QuotaExceededError by evicting caches.
      await fillQuotaWithCaches();
      final beforeHostsFailures = quotaStore.quotaFailures;
      await storage.saveHosts(<Map<String, dynamic>>[
        <String, dynamic>{'id': 'host-1', 'name': 'Mac Studio', 'url': 'https://mac.local'},
      ]);
      expect(quotaStore.quotaFailures, greaterThan(beforeHostsFailures));
      expect(quotaStore.containsRawKey('flutter.grassbag_offline_history_v1'), isFalse);
      final hosts = await storage.loadSavedHosts();
      expect(hosts, hasLength(1));
      expect(hosts!.single['id'], 'host-1');

      // 3) saveWebSecret survives QuotaExceededError even when BOTH offline_history & startup_snapshot must be evicted.
      quotaStore.maxBytes = 2 * 1024 * 1024;
      await storage.saveOfflineHistory({'h': {'blob': 'H' * 4000}});
      await storage.saveStartupSnapshot({'h': {'blob': 'S' * 4000}});
      // Leave room ONLY if both offline_history AND startup_snapshot are evicted.
      quotaStore.maxBytes = quotaStore.totalStoredBytes - 3500;
      final beforeSecretFailures = quotaStore.quotaFailures;
      await storage.saveWebSecret('host_token_1', 'tok_${'K' * 1200}');
      expect(quotaStore.quotaFailures, greaterThan(beforeSecretFailures));
      expect(quotaStore.containsRawKey('flutter.grassbag_offline_history_v1'), isFalse);
      expect(quotaStore.containsRawKey('flutter.grassbag_startup_snapshot_v1'), isFalse);
      expect(await storage.loadWebSecret('host_token_1'), 'tok_${'K' * 1200}');
    });
  });

  group('MINI-8: deleteCustomApp cleanup closure, installSelection bounds & ensureLoaded(force) race',
      () {
    late Map<String, String> diskFiles;
    late List<String> deletedSecrets;
    late List<String> deletedShards;
    bool throwOnRetireHome = false;
    bool throwOnVaultDelete = false;

    setUp(() {
      diskFiles = <String, String>{};
      deletedSecrets = <String>[];
      deletedShards = <String>[];
      throwOnRetireHome = false;
      throwOnVaultDelete = false;
      SharedPreferences.setMockInitialValues(<String, Object>{});
      storage.resetCacheForTest();
      registry.resetForTest();
      permissions.resetForTest();
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      GrassBagNativeBridge.instance.setPluginVerifiedForTest(true);
      messenger.setMockMethodCallHandler(_kNativeChannel, (call) async {
        final args = call.arguments is Map
            ? Map<Object?, Object?>.from(call.arguments as Map)
            : const <Object?, Object?>{};
        switch (call.method) {
          case 'storage.readJson':
            return diskFiles[args['name']?.toString() ?? ''];
          case 'storage.writeJson':
            diskFiles[args['name']?.toString() ?? ''] = args['data']?.toString() ?? '';
            return true;
          case 'storage.deleteJson':
            final name = args['name']?.toString() ?? '';
            deletedShards.add(name);
            diskFiles.remove(name);
            return true;
          case 'miniapp.retireHome':
            if (throwOnRetireHome) {
              throw PlatformException(code: 'HOME_ERR', message: 'retireHome failed');
            }
            return true;
          case 'vault.delete':
            final key = args['key']?.toString() ?? '';
            deletedSecrets.add(key);
            if (throwOnVaultDelete) {
              throw PlatformException(code: 'VAULT_ERR', message: 'vault failed');
            }
            return true;
        }
        return null;
      });
    });

    tearDown(() {
      messenger.setMockMethodCallHandler(_kNativeChannel, null);
      debugDefaultTargetPlatformOverride = null;
      GrassBagNativeBridge.instance.setPluginVerifiedForTest(false);
      storage.resetCacheForTest();
      registry.resetForTest();
      permissions.resetForTest();
    });

    test('deleteCustomApp cleans shard, keychain secret, sandbox files, state, KV & permissions',
        () async {
      const appId = 'cleanup-target-r6a4';
      await registry.upsertCustomApp(_makeScriptingApp(appId));
      await storage.saveMiniAppState(appId, {'step': 2});
      await storage.saveMiniAppKv(appId, {'token': 'kv-val'});
      await permissions.setGrant(appId, GbMiniAppPermission.network, GbPermissionGrant.granted);
      await storage.saveWebSecret('gb_miniapp_kc_$appId', '{"apiKey":"secret"}');

      // Seed real files inside the app's sandbox directory.
      final sandbox = MiniAppFileSandbox(appId);
      await sandbox.writeAsString('${sandbox.documentsPath}/data.txt', 'hello');
      await sandbox.writeAsString('${sandbox.tempPath}/scratch.tmp', 'tmp');
      expect(await sandbox.exists('${sandbox.documentsPath}/data.txt'), isTrue);

      // Even if retireHome throws, every other cleanup step must still finish cleanly.
      throwOnRetireHome = true;
      await registry.deleteCustomApp(appId);

      expect(registry.findById(appId), isNull);
      expect(deletedShards, contains(GrassBagStorage.miniAppShardFileName(appId)));
      expect(diskFiles.containsKey(GrassBagStorage.miniAppShardFileName(appId)), isFalse);
      expect(deletedSecrets, contains('gb_miniapp_kc_$appId'));
      expect(await storage.loadWebSecret('gb_miniapp_kc_$appId'), isNull);
      expect(await storage.loadMiniAppState(appId), isNull);
      expect(await storage.loadMiniAppKv(appId), isEmpty);
      expect(await storage.loadMiniAppPermissions(appId), isEmpty);
      expect(await sandbox.exists('${sandbox.documentsPath}/data.txt'), isFalse);
      expect(await sandbox.exists('${sandbox.tempPath}/scratch.tmp'), isFalse);
      expect(Directory(sandbox.rootPath).existsSync(), isFalse);
    });

    test('installSelection rejects negative, out-of-bounds, and empty indices cleanly', () async {
      final plan = MiniAppImportPlan(registry.allApps, [
        _makeScriptingApp('import-a', name: '导入 A'),
        _makeScriptingApp('import-b', name: '导入 B'),
      ]);

      await expectLater(
        registry.installSelection(plan, {-1}, stillCurrent: () => true),
        throwsRangeError,
      );
      await expectLater(
        registry.installSelection(plan, {2}, stillCurrent: () => true),
        throwsRangeError,
      );
      await expectLater(
        registry.installSelection(plan, {0, 99}, stillCurrent: () => true),
        throwsRangeError,
      );
      await expectLater(
        registry.installSelection(plan, <int>{}, stillCurrent: () => true),
        throwsArgumentError,
      );
      expect(registry.customApps, isEmpty);

      // Valid index installs properly.
      final installed = await registry.installSelection(plan, {1}, stillCurrent: () => true);
      expect(installed, isNotNull);
      expect(installed!, hasLength(1));
      expect(registry.customApps, hasLength(1));
    });

    test('ensureLoaded(force: true) awaits pending _writes so stale disk never clobbers new save',
        () async {
      // Persist initial version v1.
      await registry.upsertCustomApp(_makeScriptingApp('race-app', version: '1.0.0'));
      expect(registry.findById('race-app')?.version, '1.0.0');

      // Block the next shard write for 'race-app' v2 mid-flight.
      final writeStarted = Completer<void>();
      final releaseWrite = Completer<void>();
      final targetShard = GrassBagStorage.miniAppShardFileName('race-app');

      messenger.setMockMethodCallHandler(_kNativeChannel, (call) async {
        final args = call.arguments is Map
            ? Map<Object?, Object?>.from(call.arguments as Map)
            : const <Object?, Object?>{};
        switch (call.method) {
          case 'storage.readJson':
            return diskFiles[args['name']?.toString() ?? ''];
          case 'storage.writeJson':
            final name = args['name']?.toString() ?? '';
            final data = args['data']?.toString() ?? '';
            if (name == targetShard && !writeStarted.isCompleted) {
              writeStarted.complete();
              await releaseWrite.future;
            }
            diskFiles[name] = data;
            return true;
          case 'miniapp.retireHome':
            return true;
        }
        return null;
      });

      final saveV2Future = registry.upsertCustomApp(_makeScriptingApp('race-app', version: '2.0.0'));
      await writeStarted.future;

      // Kick off forced reload while v2 write is still pending (disk still holds v1!).
      var forceReloadFinished = false;
      final forceReloadFuture = registry.ensureLoaded(force: true).then((_) {
        forceReloadFinished = true;
      });

      // Pump microtasks: forced reload must still be waiting on _writes, not reading stale v1!
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(forceReloadFinished, isFalse);

      // Complete v2 write, then both futures finish with v2 intact!
      releaseWrite.complete();
      await Future.wait([saveV2Future, forceReloadFuture]);
      expect(forceReloadFinished, isTrue);
      expect(registry.findById('race-app')?.version, '2.0.0');
    });
  });

  group('R7-A1: Shard delete backfill, transient read guard, sandbox ID boundary & async purge', () {
    late Map<String, String> diskFiles;
    late List<String> writtenFiles;
    late List<String> deletedFiles;
    Set<String> failWriteFiles = <String>{};
    Set<String> nullReadFiles = <String>{};
    Set<String> throwReadFiles = <String>{};

    setUp(() {
      diskFiles = <String, String>{};
      writtenFiles = <String>[];
      deletedFiles = <String>[];
      failWriteFiles = <String>{};
      nullReadFiles = <String>{};
      throwReadFiles = <String>{};
      SharedPreferences.setMockInitialValues(<String, Object>{});
      storage.resetCacheForTest();
      registry.resetForTest();
      permissions.resetForTest();
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      GrassBagNativeBridge.instance.setPluginVerifiedForTest(true);
      messenger.setMockMethodCallHandler(_kNativeChannel, (call) async {
        final args = call.arguments is Map
            ? Map<Object?, Object?>.from(call.arguments as Map)
            : const <Object?, Object?>{};
        switch (call.method) {
          case 'storage.readJson':
            final name = args['name']?.toString() ?? '';
            if (throwReadFiles.contains(name)) {
              throw PlatformException(code: 'IO_TRANSIENT', message: 'transient disk error');
            }
            if (nullReadFiles.contains(name)) {
              return null;
            }
            return diskFiles[name];
          case 'storage.writeJson':
            final name = args['name']?.toString() ?? '';
            final data = args['data']?.toString() ?? '';
            writtenFiles.add(name);
            if (failWriteFiles.contains(name)) {
              return false;
            }
            diskFiles[name] = data;
            return true;
          case 'storage.deleteJson':
            final name = args['name']?.toString() ?? '';
            deletedFiles.add(name);
            diskFiles.remove(name);
            return true;
          case 'miniapp.retireHome':
          case 'vault.delete':
            return true;
        }
        return null;
      });
    });

    tearDown(() {
      messenger.setMockMethodCallHandler(_kNativeChannel, null);
      debugDefaultTargetPlatformOverride = null;
      GrassBagNativeBridge.instance.setPluginVerifiedForTest(false);
      storage.resetCacheForTest();
      registry.resetForTest();
      permissions.resetForTest();
    });

    test(
        'P0: deleteCustomMiniAppShard after partial legacy migration backfills remaining shards, scrubs legacy key, and survives cold restart',
        () async {
      final appA = _makeScriptingApp('legacy-del-a', version: '1.0.0');
      final appB = _makeScriptingApp('legacy-del-b', version: '2.0.0');
      final appC = _makeScriptingApp('legacy-del-c', version: '3.0.0');
      SharedPreferences.setMockInitialValues(<String, Object>{
        'grassbag_mini_apps_v1': jsonEncode([appA.toJson(), appB.toJson(), appC.toJson()]),
      });
      storage.resetCacheForTest();

      // Simulate initial migration failing mid-way on appB so no index is written
      // and legacy SharedPreferences key remains intact.
      failWriteFiles = <String>{GrassBagStorage.miniAppShardFileName('legacy-del-b')};
      await registry.ensureLoaded();
      expect(registry.customApps.map((a) => a.id), ['legacy-del-a', 'legacy-del-b', 'legacy-del-c']);
      expect(diskFiles.containsKey('miniapps_index_v1.json'), isFalse);
      final prefsBefore = await SharedPreferences.getInstance();
      expect(prefsBefore.containsKey('grassbag_mini_apps_v1'), isTrue);

      // Clear transient write error, then delete 1 app ('legacy-del-a').
      failWriteFiles = <String>{};
      writtenFiles.clear();
      await registry.deleteCustomApp('legacy-del-a');

      // Remaining shards ('legacy-del-b' & 'legacy-del-c') MUST be backfilled before index write.
      final shardB = GrassBagStorage.miniAppShardFileName('legacy-del-b');
      final shardC = GrassBagStorage.miniAppShardFileName('legacy-del-c');
      final shardA = GrassBagStorage.miniAppShardFileName('legacy-del-a');
      expect(diskFiles.containsKey(shardB), isTrue);
      expect(diskFiles.containsKey(shardC), isTrue);
      expect(diskFiles.containsKey(shardA), isFalse);
      expect(diskFiles.containsKey('miniapps_index_v1.json'), isTrue);
      expect(writtenFiles.indexOf(shardB), lessThan(writtenFiles.indexOf('miniapps_index_v1.json')));
      expect(writtenFiles.indexOf(shardC), lessThan(writtenFiles.indexOf('miniapps_index_v1.json')));
      expect((await SharedPreferences.getInstance()).containsKey('grassbag_mini_apps_v1'), isFalse);

      // Cold restart: remaining apps must reload 100% intact.
      storage.resetCacheForTest();
      registry.resetForTest();
      await registry.ensureLoaded();
      expect(registry.customApps.map((a) => a.id), ['legacy-del-b', 'legacy-del-c']);
      expect(registry.findById('legacy-del-b')?.version, '2.0.0');
      expect(registry.findById('legacy-del-c')?.version, '3.0.0');
    });

    test(
        'P0: partial missingIds backfill failure during delete never scrubs legacy key or loses user data',
        () async {
      final appA = _makeScriptingApp('safe-del-a', version: '1.0.0');
      final appB = _makeScriptingApp('safe-del-b', version: '2.0.0');
      final appC = _makeScriptingApp('safe-del-c', version: '3.0.0');
      SharedPreferences.setMockInitialValues(<String, Object>{
        'grassbag_mini_apps_v1': jsonEncode([appA.toJson(), appB.toJson(), appC.toJson()]),
      });
      storage.resetCacheForTest();

      // Fail initial migration on appB so all apps fall back to legacy key.
      failWriteFiles = <String>{GrassBagStorage.miniAppShardFileName('safe-del-b')};
      await registry.ensureLoaded();
      expect(registry.customApps, hasLength(3));

      // Now during delete of appA, allow appB backfill to succeed but fail appC backfill.
      failWriteFiles = <String>{GrassBagStorage.miniAppShardFileName('safe-del-c')};
      await expectLater(registry.deleteCustomApp('safe-del-a'), throwsStateError);

      // Index MUST NOT be written, legacy key MUST NOT be scrubbed, and in-memory apps stay intact!
      expect(diskFiles.containsKey('miniapps_index_v1.json'), isFalse);
      expect((await SharedPreferences.getInstance()).containsKey('grassbag_mini_apps_v1'), isTrue);
      expect(registry.customApps.map((a) => a.id), ['safe-del-a', 'safe-del-b', 'safe-del-c']);

      // Cold restart after storage recovers: ALL 3 apps survive with zero data loss!
      failWriteFiles = <String>{};
      storage.resetCacheForTest();
      registry.resetForTest();
      await registry.ensureLoaded();
      expect(registry.customApps.map((a) => a.id), ['safe-del-a', 'safe-del-b', 'safe-del-c']);
    });

    test(
        'transient shard read failure (null & I/O exception) preserves missing shards across sibling upsert/delete, while explicit JSON corruption & explicit delete still recover',
        () async {
      // Persist 4 healthy apps first.
      await registry.upsertCustomApp(_makeScriptingApp('stay-ok', version: '1.0.0'));
      await registry.upsertCustomApp(_makeScriptingApp('glitch-null', version: '2.0.0'));
      await registry.upsertCustomApp(_makeScriptingApp('glitch-io', version: '3.0.0'));
      await registry.upsertCustomApp(_makeScriptingApp('corrupt-json', version: '4.0.0'));
      final nullShard = GrassBagStorage.miniAppShardFileName('glitch-null');
      final ioShard = GrassBagStorage.miniAppShardFileName('glitch-io');
      final corruptShard = GrassBagStorage.miniAppShardFileName('corrupt-json');

      // Corrupt 'corrupt-json' explicitly, and simulate transient null & PlatformException reads
      // for 'glitch-null' and 'glitch-io' on reload.
      diskFiles[corruptShard] = '{not-valid-json';
      nullReadFiles = <String>{nullShard};
      throwReadFiles = <String>{ioShard};

      storage.resetCacheForTest();
      registry.resetForTest();
      await registry.ensureLoaded();

      // Only 'stay-ok' loaded; transient failures are tracked, corrupt JSON is NOT locked in protection set.
      expect(registry.customApps.map((a) => a.id), ['stay-ok']);
      expect(
        storage.transientMissingMiniAppShardIdsForTest,
        containsAll(<String>['glitch-null', 'glitch-io']),
      );
      expect(storage.transientMissingMiniAppShardIdsForTest, isNot(contains('corrupt-json')));

      // Add a new sibling app & delete 'stay-ok' while transient glitches persist.
      await registry.upsertCustomApp(_makeScriptingApp('brand-new', version: '5.0.0'));
      await registry.deleteCustomApp('stay-ok');

      // Transiently missing shards MUST still be present in index and on disk!
      final indexAfter =
          jsonDecode(diskFiles['miniapps_index_v1.json']!) as Map<String, dynamic>;
      final indexIds = (indexAfter['ids'] as List).cast<String>();
      expect(indexIds, containsAll(<String>['brand-new', 'glitch-null', 'glitch-io']));
      expect(indexIds, isNot(contains('stay-ok')));
      expect(indexIds, isNot(contains('corrupt-json')));
      expect(diskFiles.containsKey(nullShard), isTrue);
      expect(diskFiles.containsKey(ioShard), isTrue);

      // Explicit delete of a transiently-unavailable ID MUST still remove it cleanly.
      await storage.deleteCustomMiniAppShard(
        appId: 'glitch-io',
        orderedIds: <String>['brand-new'],
        fallbackAllAppsJson: () => [registry.findById('brand-new')!.toJson()],
      );
      expect(diskFiles.containsKey(ioShard), isFalse);
      expect(storage.transientMissingMiniAppShardIdsForTest, isNot(contains('glitch-io')));

      // Transient glitch resolves -> cold restart restores both 'brand-new' and 'glitch-null' 100% intact!
      nullReadFiles = <String>{};
      throwReadFiles = <String>{};
      storage.resetCacheForTest();
      registry.resetForTest();
      await registry.ensureLoaded();
      expect(registry.customApps.map((a) => a.id), ['brand-new', 'glitch-null']);
      expect(registry.findById('glitch-null')?.version, '2.0.0');
    });

    test(
        'MiniAppFileSandbox blocks ., .., ../escape, and empty IDs inside <systemTemp>/grassbag_miniapps/',
        () {
      final baseNormalized =
          '${Directory.systemTemp.path.replaceAll('\\', '/').replaceFirst(RegExp(r'/+$'), '')}/grassbag_miniapps';
      final maliciousIds = <String>[
        '.',
        '..',
        '../escape',
        r'..\escape',
        'foo..bar',
        '...',
        '.hidden',
        '',
        '   ',
      ];
      final roots = <String>{};
      for (final badId in maliciousIds) {
        final sandbox = MiniAppFileSandbox(badId);
        final normRoot = sandbox.rootPath.replaceAll('\\', '/');
        expect(normRoot.startsWith('$baseNormalized/'), isTrue, reason: 'badId=$badId -> $normRoot');
        expect(normRoot, isNot(equals(baseNormalized)), reason: 'badId=$badId');
        final leaf = normRoot.substring(baseNormalized.length + 1);
        expect(leaf.startsWith('app_'), isTrue, reason: 'badId=$badId -> leaf=$leaf');
        expect(leaf.contains('..'), isFalse, reason: 'badId=$badId -> leaf=$leaf');
        expect(leaf.contains('/'), isFalse, reason: 'badId=$badId -> leaf=$leaf');
        expect(roots.add(normRoot), isTrue, reason: 'Collision for badId=$badId -> $normRoot');
      }

      // Deterministic across repeated instantiations.
      expect(MiniAppFileSandbox('..').rootPath, MiniAppFileSandbox('..').rootPath);
      expect(MiniAppFileSandbox('../escape').rootPath, MiniAppFileSandbox('../escape').rootPath);
    });

    test(
        'purgeSandbox() and deleteCustomApp() are safe no-ops on missing sandboxes and remove empty root directories cleanly',
        () async {
      // 1) Non-existent sandbox: purgeSandbox() must NOT create root, Documents/, or tmp/.
      final ghostId = 'ghost_sandbox_${DateTime.now().microsecondsSinceEpoch}';
      final ghostSandbox = MiniAppFileSandbox(ghostId);
      expect(Directory(ghostSandbox.rootPath).existsSync(), isFalse);
      await ghostSandbox.purgeSandbox();
      expect(Directory(ghostSandbox.rootPath).existsSync(), isFalse);
      expect(Directory(ghostSandbox.documentsPath).existsSync(), isFalse);
      expect(Directory(ghostSandbox.tempPath).existsSync(), isFalse);

      // 2) Populated sandbox: purgeSandbox() removes all files and the <appId> root directory itself.
      final realId = 'purge_real_${DateTime.now().microsecondsSinceEpoch}';
      final realSandbox = MiniAppFileSandbox(realId);
      await realSandbox.writeAsString('${realSandbox.documentsPath}/note.txt', 'hello');
      await realSandbox.writeAsString('${realSandbox.tempPath}/cache.bin', 'tmp');
      expect(Directory(realSandbox.rootPath).existsSync(), isTrue);
      await realSandbox.purgeSandbox();
      expect(Directory(realSandbox.rootPath).existsSync(), isFalse);

      // 3) deleteCustomApp() on an app that never touched its sandbox does not create any directory.
      final cleanAppId = 'never_opened_${DateTime.now().microsecondsSinceEpoch}';
      await registry.upsertCustomApp(_makeScriptingApp(cleanAppId));
      final cleanSandbox = MiniAppFileSandbox(cleanAppId);
      expect(Directory(cleanSandbox.rootPath).existsSync(), isFalse);
      await registry.deleteCustomApp(cleanAppId);
      expect(Directory(cleanSandbox.rootPath).existsSync(), isFalse);
      expect(Directory(cleanSandbox.documentsPath).existsSync(), isFalse);
      expect(Directory(cleanSandbox.tempPath).existsSync(), isFalse);
    });

    test('built-in mini-app showcase copy contains no user-visible DSH hardcoding', () {
      for (final app in registry.builtInApps) {
        expect(app.name, isNot(contains('DSH')), reason: 'app=${app.id} name');
        expect(app.subtitle, isNot(contains('DSH')), reason: 'app=${app.id} subtitle');
        expect(
          jsonEncode(app.initialState),
          isNot(contains('DSH')),
          reason: 'app=${app.id} initialState',
        );
        for (final page in app.pages.values) {
          expect(page.title, isNot(contains('DSH')), reason: 'app=${app.id} page=${page.id}');
          expect(page.subtitle, isNot(contains('DSH')), reason: 'app=${app.id} page=${page.id}');
          expect(
            jsonEncode(page.body),
            isNot(contains('DSH')),
            reason: 'app=${app.id} page=${page.id} body',
          );
        }
      }
    });
  });
}
