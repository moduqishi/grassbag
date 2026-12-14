import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/main.dart' show GrassBagApp;
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

class _Forms extends InMemorySharedPreferencesStore {
  _Forms() : super.empty();
  bool refuse = false;
  bool throwsError = false;
  int writes = 0;
  Completer<bool>? gate;

  @override
  Future<bool> setValue(String type, String key, Object value) async {
    if (key == 'flutter.grassbag_mini_app_states_v1') {
      writes++;
      if (refuse) return false;
      if (throwsError) throw StateError('simulated storage failure');
      final pending = gate;
      if (pending != null && !await pending.future) return false;
    }
    return super.setValue(type, key, value);
  }
}

GbMiniAppPackage _counter() => GbMiniAppPackage(
      id: 'counter',
      name: '计数器',
      initialPage: 'home',
      initialState: const {'count': 0, 'items': []},
      pages: const {
        'home': GbMiniAppPageSpec(id: 'home', title: '计数', body: {
          'type': 'column',
          'children': [
            {'type': 'text', 'text': '轮次{{state.count}}'},
            {
              'type': 'button',
              'label': '记一轮',
              'action': {'type': 'increment', 'target': 'count'}
            },
          ],
        }),
      },
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final registry = GbMiniAppRegistry.instance;
  final skills = GbMiniAppSkillRegistry.instance;
  final storage = GrassBagStorage.instance;
  late SharedPreferencesStorePlatform initial;
  late _Forms forms;

  setUp(() async {
    GrassBagController.disableAutoAppUpdateCheck = true;
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const native = MethodChannel('dev.grassbag/native');
    m.setMockMethodCallHandler(native, (_) async => null);
    addTearDown(() => m.setMockMethodCallHandler(native, null));
    initial = SharedPreferencesStorePlatform.instance;
    SharedPreferences.setMockInitialValues({});
    forms = _Forms();
    SharedPreferencesStorePlatform.instance = forms;
    storage.resetCacheForTest();
    registry.resetForTest();
    skills.resetForTest();
    GbMiniAppPermissionManager.instance.resetForTest();
    await storage.saveMiniAppState('counter', {'count': 7, 'items': []});
    await storage.saveMiniAppState('other', {'count': 31});
    forms.writes = 0;
  });
  tearDown(() {
    SharedPreferencesStorePlatform.instance = initial;
    storage.resetCacheForTest();
    registry.resetForTest();
    skills.resetForTest();
    GbMiniAppPermissionManager.instance.resetForTest();
  });

  testWidgets('fast close orders a second edit after a suspended save', (t) async {
    await registry.upsertCustomApp(_counter());
    final ctrl = GbMiniAppController(package: registry.findById('counter')!);
    await ctrl.hydrate();
    final pause = forms.gate = Completer<bool>();
    ctrl.increment('count');
    await t.pump(const Duration(milliseconds: 200));
    expect(forms.writes, 1);
    ctrl.increment('count');
    ctrl.dispose();
    var read = false;
    final reopened = storage.loadMiniAppState('counter').then((value) {
      read = true;
      return value;
    });
    await t.pump();
    expect(read, isFalse);
    forms.gate = null;
    pause.complete(true);
    await t.pump();
    expect((await reopened)?['count'], 9);
    expect(forms.writes, 2);
    expect(await storage.loadMiniAppState('other'), {'count': 31});
  });

  testWidgets('a deferred launch cannot recreate storage after deletion', (t) async {
    await registry.upsertCustomApp(_counter());
    final pkg = registry.findById('counter')!;
    await registry.deleteCustomApp(pkg.id);
    final ctrl = GbMiniAppController(package: pkg);
    await ctrl.hydrate();
    expect(ctrl.persistState, isFalse);
    ctrl.increment('count');
    ctrl.dispose();
    expect(await storage.loadMiniAppState(pkg.id), isNull);
    expect(forms.writes, 1); // the explicit deletion only
  });

  testWidgets('stale form cannot overwrite a newer authoritative edit', (t) async {
    await registry.upsertCustomApp(_counter());
    final failures = <MiniAppStateWrite>[];
    final ctrl = GbMiniAppController(
      package: registry.findById('counter')!,
      onSaveFailure: failures.add,
    );
    await ctrl.hydrate();
    ctrl.increment('count');
    await storage.saveMiniAppState('counter', {'count': 99});
    await t.pump(const Duration(milliseconds: 200));
    expect(failures, [MiniAppStateWrite.conflict]);
    expect((await storage.loadMiniAppState('counter'))?['count'], 99);
    expect(forms.writes, 1);
    ctrl.dispose();
  });

  for (final futureThrows in [false, true]) {
    testWidgets('rejected storage leaves confirmed state and editable form: throws=$futureThrows', (t) async {
      await registry.upsertCustomApp(_counter());
      final failures = <MiniAppStateWrite>[];
      final ctrl = GbMiniAppController(
        package: registry.findById('counter')!,
        onSaveFailure: failures.add,
      );
      await ctrl.hydrate();
      forms.refuse = !futureThrows;
      forms.throwsError = futureThrows;
      ctrl.increment('count');
      await t.pump(const Duration(milliseconds: 200));
      expect(failures, [MiniAppStateWrite.failed]);
      expect(ctrl.state['count'], 8);
      expect(await ctrl.resetState(), isFalse);
      expect(ctrl.state['count'], 8);
      expect(failures, [MiniAppStateWrite.failed, MiniAppStateWrite.failed]);
      forms.refuse = forms.throwsError = false;
      await storage.saveMiniAppState('other', {'count': 32});
      expect((await storage.loadMiniAppState('counter'))?['count'], 7);
      expect((await storage.loadMiniAppState('other'))?['count'], 32);
      ctrl.dispose();
    });
  }

  testWidgets('late reset cannot undo a newer edit or save stale state on close', (t) async {
    await registry.upsertCustomApp(_counter());
    final ctrl = GbMiniAppController(package: registry.findById('counter')!);
    await ctrl.hydrate();
    final pause = forms.gate = Completer<bool>();
    final reset = ctrl.resetState();
    await t.pump();
    expect(forms.writes, 1);
    ctrl.setStateValue('count', 23);
    forms.gate = null;
    pause.complete(true);
    await t.pump();
    expect(await reset, isFalse);
    expect(ctrl.state['count'], 23);
    ctrl.dispose();
    expect((await storage.loadMiniAppState('counter'))?['count'], 23);
    expect(forms.writes, 2);
  });

  Future<void> frames(WidgetTester t) async {
    await t.pump();
    for (var i = 0; i < 5; i++) {
      await t.pump(const Duration(milliseconds: 90));
    }
    expect(t.takeException(), isNull);
  }

  for (final path in ['android-back', 'reduced-motion', 'remove-route', 'deleted', 'replaced']) {
    testWidgets('real JSON counter remains coherent across $path', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(412, 915);
      addTearDown(t.view.reset);
      if (path == 'reduced-motion') {
        t.binding.platformDispatcher.accessibilityFeaturesTestValue =
            const FakeAccessibilityFeatures(disableAnimations: true);
        addTearDown(t.binding.platformDispatcher.clearAccessibilityFeaturesTestValue);
      }
      final ctrl = GrassBagController();
      final c = ProviderContainer(overrides: [appProvider.overrideWith((_) => ctrl)]);
      addTearDown(c.dispose);
      ctrl.setGlassTier(GrassBagGlassTier.solid);
      ctrl.state = ctrl.state.copyWith(onboardingCompleted: true);
      await registry.upsertCustomApp(_counter());
      await t.pumpWidget(UncontrolledProviderScope(
        container: c,
        child: const GrassBagApp(skipLaunchGate: true),
      ));
      await frames(t);
      ctrl.requestLaunchMiniApp(registry.findById('counter')!);
      await frames(t);
      final runner = find.byType(GbMiniAppHostRunner);
      expect(runner, findsOneWidget);
      expect(find.text('轮次7'), findsOneWidget);
      await t.tap(find.text('记一轮'));
      await t.pump(const Duration(milliseconds: 12));
      expect(find.text('轮次8'), findsOneWidget);
      expect(forms.writes, 0);
      if (path == 'deleted') {
        await registry.deleteCustomApp('counter');
      } else if (path == 'replaced') {
        await registry.upsertCustomApp(_counter());
      }
      if (path == 'remove-route') {
        final route = ModalRoute.of(t.element(runner))!;
        route.navigator!.removeRoute(route);
      } else {
        await t.binding.handlePopRoute();
      }
      for (var i = 0; i < 20; i++) {
        await t.pump(const Duration(milliseconds: 16));
      }
      expect(runner, findsNothing);
      final saved = await storage.loadMiniAppState('counter');
      if (path != 'deleted') {
        ctrl.requestLaunchMiniApp(registry.findById('counter')!);
        await frames(t);
      }
      final old = find.text('轮次7').evaluate().isNotEmpty;
      final latest = find.text('轮次8').evaluate().isNotEmpty;
      await t.pumpWidget(const SizedBox.shrink());
      await t.pump(const Duration(seconds: 16));

      if (path == 'deleted') {
        expect(saved, isNull);
      } else if (path == 'replaced') {
        expect(saved?['count'], 7);
        expect(old, isTrue);
      } else {
        expect(saved?['count'], 8);
        expect(latest, isTrue);
      }
      expect(await storage.loadMiniAppState('other'), {'count': 31});
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  }
}
