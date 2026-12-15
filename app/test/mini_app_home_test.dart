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
import 'package:grassbag/ui/features/mini_apps_page.dart';
import 'package:grassbag/ui/shell/grassbag_shell.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _source = '''
import { Storage, Text, Button, VStack, useState } from "scripting"
export default function Daily() {
  const [n, setN] = useState(Storage.get("count") ?? 0)
  function inc() {
    Storage.set("count", n+1)
    setN(n+1)
  }
  return <VStack>
    <Text>{"轮次" + n}</Text>
    <Button title="记一轮" action={inc} />
  </VStack>
}''';

GbMiniAppPackage _daily({String id = 'daily'}) =>
    createBlankScriptingTemplate().copyWith(
        id: id,
        name: '每日记录',
        permissions: const ['storage'],
        files: const {'index.tsx': _source});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final registry = GbMiniAppRegistry.instance;
  final store = GrassBagStorage.instance;
  final permissions = GbMiniAppPermissionManager.instance;
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const channel = MethodChannel('dev.grassbag/native');
  final calls = <MethodCall>[];
  String? pending;
  String pinResult = 'requested';
  Completer<String?>? delay;
  Completer<String?>? historyGate;
  setUp(() {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues({});
    store.resetCacheForTest();
    registry.resetForTest();
    GbMiniAppSkillRegistry.instance.resetForTest();
    permissions.resetForTest();
    calls.clear();
    pending = null;
    delay = null;
    historyGate = null;
    pinResult = 'requested';
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'storage.readJson' &&
          call.arguments['name'] == 'offline_history_v1.json' &&
          historyGate != null) {
        return historyGate!.future;
      }
      if (call.method.startsWith('miniapp.')) calls.add(call);
      if (call.method == 'miniapp.pinHome') return pinResult;
      if (call.method == 'miniapp.takeHome') {
        if (delay != null) return delay!.future;
        final ticket = pending;
        pending = null;
        return ticket;
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  });

  Future<GbMiniAppPackage> install([String id = 'daily']) async {
    await registry.upsertCustomApp(_daily(id: id));
    return registry.findById(id)!;
  }

  Future<void> frames(WidgetTester t) async {
    await t.pump();
    for (int i = 0; i < 5; i++) {
      await t.pump(const Duration(milliseconds: 110));
    }
    expect(t.takeException(), isNull);
  }

  Future<GrassBagController> app(WidgetTester t,
      {bool temporary = false, bool fullGate = false}) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(412, 915);
    addTearDown(t.view.reset);
    final ctrl = GrassBagController();
    final c =
        ProviderContainer(overrides: [appProvider.overrideWith((_) => ctrl)]);
    addTearDown(c.dispose);
    ctrl.setGlassTier(GrassBagGlassTier.solid);
    ctrl.state = ctrl.state
        .copyWith(isTemporaryChat: temporary, onboardingCompleted: true);
    await t.pumpWidget(UncontrolledProviderScope(
        container: c, child: GrassBagApp(skipLaunchGate: !fullGate)));
    await frames(t);
    return ctrl;
  }

  Future<void> end(WidgetTester t) async {
    await t.pumpWidget(const SizedBox.shrink());
    await t.pump(const Duration(seconds: 16));
  }

  Future<void> wake(
      WidgetTester t, GrassBagController ctrl, String? key) async {
    pending = key;
    ctrl.onMiniAppHomeWake!();
    await frames(t);
  }

  Future<void> back(WidgetTester t) async {
    await t.binding.handlePopRoute();
    await frames(t);
  }

  final runner = find.byKey(const ValueKey('miniapp-home-runner'));
  final pin = find.byKey(const ValueKey('miniapp-pin-home'));
  Iterable<MethodCall> pins() =>
      calls.where((c) => c.method == 'miniapp.pinHome');

  test(
      'only a unique installed, offline-capable revision can resolve a launcher ticket',
      () async {
    final app = await install();
    final key = await MiniAppHome.ticket(app);
    expect(key, matches(RegExp(r'^gbm-[a-f0-9]{32}-[a-f0-9]{32}$')));
    expect(await MiniAppHome.resolve([app], key), same(app));
    expect(await MiniAppHome.resolve([app, app], key), isNull);
    for (final bad in [
      '',
      app.name,
      app.id,
      'scripting://run/每日记录',
      '$key?x=1',
      _source
    ]) {
      expect(await MiniAppHome.resolve([app], bad), isNull);
    }
    for (final bad in [
      app.copyWith(id: 'daily2'),
      app.copyWith(name: '改名'),
      app.copyWith(updatedAtMs: app.updatedAtMs + 1),
      app.copyWith(files: const {
        'index.tsx': _source,
        'extra.ts': 'export const value = 7;'
      }),
    ]) {
      expect(await MiniAppHome.resolve([bad], key), isNull);
    }
    for (final blocked in [
      app.copyWith(builtIn: true),
      app.copyWith(id: 'gb-import-review'),
      app.copyWith(id: '__gb_shared__'),
      app.copyWith(updatedAtMs: 0),
      app.copyWith(
          entryFile: 'widget.tsx',
          widgetFile: 'widget.tsx',
          files: const {'widget.tsx': _source}),
      app.copyWith(permissions: const ['unknown']),
      app.copyWith(permissions: const ['storage', 'network']),
      app.copyWith(files: const {'index.tsx': 'GrassBag.ai.complete("noop")'}),
    ]) {
      expect(MiniAppHome.eligible(blocked), isFalse);
    }
    registry.resetForTest();
    await registry.ensureLoaded();
    expect((await MiniAppHome.resolve(registry.customApps, key))?.id, app.id);
  });

  test(
      'offline installed bindings cannot reach a host, global Storage or revoked data',
      () async {
    final pkg = await install();
    final bridge = MiniAppHostBridge(
        package: pkg,
        homeShortcut: true,
        stillInstalled: () => identical(registry.findById(pkg.id), pkg));
    final engine = ScriptingEngine(
        files: pkg.files,
        entryFile: pkg.entryFile,
        hostBindingsBuilder: bridge.buildBindings,
        restrictedPreview: true);
    addTearDown(engine.dispose);
    addTearDown(bridge.dispose);
    await store.saveMiniAppKv('__gb_shared__', {'visible': 9});
    await store.saveMiniAppKv(pkg.id, {'count': 2});
    await bridge.hydrate();
    final bindings = bridge.buildBindings(engine);
    expect(bindings.keys,
        unorderedEquals(['Storage', 'localStorage', 'Script', 'Navigation']));
    final storage = bindings['Storage'] as Map;
    Object? call(String fn, List<Object?> args) =>
        (storage[fn] as ScriptingCallable).callSync(args);
    expect(call('get', ['count']), 2);
    expect(
        call('get', [
          'visible',
          {'shared': true}
        ]),
        isNull);
    expect(
        call('set', [
          'visible',
          5,
          {'shared': true}
        ]),
        false);
    expect(await store.loadMiniAppKv('__gb_shared__'), {'visible': 9});
    await permissions.setGrant(
        pkg.id, GbMiniAppPermission.storage, GbPermissionGrant.denied);
    expect(call('get', ['count']), isNull);
    expect(call('set', ['count', 9]), false);
    expect(call('contains', ['count']), false);
    expect(call('keys', []), isEmpty);
    expect(await store.loadMiniAppKv(pkg.id), {'count': 2});
  });

  test(
      'fast close persists last edit, retirement never resurrects a removed namespace',
      () async {
    final pkg = await install();
    Future<MiniAppHostBridge> edit(int count) async {
      final bridge = MiniAppHostBridge(
          package: pkg,
          homeShortcut: true,
          stillInstalled: () => identical(registry.findById(pkg.id), pkg));
      final engine = ScriptingEngine(
          files: pkg.files,
          entryFile: pkg.entryFile,
          hostBindingsBuilder: bridge.buildBindings,
          restrictedPreview: true);
      addTearDown(engine.dispose);
      await bridge.hydrate();
      final storage = bridge.buildBindings(engine)['Storage'] as Map;
      (storage['set'] as ScriptingCallable).callSync(['count', count]);
      return bridge;
    }

    (await edit(5)).dispose();
    await Future<void>.delayed(Duration.zero);
    expect(await store.loadMiniAppKv(pkg.id), {'count': 5});
    final stale = await edit(6);
    await registry.deleteCustomApp(pkg.id);
    stale.dispose();
    await Future<void>.delayed(Duration.zero);
    expect(await store.loadMiniAppKv(pkg.id), isEmpty);
  });

  testWidgets(
      'real Studio menu: Cancel never calls launcher, continue requests pin, never claims acceptance',
      (t) async {
    final result =
        (await t.runAsync(() => GbMiniAppTestRunner.handleDshMiniAppRpc(
            op: 'build',
            payload: {
              'appId': 'daily',
              'name': '每日记录',
              'files': {'index.tsx': _source}
            },
            approveBuild: (_) async => true)))!;
    expect(result['saved'], true);
    final pkg = registry.findById('daily')!;
    expect(pkg.requiresSkillConsent, isTrue);
    await app(t);
    final nav = Navigator.of(t.element(find.byType(GrassBagShell)));
    unawaited(nav.push(
        MaterialPageRoute<void>(builder: (_) => const MiniAppsCenterPage())));
    await frames(t);
    Future<void> ask() async {
      final menu = find.byTooltip('每日记录的更多操作');
      await Scrollable.ensureVisible(t.element(menu), alignment: .5);
      await frames(t);
      await t.tap(menu);
      await frames(t);
      await t.ensureVisible(pin);
      await t.tap(pin);
      await frames(t);
    }

    await ask();
    expect(pins(), isEmpty);
    await t.tap(find.text('取消').last);
    await frames(t);
    expect(pins(), isEmpty);
    await ask();
    await t.tap(find.text('继续添加').last);
    await frames(t);
    expect(pins().single.arguments,
        {'key': await MiniAppHome.ticket(pkg), 'label': pkg.name});
    expect(runner, findsNothing);
    expect(find.text('已请求添加，请在系统桌面确认'), findsOneWidget);
    pinResult = 'unsupported';
    await ask();
    await t.tap(find.text('继续添加').last);
    await frames(t);
    expect(pins(), hasLength(2));
    expect(find.text('当前桌面不支持添加快捷方式，可在工坊打开'), findsOneWidget);
    await end(t);
  });

  for (final tsx in [false, true]) {
    for (final exit in ['back', 'end-private', 'switch-host']) {
      testWidgets('private runner state: $exit, scripting=$tsx', (t) async {
        final pkg = tsx ? _daily(id: 'isolated-pad') : const GbMiniAppPackage(
          id: 'isolated-pad',
          name: '记录',
          initialPage: 'daily',
          initialState: {'count': 0},
          pages: {
            'daily': GbMiniAppPageSpec(id: 'daily', title: '记录', body: {
              'type': 'column',
              'children': [
                {'type': 'text', 'text': '轮次{{state.count}}'},
                {'type': 'button', 'label': '记一轮', 'action': {'type': 'increment', 'target': 'count'}},
              ],
            }),
          },
        );
        await registry.upsertCustomApp(pkg);
        final saved = registry.findById(pkg.id)!;
        final other = await install('independent');
        await store.saveMiniAppKv(other.id, {'count': 31});
        if (tsx) {
          await store.saveMiniAppKv(pkg.id, {'count': 7});
        } else {
          await store.saveMiniAppState(pkg.id, {'count': 7});
        }

        final ctrl = await app(t, temporary: true);
        ctrl.requestLaunchMiniApp(saved);
        await frames(t);
        final screen = find.byType(GbMiniAppHostRunner);
        final initial = find.text('轮次0').evaluate().isNotEmpty;
        expect(screen, findsOneWidget);
        await t.tap(find.text('记一轮'));
        await frames(t);
        final isolatedEdit = find.text('轮次1').evaluate().isNotEmpty;
        // Invalidate while another debounced edit is still pending.
        await t.tap(find.text('记一轮'));
        await t.pump();
        if (exit == 'back') {
          await back(t);
        } else if (exit == 'switch-host') {
          ctrl.state = ctrl.state.copyWith(activeHostId: 'other-host');
        } else {
          ctrl.exitTemporaryChat(silent: true);
        }
        await frames(t);
        final retired = screen.evaluate().isEmpty;
        if (!retired) await back(t);
        if (ctrl.state.isTemporaryChat) ctrl.exitTemporaryChat(silent: true);
        await frames(t);
        final old = tsx ? await store.loadMiniAppKv(pkg.id) : await store.loadMiniAppState(pkg.id);
        ctrl.requestLaunchMiniApp(saved);
        await frames(t);
        final restored = find.text('轮次7').evaluate().isNotEmpty;
        await t.tap(find.text('记一轮'));
        await frames(t);
        await back(t);
        final ordinary = tsx ? await store.loadMiniAppKv(pkg.id) : await store.loadMiniAppState(pkg.id);
        expect(old, {'count': 7});
        expect(initial, isTrue);
        expect(isolatedEdit, isTrue);
        expect(retired, isTrue);
        expect(restored, isTrue);
        expect(ordinary, {'count': 8});
        if (tsx) {
          await wake(t, ctrl, await MiniAppHome.ticket(saved));
          expect(runner, findsOneWidget);
          expect(find.text('轮次8'), findsOneWidget);
          await back(t);
        }
        await end(t);
        expect(await store.loadMiniAppKv(other.id), {'count': 31});
      }, variant: TargetPlatformVariant.only(TargetPlatform.android));
    }
  }

  test('private runner state: shared Storage and reset cannot reach ordinary namespaces', () async {
    final pkg = await install('scope-test');
    final regular = MiniAppHostBridge(package: pkg);
    final temporary = MiniAppHostBridge(package: pkg, ownsStorage: () => false);
    final engine = ScriptingEngine(
      files: pkg.files, entryFile: pkg.entryFile, hostBindingsBuilder: regular.buildBindings,
    );
    addTearDown(engine.dispose);
    addTearDown(regular.dispose);
    addTearDown(temporary.dispose);
    await store.saveMiniAppKv(pkg.id, {'count': 42});
    await regular.hydrate();
    await temporary.hydrate();
    final a = regular.buildBindings(engine)['Storage'] as Map;
    final b = temporary.buildBindings(engine)['Storage'] as Map;
    const sharing = {'shared': true};
    Object? call(Map target, String name, List<Object?> args) =>
        (target[name] as ScriptingCallable).callSync(args);
    expect(call(a, 'set', ['private-test', '普通', sharing]), isTrue);
    expect(call(b, 'get', ['private-test', sharing]), isNull);
    expect(call(b, 'get', ['count']), isNull);
    expect(call(b, 'set', ['private-test', '仅临时', sharing]), isTrue);
    expect(call(b, 'set', ['count', 99]), isTrue);
    expect(call(b, 'get', ['count']), 99);
    await temporary.flushStorageNow();
    await temporary.clearStorage();
    expect(call(a, 'get', ['private-test', sharing]), '普通');
    expect((await store.loadMiniAppKv('__gb_shared__'))['private-test'], '普通');
    expect(await store.loadMiniAppKv(pkg.id), {'count': 42});
    call(a, 'remove', ['private-test', sharing]);
  });

  testWidgets(
      'Studio and shortcut use the same saved namespace without overlapping fullscreen runners',
      (t) async {
    final pkg = await install('gb-home-fixture-roundtrip');
    final key = await MiniAppHome.ticket(pkg);
    final ctrl = await app(t);
    final nav = Navigator.of(t.element(find.byType(GrassBagShell)));
    unawaited(nav.push(
        MaterialPageRoute<void>(builder: (_) => const MiniAppsCenterPage())));
    await frames(t);
    Future<void> ordinary() async {
      final menu = find.byTooltip('每日记录的更多操作');
      await Scrollable.ensureVisible(t.element(menu), alignment: .5);
      await frames(t);
      await t.tap(menu);
      await frames(t);
      await t.tap(find.text('立即运行').last);
      await frames(t);
      expect(
          t
              .widget<GbMiniAppHostRunner>(find.byType(GbMiniAppHostRunner))
              .homeShortcut,
          isFalse);
    }

    await ordinary();
    expect(find.text('轮次0'), findsOneWidget);
    await t.tap(find.text('记一轮'));
    await frames(t);
    await wake(t, ctrl, key);
    expect(
        find.byType(GbMiniAppHostRunner, skipOffstage: false), findsOneWidget);
    expect(runner, findsNothing);
    await back(t);
    await wake(t, ctrl, null);
    expect(runner, findsNothing);
    await wake(t, ctrl, key);
    expect(runner, findsOneWidget);
    expect(find.text('轮次1'), findsOneWidget);
    await t.tap(find.text('记一轮'));
    await frames(t);
    await back(t);
    await ordinary();
    expect(find.text('轮次2'), findsOneWidget);
    await end(t);
  });

  testWidgets(
      'cold and warm real app share installed data, do not duplicate or cross project, Back restores shell',
      (t) async {
    final pkg = await install();
    final other = await install('other');
    await store.saveMiniAppKv(pkg.id, {'count': 7});
    await store.saveMiniAppKv(other.id, {'count': 20});
    final key = await MiniAppHome.ticket(pkg);
    final second = await MiniAppHome.ticket(other);
    pending = key;
    registry.resetForTest();
    final ctrl = await app(t);
    expect(runner, findsOneWidget);
    expect(t.widget<GbMiniAppHostRunner>(runner).homeShortcut, isTrue);
    expect(find.text('轮次7'), findsOneWidget);
    expect(find.byType(MiniAppsCenterPage), findsNothing);
    expect(find.byType(GrassBagShell), findsNothing);
    await t.tap(find.text('记一轮'));
    await frames(t);
    expect(find.text('轮次8'), findsOneWidget);
    await wake(t, ctrl, key);
    await wake(t, ctrl, second);
    expect(
        find.byType(GbMiniAppHostRunner, skipOffstage: false), findsOneWidget);
    expect(find.text('轮次8'), findsOneWidget);
    await back(t);
    expect(find.byType(GrassBagShell), findsOneWidget);
    expect(runner, findsNothing);
    expect(await store.loadMiniAppKv(pkg.id), {'count': 8});
    expect(await store.loadMiniAppKv(other.id), {'count': 20});
    pending = key;
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await frames(t);
    expect(find.text('轮次8'), findsOneWidget);
    await back(t);
    await wake(t, ctrl, second);
    expect(find.text('轮次20'), findsOneWidget);
    await end(t);
  });

  testWidgets(
      'returning Android cold boot opens behind the real gate, revoked storage cannot give a false empty state',
      (t) async {
    final pkg = await install();
    final ticket = await MiniAppHome.ticket(pkg);
    pending = ticket;
    final ctrl = await app(t, fullGate: true);
    for (int i = 0; i < 10 && runner.evaluate().isEmpty; i++) {
      await frames(t);
    }
    await frames(t);
    expect(runner, findsOneWidget);
    expect(find.text('轮次0'), findsOneWidget);
    await back(t);
    await t.pump(const Duration(seconds: 10));
    await frames(t);
    await permissions.setGrant(
        pkg.id, GbMiniAppPermission.storage, GbPermissionGrant.denied);
    await wake(t, ctrl, ticket);
    expect(runner, findsNothing);
    expect(pending, isNull);
    await end(t);
  });

  test('same source save keeps a pinned revision; edit, restore and delete revoke old entries', () async {
    final current = await install();
    final key = await MiniAppHome.ticket(current);
    final stored = {'count': 2, 'grassbag.widget': {'value': 2, 'goal': 6}};
    await store.saveMiniAppKv(current.id, stored);
    Iterable<MethodCall> retirements() => calls.where((call) => call.method == 'miniapp.retireHome');

    final duplicate = GbMiniAppPackage.fromJson(current.toJson());
    expect(await registry.saveIfCurrent(duplicate, revision: current.updatedAtMs,
        stillCurrent: () => false), isFalse);
    expect(await registry.saveIfCurrent(duplicate, revision: current.updatedAtMs), isTrue);
    expect(registry.findById(current.id), same(current));
    expect(await MiniAppHome.resolve(registry.allApps, key), same(current));
    expect(registry.previousVersion(current.id), isNull);
    expect(retirements(), isEmpty);
    expect(await store.loadMiniAppKv(current.id), stored);

    final edited = current.copyWith(files: {'index.tsx': _source.replaceFirst('轮次', '新版轮次')});
    expect(await registry.saveIfCurrent(edited, revision: current.updatedAtMs), isTrue);
    final updated = registry.findById(current.id)!;
    final changedKey = await MiniAppHome.ticket(updated);
    expect(changedKey, isNot(key));
    expect(await MiniAppHome.resolve(registry.allApps, key), isNull);
    expect(await registry.saveIfCurrent(duplicate, revision: current.updatedAtMs), isFalse);
    expect(retirements(), hasLength(1));

    expect(await registry.restorePrevious(current.id, revision: updated.updatedAtMs), isTrue);
    final restored = registry.findById(current.id)!;
    final restoredKey = await MiniAppHome.ticket(restored);
    expect(restored.entrySource, current.entrySource);
    expect(restoredKey, isNot(anyOf(key, changedKey)));
    expect(await MiniAppHome.resolve(registry.allApps, key), isNull);
    expect(await MiniAppHome.resolve(registry.allApps, changedKey), isNull);
    expect(await store.loadMiniAppKv(current.id), stored);
    expect(retirements(), hasLength(2));

    await registry.deleteCustomApp(current.id);
    expect(await MiniAppHome.resolve(registry.allApps, restoredKey), isNull);
    expect(await store.loadMiniAppKv(current.id), isEmpty);
    expect(retirements(), hasLength(3));
  });

  testWidgets(
      'modified, deleted and replacement IDs cannot reuse stale tickets or replay pending',
      (t) async {
    final first = await install();
    final stale = await MiniAppHome.ticket(first);
    final ctrl = await app(t);
    await wake(t, ctrl, stale);
    expect(runner, findsOneWidget);
    final edited = await install();
    await frames(t);
    expect(runner, findsNothing);
    await wake(t, ctrl, stale);
    expect(runner, findsNothing);
    final current = await MiniAppHome.ticket(edited);
    await registry.deleteCustomApp(first.id);
    await wake(t, ctrl, current);
    expect(runner, findsNothing);
    await install();
    await wake(t, ctrl, current);
    expect(runner, findsNothing);
    final retired = calls.where((c) => c.method == 'miniapp.retireHome');
    expect(retired, hasLength(2));
    expect(retired.first.arguments, {'prefix': MiniAppHome.prefix(first.id)});
    await end(t);
  });

  testWidgets('cold Android shortcut survives restoring cached ordinary chat identity', (t) async {
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final pkg = await install();
    final key = await MiniAppHome.ticket(pkg);
    await store.saveMiniAppKv(pkg.id, {'count': 7});
    const sessionId = 'offline-startup-fixture';
    expect(await store.saveHostContexts({
      'local': {'lastSessionId': sessionId},
    }), isTrue);
    final history = Completer<String?>();
    final ticket = Completer<String?>();
    historyGate = history;
    delay = ticket;
    final ctrl = await app(t, fullGate: true);
    try {
      for (var i = 0; i < 4 && !calls.any((c) => c.method == 'miniapp.takeHome'); i++) {
        await frames(t);
      }
      expect(calls.where((c) => c.method == 'miniapp.takeHome'), isNotEmpty);
      final starting = ctrl.state.chatScope;
      expect(starting.session, isNull);
      expect(starting.temporary, isFalse);
      history.complete(jsonEncode({
        'local': {
          'savedAt': 1000,
          'sessions': {
            sessionId: {
              'id': sessionId,
              'title': '启动恢复样例',
              'turns': [
                {'turnId': 'one', 'userText': '归档样例', 'assistantText': '已保存'},
              ],
            },
          },
        },
      }));
      await t.idle();
      expect(ctrl.state.activeSessionId, sessionId, reason: 'The real startup loader must restore the saved ordinary conversation.');
      expect(ctrl.state.sessionRenderGen, starting.generation,
          reason: 'Restoring a cached ID is not new user navigation.');
      delay = null;
      ticket.complete(key);
      await frames(t);
      expect(runner, findsOneWidget);
      expect(find.text('轮次7'), findsOneWidget);
    } finally {
      if (!history.isCompleted) history.complete(null);
      if (!ticket.isCompleted) ticket.complete(null);
      historyGate = null;
      delay = null;
      await end(t);
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  for (final change in ['next-chat', 'private-roundtrip', 'queued-while-private']) {
    testWidgets('pending Android launcher wake keeps its original context ($change)', (t) async {
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      final pkg = await install();
      final key = await MiniAppHome.ticket(pkg);
      await store.saveMiniAppKv(pkg.id, {'count': 7});
      final ctrl = await app(t);
      try {
        if (change == 'next-chat') {
          ctrl.state = ctrl.state.copyWith(activeSessionId: 'ordinary-origin');
          await frames(t);
        }
        final origin = ctrl.state.chatScope;
        final delayed = Completer<String?>();
        delay = delayed;
        int reads() => calls.where((c) => c.method == 'miniapp.takeHome').length;
        final before = reads();
        ctrl.onMiniAppHomeWake!();
        await t.idle();
        expect(reads(), before + 1, reason: 'The native ticket read must already be awaiting a reply.');
        expect(runner, findsNothing);

        if (change == 'next-chat') {
          ctrl.startNewChat();
          expect(ctrl.state.activeSessionId, isNull);
        } else {
          ctrl.startTemporaryChat(announce: false);
          expect(ctrl.state.isTemporaryChat, isTrue);
          if (change == 'queued-while-private') {
            pending = key;
            ctrl.onMiniAppHomeWake!();
            await t.idle();
            expect(reads(), before + 1, reason: 'The second wake must be coalesced, not take the ticket early.');
          }
          ctrl.exitTemporaryChat(silent: true);
          expect(ctrl.state.isTemporaryChat, isFalse);
          expect(ctrl.state.activeSessionId, origin.session);
        }
        expect(ctrl.state.activeHostId, origin.host);
        expect(ctrl.state.chatScope, isNot(origin));
        if (change == 'queued-while-private') {
          // The shell may also wake on resume after leaving Temporary Chat.
          // It cannot relabel the existing private request as ordinary.
          ctrl.onMiniAppHomeWake!();
          await t.idle();
          expect(reads(), before + 1);
        }

        delay = null;
        delayed.complete(change == 'queued-while-private' ? null : key);
        await frames(t);
        expect(runner, findsNothing, reason: 'A launcher wake must not open after its original context has changed.');
        expect(find.byType(GbMiniAppHostRunner, skipOffstage: false), findsNothing);
        expect(find.text(change == 'queued-while-private'
            ? '请在普通会话中重新打开桌面快捷方式'
            : '界面已切换，请从桌面重新打开小程序'), findsOneWidget);
        expect(pending, isNull);
        expect(await store.loadMiniAppKv(pkg.id), {'count': 7});

        // An empty resume must not replay the rejected wake, but a fresh tap
        // from the current ordinary conversation may still open saved data.
        await wake(t, ctrl, null);
        expect(runner, findsNothing);
        await wake(t, ctrl, key);
        expect(runner, findsOneWidget);
        expect(find.text('轮次7'), findsOneWidget);
        await back(t);
      } finally {
        delay = null;
        await end(t);
      }
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  }

  testWidgets(
      'temporary, modal, payload and host change block shortcut without deferred replay',
      (t) async {
    final key = await MiniAppHome.ticket(await install());
    final ctrl = await app(t, temporary: true);
    await wake(t, ctrl, key);
    expect(runner, findsNothing);
    ctrl.state = ctrl.state.copyWith(isTemporaryChat: false);
    await wake(t, ctrl, null);
    expect(runner, findsNothing);
    await wake(t, ctrl, 'scripting://run/每日记录');
    expect(runner, findsNothing);
    final context = t.element(find.byType(GrassBagShell));
    unawaited(showDialog<void>(
        context: context,
        builder: (_) => const AlertDialog(title: Text('保持弹窗'))));
    await frames(t);
    await wake(t, ctrl, key);
    expect(find.text('保持弹窗'), findsOneWidget);
    expect(runner, findsNothing);
    await back(t);
    await wake(t, ctrl, null);
    expect(runner, findsNothing);
    final delayed = Completer<String?>();
    delay = delayed;
    ctrl.onMiniAppHomeWake!();
    await t.pump();
    ctrl.state = ctrl.state.copyWith(activeHostId: 'changed');
    delay = null;
    delayed.complete(key);
    await frames(t);
    expect(runner, findsNothing);
    await wake(t, ctrl, key);
    expect(runner, findsOneWidget);
    ctrl.state = ctrl.state.copyWith(isTemporaryChat: true);
    await frames(t);
    expect(runner, findsNothing);
    await end(t);
  });
}
