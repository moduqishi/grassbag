import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/main.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/ui/onboarding/launch_splash_overlay.dart';
import 'package:grassbag/ui/onboarding/onboarding_page.dart';
import 'package:grassbag/ui/shell/grassbag_shell.dart';
import 'package:shared_preferences/shared_preferences.dart';

void _clearPreloadedStatics() {
  GrassBagController.preloadedInitialPrefs = null;
  GrassBagController.preloadedInitialHosts = null;
  GrassBagController.preloadedInitialHostContexts = null;
  GrassBagController.preloadedInitialStartupSnapshot = null;
}

void main() {
  setUp(() {
    GrassBagController.disableAutoAppUpdateCheck = true;
    _clearPreloadedStatics();
    GrassBagStorage.instance.resetCacheForTest();
  });

  tearDown(() {
    _clearPreloadedStatics();
    GrassBagStorage.instance.resetCacheForTest();
  });

  test('Corrupted and legacy v3 startup snapshots never crash Frame 0 or block startupStorageHydrated',
      () async {
    final malformedSnapshot = <String, dynamic>{
      'local': <String, dynamic>{
        'v': 3,
        'origin': 'local',
        'updatedAtMs': '1700000000000',
        'sessions': <dynamic>[
          'bad-non-map-session',
          <String, dynamic>{
            'id': 'legacy-s1',
            'title': '旧版 v3 快照会话',
            'updatedAt': '1700000000000',
            'pinned': 'yes',
          },
        ],
        'workspaces': <dynamic>[
          42,
          <String, dynamic>{
            'id': 'ws-1',
            'path': '/workspace/app',
            'sessionCount': '7',
          },
        ],
        'modelGroups': <dynamic>[
          <String, dynamic>{
            'id': 'deepseek',
            'name': 'DeepSeek',
            'models': <dynamic>[
              <String, dynamic>{
                'id': 'deepseek-chat',
                'name': 'DeepSeek Chat',
                'contextWindow': '128000',
                'maxTokens': '8192',
                'efforts': <dynamic>[
                  <String, dynamic>{'id': 123, 'label': <String>['bad-label-type']},
                  <String, dynamic>{'id': 'high', 'label': '高'},
                ],
                'inputModalities': 'not-a-list',
              },
            ],
          },
        ],
        'routableProviders': 'not-a-list-provider',
        'activeModelProvider': 'deepseek',
        'activeModelId': 'deepseek-chat',
        'modelName': 'DeepSeek Chat',
        'modelShort': 'DeepSeek',
        'activePermissionId': 'workspace-write',
        'activePresetId': 'custom-architect',
        'presets': <dynamic>[
          'bad-preset-entry',
          <String, dynamic>{
            'id': 'custom-architect',
            'name': '架构师',
            'pluginCount': '3',
            'bundledRev': '2',
            'hasPersona': 'invalid-bool',
          },
        ],
        'permissionTiers': <dynamic>[
          null,
          <String, dynamic>{'id': 'workspace-write', 'name': '工作区写入'},
        ],
      },
    };

    SharedPreferences.setMockInitialValues(<String, Object>{
      'grassbag_app_prefs_v2': jsonEncode(<String, dynamic>{
        'isDark': true,
        'accent': 'teal',
        'glassTier': 'solid',
        'onboardingCompleted': true,
        'activeHostId': 'local',
      }),
      'grassbag_startup_snapshot_v1': jsonEncode(malformedSnapshot),
      'grassbag_offline_history_v1': '{broken-json',
    });
    GrassBagStorage.instance.resetCacheForTest();

    final bundle = await GrassBagStorage.instance.preloadStartupBundle();
    expect(bundle.prefs, isNotNull);
    expect(bundle.startupSnapshot, isNotNull);

    GrassBagController.preloadedInitialPrefs = bundle.prefs;
    GrassBagController.preloadedInitialStartupSnapshot = bundle.startupSnapshot;

    final container = ProviderContainer();
    addTearDown(container.dispose);

    // Frame 0 initialization must succeed with recovered valid fields and zero TypeErrors.
    final initial = container.read(appProvider);
    expect(initial.sessions.map((s) => s.id), ['legacy-s1']);
    expect(initial.sessions.first.updatedAt, 1700000000000);
    expect(initial.workspaces.first.sessionCount, 7);
    expect(initial.modelGroups.first.models.first.contextWindow, 128000);
    expect(initial.modelGroups.first.models.first.maxTokens, 8192);
    expect(initial.presets.map((p) => p.id), ['custom-architect']);
    expect(initial.presets.first.pluginCount, 3);
    expect(initial.presets.first.bundledRev, 2);

    // Async hydration must always settle `startupStorageHydrated = true`.
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(container.read(appProvider).startupStorageHydrated, isTrue);
  });

  test('isStartupHydrationSettled releases startupStorageHydrated gate when storageHydrationTimedOut is true',
      () {
    GrassBagController.preloadedInitialPrefs = <String, dynamic>{
      'onboardingCompleted': true,
    };
    const state = GrassBagAppState(
      onboardingCompleted: true,
      startupStorageHydrated: false,
      nativeStatusHydrated: true,
      connectionPhase: ConnectionPhase.connected,
      initialDomainsHydrated: true,
    );

    expect(
      GrassBagAppGate.isStartupHydrationSettled(
        state,
        isAndroidOverride: false,
        storageHydrationTimedOut: false,
      ),
      isFalse,
    );
    expect(
      GrassBagAppGate.isStartupHydrationSettled(
        state,
        isAndroidOverride: false,
        storageHydrationTimedOut: true,
      ),
      isTrue,
    );
  });

  testWidgets(
      'GrassBagAppGate force-releases splash on storage hydration timeout and never re-triggers splash across pause/resume cycles',
      (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'grassbag_app_prefs_v2': jsonEncode(<String, dynamic>{
        'isDark': true,
        'accent': 'teal',
        'glassTier': 'solid',
        'onboardingCompleted': true,
        'activeHostId': 'local',
      }),
    });
    GrassBagStorage.instance.resetCacheForTest();

    GrassBagController.preloadedInitialPrefs = <String, dynamic>{
      'isDark': true,
      'accent': 'teal',
      'glassTier': 'solid',
      'onboardingCompleted': true,
      'activeHostId': 'local',
    };

    final container = ProviderContainer();
    addTearDown(container.dispose);
    final ctrl = container.read(appProvider.notifier);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const GrassBagApp(),
      ),
    );
    await tester.pump();

    // Let initial frame settle so GrassBagAnimatedLogo starts its forward ticker,
    // then force `startupStorageHydrated = false` to simulate a stalled storage read.
    await tester.pump();
    ctrl.state = ctrl.state.copyWith(
      startupStorageHydrated: false,
      nativeStatusHydrated: true,
      connectionPhase: ConnectionPhase.connected,
      initialDomainsHydrated: true,
      loadingSessions: false,
      hydratingDomains: false,
    );
    // Advance past logo assembly (460ms): splash must STILL be held while storage is unhydrated
    // before the 1500ms storage-hydration guard expires.
    await tester.pump(const Duration(milliseconds: 520));
    expect(find.byType(GrassBagAnimatedLogo), findsOneWidget);

    // Advance past `kStartupStorageHydrationMaxWait` (1500ms) + shell warmup + dissolve:
    // splash MUST force-release cleanly!
    await tester.pump(const Duration(milliseconds: 1100));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 220));
    await tester.pump();

    expect(find.byType(GrassBagAnimatedLogo), findsNothing);
    expect(find.byType(GrassBagShell), findsOneWidget);
    expect(ctrl.launchSplashCompleted, isTrue);

    // Simulate repeated "exit to desktop -> tap launcher icon" lifecycle transitions:
    // Splash must NEVER re-appear and GrassBagShell must remain mounted & responsive.
    for (var i = 0; i < 3; i++) {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump(const Duration(milliseconds: 20));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      await tester.pump(const Duration(milliseconds: 20));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump(const Duration(milliseconds: 80));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      await tester.pump(const Duration(milliseconds: 20));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump(const Duration(milliseconds: 20));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump(const Duration(milliseconds: 80));

      expect(find.byType(GrassBagAnimatedLogo), findsNothing);
      expect(find.byType(GrassBagShell), findsOneWidget);
    }

    await tester.pump(const Duration(milliseconds: 700));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'Backgrounding mid-splash and resuming from desktop icon settles cleanly into GrassBagShell without wedging',
      (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'grassbag_app_prefs_v2': jsonEncode(<String, dynamic>{
        'isDark': true,
        'accent': 'teal',
        'glassTier': 'solid',
        'onboardingCompleted': true,
        'activeHostId': 'local',
      }),
    });
    GrassBagStorage.instance.resetCacheForTest();

    GrassBagController.preloadedInitialPrefs = <String, dynamic>{
      'isDark': true,
      'accent': 'teal',
      'glassTier': 'solid',
      'onboardingCompleted': true,
      'activeHostId': 'local',
    };

    final container = ProviderContainer();
    addTearDown(container.dispose);
    final ctrl = container.read(appProvider.notifier);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const GrassBagApp(),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));

    // User exits to desktop mid-splash while hydration finishes.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    ctrl.state = ctrl.state.copyWith(
      startupStorageHydrated: true,
      nativeStatusHydrated: true,
      connectionPhase: ConnectionPhase.connected,
      initialDomainsHydrated: true,
      loadingSessions: false,
      hydratingDomains: false,
    );
    await tester.pump(const Duration(milliseconds: 500));

    // User taps the desktop icon again: resume must promptly complete splash exit.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 220));
    await tester.pump();

    expect(find.byType(GrassBagAnimatedLogo), findsNothing);
    expect(find.byType(GrassBagShell), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 700));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'Repeated Android background/reopen cycles keep GrassBagShell responsive with zero exceptions',
      (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'grassbag_app_prefs_v2': jsonEncode(<String, dynamic>{
        'isDark': true,
        'accent': 'teal',
        'glassTier': 'solid',
        'onboardingCompleted': true,
        'activeHostId': 'local',
      }),
    });
    GrassBagStorage.instance.resetCacheForTest();

    GrassBagController.preloadedInitialPrefs = <String, dynamic>{
      'isDark': true,
      'accent': 'teal',
      'glassTier': 'solid',
      'onboardingCompleted': true,
      'activeHostId': 'local',
    };

    final container = ProviderContainer();
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const GrassBagApp(skipLaunchGate: true),
      ),
    );
    await tester.pump(const Duration(milliseconds: 180));
    expect(find.byType(GrassBagShell), findsOneWidget);

    for (var i = 0; i < 12; i++) {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump(const Duration(milliseconds: 40));

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump(const Duration(milliseconds: 40));
    }

    expect(find.byType(GrassBagShell), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 200));
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets(
      'Android onboarding first-launch double-back shows exit toast then exits cleanly',
      (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagStorage.instance.resetCacheForTest();

    var platformExitCalls = 0;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'SystemNavigator.pop') platformExitCalls++;
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );

    final container = ProviderContainer();
    addTearDown(container.dispose);
    final ctrl = container.read(appProvider.notifier);
    ctrl.state = ctrl.state.copyWith(onboardingCompleted: false);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: OnboardingPage(
            isFirstLaunch: true,
            onFinished: () {},
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 180));

    await tester.binding.handlePopRoute();
    await tester.pump(const Duration(milliseconds: 100));
    expect(ctrl.state.toast?.text, '再按一次返回退出 GrassBag');
    expect(platformExitCalls, 0);

    await tester.binding.handlePopRoute();
    await tester.pump(const Duration(milliseconds: 100));
    expect(platformExitCalls, 1);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 3));
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));
}
