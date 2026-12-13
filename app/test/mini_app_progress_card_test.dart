import 'dart:async';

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
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

const _source = '''
import { Storage, Text, Button, VStack, useState } from "scripting"

export default function Focus() {
  const [n, setN] = useState(Storage.get("count") ?? 0)
  function save(value) {
    Storage.set("count", value)
    Storage.set("grassbag.widget", { value: value, goal: 4 })
    setN(value)
  }
  return <VStack spacing={16}>
    <Text font="title">专注练习</Text>
    <Text font="largeTitle">{n + " / 4"}</Text>
    <Button title="完成一轮" action={() => save(n < 4 ? n + 1 : 4)} />
    <Button title="重新开始" action={() => save(0)} />
  </VStack>
}
''';
const _field = MiniAppProgressCard.field;

class _TestStorage extends InMemorySharedPreferencesStore {
  _TestStorage() : super.empty();
  bool reject = false;
  Completer<bool>? slow;

  @override
  Future<bool> setValue(String type, String key, Object value) async {
    if (key == 'flutter.grassbag_mini_app_kv_v1') {
      if (reject) return false;
      if (slow != null) return slow!.future;
    }
    return super.setValue(type, key, value);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final registry = GbMiniAppRegistry.instance;
  final store = GrassBagStorage.instance;
  final grants = GbMiniAppPermissionManager.instance;
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const channel = MethodChannel('dev.grassbag/native');
  final calls = <MethodCall>[];
  final show = find.byKey(const ValueKey('miniapp-pin-progress'));
  final runner = find.byKey(const ValueKey('miniapp-home-runner'));
  Iterable<MethodCall> sent(String name) => calls.where((c) => c.method == 'miniapp.$name');
  final pkg = createBlankScriptingTemplate().copyWith(
      id: 'gb-progress',
      name: '专注练习',
      permissions: const ['storage'],
      files: const {'index.tsx': _source});
  late GbMiniAppPackage installed;
  late String ticket;
  late SharedPreferencesStorePlatform initial;
  late _TestStorage database;
  bool active = false;
  String? pending;
  Completer<bool>? block;
  setUp(() async {
    GrassBagController.disableAutoAppUpdateCheck = true;
    initial = SharedPreferencesStorePlatform.instance;
    database = _TestStorage();
    SharedPreferencesStorePlatform.instance = database;
    SharedPreferences.resetStatic();
    store.resetCacheForTest();
    registry.resetForTest();
    GbMiniAppSkillRegistry.instance.resetForTest();
    grants.resetForTest();
    calls.clear();
    active = false;
    block = null;
    pending = null;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method.startsWith('miniapp.')) calls.add(call);
      switch (call.method) {
        case 'miniapp.pinProgress':
          return 'requested';
        case 'miniapp.progressActive':
          if (block != null) return block!.future;
          return active;
        case 'miniapp.updateProgress':
          return true;
        case 'miniapp.retireProgress':
          active = false;
          return true;
        case 'miniapp.takeHome':
          final value = pending;
          pending = null;
          return value;
      }
      return null;
    });
    await registry.upsertCustomApp(pkg);
    installed = registry.findById(pkg.id)!;
    ticket = await MiniAppHome.ticket(installed);
    await grants.ensureLoaded();
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    GrassBagController.disableAutoAppUpdateCheck = false;
    SharedPreferences.resetStatic();
    store.resetCacheForTest();
    SharedPreferencesStorePlatform.instance = initial;
  });

  Future<void> frames(WidgetTester t) async {
    await t.pump();
    for (int i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 110));
    }
    expect(t.takeException(), isNull);
  }

  Future<GrassBagController> app(WidgetTester t,
      {bool temporary = false, bool studio = false}) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(412, 915);
    addTearDown(t.view.reset);
    final ctrl = GrassBagController();
    final c = ProviderContainer(overrides: [appProvider.overrideWith((_) => ctrl)]);
    addTearDown(c.dispose);
    ctrl.setGlassTier(GrassBagGlassTier.solid);
    ctrl.state = ctrl.state.copyWith(isTemporaryChat: temporary, onboardingCompleted: true);
    await t.pumpWidget(
        UncontrolledProviderScope(container: c, child: const GrassBagApp(skipLaunchGate: true)));
    await frames(t);
    if (studio) {
      final nav = Navigator.of(t.element(find.byType(GrassBagShell)));
      unawaited(nav.push(MaterialPageRoute<void>(builder: (_) => const MiniAppsCenterPage())));
      await frames(t);
    }
    return ctrl;
  }

  Future<void> end(WidgetTester t) async {
    await t.pumpWidget(const SizedBox.shrink());
    await t.pump(const Duration(seconds: 16));
  }

  Future<void> menu(WidgetTester t) async {
    final more = find.byTooltip('专注练习的更多操作');
    await Scrollable.ensureVisible(t.element(more), alignment: .5);
    await frames(t);
    await t.tap(more);
    await frames(t);
  }

  Future<void> configure(WidgetTester t) async {
    await menu(t);
    await t.ensureVisible(show);
    await t.tap(show);
    await frames(t);
  }

  Future<void> close(WidgetTester t) async {
    await t.binding.handlePopRoute();
    await frames(t);
  }

  test('bounded progress contract: no strings, extra data, external apps or extra privileges', () {
    expect(MiniAppProgressCard.supports(installed), isTrue);
    expect(MiniAppProgressCard.parse({'value': 0, 'goal': 999.0}), (value: 0, goal: 999));
    for (final invalid in [
      null,
      '1',
      1,
      {},
      {'value': 1, 'goal': 0},
      {'value': -1, 'goal': 3},
      {'value': 4, 'goal': 3},
      {'value': 3, 'goal': 1000},
      {'value': 1.5, 'goal': 4},
      {'value': double.nan, 'goal': 3},
      {'value': 1, 'goal': 4, 'other': 'unrelated'},
      {'value': '1', 'goal': 4},
      {'value': 1, 'goal': double.infinity},
    ]) {
      expect(MiniAppProgressCard.parse(invalid), isNull);
    }
    for (final other in [
      pkg,
      installed.copyWith(id: 'gb-import-42'),
      installed.copyWith(builtIn: true),
      installed.copyWith(permissions: ['storage', 'network']),
      installed.copyWith(name: 'two\nlines'),
      installed.copyWith(name: 'https://example.invalid'),
      installed.copyWith(files: {'index.tsx': 'export default () => <Text>no card</Text>'}),
    ]) {
      expect(MiniAppProgressCard.supports(other), isFalse);
    }
  });

  testWidgets('real Studio to TSX to consent: only the exact displayed revision and two numbers',
      (t) async {
    await app(t, studio: true);
    await configure(t);
    expect(find.text('添加桌面进度卡？'), findsNothing);
    await menu(t);
    await t.tap(find.text('立即运行').last);
    await frames(t);
    await t.tap(find.text('完成一轮'));
    await frames(t);
    expect(find.text('1 / 4'), findsOneWidget);
    expect(sent('updateProgress'), isEmpty);
    expect(sent('pinProgress'), isEmpty);
    await close(t);
    await configure(t);
    expect(find.textContaining('1 / 4'), findsOneWidget);
    await t.tap(find.text('取消').last);
    await frames(t);
    expect(sent('pinProgress'), isEmpty);
    await configure(t);
    await t.tap(find.text('继续添加').last);
    await frames(t);
    expect(sent('pinProgress').single.arguments, {
      'key': ticket,
      'label': installed.name,
      'value': 1,
      'goal': 4,
    });
    expect(sent('pinHome'), isEmpty);
    expect(find.textContaining('已添加'), findsNothing);
    active = true;
    await configure(t);
    await t.tap(find.text('停止桌面显示'));
    await frames(t);
    expect(sent('retireProgress').single.arguments, {'prefix': MiniAppHome.prefix(installed.id)});
    await end(t);
  });

  testWidgets(
      'host-supplied widget wake uses one restricted runner; stale and refused saves never publish',
      (t) async {
    active = true;
    pending = ticket;
    final ctrl = await app(t);
    expect(runner, findsOneWidget);
    expect(t.widget<GbMiniAppHostRunner>(runner).homeShortcut, isTrue);
    await t.tap(find.text('完成一轮'));
    await frames(t);
    expect(sent('updateProgress').single.arguments, {'key': ticket, 'value': 1, 'goal': 4});
    database.reject = true;
    await t.tap(find.text('完成一轮'));
    await frames(t);
    expect(sent('updateProgress'), hasLength(1));
    expect((await store.loadMiniAppKv(installed.id))['count'], 1);
    database.reject = false;
    await t.tap(find.text('完成一轮'));
    await close(t);
    expect(sent('updateProgress').last.arguments, {'key': ticket, 'value': 3, 'goal': 4});
    await registry.upsertCustomApp(pkg.copyWith(name: '不同版本'));
    expect(sent('retireHome').single.arguments, {'prefix': MiniAppHome.prefix(installed.id)});
    pending = ticket;
    ctrl.onMiniAppHomeWake!();
    await frames(t);
    expect(runner, findsNothing);
    await end(t);
  });

  testWidgets('temporary mode neither exposes setup nor takes widget as a permission', (t) async {
    pending = ticket;
    await app(t, temporary: true, studio: true);
    await menu(t);
    expect(show, findsNothing);
    expect(runner, findsNothing);
    expect(sent('updateProgress'), isEmpty);
    expect(sent('pinProgress'), isEmpty);
    expect(await store.loadMiniAppKv(installed.id), isEmpty);
    await end(t);
  });

  testWidgets('display approval expires with permission, data and chat changes', (t) async {
    await store.saveMiniAppKv(pkg.id, {
      _field: {'value': 1, 'goal': 4}
    });
    final ctrl = await app(t, studio: true);
    await configure(t);
    await store.saveMiniAppKv(pkg.id, {
      _field: {'value': 2, 'goal': 4}
    });
    await t.tap(find.text('继续添加'));
    await frames(t);
    expect(sent('pinProgress'), isEmpty);
    await configure(t);
    await grants.setGrant(pkg.id, GbMiniAppPermission.storage, GbPermissionGrant.denied);
    await t.tap(find.text('继续添加'));
    await frames(t);
    expect(sent('pinProgress'), isEmpty);
    expect(sent('retireProgress').single.arguments, {'prefix': MiniAppHome.prefix(pkg.id)});
    await grants.setGrant(pkg.id, GbMiniAppPermission.storage, GbPermissionGrant.granted);
    await configure(t);
    ctrl.startTemporaryChat(announce: false);
    await frames(t);
    await t.tap(find.text('继续添加'));
    await frames(t);
    expect(sent('pinProgress'), isEmpty);
    await end(t);
  });

  test('superseded updates and withdrawn grants cannot publish delayed data', () async {
    final publish = MiniAppProgressPublisher(installed, () => true);
    active = true;
    final slow = block = Completer<bool>();
    final a = publish.saved((value: 1, goal: 4));
    await Future<void>.delayed(Duration.zero);
    block = null;
    await publish.saved((value: 3, goal: 4));
    slow.complete(true);
    await a;
    expect(sent('updateProgress').single.arguments, {'key': ticket, 'value': 3, 'goal': 4});
    await grants.setGrant(pkg.id, GbMiniAppPermission.storage, GbPermissionGrant.denied);
    await publish.saved((value: 4, goal: 4));
    expect(sent('updateProgress'), hasLength(1));
    expect(active, isFalse);
  });

  test('delayed refused write cannot bleed into another installed project or wipe it', () async {
    await store.saveMiniAppKv(pkg.id, {'count': 1});
    final slow = database.slow = Completer<bool>();
    final a = store.saveMiniAppKvConfirmed(pkg.id, {'count': 2});
    await Future<void>.delayed(Duration.zero);
    final b = store.saveMiniAppKvConfirmed('other', {'count': 10});
    database.slow = null;
    slow.complete(false);
    expect(await a, isFalse);
    expect(await b, isTrue);
    expect(await store.loadMiniAppKv(pkg.id), {'count': 1});
    expect(await store.loadMiniAppKv('other'), {'count': 10});
  });
}
