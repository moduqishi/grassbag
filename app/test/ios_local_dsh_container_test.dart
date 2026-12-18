import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/services/native_bridge.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/apple_native_widgets.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/android_runtime_action.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui/onboarding/onboarding_page.dart';
import 'package:grassbag/ui/settings/settings_page.dart';

import 'support/loopback_http.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const nativeChannel = MethodChannel('dev.grassbag/native');

  setUp(() {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagStorage.instance.resetCacheForTest();
    GrassBagAppleNativeUi.enabled.value = true;
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(nativeChannel, null);
    debugDefaultTargetPlatformOverride = null;
    GrassBagController.allowLoopbackRemoteForTest = false;
    GrassBagStorage.instance.resetCacheForTest();
    GrassBagAppleNativeUi.enabled.value = true;
  });

  test('GrassBagNativeBridge exposes mobile container support on iOS while keeping Android-only boundaries', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final bridge = GrassBagNativeBridge.instance;

    expect(bridge.isIosNative, isTrue);
    expect(bridge.isAndroidNative, isFalse);
    expect(bridge.supportsMobileContainer, isTrue);
    expect(bridge.supportsManagedLocalEngine, isTrue);
    expect(bridge.supportsLocalDshHost, isTrue);
    expect(bridge.supportsAndroidContainer, isFalse);
    expect(bridge.supportsInAppSelfUpdate, isFalse);
    expect(
      ManagedHost.defaultLocalContainerEnv(),
      'NodeMobile 24 (轻量模式)',
    );
    expect(
      ManagedHost.defaultLocalContainerEnv(ishAvailable: true),
      'Alpine 3.21 aarch64 (iSH) · NodeMobile 24',
    );
  });

  test('NativeRuntimeStatus parses ishAvailable with legacy executorMode fallback', () {
    final explicitFalse = NativeRuntimeStatus.fromMap(<String, Object?>{
      'executorMode': 'ish+nodemobile',
      'ishAvailable': false,
    });
    expect(explicitFalse.ishAvailable, isFalse);

    final explicitTrue = NativeRuntimeStatus.fromMap(<String, Object?>{
      'executorMode': 'nodemobile-only',
      'ishAvailable': true,
    });
    expect(explicitTrue.ishAvailable, isTrue);

    final legacyLite = NativeRuntimeStatus.fromMap(<String, Object?>{
      'executorMode': 'nodemobile-only',
    });
    expect(legacyLite.ishAvailable, isFalse);

    final legacyDefault = NativeRuntimeStatus.fromMap(<String, Object?>{
      'executorMode': 'proot',
    });
    expect(legacyDefault.ishAvailable, isTrue);
    expect(legacyDefault.copyWith(ishAvailable: false).ishAvailable, isFalse);
    expect(legacyDefault, isNot(equals(legacyDefault.copyWith(ishAvailable: false))));
  });

  test('getRuntimeStatus(forRebuild: true) accepts iOS 64-hex rebuildToken across bundled and remote quotes', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final validToken = 'a' * 64;
    var bundledMode = true;

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(nativeChannel, (call) async {
      if (call.method == 'runtime.status') {
        final args = call.arguments as Map?;
        final forRebuild = args?['forRebuild'] == true;
        if (bundledMode) {
          return <String, Object?>{
            'initialized': true,
            'containerExtracted': true,
            'slotExtracted': true,
            'engineState': 'running',
            'engineRunning': true,
            'activeSlot': 'slot-a',
            'lkgSlot': 'slot-b',
            'canRollback': false,
            'dshVersion': '0.3.0-rc.2',
            'dshBootstrapVersion': '0.3.0-rc.2',
            'bridgeVersion': '0.2.2',
            'containerVersion': 'Alpine 3.21 aarch64 (iSH) · NodeMobile 24',
            'executorMode': 'ish+nodemobile',
            'configuredExecutorMode': 'ish+nodemobile',
            'hasBundledAssets': true,
            'hasBundledRuntimePayloads': true,
            'runtimeDelivery': 'bundled',
            'runtimeReleaseTag': 'ios-runtime-arm64-r1',
            'rebuildToken': forRebuild ? validToken : '',
            'runtimeTotalBytes': 0,
            'runtimeDownloadBytes': 0,
            'hasPartialDownload': false,
            'isMeteredNetwork': false,
            'bootstrapActive': false,
          };
        }
        return <String, Object?>{
          'initialized': true,
          'containerExtracted': true,
          'slotExtracted': true,
          'engineState': 'running',
          'engineRunning': true,
          'activeSlot': 'slot-a',
          'lkgSlot': 'slot-b',
          'canRollback': false,
          'dshVersion': '0.3.0-rc.2',
          'dshBootstrapVersion': '0.3.0-rc.2',
          'bridgeVersion': '0.2.2',
          'containerVersion': 'Alpine 3.21 aarch64 (iSH) · NodeMobile 24',
          'executorMode': 'ish+nodemobile',
          'configuredExecutorMode': 'ish+nodemobile',
          'hasBundledAssets': true,
          'hasBundledRuntimePayloads': false,
          'runtimeDelivery': 'remote',
          'runtimeReleaseTag': 'ios-runtime-arm64-r1',
          'rebuildToken': forRebuild ? validToken : '',
          'runtimeTotalBytes': 3918377,
          'runtimeDownloadBytes': 3918377,
          'hasPartialDownload': false,
          'isMeteredNetwork': true,
          'bootstrapActive': false,
        };
      }
      return null;
    });

    final bundledQuote = await GrassBagNativeBridge.instance.getRuntimeStatus(
      forBootstrap: true,
      forRebuild: true,
    );
    expect(bundledQuote, isNotNull);
    expect(bundledQuote!.rebuildToken, validToken);
    expect(bundledQuote.runtimeDelivery, 'bundled');
    expect(bundledQuote.hasBundledRuntimePayloads, isTrue);

    bundledMode = false;
    final remoteQuote = await GrassBagNativeBridge.instance.getRuntimeStatus(
      forBootstrap: true,
      forRebuild: true,
    );
    expect(remoteQuote, isNotNull);
    expect(remoteQuote!.rebuildToken, validToken);
    expect(remoteQuote.runtimeDelivery, 'remote');
    expect(remoteQuote.isMeteredNetwork, isTrue);
    expect(remoteQuote.runtimeDownloadBytes, 3918377);
  });

  test('iOS cold-boot with initialized local container auto-starts NodeMobile+iSH DSH engine and connects', () async {
    final prevOverrides = HttpOverrides.current;
    HttpOverrides.global = LoopbackHttpOverrides();
    addTearDown(() => HttpOverrides.global = prevOverrides);

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    const localToken = 'gb-ios-local-token-2026';
    final capPayload = {
      'v': 1,
      'bridgeVersion': '0.2.2',
      'dshVersion': '0.3.0-rc.2',
      'bootId': 'boot-ios-local-1',
      'bridgeMode': 'lan',
      'host': {
        'name': 'iPhoneLocal',
        'platform': 'darwin',
        'arch': 'arm64',
        'isLocalAndroid': true,
      },
      'transport': {
        'wsPath': '/gbridge/v1/stream',
        'coalesceMs': 16,
        'replayCapacity': 800,
      },
      'domains': {
        'chat': {'ok': true, 'features': ['streaming', 'turns']},
        'settings': {'ok': true, 'features': ['models', 'schema']},
        'workspaces': {'ok': true, 'features': ['list']},
      },
    };

    server.listen((req) async {
      final path = req.uri.path;
      if (path == '/gbridge/v1/stream' && WebSocketTransformer.isUpgradeRequest(req)) {
        final ws = await WebSocketTransformer.upgrade(req);
        ws.add(jsonEncode({
          'op': 'welcome',
          'bootId': 'boot-ios-local-1',
          'currentSeq': 1,
          'resumed': false,
          'heartbeatMs': 20000,
          'pendingInteractions': const [],
        }));
        ws.listen((_) {}, onDone: () {});
        return;
      }
      req.response.headers.contentType = ContentType.json;
      if (path == '/gbridge/v1/bootstrap') {
        req.response.write(jsonEncode({
          'v': 1,
          'capabilities': capPayload,
          'sessionsOk': true,
          'sessions': const [],
          'workspacesOk': true,
          'workspaces': const [],
          'modelsOk': true,
          'models': {
            'v': 1,
            'catalog': {
              'groups': [
                {
                  'id': 'deepseek',
                  'name': 'DeepSeek',
                  'models': [
                    {'id': 'deepseek-chat', 'name': 'DeepSeek V3'},
                  ],
                },
              ],
              'routableProviders': ['deepseek'],
              'default': {'provider': 'deepseek', 'model': 'deepseek-chat'},
            },
            'providers': [
              {'id': 'deepseek', 'displayName': 'DeepSeek'},
            ],
            'configurable': const [],
          },
          'account': {
            'v': 1,
            'fast': true,
            'state': {'status': 'signed-in'},
          },
        }));
      } else if (path == '/gbridge/v1/capabilities') {
        req.response.write(jsonEncode(capPayload));
      } else {
        req.response.write(jsonEncode({'v': 1, 'ok': true}));
      }
      await req.response.close();
    });

    var engineRunning = false;
    var startEngineCalls = 0;

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(nativeChannel, (call) async {
      switch (call.method) {
        case 'runtime.status':
          return <String, Object?>{
            'initialized': true,
            'containerExtracted': true,
            'slotExtracted': true,
            'engineState': engineRunning ? 'running' : 'stopped',
            'engineRunning': engineRunning,
            'activeSlot': 'slot-a',
            'lkgSlot': 'slot-b',
            'canRollback': false,
            'dshVersion': '0.3.0-rc.2',
            'dshBootstrapVersion': '0.3.0-rc.2',
            'bridgeVersion': '0.2.2',
            'containerVersion': 'Alpine 3.21 aarch64 (iSH) · NodeMobile 24',
            'executorMode': 'ish+nodemobile',
            'configuredExecutorMode': 'ish+nodemobile',
            'hasBundledAssets': true,
            'hasBundledRuntimePayloads': false,
            'runtimeDelivery': 'remote',
            'runtimeReleaseTag': 'ios-runtime-arm64-r1',
            'bridgeSocketPath': '',
            'bridgeHttpUrl': 'http://127.0.0.1:${server.port}',
            'dshWebUrl': 'http://127.0.0.1:${server.port}',
            'bridgeToken': engineRunning ? localToken : '',
            'udsReady': false,
            'bridgeReady': engineRunning,
            'installedToolkits': const <String>['git'],
            'toolkitInventoryComplete': true,
          };
        case 'runtime.startEngine':
          startEngineCalls++;
          engineRunning = true;
          return <String, Object?>{
            'ok': true,
            'bridgeHttpUrl': 'http://127.0.0.1:${server.port}',
            'bridgeToken': localToken,
          };
        case 'permissions.status':
          return <String, Object?>{'notificationsGranted': true};
        default:
          return null;
      }
    });

    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;

    final container = ProviderContainer();
    addTearDown(container.dispose);

    // Cold-boot on TargetPlatform.iOS with default activeHostId == 'local'
    expect(container.read(appProvider).activeHostId, 'local');

    // Once startLocalEngine flips engineRunning -> true, refreshNativeStatus connects live!
    for (var i = 0; i < 50; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
      if (startEngineCalls > 0 && container.read(appProvider).connectionPhase != ConnectionPhase.connected) {
        await container.read(appProvider.notifier).refreshNativeStatus(forceFresh: true);
      }
      if (container.read(appProvider).connectionPhase == ConnectionPhase.connected) {
        break;
      }
    }

    final finalState = container.read(appProvider);
    expect(startEngineCalls, 1);
    expect(finalState.activeHostId, 'local');
    expect(finalState.connectionPhase, ConnectionPhase.connected);
    expect(finalState.isActiveHostDesktop, isFalse);
    expect(
      finalState.localHost.containerVersion,
      'Alpine 3.21 aarch64 (iSH) · NodeMobile 24',
    );
    expect(AndroidRuntimeStep.read(finalState), isNull);
  });

  testWidgets('iOS Onboarding exposes both Local Container and Remote PC modes while omitting Android permissions', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    tester.view.physicalSize = const Size(393, 852);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.reset();
      debugDefaultTargetPlatformOverride = null;
    });

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appProvider.overrideWith((ref) {
            final ctrl = GrassBagController();
            ctrl.setGlassTier(GrassBagGlassTier.frosted);
            return ctrl;
          }),
        ],
        child: MediaQuery(
          data: const MediaQueryData(size: Size(393, 852), disableAnimations: true),
          child: MaterialApp(
            theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark).toMaterialTheme(),
            builder: (_, child) => GrassBagGlobalToastHost(child: child ?? const SizedBox.shrink()),
            home: const OnboardingPage(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('本机运行环境'), findsOneWidget);

    // Advance to Step 1 (Mode selector)
    await tester.tap(find.text('开始配置'));
    await tester.pumpAndSettle();

    expect(find.text('本机独立运行'), findsOneWidget);
    expect(find.text('连接远程电脑'), findsOneWidget);
    expect(find.text('本机运行环境'), findsOneWidget);

    // Advance to Step 2 (Readiness hub) -> must NOT render Android Accessibility / Overlay tiles
    await tester.tap(find.text('稍后配置'));
    await tester.pumpAndSettle();

    expect(find.text('无障碍屏幕操控'), findsNothing);
    expect(find.text('悬浮窗权限'), findsNothing);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('iOS Settings exposes Local Container management while hiding Android-only /sdcard and PRoot rows', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    tester.view.physicalSize = const Size(820, 1180);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.reset();
      debugDefaultTargetPlatformOverride = null;
    });

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appProvider.overrideWith((ref) {
            final ctrl = GrassBagController();
            ctrl.setGlassTier(GrassBagGlassTier.frosted);
            return ctrl;
          }),
        ],
        child: MediaQuery(
          data: const MediaQueryData(size: Size(820, 1180)),
          child: MaterialApp(
            theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark).toMaterialTheme(),
            builder: (_, child) => GrassBagGlobalToastHost(child: child ?? const SizedBox.shrink()),
            home: SettingsPage(
              initialSection: SettingsSection.local,
              onOpenWebUi: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('运行架构'), findsOneWidget);
    expect(find.text('「文件」共享目录'), findsOneWidget);
    expect(find.text('保留 /root 重建容器'), findsOneWidget);
    expect(find.text('容器工具链'), findsOneWidget);

    // Android-only container items must stay hidden on iOS/iPadOS
    expect(find.text('容器启动器模式'), findsNothing);
    expect(find.text('访问手机存储 (/sdcard)'), findsNothing);
    debugDefaultTargetPlatformOverride = null;
  });
}
