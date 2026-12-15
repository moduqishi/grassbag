import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/main.dart' show GrassBagApp;
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/features/mini_app_studio_ide.dart';
import 'package:grassbag/ui/features/mini_apps_page.dart';
import 'package:grassbag/ui/shell/grassbag_shell.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

const _jsonId = 'journal';
const _jsonName = '我的练习册';
const _tsId = 'notes';
const _tsName = '本地计数表';

GbMiniAppPackage _journal(String edition, {bool reorder = false}) => GbMiniAppPackage(
      id: _jsonId,
      name: _jsonName,
      initialPage: 'home',
      initialState: const {'count': 0},
      pages: {
        'home': GbMiniAppPageSpec(
          id: 'home',
          title: '练习',
          body: {
            if (reorder) 'children': _controls(edition),
            'type': 'column',
            if (!reorder) 'children': _controls(edition),
          },
        )
      },
    );

List<Object?> _controls(String edition) => [
      {'type': 'text', 'text': '$edition · {{state.count}}'},
      {
        'type': 'button',
        'label': '记一次',
        'action': {'type': 'increment', 'target': 'count'}
      },
    ];

String _source(String edition) => '''
import { Storage, VStack, Text, Button, useState } from "scripting";
export default function Counter() {
  const [n, setN] = useState(Storage.get("count") ?? 0);
  const [status, setStatus] = useState("");
  function add() {
    if (!Storage.set("count", n + 1)) { setStatus("保存未完成"); return; }
    setN(n + 1);
  }
  return <VStack><Text>{"$edition · " + n}</Text>
    <Button title="增加次数" action={add}/><Text>{status}</Text></VStack>;
}
''';

class _CatalogStore extends InMemorySharedPreferencesStore {
  _CatalogStore() : super.empty();
  bool refuse = false;

  @override
  Future<bool> setValue(String type, String key, Object value) async {
    if (key == 'flutter.grassbag_mini_apps_v1' && refuse) return false;
    return super.setValue(type, key, value);
  }
}

Future<void> _frames(WidgetTester tester) async {
  await tester.pump();
  for (final ms in [16, 80, 110, 230, 400]) {
    await tester.pump(Duration(milliseconds: ms));
  }
  expect(tester.takeException(), isNull);
}

Future<void> _tap(WidgetTester tester, Finder button) async {
  await _frames(tester);
  expect(button, findsOneWidget);
  await Scrollable.ensureVisible(tester.element(button), alignment: 0.5);
  await _frames(tester);
  expect(button.hitTestable(), findsOneWidget);
  await tester.tap(button);
  await _frames(tester);
}

Future<void> _back(WidgetTester tester) async {
  await tester.binding.handlePopRoute();
  await _frames(tester);
}

Future<void> _end(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(seconds: 16));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final registry = GbMiniAppRegistry.instance;
  final storage = GrassBagStorage.instance;
  final perms = GbMiniAppPermissionManager.instance;
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const channel = MethodChannel('dev.grassbag/native');
  late SharedPreferencesStorePlatform previousStore;
  late _CatalogStore fakeStore;
  Uint8List? pickedArchive;
  setUp(() {
    GrassBagController.disableAutoAppUpdateCheck = true;
    previousStore = SharedPreferencesStorePlatform.instance;
    SharedPreferences.setMockInitialValues({});
    fakeStore = _CatalogStore();
    SharedPreferencesStorePlatform.instance = fakeStore;
    storage.resetCacheForTest();
    registry.resetForTest();
    GbMiniAppSkillRegistry.instance.resetForTest();
    perms.resetForTest();
    pickedArchive = null;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method != 'picker.pickFile' || pickedArchive == null) return null;
      return {'name': '日常.scripting', 'mimeType': 'application/zip', 'bytes': pickedArchive};
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    SharedPreferencesStorePlatform.instance = previousStore;
    storage.resetCacheForTest();
    registry.resetForTest();
    GbMiniAppSkillRegistry.instance.resetForTest();
    perms.resetForTest();
  });

  Future<GrassBagController> openApp(WidgetTester t, {bool openWorkshop = true}) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(412, 915);
    addTearDown(t.view.reset);
    final ctrl = GrassBagController();
    final container = ProviderContainer(overrides: [appProvider.overrideWith((_) => ctrl)]);
    addTearDown(container.dispose);
    ctrl.setGlassTier(GrassBagGlassTier.solid);
    ctrl.state = ctrl.state.copyWith(onboardingCompleted: true);
    await t.pumpWidget(
        UncontrolledProviderScope(container: container, child: const GrassBagApp(skipLaunchGate: true)));
    await _frames(t);
    if (openWorkshop) {
      final navigator = Navigator.of(t.element(find.byType(GrassBagShell)));
      unawaited(navigator.push(MaterialPageRoute<void>(builder: (_) => const MiniAppsCenterPage())));
      await _frames(t);
    }
    return ctrl;
  }

  Future<void> openMenu(WidgetTester t, String label) => _tap(t, find.byTooltip('$label的更多操作'));

  testWidgets('Android workshop restores a schema-only save without changing form records or grants',
      (t) async {
    const older = '四轮';
    const newer = '六轮';
    await registry.upsertCustomApp(_journal(older));
    await openApp(t);
    await _tap(t, find.text(_jsonName).first);
    expect(find.text('$older · 0'), findsOneWidget);
    await _tap(t, find.text('记一次'));
    await _back(t);
    expect(await storage.loadMiniAppState(_jsonId), {'count': 1});

    final clipboard = GbMiniAppPermission.clipboard;
    await perms.setGrant(_jsonId, clipboard, GbPermissionGrant.denied);

    await openMenu(t, _jsonName);
    await _tap(t, find.text('在源码工坊中编辑源码'));
    final ide = find.byType(MiniAppStudioIdePage);
    expect(ide, findsOneWidget);
    final source = find.descendant(of: ide, matching: find.byType(TextField)).last;
    await t.enterText(source, _journal(newer).toPrettyJson());
    await _frames(t);
    await _tap(t, find.text('保存'));
    expect(registry.findById(_jsonId)?.pages['home']?.toJson(), _journal(newer).pages['home']?.toJson());
    await _back(t);
    expect(ide, findsNothing);
    await _tap(t, find.text(_jsonName).first);
    expect(find.text('$newer · 1'), findsOneWidget);
    await _tap(t, find.text('记一次'));
    await _back(t);

    await openMenu(t, _jsonName);
    final rollback = find.text('还原上个版本');
    final available = rollback.evaluate().isNotEmpty;
    if (!available) await _end(t);
    expect(available, isTrue, reason: 'schema.json changed; the editable previous version must be offered');
    await _tap(t, rollback);
    expect(find.text('还原「$_jsonName」？'), findsOneWidget);
    await _tap(t, find.text('取消').last);
    expect(registry.findById(_jsonId)?.pages['home']?.body, _journal(newer).pages['home']?.body);

    await openMenu(t, _jsonName);
    await _tap(t, rollback);
    fakeStore.refuse = true;
    await _tap(t, find.text('还原版本'));
    expect(find.text('还原失败，原项目已保留'), findsOneWidget);
    expect(registry.findById(_jsonId)?.pages['home']?.body, _journal(newer).pages['home']?.body);
    expect(await storage.loadMiniAppState(_jsonId), {'count': 2});

    fakeStore.refuse = false;
    await openMenu(t, _jsonName);
    await _tap(t, rollback);
    await _tap(t, find.text('还原版本'));
    await _tap(t, find.text(_jsonName).first);
    expect(find.text('$older · 2'), findsOneWidget);
    await _back(t);
    expect(await storage.loadMiniAppState(_jsonId), {'count': 2});
    expect(await storage.loadMiniAppPermissions(_jsonId), {'clipboard': 'denied'});
    await _end(t);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  test('schema rollback is the latest real edit and survives field ordering and rejected saves', () async {
    await registry.upsertCustomApp(_journal('一'));
    final one = registry.findById(_jsonId)!;
    await registry.upsertCustomApp(_journal('二'));
    final two = registry.findById(_jsonId)!;
    expect(registry.previousVersion(_jsonId), same(one));
    await registry.upsertCustomApp(_journal('二', reorder: true));
    final noOp = registry.findById(_jsonId)!;
    expect(registry.previousVersion(_jsonId), same(one));
    fakeStore.refuse = true;
    await expectLater(registry.upsertCustomApp(_journal('三')), throwsStateError);
    expect(registry.findById(_jsonId), same(noOp));
    expect(registry.previousVersion(_jsonId), same(one));
    fakeStore.refuse = false;
    await registry.upsertCustomApp(_journal('三'));
    final three = registry.findById(_jsonId)!;
    expect(registry.previousVersion(_jsonId)?.pages['home']?.body, two.pages['home']?.body);
    expect(await registry.restorePrevious(_jsonId, revision: noOp.updatedAtMs), isFalse);
    expect(await registry.restorePrevious(_jsonId, revision: three.updatedAtMs), isTrue);
    expect(registry.findById(_jsonId)?.pages['home']?.body, two.pages['home']?.body);
  });

  test('declarative snapshots count against the same bounded source budget', () async {
    final seed = 'x' * 2800000;
    for (var i = 0; i < 3; i++) {
      final id = 'backup-$i';
      await registry.upsertCustomApp(_journal('旧').copyWith(id: id, initialState: {'seed': seed}));
      await registry.upsertCustomApp(_journal('新').copyWith(id: id));
    }
    expect(registry.previousVersion('backup-0'), isNull);
    for (final id in ['backup-1', 'backup-2']) {
      final retained = registry.previousVersion(id)?.initialState['seed'] as String?;
      expect(retained?.length, seed.length);
    }
    // A cold catalog reload reads the saved revision, not the volatile rollback.
    registry.resetForTest();
    await registry.ensureLoaded();
    expect(registry.findById('backup-2')?.initialState, {'count': 0});
    expect(registry.previousVersion('backup-2'), isNull);
  });

  testWidgets('saved from the active runner’s editor does not resume the retired source',
      (t) async {
    const older = '旧版计数';
    const newer = '新版计数';
    final installed = await t.runAsync(() => GbMiniAppTestRunner.handleDshMiniAppRpc(
      op: 'build',
      payload: {
        'appId': _tsId,
        'name': _tsName,
        'files': {'index.tsx': _source(older)},
      },
      approveBuild: (_) async => true,
    ));
    expect(installed?['saved'], true);
    final initial = registry.findById(_tsId)!;
    await openApp(t);
    try {
      await _tap(t, find.text(_tsName).first);
      expect(find.text('$older · 0'), findsOneWidget);
      await _tap(t, find.text('增加次数'));
      expect(find.text('$older · 1'), findsOneWidget);
      await _tap(t, find.byTooltip('小程序菜单'));
      await _tap(t, find.text('编辑源码'));
      final ide = find.byType(MiniAppStudioIdePage);
      expect(ide, findsOneWidget);
      final editor = find.descendant(of: ide, matching: find.byType(TextField)).last;
      expect(t.widget<TextField>(editor).controller!.text, contains('function Counter'));
      await t.enterText(editor, _source(newer));
      await _frames(t);
      await _tap(t, find.text('保存'));
      final saved = registry.findById(_tsId)!;
      expect(saved.updatedAtMs, greaterThan(initial.updatedAtMs));
      expect(saved.files['index.tsx'], contains(newer));
      await _back(t);
      expect(ide, findsNothing);
      expect(find.text('$older · 1'), findsNothing,
          reason: 'Changing the installed revision in the runner’s own editor must retire its old UI.');
      expect(find.text('小程序已有新版本'), findsOneWidget);
      expect(find.text('$newer · 1'), findsNothing, reason: 'Do not execute source until the user opens it.');
      expect(await storage.loadMiniAppKv(_tsId), {'count': 1});
      await _tap(t, find.text('打开已保存的版本'));
      expect(find.text('$newer · 1'), findsOneWidget);
      await _tap(t, find.text('增加次数'));
      await _back(t);
      expect(find.byType(MiniAppsCenterPage), findsOneWidget);
      await _tap(t, find.text(_tsName).first);
      expect(find.text('$newer · 2'), findsOneWidget);

      // A removed installed app cannot be relaunched, including the still
      // visible fullscreen route. Its real data cleanup remains authoritative.
      await t.runAsync(() => registry.deleteCustomApp(_tsId));
      await _frames(t);
      expect(find.text('小程序已删除'), findsOneWidget);
      expect(find.text('打开已保存的版本'), findsNothing);
      expect(find.text('增加次数'), findsNothing);
      await _back(t);
      expect(find.text(_tsName), findsNothing);
      expect(await storage.loadMiniAppKv(_tsId), isEmpty);
    } finally {
      await _end(t);
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));


  for (final revisionChanged in [false, true]) {
    testWidgets('ordinary chat miniapp_open cannot hijack the screen after '
        '${revisionChanged ? 'the installed revision changes' : 'leaving its originating conversation'}',
        (t) async {
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await registry.upsertCustomApp(_journal('原版'));
      final ctrl = await openApp(t, openWorkshop: false);
      try {
        ctrl.state = ctrl.state.copyWith(activeSessionId: 'ordinary-lab-origin');
        await _frames(t);
        final opening = ctrl.state.chatScope;

        Future<Map<String, dynamic>> request(String mode) {
          final scope = ctrl.state.chatScope;
          return GbMiniAppTestRunner.handleDshMiniAppRpc(
            op: 'open',
            payload: {'appId': _jsonId, 'mode': mode},
            appState: ctrl.state,
            appController: ctrl,
            stillCurrent: () => ctrl.state.chatScope == scope,
          );
        }

        final originalRequest = request('ide');
        await t.idle(); // Deliver the queued request, not its presentation frame.
        expect(find.byType(MiniAppStudioIdePage), findsNothing);
        if (revisionChanged) {
          final installed = registry.findById(_jsonId)!;
          expect(await registry.saveIfCurrent(_journal('当前版'), revision: installed.updatedAtMs),
              true);
          expect(registry.findById(_jsonId), isNot(same(installed)));
          expect(ctrl.state.chatScope, opening);
        } else {
          ctrl.startNewChat();
          expect(ctrl.state.chatScope, isNot(opening));
        }
        await _frames(t);
        final rejected = await originalRequest;
        expect(rejected['requested'], false);
        expect(rejected['retryable'], false);
        expect(rejected['code'], revisionChanged ? 'open_revision_changed' : 'open_chat_changed');
        expect(find.byType(MiniAppStudioIdePage), findsNothing,
            reason: 'Opening on the next frame cannot retain old navigation authority.');
        expect(find.byType(GbMiniAppHostRunner), findsNothing);

        // A fresh request from the viewed ordinary chat still opens the real
        // fullscreen runner. Going back and reopening keeps the saved data.
        ctrl.state = ctrl.state.copyWith(activeSessionId: 'ordinary-lab-current');
        await _frames(t);
        final valid = ctrl.state.chatScope;
        final edition = revisionChanged ? '当前版' : '原版';
        Future<void> openThroughChat(String mode) async {
          final result = request(mode);
          await _frames(t);
          expect((await result)['requested'], true);
        }

        await openThroughChat('ide');
        expect(find.byType(MiniAppStudioIdePage), findsOneWidget);
        await _back(t);
        expect(ctrl.state.chatScope, valid);
        await openThroughChat('run');
        expect(find.byType(GbMiniAppHostRunner), findsOneWidget);
        expect(find.text('$edition · 0'), findsOneWidget);
        await _tap(t, find.text('记一次'));
        await _back(t);
        expect(ctrl.state.chatScope, valid);
        await openThroughChat('run');
        expect(find.text('$edition · 1'), findsOneWidget);
      } finally {
        await _end(t);
      }
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  }

  testWidgets('an unpresented miniapp_open expires and never replays when the shell appears', (t) async {
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await registry.upsertCustomApp(_journal('过期测试'));
    final ctrl = GrassBagController();
    final container = ProviderContainer(overrides: [appProvider.overrideWith((_) => ctrl)]);
    addTearDown(container.dispose);
    container.read(appProvider);
    await _frames(t);
    ctrl.setGlassTier(GrassBagGlassTier.solid);
    ctrl.state = ctrl.state.copyWith(onboardingCompleted: true, activeSessionId: 'ordinary-no-shell');

    final result = GbMiniAppTestRunner.handleDshMiniAppRpc(
      op: 'open', payload: {'appId': _jsonId, 'mode': 'ide'},
      appState: ctrl.state, appController: ctrl,
    );
    await t.idle();
    expect(ctrl.state.pendingLaunchMiniApp?.id, _jsonId);
    await t.pump(const Duration(seconds: 3));
    final refused = await result;
    expect(refused['code'], 'open_unavailable');
    expect(refused['requested'], false);
    expect(refused['retryable'], false);
    expect(ctrl.state.pendingLaunchMiniApp, isNull);

    await t.pumpWidget(
        UncontrolledProviderScope(container: container, child: const GrassBagApp(skipLaunchGate: true)));
    await _frames(t);
    expect(find.byType(GrassBagShell), findsOneWidget);
    expect(find.byType(MiniAppStudioIdePage), findsNothing);
    expect(find.byType(GbMiniAppHostRunner), findsNothing);
    await _end(t);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('a deleted workshop entry never launches a stale installed program',
      (t) async {
    await registry.upsertCustomApp(GbMiniAppPackage(
      id: _tsId,
      name: _tsName,
      initialPage: '',
      pages: const {},
      runtimeKind: GbMiniAppRuntimeKind.scripting,
      entryFile: 'index.tsx',
      files: {'index.tsx': _source('已安装')},
    ));
    await openApp(t);
    try {
      await openMenu(t, _tsName);
      expect(find.text('立即运行'), findsOneWidget);
      // A separate authorized edit surface finishes deletion after this
      // option was built. Do not apply it to a detached preview.
      await t.runAsync(() => registry.deleteCustomApp(_tsId));
      await _tap(t, find.text('立即运行'));
      expect(find.text('小程序已删除，无法打开'), findsOneWidget);
      expect(find.byType(GbMiniAppHostRunner), findsNothing);
      expect(await storage.loadMiniAppKv(_tsId), isEmpty);
    } finally {
      await _end(t);
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));


  testWidgets('saved AI revisions reopen one TSX store; imports and temporary runs do not inherit it',
      (t) async {
    const older = '初稿';
    const newer = '新稿';
    Future<Map<String, dynamic>> save(String edition, {int? revision, bool approve = true}) => t
        .runAsync(() => GbMiniAppTestRunner.handleDshMiniAppRpc(
              op: 'build',
              payload: {
                'appId': _tsId,
                'name': _tsName,
                'files': {'index.tsx': _source(edition)},
                if (revision != null) 'baseRevision': revision,
              },
              approveBuild: (_) async => approve,
            ))
        .then((result) => result!);
    expect((await save(older))['saved'], true);
    final first = registry.findById(_tsId)!;
    final ctrl = await openApp(t);
    await _tap(t, find.text(_tsName).first);
    expect(find.text('$older · 0'), findsOneWidget);
    await _tap(t, find.text('增加次数'));
    await _back(t);
    expect(await storage.loadMiniAppKv(_tsId), {'count': 1});

    expect((await save(newer, revision: first.updatedAtMs, approve: false))['saved'], false);
    expect(registry.findById(_tsId), same(first));
    expect((await save(newer, revision: first.updatedAtMs))['saved'], true);
    final revised = registry.findById(_tsId)!;
    await _frames(t);
    await _tap(t, find.text(_tsName).first);
    expect(find.text('$newer · 1'), findsOneWidget);
    await _back(t);

    final archive = ScriptingPackageImporter.buildStoredZip({
      'script.json': Uint8List.fromList(utf8.encode(jsonEncode({'name': _tsName, 'id': _tsId}))),
      'index.tsx': Uint8List.fromList(utf8.encode(_source('导入稿'))),
    });
    pickedArchive = archive;
    await _tap(t, find.text('导入').first);
    await _tap(t, find.text('选择本地 .scripting / .zip / .tsx 文件'));
    final review = find.text('检查小程序');
    // Archive inspection uses a real worker isolate in the app. Wait for the
    // review itself, not a fixed number of synthetic animation frames.
    final stop = DateTime.now().add(const Duration(seconds: 6));
    while (review.evaluate().isEmpty && DateTime.now().isBefore(stop)) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await t.pump(const Duration(milliseconds: 35));
    }
    await _frames(t);
    expect(review, findsOneWidget);
    expect(registry.customApps.single, same(revised));
    expect(find.byType(GbMiniAppHostRunner), findsNothing);
    await _tap(t, find.text('保存副本，不运行'));
    final installed = registry.customApps.singleWhere((p) => p.id != _tsId);
    expect(installed.name, '$_tsName（导入）');
    expect(find.byType(GbMiniAppHostRunner), findsNothing);
    expect(await storage.loadMiniAppKv(installed.id), isEmpty);
    expect(await storage.loadMiniAppPermissions(installed.id), isEmpty);
    await _tap(t, find.text(installed.name).first);
    expect(find.text('导入稿 · 0'), findsOneWidget);
    await _tap(t, find.text('增加次数'));
    await _back(t);
    expect(await storage.loadMiniAppKv(installed.id), {'count': 1});
    expect(await storage.loadMiniAppKv(_tsId), {'count': 1});

    final permission = GbMiniAppPermission.storage;
    await perms.setGrant(_tsId, permission, GbPermissionGrant.denied);
    await _tap(t, find.text(_tsName).first);
    expect(find.text('$newer · 0'), findsOneWidget);
    await _tap(t, find.text('增加次数'));
    expect(find.text('保存未完成'), findsOneWidget);
    await _back(t);
    expect(await storage.loadMiniAppKv(_tsId), {'count': 1});
    expect(await registry.restorePrevious(_tsId, revision: revised.updatedAtMs), isTrue);
    expect(perms.grantState(_tsId, permission), GbPermissionGrant.denied);
    await openMenu(t, _tsName);
    await _tap(t, find.text('创建副本并定制'));
    final duplicate = registry.customApps.singleWhere((pkg) => pkg.id.startsWith('gb-copy-'));
    expect(await storage.loadMiniAppKv(duplicate.id), isEmpty);
    expect(await storage.loadMiniAppPermissions(duplicate.id), isEmpty);
    await perms.setGrant(_tsId, permission, GbPermissionGrant.granted);
    await _back(t); // back from Studio to the actual Shell before opening in Temporary.
    ctrl.startTemporaryChat(announce: false);
    ctrl.requestLaunchMiniApp(registry.findById(_tsId)!);
    await _frames(t);
    expect(find.text('$older · 0'), findsOneWidget);
    await _tap(t, find.text('增加次数'));
    GrassBagController.allowLoopbackRemoteForTest = true;
    addTearDown(() => GrassBagController.allowLoopbackRemoteForTest = false);
    final host = ctrl.addRemoteHost('http://127.0.0.1:9', name: '合成离线主机', autoProbe: false, silent: true)!;
    ctrl.state = ctrl.state.copyWith(activeHostId: host.id);
    await _frames(t);
    expect(find.byType(GbMiniAppHostRunner), findsNothing);
    expect(await storage.loadMiniAppKv(_tsId), {'count': 1});
    expect(await storage.loadMiniAppKv(installed.id), {'count': 1});
    ctrl.exitTemporaryChat(silent: true);
    ctrl.requestLaunchMiniApp(registry.findById(_tsId)!);
    await _frames(t);
    expect(find.text('$older · 1'), findsOneWidget);
    await _back(t);
    await _end(t);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));
}
