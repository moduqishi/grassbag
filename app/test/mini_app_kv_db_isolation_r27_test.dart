import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:shared_preferences/shared_preferences.dart';

GbMiniAppPackage _makePkg(String id) {
  return GbMiniAppPackage(
    id: id,
    name: id,
    runtimeKind: GbMiniAppRuntimeKind.scripting,
    initialPage: 'index',
    pages: const {},
    entryFile: 'index.tsx',
    files: const <String, String>{
      'index.tsx': 'export default function App() { return null; }',
    },
  );
}

Future<void> _grantStorage(String appId) async {
  await GbMiniAppPermissionManager.instance.ensureLoaded();
  await GbMiniAppPermissionManager.instance.setGrant(
    appId,
    GbMiniAppPermission.storage,
    GbPermissionGrant.granted,
  );
}

Future<void> _cleanupSandbox(MiniAppHostBridge bridge) async {
  bridge.dispose();
  final dir = Directory(bridge.sandbox.rootPath);
  if (dir.existsSync()) {
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {}
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GbMiniAppPermissionManager.instance.resetForTest();
  });

  group('R27-A1: Mini-app KV and Database isolation', () {
    test('buildBindings and read-only Database calls do not inject __gb_db__ into KV', () async {
      final appId = 'r27_zero_startup_side_effect_${DateTime.now().microsecondsSinceEpoch}';
      await _grantStorage(appId);

      final bridge = MiniAppHostBridge(
        package: _makePkg(appId),
        persistKv: true,
        stillInstalled: () => true,
      );
      addTearDown(() => _cleanupSandbox(bridge));

      final engine = ScriptingEngine(
        files: bridge.package.files,
        entryFile: bridge.package.entryFile,
        hostBindingsBuilder: bridge.buildBindings,
      );
      addTearDown(engine.dispose);

      final bindings = bridge.buildBindings(engine);
      final storage = bindings['Storage']! as Map<String, Object?>;
      final db = bindings['Database']! as Map<String, Object?>;

      // Write a normal user key and verify no __gb_db__ was injected at startup.
      expect((storage['set']! as ScriptingCallable).callSync(const ['count', 1]), isTrue);
      await bridge.flushStorageNow();
      expect(
        await GrassBagStorage.instance.loadMiniAppKv(appId),
        equals(<String, dynamic>{'count': 1}),
      );

      // Read-only / no-op Database operations must not create __gb_db__.
      expect((db['tables']! as ScriptingCallable).callSync(const []), isEmpty);
      expect((db['drop']! as ScriptingCallable).callSync(const ['nonexistent']), isFalse);
      expect((db['query']! as ScriptingCallable).callSync(const ['nonexistent']), isEmpty);
      expect((db['all']! as ScriptingCallable).callSync(const ['nonexistent']), isEmpty);
      expect((db['close']! as ScriptingCallable).callSync(const []), isTrue);

      final conn = (db['open']! as ScriptingCallable).callSync(const ['custom'])!
          as Map<String, Object?>;
      expect((conn['tables']! as ScriptingCallable).callSync(const []), isEmpty);
      expect((conn['all']! as ScriptingCallable).callSync(const []), isEmpty);
      expect((conn['find']! as ScriptingCallable).callSync(const []), isEmpty);
      expect((conn['findOne']! as ScriptingCallable).callSync(const []), isNull);
      expect((conn['count']! as ScriptingCallable).callSync(const []), equals(0));
      expect(
        (conn['update']! as ScriptingCallable).callSync(const [
          {'id': '1'},
          {'v': 2},
        ]),
        equals(0),
      );
      expect(
        (conn['remove']! as ScriptingCallable).callSync(const [
          {'id': '1'},
        ]),
        equals(0),
      );
      expect((conn['clear']! as ScriptingCallable).callSync(const []), isTrue);
      expect((conn['close']! as ScriptingCallable).callSync(const []), isTrue);

      await bridge.flushStorageNow();
      expect(
        await GrassBagStorage.instance.loadMiniAppKv(appId),
        equals(<String, dynamic>{'count': 1}),
      );
    });

    test('lazy Database SQL and KV table writes persist and drop cleanly', () async {
      final appId = 'r27_lazy_db_writes_${DateTime.now().microsecondsSinceEpoch}';
      await _grantStorage(appId);

      final bridge = MiniAppHostBridge(
        package: _makePkg(appId),
        persistKv: true,
        stillInstalled: () => true,
      );
      addTearDown(() => _cleanupSandbox(bridge));

      final engine = ScriptingEngine(
        files: bridge.package.files,
        entryFile: bridge.package.entryFile,
        hostBindingsBuilder: bridge.buildBindings,
      );
      addTearDown(engine.dispose);

      final bindings = bridge.buildBindings(engine);
      final db = bindings['Database']! as Map<String, Object?>;

      (db['exec']! as ScriptingCallable).callSync(const [
        'CREATE TABLE items (id INTEGER PRIMARY KEY, title TEXT)',
      ]);
      (db['exec']! as ScriptingCallable).callSync(const [
        'INSERT INTO items (id, title) VALUES (?, ?)',
        [1, 'hello'],
      ]);

      final rows = (db['query']! as ScriptingCallable).callSync(const [
        'SELECT id, title FROM items',
      ]) as List<Object?>;
      expect(rows, hasLength(1));
      expect((rows.first! as Map)['title'], equals('hello'));

      (db['insert']! as ScriptingCallable).callSync(const [
        'notes',
        {'title': 'note-1'},
      ]);
      final tables = ((db['tables']! as ScriptingCallable).callSync(const []) as List<Object?>)
          .map((e) => e.toString())
          .toSet();
      expect(tables, containsAll(<String>['items', 'notes']));

      await bridge.flushStorageNow();
      final persisted = await GrassBagStorage.instance.loadMiniAppKv(appId);
      expect(persisted.containsKey('__gb_db__'), isTrue);

      expect((db['drop']! as ScriptingCallable).callSync(const ['notes']), isTrue);
      expect((db['drop']! as ScriptingCallable).callSync(const ['items']), isTrue);
      expect((db['tables']! as ScriptingCallable).callSync(const []), isEmpty);
    });

    test('Storage protects __gb_db__ and __gb_file_bookmarks__ from read, write, keys, remove, and clear', () async {
      final appId = 'r27_storage_reserved_key_guard_${DateTime.now().microsecondsSinceEpoch}';
      await _grantStorage(appId);

      final bridge = MiniAppHostBridge(
        package: _makePkg(appId),
        persistKv: true,
        stillInstalled: () => true,
      );
      addTearDown(() => _cleanupSandbox(bridge));

      final engine = ScriptingEngine(
        files: bridge.package.files,
        entryFile: bridge.package.entryFile,
        hostBindingsBuilder: bridge.buildBindings,
      );
      addTearDown(engine.dispose);

      final bindings = bridge.buildBindings(engine);
      final storage = bindings['Storage']! as Map<String, Object?>;
      final db = bindings['Database']! as Map<String, Object?>;
      final fm = bindings['FileManager']! as Map<String, Object?>;

      final storageGet = storage['get']! as ScriptingCallable;
      final storageGetItem = storage['getItem']! as ScriptingCallable;
      final storageGetData = storage['getData']! as ScriptingCallable;
      final storageSet = storage['set']! as ScriptingCallable;
      final storageSetItem = storage['setItem']! as ScriptingCallable;
      final storageSetData = storage['setData']! as ScriptingCallable;
      final storageRemove = storage['remove']! as ScriptingCallable;
      final storageRemoveItem = storage['removeItem']! as ScriptingCallable;
      final storageContains = storage['contains']! as ScriptingCallable;
      final storageKeys = storage['keys']! as ScriptingCallable;
      final storageClear = storage['clear']! as ScriptingCallable;

      // Seed internal DB, internal file bookmark, and normal user KV key.
      (db['exec']! as ScriptingCallable).callSync(const [
        'CREATE TABLE tasks (id INTEGER PRIMARY KEY, name TEXT)',
      ]);
      (db['exec']! as ScriptingCallable).callSync(const [
        'INSERT INTO tasks (id, name) VALUES (?, ?)',
        [1, 'keep-me'],
      ]);
      (db['insert']! as ScriptingCallable).callSync(const [
        'kv_notes',
        {'body': 'keep-kv-note'},
      ]);
      expect(
        (fm['addFileBookmark']! as ScriptingCallable).callSync(const ['/docs/spec.txt', 'spec']),
        equals('spec'),
      );
      expect(storageSet.callSync(const ['userKey', 'hello']), isTrue);

      // 1. keys() must filter out internal reserved keys.
      expect(storageKeys.callSync(const []), equals(<String>['userKey']));

      // 2. get / getItem / getData / contains must reject reserved internal keys.
      for (final reserved in const ['__gb_db__', '__gb_file_bookmarks__']) {
        expect(storageGet.callSync([reserved]), isNull);
        expect(storageGetItem.callSync([reserved]), isNull);
        expect(storageGetData.callSync([reserved]), isNull);
        expect(storageContains.callSync([reserved]), isFalse);
      }

      // 3. set / setItem / setData / remove / removeItem must reject reserved internal keys.
      for (final reserved in const ['__gb_db__', '__gb_file_bookmarks__']) {
        expect(storageSet.callSync([reserved, 'tampered']), isFalse);
        expect(storageSetItem.callSync([reserved, 'tampered']), isFalse);
        expect(storageSetData.callSync([reserved, 'tampered']), isFalse);
        expect(storageRemove.callSync([reserved]), isFalse);
        expect(storageRemoveItem.callSync([reserved]), isFalse);
      }

      // Shared storage domain also rejects reserved keys.
      expect(
        storageSet.callSync(const ['__gb_db__', 'tampered', {'shared': true}]),
        isFalse,
      );
      expect(
        storageContains.callSync(const ['__gb_db__', {'shared': true}]),
        isFalse,
      );

      // 4. clear() removes user keys while preserving DB and file bookmarks.
      expect(storageClear.callSync(const []), isTrue);
      expect(storageGet.callSync(const ['userKey']), isNull);
      expect(storageKeys.callSync(const []), isEmpty);

      final sqlRows = (db['query']! as ScriptingCallable).callSync(const [
        'SELECT name FROM tasks',
      ]) as List<Object?>;
      expect(sqlRows, hasLength(1));
      expect((sqlRows.first! as Map)['name'], equals('keep-me'));

      final kvRows = (db['all']! as ScriptingCallable).callSync(const ['kv_notes']) as List<Object?>;
      expect(kvRows, hasLength(1));
      expect((kvRows.first! as Map)['body'], equals('keep-kv-note'));

      expect(
        (fm['bookmarkExists']! as ScriptingCallable).callSync(const ['spec']),
        isTrue,
      );
      expect(
        (fm['bookmarkedPath']! as ScriptingCallable).callSync(const ['spec']),
        equals('/docs/spec.txt'),
      );

      // Verify persisted KV retains internal stores and dropped userKey.
      await bridge.flushStorageNow();
      final persisted = await GrassBagStorage.instance.loadMiniAppKv(appId);
      expect(persisted.containsKey('userKey'), isFalse);
      expect(persisted.containsKey('__gb_db__'), isTrue);
      expect(persisted.containsKey('__gb_file_bookmarks__'), isTrue);
    });
  });
}
