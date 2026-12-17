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

GbMiniAppPackage _counter({Map<String, dynamic>? task, bool confirm = false}) => GbMiniAppPackage(
      id: 'counter',
      name: '计数器',
      initialPage: 'home',
      initialState: const {'count': 0, 'items': []},
      scriptingMeta: task == null
          ? const {}
          : {
              'skills': [
                {'id': 'change', 'name': '调整', 'action': task, 'requiresConfirmation': confirm}
              ],
            },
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

  const add = {'type': 'increment', 'target': 'count'};

  Future<GbMiniAppSkillExecutionResult> invoke(
    Map<String, dynamic> task, {
    bool granted = true,
    bool persist = true,
  }) async {
    final pkg = _counter(task: task);
    await registry.upsertCustomApp(pkg);
    return skills.invokeSkill(
        appId: pkg.id,
        skillId: 'change',
        caller: 'dsh_ai',
        requireApproval: true,
        approve: (_, __) async => granted,
        persistStorage: persist);
  }

  Future<void> unchanged() async {
    expect(await storage.loadMiniAppState('counter'), {'count': 7, 'items': []});
    expect(await storage.loadMiniAppState('other'), {'count': 31});
  }

  for (final (label, step) in <(String, Object?)>[
    ('dsh_prompt', {'type': 'dsh_prompt', 'value': '未发出的合成笔记'}),
    ('copy', {'type': 'copy', 'value': '未授权复制'}),
    ('navigate', {'type': 'navigate', 'target': 'home'}),
    ('unknown', {'type': 'not_registered'}),
    ('missing', null),
    ('empty-list-add', {'type': 'append_item', 'target': 'items', 'value': ''}),
    ('absent-item', {'type': 'toggle_item', 'target': 'items', 'value': 3}),
    ('invalid-index', {'type': 'remove_item', 'target': 'items', 'value': -1}),
    ('request-ui', {'type': 'increment', 'target': 'count', 'confirmTitle': '确认修改'}),
    ('open-host', {'type': 'open_host_settings'}),
    ('url', {'type': 'open_url', 'value': 'https://example.invalid'}),
    ('pop', {'type': 'pop'}),
    ('toast', {'type': 'toast', 'value': '不得暗示成功'}),
    ('sdui', {'type': 'sdui_action', 'id': 'none'}),
    ('nested-empty', {'type': 'batch', 'steps': []}),
    ('nested-wrong-container', {'type': 'batch', 'steps': 'bad'}),
    (
      'hidden-step',
      {
        'type': 'increment',
        'target': 'count',
        'steps': [add]
      }
    ),
    ('typo-action', 'short-id'),
    ('malformed-payload', {'type': 'increment', 'target': 'count', 'payload': 'wrong'}),
    (
      'payload-range',
      {
        'type': 'increment',
        'target': 'count',
        'payload': {'min': 3, 'max': 2}
      }
    ),
    ('invalid-scalar', {'type': 'increment', 'target': 'count', 'by': 'bad'}),
    ('invalid-list', {'type': 'append_item', 'target': 'count', 'value': 'oops'}),
    ('destructive', {'type': 'increment', 'target': 'count', 'destructive': true}),
    ('no-value', {'type': 'set_state', 'target': 'count'}),
    ('missing-arg', {'type': 'increment', 'target': 'count', 'value': '{{args.missing}}'}),
    ('change-target', {'type': 'increment', 'target': '{{args.location}}'}),
    ('invalid-shape', {'type': 'set_state', 'target': 'count.name', 'value': 'oops'}),
    ('invalid-target', {'type': 'set_state', 'value': 4}),
  ]) {
    test('headless JSON rejects before any commit for $label at exact nested step', () async {
      final writes = <String>[];
      final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      m.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') writes.add(call.method);
        return null;
      });
      addTearDown(() => m.setMockMethodCallHandler(SystemChannels.platform, null));
      final result = await invoke({
        'type': 'batch',
        'steps': [
          add,
          {
            'type': 'batch',
            'steps': [add, step]
          },
          add,
        ],
      });

      expect(result.ok, isFalse, reason: result.summary);
      expect(result.error, contains('steps[1].steps[1]'));
      expect(writes, isEmpty);
      expect(forms.writes, 0);
      await unchanged();
    });
  }

  for (final futureThrows in [false, true]) {
    test('headless JSON storage failure not reported or resurrected: throws=$futureThrows', () async {
      forms.refuse = !futureThrows;
      forms.throwsError = futureThrows;
      final result = await invoke(add);
      expect(result.ok, isFalse);
      expect(result.error, contains('保存'));
      expect(forms.writes, 1);
      await unchanged();
      forms.refuse = forms.throwsError = false;
      await storage.saveMiniAppState('other', {'count': 32});
      expect((await storage.loadMiniAppState('counter'))?['count'], 7);
      expect((await storage.loadMiniAppState('other'))?['count'], 32);
    });
  }

  test('explicit cancellation or nonpersistent run never writes; valid batch writes once', () async {
    final denied = await invoke(add, granted: false);
    expect(denied.ok, isFalse);
    expect(denied.error, contains('未确认'));
    expect(forms.writes, 0);
    final temporary = await invoke(add, persist: false);
    expect(temporary.ok, isTrue);
    expect(forms.writes, 0);
    await unchanged();
    final result = await invoke({
      'type': 'batch',
      'steps': [
        add,
        {
          'type': 'append_item',
          'target': 'items',
          'value': {'title': '新增', 'done': false}
        },
        {'type': 'toggle_item', 'target': 'items', 'value': 0},
      ]
    });
    expect(result.ok, isTrue, reason: result.error);
    expect(forms.writes, 1);
    expect(await storage.loadMiniAppState('counter'), {
      'count': 8,
      'items': [
        {'title': '新增', 'done': true}
      ],
    });
  });

  test('skill RPC preserves typed arguments, state dependencies and explicit acknowledgement', () async {
    await registry.upsertCustomApp(_counter(task: {
      'type': 'batch',
      'steps': [
        {
          'type': 'increment',
          'target': 'count',
          'value': '{{args.by}}',
          'payload': {'max': 10}
        },
        {'type': 'set_state', 'target': 'ledger.last', 'value': '{{state.count}}'},
        {'type': 'set_state', 'target': 'note', 'value': '{{args.note}}'},
        {'type': 'toggle_state', 'target': 'done'},
        {'type': 'append_item', 'target': 'items', 'value': '{{args.row}}'},
        {'type': 'remove_item', 'target': 'items', 'value': 0},
      ]
    }));
    var approvals = 0;
    final result = await GbMiniAppTestRunner.handleDshMiniAppRpc(
      op: 'call_skill',
      payload: {
        'appId': 'counter',
        'skillId': 'change',
        'args': {
          'by': 5,
          'note': '{{state.count}}',
          'row': {'title': '合成任务'}
        }
      },
      reviews: MiniAppReviewQueue(),
      approveSkill: (_, __) async {
        approvals++;
        return true;
      },
    );
    expect(result['ok'], isTrue, reason: result.toString());
    expect(approvals, 1);
    expect(result['retryable'], false);
    expect((result['data'] as Map)['saved'], true);
    expect(await storage.loadMiniAppState('counter'), {
      'count': 10,
      'items': [],
      'done': true,
      'note': '{{state.count}}',
      'ledger': {'last': 10}
    });
    expect(forms.writes, 1);
  });

  test('declared confirmation never downgraded when called without a reviewer', () async {
    await registry.upsertCustomApp(_counter(task: add, confirm: true));
    final outcome = await skills.invokeSkill(appId: 'counter', skillId: 'change', caller: 'miniapp');
    expect(outcome.ok, isFalse);
    expect(outcome.error, contains('确认'));
    expect(forms.writes, 0);
    await unchanged();
  });

  for (final mode in ['removed', 'replaced', 'revoked', 'session']) {
    testWidgets('permission or identity changes after approval: $mode', (t) async {
      await registry.upsertCustomApp(_counter(task: add));
      var live = true;
      var approved = false;
      final stop = forms.gate = Completer<bool>();
      final concurrent = storage.saveMiniAppState('other', {'count': 32});
      await t.pump();
      final result = skills.invokeSkill(
        appId: 'counter',
        skillId: 'change',
        requireApproval: true,
        caller: 'dsh_ai',
        approve: (_, __) async {
          approved = true;
          return true;
        },
        stillCurrent: () => live,
      );
      await t.pump();
      expect(approved, isTrue);
      Future<void>? deletion;
      if (mode == 'session') live = false;
      if (mode == 'revoked') await skills.setSkillEnabled('counter', 'change', false);
      if (mode == 'removed') deletion = registry.deleteCustomApp('counter');
      if (mode == 'replaced') await registry.upsertCustomApp(_counter(task: add));
      await t.pump();
      forms.gate = null;
      stop.complete(true);
      await t.pump();
      await concurrent;
      if (deletion != null) await deletion;
      final blocked = await result;
      expect(blocked.ok, isFalse, reason: mode);
      expect(blocked.error, contains('变化'));
      expect(forms.writes, mode == 'removed' ? 2 : 1);
      expect((await storage.loadMiniAppState('counter'))?['count'], mode == 'removed' ? null : 7);
      expect((await storage.loadMiniAppState('other'))?['count'], 32);
    });
  }

  testWidgets('a late change of session cannot publish old state or replay a submitted write', (t) async {
    await registry.upsertCustomApp(_counter(task: add));
    var current = true;
    final wait = forms.gate = Completer<bool>();
    final result = skills.invokeSkill(
        appId: 'counter',
        skillId: 'change',
        caller: 'dsh_ai',
        requireApproval: true,
        approve: (_, __) async => true,
        stillCurrent: () => current);
    await t.pump();
    expect(forms.writes, 1);
    current = false;
    wait.complete(true);
    await t.pump();
    final late = await result;
    expect(late.ok, isFalse);
    expect((late.data as Map)['code'], 'SCOPE_CHANGED');
    expect(late.data, isNot(contains('state')));
    expect((await storage.loadMiniAppState('counter'))?['count'], 8);
    expect(forms.writes, 1);
  });

  test('read-only lookup and temporary RPC never change persistent storage', () async {
    await registry.upsertCustomApp(_counter(task: add));
    final reading =
        await skills.invokeSkill(appId: 'counter', skillId: 'read_state', caller: 'studio_tester');
    expect(reading.ok, isTrue);
    expect((reading.data as Map)['saved'], isFalse);
    expect((reading.data as Map)['state']['count'], 7);
    var reviews = 0;
    final tempRes = await GbMiniAppTestRunner.handleDshMiniAppRpc(
      op: 'call_skill',
      payload: {'appId': 'counter', 'skillId': 'change'},
      reviews: MiniAppReviewQueue(),
      approveSkill: (_, __) async {
        reviews++;
        return true;
      },
      appState: const GrassBagAppState(isTemporaryChat: true),
    );
    expect(tempRes['ok'], true);
    expect((tempRes['data'] as Map)['saved'], isFalse);
    expect(reviews, 1);
    expect(forms.writes, 0);
    await unchanged();
  });

  test('reset is staged with the batch, never applied in advance of validation', () async {
    const reset = {'type': 'reset_state'};
    final failed = await invoke({
      'type': 'batch',
      'steps': [
        reset,
        {'type': 'remove_item', 'target': 'items', 'value': 0}
      ]
    });
    expect(failed.ok, isFalse);
    expect(forms.writes, 0);
    await unchanged();
    final applied = await invoke({
      'type': 'batch',
      'steps': [reset, add]
    });
    expect(applied.ok, isTrue, reason: applied.error);
    expect((await storage.loadMiniAppState('counter'))?['count'], 1);
    expect(forms.writes, 1);
  });

  test('parallel changes conflict instead of both claiming the same increment', () async {
    await registry.upsertCustomApp(_counter(task: add));
    final results = await Future.wait([
      for (var i = 0; i < 2; i++) skills.invokeSkill(appId: 'counter', skillId: 'change', caller: 'miniapp')
    ]);
    final accepted = results.where((x) => x.ok).length;
    expect((await storage.loadMiniAppState('counter'))?['count'], 7 + accepted);
    expect(forms.writes, accepted);
    expect(accepted, greaterThan(0));
    for (final item in results.where((r) => !r.ok)) {
      expect((item.data as Map)['code'], 'STATE_CONFLICT');
    }
  });

  test('headless step/depth limits reject before publishing any prefix', () async {
    Object? nested = add;
    for (var i = 0; i < 19; i++) {
      nested = {
        'type': 'batch',
        'steps': [nested]
      };
    }
    for (final tooMuch in [
      nested,
      {'type': 'batch', 'steps': List.filled(257, add)}
    ]) {
      final outcome = await invoke(tooMuch as Map<String, dynamic>);
      expect(outcome.ok, isFalse);
      expect(forms.writes, 0);
    }
    await unchanged();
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
