import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/services/native_bridge.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/onboarding/onboarding_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
    GrassBagController.disableAutoAppUpdateCheck = true;
  });

  Future<GrassBagController> selectLocal(WidgetTester tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final ctrl = container.read(appProvider.notifier);
    ctrl.setGlassTier(GrassBagGlassTier.solid);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light)
            .toMaterialTheme(),
        home: const OnboardingPage(),
      ),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    await tester.tap(find.text('开始配置'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.text('本机独立运行'), findsOneWidget);
    return ctrl;
  }

  Future<void> settle(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 450));
  }

  testWidgets(
      'installed engine failure has one outcome and one guarded retry, not a reinstall',
      (tester) async {
    final ctrl = await selectLocal(tester);
    final retry = Completer<Object?>();
    final calls = <String>[];
    const channel = MethodChannel('dev.grassbag/native');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'runtime.restartEngine') {
        calls.add(call.method);
        return retry.future;
      }
      if (call.method == 'runtime.bootstrap') calls.add(call.method);
      if (call.method == 'runtime.status') {
        return {
          'initialized': true,
          'engineState': 'error',
          'engineError': '启动超时'
        };
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    ctrl.state = ctrl.state.copyWith(
      connectionPhase: ConnectionPhase.error,
      nativeRuntimeStatus: const NativeRuntimeStatus(
        initialized: true,
        engineState: 'error',
        engineError: '启动超时',
      ),
    );
    await settle(tester);
    expect(find.text('启动超时'), findsOneWidget);
    expect(find.text('本机容器已部署完成'), findsNothing);
    expect(find.text('本机引擎运行正常'), findsNothing);
    expect(find.text('重试部署本机环境'), findsNothing);
    final button = find.text('重试启动本机引擎');
    expect(button, findsOneWidget);
    await tester.tap(button);
    await settle(tester);
    expect(calls, ['runtime.restartEngine']);
    expect(button, findsNothing);
    expect(find.text('正在启动本机引擎…'), findsOneWidget);
    expect(find.text('启动超时'), findsNothing);
    retry.complete({'ok': false, 'error': '启动超时'});
    await settle(tester);
    expect(button, findsOneWidget);
    expect(calls, ['runtime.restartEngine']);
    ctrl.state = ctrl.state.copyWith(
      connectionPhase: ConnectionPhase.connected,
      nativeRuntimeStatus: const NativeRuntimeStatus(
        initialized: true,
        engineState: 'running',
        engineRunning: true,
      ),
    );
    await settle(tester);
    expect(find.text('本机引擎运行正常'), findsOneWidget);
    expect(button, findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 4));
  });

  testWidgets(
      'a connected remote computer cannot make a stopped phone engine ready',
      (tester) async {
    final ctrl = await selectLocal(tester);
    const host = ManagedHost(
      id: 'demo',
      isLocal: false,
      name: 'Demo',
      address: 'https://example.invalid',
      latency: '8ms',
      online: true,
      bridged: true,
    );
    ctrl.state = ctrl.state.copyWith(
      hosts: [ctrl.state.localHost, host],
      activeHostId: host.id,
      connectionPhase: ConnectionPhase.connected,
      nativeRuntimeStatus: const NativeRuntimeStatus(initialized: true),
    );
    await settle(tester);
    expect(find.text('已接入'), findsOneWidget);
    expect(find.text('本机引擎运行正常'), findsNothing);
    expect(find.text('启动本机引擎'), findsOneWidget);
    expect(find.text('本机容器已就绪（引擎未运行）'), findsOneWidget);
    expect(ctrl.state.activeHostId, 'demo');
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets(
      'empty native error, missing engine and active download have distinct actions',
      (tester) async {
    final ctrl = await selectLocal(tester);
    ctrl.state = ctrl.state.copyWith(
      connectionPhase: ConnectionPhase.error,
      nativeRuntimeStatus: const NativeRuntimeStatus(engineState: 'error'),
    );
    await settle(tester);
    expect(find.text('重试部署本机环境'), findsOneWidget);
    expect(find.text('重试启动本机引擎'), findsNothing);
    ctrl.state = ctrl.state.copyWith(
      connectionPhase: ConnectionPhase.bootstrapping,
      nativeRuntimeStatus: const NativeRuntimeStatus(
          bootstrapActive: true, engineState: 'error'),
      runtimeProgressPct: 42,
      runtimeProgressCanCancel: true,
    );
    await settle(tester);
    expect(find.text('暂停'), findsOneWidget);
    expect(find.text('重试部署本机环境'), findsNothing);
    expect(find.text('本机容器启动遇到异常'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 3));
  });
}
