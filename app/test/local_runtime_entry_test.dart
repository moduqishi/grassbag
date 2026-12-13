import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/main.dart' show GrassBagApp;
import 'package:grassbag/services/native_bridge.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

const _channel = MethodChannel('dev.grassbag/native');
const _download = '下载部署';
const _draftFailure = ValueKey('ordinary-draft-save-warning');
const _status = <String, Object>{
  'initialized': false,
  'engineRunning': false,
  'hasBundledRuntimePayloads': false,
  'runtimeDownloadBytes': 188 * 1024 * 1024,
  'isMeteredNetwork': true,
};

class _RefuseDraft extends InMemorySharedPreferencesStore {
  _RefuseDraft() : super.empty();

  @override
  Future<bool> setValue(String type, String key, Object value) async {
    if (key == 'flutter.grassbag_host_contexts_v1') return false;
    return super.setValue(type, key, value);
  }
}

class _Local {
  final calls = <String>[];
  late final bootstrap = Completer<Object?>();
  late final engine = Completer<Object?>();
  Map<String, Object> status = _status;
  Completer<Object?>? slowStatus;
  int checks = 0;

  Future<Object?> handle(MethodCall call) async {
    if (call.method == 'runtime.status') {
      checks++;
      if (slowStatus != null) return slowStatus!.future;
      return status;
    }
    if (call.method == 'runtime.bootstrap') {
      calls.add(call.method);
      return bootstrap.future;
    }
    if (call.method == 'runtime.restartEngine') {
      calls.add(call.method);
      return engine.future;
    }
    if (call.method == 'runtime.cancelBootstrap') {
      calls.add(call.method);
      return {'ok': true};
    }
    return null;
  }
}

Future<void> _pump(WidgetTester tester) async {
  await tester.pump();
  for (final ms in [17, 35, 80, 175, 240, 450, 650]) {
    await tester.pump(Duration(milliseconds: ms));
  }
  expect(tester.takeException(), isNull);
}

Future<GrassBagController> _app(
  WidgetTester tester,
  _Local local, {
  Size size = const Size(412, 915),
  double scale = 1,
  bool dark = false,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  tester.view.viewPadding = const FakeViewPadding(top: 44, bottom: 24);
  tester.view.padding = const FakeViewPadding(top: 44, bottom: 24);
  tester.platformDispatcher.textScaleFactorTestValue = scale;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(_channel, local.handle);
  addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
  final container = ProviderContainer();
  addTearDown(container.dispose);
  final ctrl = container.read(appProvider.notifier);
  ctrl.setGlassTier(GrassBagGlassTier.solid);
  await tester.pumpWidget(UncontrolledProviderScope(
      container: container, child: const GrassBagApp(skipLaunchGate: true)));
  await _pump(tester);
  ctrl.setDark(dark);
  ctrl.state = ctrl.state.copyWith(
    nativeStatusHydrated: true,
    nativeRuntimeStatus: NativeRuntimeStatus.fromMap(local.status),
    connectionPhase: ConnectionPhase.disconnected,
  );
  await _pump(tester);
  return ctrl;
}

Future<void> _type(WidgetTester tester, {double keyboard = 336}) async {
  await tester.enterText(find.byType(EditableText).first, '检查这份布局');
  tester.view.padding = const FakeViewPadding(top: 44);
  for (final frame in [.18, .48, .77, 1.0]) {
    tester.view.viewInsets = FakeViewPadding(bottom: keyboard * frame);
    await tester.pump(const Duration(milliseconds: 55));
  }
  await _pump(tester);
  await _pump(tester);
}

Future<void> _close(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(seconds: 3));
}

Finder _primary(String label) =>
    find.ancestor(of: find.text(label), matching: find.byType(GrassBagPrimaryGlassButton));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Local local;
  late SharedPreferencesStorePlatform store;
  setUp(() {
    store = SharedPreferencesStorePlatform.instance;
    SharedPreferencesStorePlatform.instance = _RefuseDraft();
    SharedPreferences.resetStatic();
    GrassBagStorage.instance.resetCacheForTest();
    GrassBagController.disableAutoAppUpdateCheck = true;
    local = _Local();
  });
  tearDown(() {
    GrassBagController.disableAutoAppUpdateCheck = false;
    SharedPreferences.resetStatic();
    GrassBagStorage.instance.resetCacheForTest();
    SharedPreferencesStorePlatform.instance = store;
  });

  for (final narrow in [false, true]) {
    testWidgets(
        'Android local setup is actionable above an open IME and draft warning (narrow: $narrow)',
        (tester) async {
      final ctrl = await _app(tester, local,
          size: narrow ? const Size(320, 695) : const Size(412, 915),
          scale: narrow ? 2 : 1,
          dark: !narrow);
      expect(find.text(_download), findsOneWidget);
      final closed = tester.getRect(_primary(_download));
      final closedLimit = tester.getTopLeft(find.byType(EditableText).first).dy;
      await _type(tester, keyboard: narrow ? 305 : 336);
      expect(find.byKey(_draftFailure), findsOneWidget);
      final open = tester.getRect(_primary(_download));
      final limit = tester.getTopLeft(find.byKey(_draftFailure)).dy;
      expect(closed.bottom, lessThan(closedLimit));
      expect(closed.height, greaterThanOrEqualTo(48));
      expect(open.bottom, lessThanOrEqualTo(limit - 8));
      expect(open.height, greaterThanOrEqualTo(48));
      expect(open.width, greaterThanOrEqualTo(48));
      expect(open.top, greaterThanOrEqualTo(90));
      expect(_primary(_download).hitTestable(at: const Alignment(0, .85)), findsOneWidget);
      expect(find.bySemanticsLabel(_download), findsOneWidget);
      expect(
          tester.widget<EditableText>(find.byType(EditableText).first).focusNode.hasFocus, isTrue);
      expect(ctrl.getComposerDraftForActiveHost(), '检查这份布局');
      expect(local.calls, isEmpty);
      if (narrow) {
        await tester.tapAt(Offset(open.center.dx, open.bottom - 3));
        await _pump(tester);
        expect(find.text('正在使用移动数据网络'), findsOneWidget);
        final cancel = find.text('暂不下载');
        expect(cancel.hitTestable(), findsOneWidget);
        await tester.tap(cancel);
        await _pump(tester);
        expect(local.calls, isEmpty);
      }
      await _close(tester);
    });
  }

  testWidgets(
      'Android ordinary setup: explicit tap, metered cancel, no bootstrap until confirmation',
      (tester) async {
    final ctrl = await _app(tester, local);
    await _type(tester);
    final button = _primary(_download);
    await tester.tap(button);
    await _pump(tester);
    expect(find.text('正在使用移动数据网络'), findsOneWidget);
    expect(local.calls, isEmpty);
    await tester.tap(find.text('暂不下载'));
    await _pump(tester);
    expect(tester.widget<EditableText>(find.byType(EditableText).first).focusNode.hasFocus, isTrue);
    expect(local.calls, isEmpty);
    expect(ctrl.getComposerDraftForActiveHost(), '检查这份布局');
    await tester.tap(button);
    await _pump(tester);
    await tester.tap(find.text('下载并部署'));
    await _pump(tester);
    expect(local.calls, ['runtime.bootstrap']);
    expect(find.text('暂停'), findsOneWidget);
    await tester.tap(find.text('暂停'));
    await _pump(tester);
    expect(local.calls, ['runtime.bootstrap', 'runtime.cancelBootstrap']);
    local.status = {..._status, 'hasPartialDownload': true};
    local.bootstrap.complete({'cancelled': true});
    await _pump(tester);
    expect(find.text('继续下载'), findsOneWidget);
    expect(ctrl.getComposerDraftForActiveHost(), '检查这份布局');
    await _close(tester);
  });
  testWidgets(
      'Android unmetered setup: repeated taps start only one deployment; failure keeps the action',
      (tester) async {
    local.status = {..._status, 'isMeteredNetwork': false};
    final ctrl = await _app(tester, local);
    await _type(tester);
    final pending = local.slowStatus = Completer<Object?>();
    await tester.tap(_primary(_download));
    await tester.pump();
    await tester.tap(_primary(_download));
    await tester.pump();
    expect(local.calls, isEmpty);
    local.slowStatus = null;
    pending.complete(local.status);
    await _pump(tester);
    expect(local.calls, ['runtime.bootstrap']);
    expect(find.text(_download), findsNothing);
    local.bootstrap.complete({'ok': false, 'error': '存储空间不足'});
    await _pump(tester);
    expect(_primary(_download).hitTestable(), findsOneWidget);
    expect(local.calls, ['runtime.bootstrap']);
    expect(ctrl.getComposerDraftForActiveHost(), '检查这份布局');
    await _close(tester);
  });

  testWidgets('Android local setup never replaces a ready engine or a paired host', (tester) async {
    final ctrl = await _app(tester, local);
    ctrl.state = ctrl.state.copyWith(nativeStatusHydrated: false);
    await _pump(tester);
    expect(find.text(_download), findsNothing);
    ctrl.state = ctrl.state.copyWith(
        nativeStatusHydrated: true,
        nativeRuntimeStatus: const NativeRuntimeStatus(
            initialized: true, engineState: 'running', engineRunning: true),
        connectionPhase: ConnectionPhase.connected);
    await _pump(tester);
    expect(find.byKey(const ValueKey('chat-local-runtime-setup')), findsNothing);
    _pair(ctrl);
    await _pump(tester);
    expect(find.text(_download), findsNothing);
    expect(find.byKey(const ValueKey('chat-local-runtime-setup')), findsNothing);
    expect(local.calls, isEmpty);
    await _close(tester);
  });

  testWidgets('Android installed engine error: restart is not a deployment', (tester) async {
    final ctrl = await _app(tester, local);
    local.status = {'initialized': true, 'engineState': 'error', 'engineError': '启动超时'};
    ctrl.state = ctrl.state.copyWith(
        nativeRuntimeStatus: NativeRuntimeStatus.fromMap(local.status),
        connectionPhase: ConnectionPhase.error);
    await _pump(tester);
    await _type(tester);
    expect(find.text('启动超时'), findsOneWidget);
    expect(find.text(_download), findsNothing);
    await tester.tap(find.text('重试启动'));
    await _pump(tester);
    expect(local.calls, ['runtime.restartEngine']);
    local.engine.complete({'ok': false, 'error': '启动超时'});
    await _pump(tester);
    expect(find.text('重试启动'), findsOneWidget);
    expect(ctrl.getComposerDraftForActiveHost(), '检查这份布局');
    ctrl.state = ctrl.state.copyWith(
        nativeRuntimeStatus: const NativeRuntimeStatus(
            initialized: true, engineState: 'running', engineRunning: true),
        connectionPhase: ConnectionPhase.error);
    await _pump(tester);
    expect(find.text('重试连接'), findsOneWidget);
    expect(find.text('本机 DSH 引擎启动异常'), findsNothing);
    expect(local.calls, ['runtime.restartEngine']);
    await _close(tester);
  });

  testWidgets('Android temporary typing keeps setup explicit and private', (tester) async {
    final ctrl = await _app(tester, local);
    ctrl.startTemporaryChat(announce: false);
    await _pump(tester);
    await _type(tester);
    expect(_primary(_download).hitTestable(), findsOneWidget);
    expect(find.textContaining('不进历史'), findsWidgets);
    expect(find.byKey(_draftFailure), findsNothing);
    expect(ctrl.activeDraftScope, isNull);
    expect(ctrl.getComposerDraftForActiveHost(), '检查这份布局');
    ctrl.exitTemporaryChat(silent: true);
    await _pump(tester);
    expect(ctrl.getComposerDraftForActiveHost(), isEmpty);
    expect(local.calls, isEmpty);
    await _close(tester);
  });

  testWidgets('Android local setup discards a delayed status after changing host', (tester) async {
    final ctrl = await _app(tester, local);
    final pending = local.slowStatus = Completer<Object?>();
    final previous = local.checks;
    await tester.tap(_primary(_download));
    await tester.pump();
    await tester.tap(_primary(_download));
    await tester.pump();
    _pair(ctrl);
    await _pump(tester);
    local.slowStatus = null;
    pending.complete({..._status, 'isMeteredNetwork': false});
    await _pump(tester);
    expect(local.calls, isEmpty);
    expect(local.checks - previous, 1);
    expect(find.text(_download), findsNothing);
    await _close(tester);
  });

  testWidgets('Android setup no stale approval after switching to temporary chat', (tester) async {
    final ctrl = await _app(tester, local);
    await tester.tap(_primary(_download));
    await _pump(tester);
    expect(find.text('正在使用移动数据网络'), findsOneWidget);
    ctrl.startTemporaryChat(announce: false);
    await _pump(tester);
    await tester.tap(find.text('下载并部署'));
    await _pump(tester);
    expect(ctrl.state.isTemporaryChat, isTrue);
    expect(local.calls, isEmpty);
    ctrl.exitTemporaryChat(silent: true);
    await _pump(tester);
    await _close(tester);
  });

  testWidgets('Android local setup: a fresh ready status supersedes a stale download button',
      (tester) async {
    final ctrl = await _app(tester, local);
    local.status = {'initialized': true, 'engineRunning': true, 'engineState': 'running'};
    await tester.tap(_primary(_download));
    await _pump(tester);
    expect(local.calls, isEmpty);
    expect(ctrl.state.activeHost.isLocal, isTrue);
    expect(ctrl.state.nativeRuntimeStatus.initialized, isTrue);
    expect(find.text(_download), findsNothing);
    await _close(tester);
  });

  testWidgets(
      'Android local setup: an active native bootstrap without percent cannot start a second download',
      (tester) async {
    local.status = {..._status, 'bootstrapActive': true};
    await _app(tester, local);
    expect(find.text(_download), findsNothing);
    expect(find.text('正在部署本机运行环境'), findsOneWidget);
    expect(local.calls, isEmpty);
    await _close(tester);
  });
}

void _pair(GrassBagController ctrl) {
  const paired = ManagedHost(
      id: 'paired',
      isLocal: false,
      online: true,
      bridged: true,
      name: '桌面',
      address: 'https://example.invalid',
      latency: '4ms');
  ctrl.state = ctrl.state.copyWith(
      hosts: [ctrl.state.localHost, paired],
      activeHostId: paired.id,
      nativeRuntimeStatus: NativeRuntimeStatus.fromMap(_status),
      nativeStatusHydrated: true,
      connectionPhase: ConnectionPhase.connected);
}
