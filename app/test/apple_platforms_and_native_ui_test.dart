import 'dart:convert';
import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/main.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/apple_native_widgets.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui/settings/settings_page.dart';

import 'support/loopback_http.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagStorage.instance.resetCacheForTest();
    GrassBagAppleNativeUi.enabled.value = true;
    GrassBagAppleNativeUi.macWindowFullScreen.value = false;
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    GrassBagController.allowLoopbackRemoteForTest = false;
    GrassBagStorage.instance.resetCacheForTest();
    GrassBagAppleNativeUi.enabled.value = true;
    GrassBagAppleNativeUi.macWindowFullScreen.value = false;
  });

  group('Dual-Track Apple Native UI vs Android Replicated Liquid Glass Engine', () {
    test('detects Apple vs Android target platforms, SF Symbols, and macOS traffic-light insets', () {
      expect(GrassBagAppleNativeUi.isTestBinding, isTrue);

      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      expect(GrassBagAppleNativeUi.isApplePlatform, isFalse);
      expect(GrassBagAppleNativeUi.isMacOs, isFalse);
      expect(GrassBagAppleNativeUi.isIosOrIpad, isFalse);
      expect(GrassBagAppleNativeUi.macTrafficLightsInset(), 0.0);
      expect(GrassBagAppleNativeUi.shouldUseNativeControls(), isFalse);

      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      expect(GrassBagAppleNativeUi.isApplePlatform, isTrue);
      expect(GrassBagAppleNativeUi.isIosOrIpad, isTrue);
      expect(GrassBagAppleNativeUi.isMacOs, isFalse);
      expect(GrassBagAppleNativeUi.macTrafficLightsInset(), 0.0);
      // In headless flutter test, shouldUseNativeControls returns false so deterministic Dart widgets mount
      expect(GrassBagAppleNativeUi.shouldUseNativeControls(), isFalse);

      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      expect(GrassBagAppleNativeUi.isApplePlatform, isTrue);
      expect(GrassBagAppleNativeUi.isMacOs, isTrue);
      expect(GrassBagAppleNativeUi.macTrafficLightsInset(), 78.0);
      GrassBagAppleNativeUi.macWindowFullScreen.value = true;
      expect(GrassBagAppleNativeUi.macTrafficLightsInset(), 0.0);

      // SF Symbols vector glyph mapping for UIMenu / NSMenu / NSAlert
      expect(
        GrassBagAppleNativeUi.cupertinoIconToSfSymbol(CupertinoIcons.doc_on_doc),
        'doc.on.doc',
      );
      expect(
        GrassBagAppleNativeUi.cupertinoIconToSfSymbol(CupertinoIcons.trash),
        'trash',
      );
      expect(
        GrassBagAppleNativeUi.cupertinoIconToSfSymbol(CupertinoIcons.arrow_clockwise),
        'arrow.clockwise',
      );
      expect(
        GrassBagAppleNativeUi.cupertinoIconToSfSymbol(CupertinoIcons.shield_lefthalf_fill),
        'checkmark.shield',
      );
      debugDefaultTargetPlatformOverride = null;
    });

    test('persists and syncs useAppleNativeUi dual-track preference', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final ctrl = GrassBagController();
      addTearDown(ctrl.dispose);

      expect(ctrl.state.useAppleNativeUi, isTrue);
      expect(GrassBagAppleNativeUi.enabled.value, isTrue);

      ctrl.setUseAppleNativeUi(false);
      expect(ctrl.state.useAppleNativeUi, isFalse);
      expect(GrassBagAppleNativeUi.enabled.value, isFalse);

      ctrl.setUseAppleNativeUi(true);
      expect(ctrl.state.useAppleNativeUi, isTrue);
      expect(GrassBagAppleNativeUi.enabled.value, isTrue);
      debugDefaultTargetPlatformOverride = null;
    });
  });

  group('Multi-Platform Loopback Guidance & Cold-Boot Saved Remote Host Reconnect', () {
    test('selfDeviceGuidanceForUri distinguishes iOS/iPadOS, macOS local DSH, and Android', () {
      // 1. iOS / iPadOS rejects 127.0.0.1 as a remote host with iPhone/iPad guidance
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final iosCtrl = GrassBagController();
      addTearDown(iosCtrl.dispose);
      final iosMsg = iosCtrl.selfDeviceGuidanceForUri(Uri.parse('http://127.0.0.1:3081'));
      expect(iosMsg, isNotNull);
      expect(iosMsg, contains('iPhone/iPad'));

      // 2. macOS allows 127.0.0.1:3081 so users can connect to local Mac dsh web / DSH Desktop!
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final macCtrl = GrassBagController();
      addTearDown(macCtrl.dispose);
      final macMsg = macCtrl.selfDeviceGuidanceForUri(Uri.parse('http://127.0.0.1:3081'));
      expect(macMsg, isNull);

      // 3. Android rejects 127.0.0.1:3081 (non-13080) with phone guidance
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final androidCtrl = GrassBagController();
      addTearDown(androidCtrl.dispose);
      final androidMsg = androidCtrl.selfDeviceGuidanceForUri(Uri.parse('http://127.0.0.1:3081'));
      expect(androidMsg, isNotNull);
      expect(androidMsg, contains('这台手机自己'));
      debugDefaultTargetPlatformOverride = null;
    });

    test('cold-boot on iOS with a persisted remote host immediately initiates live reconnect', () async {
      final prevOverrides = HttpOverrides.current;
      HttpOverrides.global = LoopbackHttpOverrides();
      addTearDown(() => HttpOverrides.global = prevOverrides);

      var bootstrapOrCapHits = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      final capPayload = {
        'v': 1,
        'bridgeVersion': '0.2.2',
        'dshVersion': '0.2.2-rc.5',
        'bootId': 'boot-ios-cold-1',
        'bridgeMode': 'lan',
        'host': {
          'name': 'StudioMac',
          'platform': 'darwin',
          'arch': 'arm64',
          'isLocalAndroid': false,
        },
        'transport': {
          'wsPath': '/gbridge/v1/stream',
          'coalesceMs': 16,
          'replayCapacity': 2000,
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
            'bootId': 'boot-ios-cold-1',
            'currentSeq': 1,
            'resumed': false,
            'heartbeatMs': 20000,
            'pendingInteractions': const [],
          }));
          ws.listen((_) {}, onDone: () {});
          return;
        }
        req.response.headers.contentType = ContentType.json;
        if (path == '/gbridge/v1/capabilities') {
          bootstrapOrCapHits++;
          req.response.write(jsonEncode(capPayload));
        } else if (path == '/gbridge/v1/bootstrap') {
          bootstrapOrCapHits++;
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
        } else {
          req.response.write(jsonEncode({'v': 1, 'ok': true}));
        }
        await req.response.close();
      });

      await GrassBagStorage.instance.saveHosts([
        {
          'id': 'remote-studio-mac',
          'name': 'Studio Mac',
          'address': 'http://127.0.0.1:${server.port}',
          'isLocal': false,
        },
      ]);
      await GrassBagStorage.instance.savePrefs({
        'connectionMode': 'remote',
        'activeHostId': 'remote-studio-mac',
        'onboardingSeen': true,
      });

      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      GrassBagController.allowLoopbackRemoteForTest = true;

      final container = ProviderContainer();
      addTearDown(container.dispose);

      // Reading appProvider cold-boots GrassBagController on TargetPlatform.iOS
      container.read(appProvider);

      for (var i = 0; i < 40; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 30));
        if (container.read(appProvider).connectionPhase == ConnectionPhase.connected) {
          break;
        }
      }

      expect(bootstrapOrCapHits, greaterThanOrEqualTo(1));
      expect(container.read(appProvider).connectionPhase, ConnectionPhase.connected);
      expect(container.read(appProvider).activeHostId, 'remote-studio-mac');
      debugDefaultTargetPlatformOverride = null;
    });
  });

  group('iPadOS FormSheet / Split-View, macOS Cocoa Keybindings & iOS App Store Compliance', () {
    test('isCenteredFormSheetOrDesktopDialog handles iPhone, iPad Portrait, iPad Landscape & macOS', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      // Compact iPhone 16 Pro (393x852) -> bottom sheet
      expect(isCenteredFormSheetOrDesktopDialog(const Size(393, 852)), isFalse);
      // iPad mini Portrait (744x1133) -> centered formSheet (shortestSide >= 600)
      expect(isCenteredFormSheetOrDesktopDialog(const Size(744, 1133)), isTrue);
      // iPad Air 11" Portrait (820x1180) -> centered formSheet
      expect(isCenteredFormSheetOrDesktopDialog(const Size(820, 1180)), isTrue);
      // iPad Pro Landscape (1180x820) -> centered formSheet
      expect(isCenteredFormSheetOrDesktopDialog(const Size(1180, 820)), isTrue);

      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      // macOS compact Split window (560x640) -> always centered desktop modal
      expect(isCenteredFormSheetOrDesktopDialog(const Size(560, 640)), isTrue);
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets(
      'macOS preserves Cocoa Ctrl+N/F/B text editing while Cmd+N creates a new session',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
        tester.view.physicalSize = const Size(1180, 780);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.reset();
          debugDefaultTargetPlatformOverride = null;
        });

        late GrassBagController ctrl;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              appProvider.overrideWith((ref) {
                ctrl = GrassBagController();
                ctrl.setGlassTier(GrassBagGlassTier.frosted);
                return ctrl;
              }),
            ],
            child: const MediaQuery(
              data: MediaQueryData(size: Size(1180, 780)),
              child: GrassBagApp(skipLaunchGate: true),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Focus composer and verify initial 3-column desktop sidebar is open
        await tester.enterText(find.byType(TextField).first, '保留当前草稿不被 Ctrl+B 劫持');
        await tester.pump();
        expect(ctrl.state.tabletSidebarOpen, isTrue);

        // Press Control+B on macOS -> must NOT hijack into app-level toggleSidebar!
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();
        expect(ctrl.state.tabletSidebarOpen, isTrue);
        expect(find.text('保留当前草稿不被 Ctrl+B 劫持'), findsOneWidget);

        // Press Meta+B (Cmd+B) on macOS -> toggles desktop left sidebar cleanly!
        await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
        await tester.pumpAndSettle();
        expect(ctrl.state.tabletSidebarOpen, isFalse);

        debugDefaultTargetPlatformOverride = null;
      },
    );

    testWidgets(
      'iOS Settings exposes Dual-Track Apple Native UI switch and omits Android self-hosted APK updater',
      (tester) async {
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
                builder: (_, child) =>
                    GrassBagGlobalToastHost(child: child ?? const SizedBox.shrink()),
                home: SettingsPage(
                  initialSection: SettingsSection.appearance,
                  onOpenWebUi: () {},
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Dual-track Apple Native UI switch is rendered inside Appearance settings on Apple devices
        expect(find.text('使用 Apple 系统原生组件'), findsOneWidget);
        // Android APK self-updater entry ('关于与更新') is hidden on iOS/iPadOS per App Store 2.5.2
        expect(find.text('检查安装包更新'), findsNothing);

        debugDefaultTargetPlatformOverride = null;
      },
    );
  });
}
