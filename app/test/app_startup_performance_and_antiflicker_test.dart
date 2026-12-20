import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/main.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/onboarding/launch_splash_overlay.dart';
import 'package:grassbag/ui/shell/grassbag_shell.dart';
import 'package:shared_preferences/shared_preferences.dart';

void _clearPreloadedStatics() {
  GrassBagController.preloadedInitialPrefs = null;
  GrassBagController.preloadedInitialHosts = null;
  GrassBagController.preloadedInitialHostContexts = null;
  GrassBagController.preloadedInitialStartupSnapshot = null;
}

Map<String, Object> _buildWarmColdStartStorageFixture({
  bool isDark = true,
  String accent = 'moss',
  String glassTier = 'solid',
  String lastSessionId = 'cached-s1',
  String activePermissionId = 'full-access',
  String activePresetId = 'architect',
  bool planMode = true,
}) {
  final nowMs = DateTime.now().millisecondsSinceEpoch;
  return <String, Object>{
    'grassbag_app_prefs_v2': jsonEncode(<String, dynamic>{
      'isDark': isDark,
      'accent': accent,
      'glassTier': glassTier,
      'onboardingCompleted': true,
      'activeHostId': 'local',
    }),
    'grassbag_saved_hosts_v2': jsonEncode(<Map<String, dynamic>>[
      <String, dynamic>{
        'id': 'local',
        'isLocal': true,
        'name': '本机',
        'address': '本机内置运行环境',
        'latency': '本地',
        'online': false,
        'bridged': false,
      },
    ]),
    'grassbag_host_contexts_v1': jsonEncode(<String, dynamic>{
      'local': <String, dynamic>{
        'lastHostOrigin': 'local',
        'lastSessionId': lastSessionId,
        'lastWorkspace': '/workspace/grassbag',
      },
    }),
    'grassbag_startup_snapshot_v1': jsonEncode(<String, dynamic>{
      'local': <String, dynamic>{
        'origin': 'local',
        'updatedAtMs': nowMs,
        'sessions': <Map<String, dynamic>>[
          <String, dynamic>{
            'id': lastSessionId,
            'title': '上次冷启动缓存会话',
            'updatedAt': nowMs,
            'workspaceId': 'ws-main',
            'workspaceName': 'grassbag',
            'cwd': '/workspace/grassbag',
          },
        ],
        'workspaces': <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'ws-main',
            'name': 'grassbag',
            'path': '/workspace/grassbag',
            'explicit': true,
            'sessionCount': 1,
          },
        ],
        'activeWorkspace': 'ws-main',
        'modelGroups': <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'deepseek-official',
            'name': 'DeepSeek',
            'routable': true,
            'models': <Map<String, dynamic>>[
              <String, dynamic>{
                'id': 'deepseek-chat',
                'name': 'DeepSeek Chat',
              },
            ],
          },
        ],
        'routableProviders': <String>['deepseek-official'],
        'activeModelProvider': 'deepseek-official',
        'activeModelId': 'deepseek-chat',
        'modelName': 'DeepSeek Chat',
        'modelShort': 'DeepSeek',
        'modelEffortId': 'high',
        'modelEffort': '高',
        'accountSignedIn': true,
        'activePermissionId': activePermissionId,
        'activePresetId': activePresetId,
        'planMode': planMode,
      },
    }),
    'grassbag_offline_history_v1': jsonEncode(<String, dynamic>{
      'local': <String, dynamic>{
        'savedAt': nowMs,
        'sessions': <String, dynamic>{
          lastSessionId: <String, dynamic>{
            'id': lastSessionId,
            'title': '上次冷启动缓存会话',
            'group': '今天',
            'updatedAt': nowMs,
            'turns': <Map<String, dynamic>>[
              <String, dynamic>{
                'turnId': 'turn-cached-1',
                'userText': '你好，检查冷启动恢复',
                'assistantText': '冷启动缓存会话已原子水合就绪。',
                'status': 'completed',
              },
            ],
          },
        },
      },
    }),
  };
}

void main() {
  setUp(() {
    _clearPreloadedStatics();
    GrassBagStorage.instance.resetCacheForTest();
  });

  tearDown(() {
    _clearPreloadedStatics();
    GrassBagStorage.instance.resetCacheForTest();
  });

  test('preloadStartupBundle loads prefs, hosts, contexts & warm snapshot in one parallel pass and hydrates Frame 0 atomically',
      () async {
    SharedPreferences.setMockInitialValues(_buildWarmColdStartStorageFixture());
    GrassBagStorage.instance.resetCacheForTest();

    final bundle = await GrassBagStorage.instance.preloadStartupBundle();
    expect(bundle.prefs, isNotNull);
    expect(bundle.savedHosts, isNotNull);
    expect(bundle.hostContexts, isNotNull);
    expect(bundle.startupSnapshot, isNotNull);

    GrassBagController.preloadedInitialPrefs = bundle.prefs;
    GrassBagController.preloadedInitialHosts = bundle.savedHosts;
    GrassBagController.preloadedInitialHostContexts = bundle.hostContexts;
    GrassBagController.preloadedInitialStartupSnapshot = bundle.startupSnapshot;

    final container = ProviderContainer();
    addTearDown(container.dispose);

    final stateEmits = <GrassBagAppState>[];
    final themeFlips = <bool>[];
    final sub = container.listen<GrassBagAppState>(
      appProvider,
      (prev, next) {
        stateEmits.add(next);
        if (prev != null &&
            (prev.isDark != next.isDark ||
                prev.accent != next.accent ||
                prev.glassTier != next.glassTier)) {
          themeFlips.add(next.isDark);
        }
      },
    );
    addTearDown(sub.close);

    // Frame 0 (before async `_hydrateFromStorageAndNative()` even resolves):
    // theme, accent, glassTier, warm sessions, and model catalog MUST already be ready!
    final frame0 = container.read(appProvider);
    expect(frame0.isDark, isTrue);
    expect(frame0.accent, GrassBagAccent.moss);
    expect(frame0.glassTier, GrassBagGlassTier.solid);
    expect(frame0.onboardingCompleted, isTrue);
    expect(frame0.sessions.map((s) => s.id), ['cached-s1']);
    expect(frame0.modelGroups, isNotEmpty);
    expect(frame0.activeModelId, 'deepseek-chat');
    expect(frame0.isAccountSignedIn, isTrue);
    expect(frame0.activePermissionId, 'full-access');
    expect(frame0.activePresetId, 'architect');
    expect(frame0.planMode, isTrue);

    // Non-first-frame tasks must NOT have started during Frame 0 before splash completes.
    final ctrl = container.read(appProvider.notifier);
    expect(ctrl.deferredPostFirstFrameTasksStarted, isFalse);

    // Let `_hydrateFromStorageAndNative()` complete its single atomic commit.
    await Future<void>.delayed(const Duration(milliseconds: 50));

    final settled = container.read(appProvider);
    expect(settled.startupStorageHydrated, isTrue);
    expect(settled.activeSessionId, 'cached-s1');
    expect(settled.turns, hasLength(1));
    expect(settled.turns.first.assistantText, contains('冷启动缓存会话已原子水合就绪'));

    // Single atomic hydration commit: no 5~10x state rebuild storm and ZERO theme flips!
    expect(
      stateEmits.length,
      lessThanOrEqualTo(2),
      reason: 'Cold startup storage hydration must commit atomically without a state storm',
    );
    expect(themeFlips, isEmpty, reason: 'Theme polarity/accent/glassTier must never flip during cold start');
  });

  testWidgets('GrassBagApp warm cold start keeps theme & cached session locked before splash exit and defers heavy tasks until post-splash',
      (tester) async {
    SharedPreferences.setMockInitialValues(
      _buildWarmColdStartStorageFixture(
        isDark: true,
        accent: 'teal',
        glassTier: 'solid',
        lastSessionId: 'cached-s1',
      ),
    );
    GrassBagStorage.instance.resetCacheForTest();

    final bundle = await tester.runAsync(
      () => GrassBagStorage.instance.preloadStartupBundle(),
    );
    expect(bundle, isNotNull);
    GrassBagController.preloadedInitialPrefs = bundle!.prefs;
    GrassBagController.preloadedInitialHosts = bundle.savedHosts;
    GrassBagController.preloadedInitialHostContexts = bundle.hostContexts;
    GrassBagController.preloadedInitialStartupSnapshot = bundle.startupSnapshot;

    final container = ProviderContainer();
    addTearDown(container.dispose);

    final observedThemes = <Brightness>[];
    final ctrl = container.read(appProvider.notifier);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const GrassBagApp(),
      ),
    );

    // Frame 0: MaterialApp is already Dark; deferred background tasks have NOT started yet.
    final mat0 = tester.widget<MaterialApp>(find.byType(MaterialApp));
    observedThemes.add(mat0.themeMode == ThemeMode.dark ? Brightness.dark : Brightness.light);
    expect(mat0.themeMode, ThemeMode.dark);
    expect(ctrl.deferredPostFirstFrameTasksStarted, isFalse);
    expect(find.byType(GrassBagAnimatedLogo), findsOneWidget);

    // Let async storage/offline-history hydration complete behind the opaque splash.
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
    await tester.pump();
    expect(container.read(appProvider).startupStorageHydrated, isTrue);
    expect(container.read(appProvider).activeSessionId, 'cached-s1');
    expect(container.read(appProvider).turns, hasLength(1));

    // Warm-snapshot fast path: GrassBagShell pre-mounts behind the opaque splash on Frame 1
    // and dissolves cleanly within ~380ms (260ms kinetic logo + 120ms dissolve).
    expect(find.byType(GrassBagShell), findsOneWidget);
    expect(ctrl.deferredPostFirstFrameTasksStarted, isFalse);

    // Simulate a transient connection phase update right as the splash is exiting to confirm
    // the frozen splash layer dissolves cleanly with zero jitter or exceptions.
    await tester.pump(const Duration(milliseconds: 280));
    ctrl.state = ctrl.state.copyWith(connectionPhase: ConnectionPhase.connecting);
    await tester.pump(const Duration(milliseconds: 60));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 40));

    // Splash is completely gone; GrassBagShell is visible with the cached session already rendered!
    expect(find.byType(GrassBagAnimatedLogo), findsNothing);
    expect(find.byType(GrassBagShell), findsOneWidget);
    expect(container.read(appProvider).activeSessionId, 'cached-s1');
    expect(find.textContaining('冷启动缓存会话已原子水合就绪'), findsOneWidget);

    // Cold-start composer MUST immediately render the real hydrated model & effort
    // (NOT '未连接' / '连接中…' / '配置模型') even while connectionPhase is still `connecting`!
    expect(find.text('DeepSeek'), findsOneWidget);
    expect(find.text('高'), findsOneWidget);
    expect(find.text('未连接'), findsNothing);
    expect(find.text('连接中…'), findsNothing);
    expect(find.text('配置模型'), findsNothing);
    expect(container.read(appProvider).activePermissionId, 'full-access');
    expect(container.read(appProvider).activePresetId, 'architect');
    expect(container.read(appProvider).planMode, isTrue);

    // Non-first-frame background tasks unlock strictly AFTER splash exit + post-frame!
    await tester.pump();
    expect(ctrl.deferredPostFirstFrameTasksStarted, isTrue);

    final matAfter = tester.widget<MaterialApp>(find.byType(MaterialApp));
    observedThemes.add(matAfter.themeMode == ThemeMode.dark ? Brightness.dark : Brightness.light);
    expect(observedThemes.toSet(), {Brightness.dark}, reason: 'Zero light/dark theme flash across splash exit');

    // Advance past the 650ms offstage phone-drawer prewarm timer and verify zero errors.
    await tester.pump(const Duration(milliseconds: 750));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
    expect(tester.takeException(), isNull);
  });

  testWidgets('GrassBagAppGate bypasses splash immediately when launchSplashCompleted is already true (resume/remount safety)',
      (tester) async {
    SharedPreferences.setMockInitialValues(
      _buildWarmColdStartStorageFixture(
        isDark: true,
        accent: 'teal',
        glassTier: 'solid',
        lastSessionId: 'cached-s1',
      ),
    );
    GrassBagStorage.instance.resetCacheForTest();

    final bundle = await tester.runAsync(
      () => GrassBagStorage.instance.preloadStartupBundle(),
    );
    GrassBagController.preloadedInitialPrefs = bundle!.prefs;
    GrassBagController.preloadedInitialHosts = bundle.savedHosts;
    GrassBagController.preloadedInitialHostContexts = bundle.hostContexts;
    GrassBagController.preloadedInitialStartupSnapshot = bundle.startupSnapshot;

    final container = ProviderContainer();
    addTearDown(container.dispose);
    container.read(appProvider.notifier).markLaunchSplashCompleted();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const GrassBagApp(),
      ),
    );
    await tester.pump();

    expect(find.byType(GrassBagAnimatedLogo), findsNothing);
    expect(find.byType(GrassBagShell), findsOneWidget);
    expect(find.text('DeepSeek'), findsOneWidget);
    expect(find.text('未连接'), findsNothing);

    await tester.pump(const Duration(milliseconds: 750));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
    expect(tester.takeException(), isNull);
  });
}
