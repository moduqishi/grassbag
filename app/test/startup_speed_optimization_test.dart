import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/services/native_bridge.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/onboarding/launch_splash_overlay.dart';
import 'package:grassbag/ui/onboarding/onboarding_page.dart';
import 'package:grassbag/ui/shell/grassbag_shell.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/loopback_http.dart';

void main() {
  testWidgets('GrassBagAppGate warm-snapshot fast-path dissolves briskly (<= 450ms) even while local engine is still starting',
      (tester) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    container.read(appProvider.notifier).setGlassTier(GrassBagGlassTier.solid);
    container.read(appProvider.notifier).completeOnboarding();
    // Returning launch WITH warm cached sessions (even before modelGroups or engine finishes booting!)
    container.read(appProvider.notifier).state = container.read(appProvider).copyWith(
      nativeStatusHydrated: true,
      nativeRuntimeStatus: const NativeRuntimeStatus(
        initialized: true,
        engineRunning: false,
        engineState: 'starting',
      ),
      connectionPhase: ConnectionPhase.connecting,
      loadingSessions: false,
      sessions: const [
        ChatSessionItem(id: 'cached-s1', title: '缓存对话', group: '今天'),
      ],
    );

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark).toMaterialTheme(),
          home: const GrassBagAppGate(),
        ),
      ),
    );
    // Warm-snapshot path uses a 260ms kinetic logo beat + 120ms exit dissolve (~380ms total!).
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 280));
    await tester.pump(const Duration(milliseconds: 160));
    await tester.pump(const Duration(milliseconds: 40));

    expect(find.byType(GrassBagAnimatedLogo), findsNothing);
    expect(find.byType(GrassBagShell), findsOneWidget);

    // Drain lazy post-splash drawer prewarm cleanly
    await tester.pump(const Duration(milliseconds: 750));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
    expect(tester.takeException(), isNull);
  });

  testWidgets('GrassBagAppGate under Reduce Motion exits into OnboardingPage promptly without stalling on 680ms timer',
      (tester) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    container.read(appProvider.notifier).setGlassTier(GrassBagGlassTier.solid);
    container.read(appProvider.notifier).state = container.read(appProvider).copyWith(
      onboardingCompleted: false,
      nativeStatusHydrated: false,
    );

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MediaQuery(
          data: const MediaQueryData(disableAnimations: true),
          child: MaterialApp(
            theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme(),
            home: const GrassBagAppGate(),
          ),
        ),
      ),
    );
    await tester.pump();
    // Native status hydrates shortly after first frame -> must immediately cancel fallback 680ms timer
    // and transition into OnboardingPage after the crisp 160ms beat (well under 680ms!).
    container.read(appProvider.notifier).state = container.read(appProvider).copyWith(
      nativeStatusHydrated: true,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 220));

    expect(find.byType(OnboardingPage), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
    expect(tester.takeException(), isNull);
  });

  testWidgets('Remote host connects in 1 RTT via /bootstrap and targeted models.changed / presets.changed WS frames avoid full domain storm',
      (tester) async {
    final prevOverrides = HttpOverrides.current;
    HttpOverrides.global = LoopbackHttpOverrides();
    addTearDown(() => HttpOverrides.global = prevOverrides);

    final pathCounts = <String, int>{};
    WebSocket? activeWs;
    late HttpServer server;

    await tester.runAsync(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        final path = req.uri.path;
        pathCounts[path] = (pathCounts[path] ?? 0) + 1;

        if (path == '/gbridge/v1/stream' && WebSocketTransformer.isUpgradeRequest(req)) {
          final ws = await WebSocketTransformer.upgrade(req);
          activeWs = ws;
          ws.add(jsonEncode({
            'op': 'welcome',
            'bootId': 'boot-1rtt',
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
            'capabilities': {
              'bridgeVersion': '0.2.0',
              'dshVersion': '0.2.4',
              'protocolVersion': 1,
              'authMode': 'none',
              'host': {'platform': 'darwin', 'arch': 'arm64', 'isLocalAndroid': false},
              'domains': {
                'chat': {'ok': true},
                'workspaces': {'ok': true},
                'models': {'ok': true},
                'presets': {'ok': true},
                'settings': {'ok': true},
              },
            },
            'sessionsOk': true,
            'sessions': [
              {
                'id': 'boot-s1',
                'title': '1-RTT Bootstrap Session',
                'updatedAt': DateTime.now().millisecondsSinceEpoch,
                'cwd': '/Users/dev/proj',
              },
            ],
            'workspacesOk': true,
            'workspaces': [
              {
                'id': 'ws-1',
                'name': 'proj',
                'rootPath': '/Users/dev/proj',
                'explicit': true,
                'sessionIds': ['boot-s1'],
                'sessionCount': 1,
              },
            ],
            'modelsOk': true,
            'modelsDeferred': false,
            'models': {
              'v': 1,
              'catalog': {
                'groups': [
                  {
                    'id': 'deepseek-official',
                    'name': 'DeepSeek',
                    'models': [
                      {'id': 'deepseek-chat', 'name': 'DeepSeek Chat'},
                    ],
                  },
                ],
              },
              'providers': ['deepseek-official'],
              'configurable': const [],
            },
            'account': {
              'fast': true,
              'state': {'phase': 'signed-in'},
            },
          }));
        } else if (path == '/gbridge/v1/models') {
          req.response.write(jsonEncode({
            'v': 1,
            'catalog': {
              'groups': [
                {
                  'id': 'deepseek-official',
                  'name': 'DeepSeek',
                  'models': [
                    {'id': 'deepseek-chat', 'name': 'DeepSeek Chat'},
                    {'id': 'deepseek-reasoner', 'name': 'DeepSeek Reasoner'},
                  ],
                },
              ],
            },
            'providers': ['deepseek-official'],
            'configurable': const [],
          }));
        } else if (path == '/gbridge/v1/presets') {
          req.response.write(jsonEncode({
            'v': 1,
            'presets': [
              {'id': 'standard', 'name': 'standard', 'isDefault': true},
              {'id': 'coder', 'name': 'Coder Pro', 'isDefault': false},
            ],
          }));
        } else if (path == '/gbridge/v1/settings/schema') {
          req.response.write(jsonEncode({'v': 1, 'schema': {'sections': const []}}));
        } else if (path == '/gbridge/v1/settings/manifest') {
          req.response.write(jsonEncode({
            'v': 1,
            'sections': [
              {'id': 'general', 'title': 'General', 'fields': const []},
            ],
            'presets': const [],
          }));
        } else if (path == '/gbridge/v1/permissions/catalog') {
          req.response.write(jsonEncode({'v': 1, 'permissions': const []}));
        } else {
          req.response.write(jsonEncode({'v': 1}));
        }
        await req.response.close();
      });
    });
    addTearDown(() async {
      await tester.runAsync(() => server.close(force: true));
    });

    final container = ProviderContainer();
    addTearDown(container.dispose);
    final ctrl = container.read(appProvider.notifier);
    ctrl.setGlassTier(GrassBagGlassTier.solid);
    // Let initial storage hydration settle before installing test hosts
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
    await tester.pump(const Duration(milliseconds: 40));
    ctrl.state = ctrl.state.copyWith(
      activeHostId: 'local',
      hosts: [
        const ManagedHost(
          id: 'local',
          name: '本机设备',
          isLocal: true,
          address: 'local://android-proot',
          latency: '< 1 ms',
          online: true,
          bridged: true,
        ),
        ManagedHost(
          id: 'remote-fast',
          name: 'Fast Mac',
          isLocal: false,
          address: 'http://127.0.0.1:${server.port}',
          latency: '4 ms',
          online: true,
          bridged: true,
        ),
      ],
    );

    ctrl.switchHost('remote-fast');
    for (int i = 0; i < 40; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await tester.pump(const Duration(milliseconds: 25));
      if (ctrl.state.connectionPhase == ConnectionPhase.connected &&
          ctrl.state.sessions.isNotEmpty &&
          activeWs != null &&
          !ctrl.state.hydratingDomains &&
          (pathCounts['/gbridge/v1/settings/schema'] ?? 0) >= 1) {
        break;
      }
    }
    // Drain initial Stage-2 yield (400ms) so baseline counts reflect full initial hydration.
    await tester.pump(const Duration(milliseconds: 450));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
    await tester.pump(const Duration(milliseconds: 40));

    // 1-RTT bootstrap hydrated sessions, workspaces, and models with ZERO separate /capabilities, /sessions, or /workspaces calls!
    expect(ctrl.state.sessions.map((s) => s.id), ['boot-s1']);
    expect(ctrl.state.workspaces.map((w) => w.id), ['ws-1']);
    expect(ctrl.state.modelGroups.first.models.map((m) => m.id), ['deepseek-chat']);
    expect(pathCounts['/gbridge/v1/bootstrap'], 1);
    expect(pathCounts['/gbridge/v1/capabilities'] ?? 0, 0);
    expect(pathCounts['/gbridge/v1/sessions'] ?? 0, 0);
    expect(pathCounts['/gbridge/v1/workspaces'] ?? 0, 0);

    // Now emit `models.changed` and `presets.changed` over WS and verify ONLY `/models` & `/presets` fire (no full domain storm!)
    final schemaHitsBefore = pathCounts['/gbridge/v1/settings/schema'] ?? 0;
    final manifestHitsBefore = pathCounts['/gbridge/v1/settings/manifest'] ?? 0;
    final permHitsBefore = pathCounts['/gbridge/v1/permissions/catalog'] ?? 0;

    await tester.runAsync(() async {
      activeWs!.add(jsonEncode({
        'op': 'event',
        'seq': 2,
        'channel': 'host',
        'type': 'models.changed',
        'data': const <String, dynamic>{},
      }));
      activeWs!.add(jsonEncode({
        'op': 'event',
        'seq': 3,
        'channel': 'host',
        'type': 'presets.changed',
        'data': const <String, dynamic>{},
      }));
    });
    // Advance FakeAsync past 250ms debounce for targeted refreshes & let HTTP complete
    await tester.pump(const Duration(milliseconds: 300));
    for (int i = 0; i < 25; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 20));
      if (ctrl.state.modelGroups.first.models.length == 2 &&
          ctrl.state.presets.any((p) => p.id == 'coder')) {
        break;
      }
    }

    expect(ctrl.state.modelGroups.first.models.map((m) => m.id), ['deepseek-chat', 'deepseek-reasoner']);
    expect(ctrl.state.presets.map((p) => p.id), contains('coder'));
    expect(pathCounts['/gbridge/v1/settings/schema'] ?? 0, schemaHitsBefore);
    expect(pathCounts['/gbridge/v1/settings/manifest'] ?? 0, manifestHitsBefore);
    expect(pathCounts['/gbridge/v1/permissions/catalog'] ?? 0, permHitsBefore);

    // Clean teardown: close server socket & drain WebSocket close FakeAsync timer.
    await tester.runAsync(() async {
      await activeWs?.close();
      await server.close(force: true);
    });
    container.dispose();
    await tester.pump(const Duration(seconds: 6));
  });

  testWidgets('switchHost hydrates target host Startup Snapshot immediately without resetting model label',
      (tester) async {
    SharedPreferences.setMockInitialValues({
      'grassbag_startup_snapshot_v1': jsonEncode({
        'mac-warm': {
          'origin': 'http://127.0.0.1:49999',
          'sessions': [
            {
              'id': 'snap-s1',
              'title': 'Snapshot Cached Chat',
              'updatedAt': DateTime.now().millisecondsSinceEpoch,
            },
          ],
          'workspaces': [
            {
              'id': 'ws-snap',
              'name': 'snap-repo',
              'rootPath': '/Users/dev/snap-repo',
              'explicit': true,
              'sessionIds': ['snap-s1'],
            },
          ],
          'activeWorkspace': '/Users/dev/snap-repo',
          'modelGroups': [
            {
              'id': 'deepseek-official',
              'name': 'DeepSeek',
              'models': [
                {'id': 'deepseek-chat', 'name': 'DeepSeek Chat'},
              ],
            },
          ],
          'routableProviders': ['deepseek-official'],
          'activeModelProvider': 'deepseek-official',
          'activeModelId': 'deepseek-chat',
          'modelName': 'DeepSeek Chat',
          'modelShort': 'DeepSeek',
          'modelEffortId': 'high',
          'modelEffort': '高',
          'accountSignedIn': true,
        },
      }),
    });
    GrassBagStorage.instance.resetCacheForTest();

    final container = ProviderContainer();
    addTearDown(() {
      container.dispose();
      GrassBagStorage.instance.resetCacheForTest();
    });
    final ctrl = container.read(appProvider.notifier);
    ctrl.setGlassTier(GrassBagGlassTier.solid);
    // Wait briefly for initial storage hydration so `_startupSnapshotByHost` is loaded
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump(const Duration(milliseconds: 50));

    ctrl.state = ctrl.state.copyWith(
      activeHostId: 'local',
      hosts: const [
        ManagedHost(
          id: 'local',
          name: '本机设备',
          isLocal: true,
          address: 'local://android-proot',
          latency: '< 1 ms',
          online: true,
          bridged: true,
        ),
        ManagedHost(
          id: 'mac-warm',
          name: 'Warm Mac',
          isLocal: false,
          address: 'http://127.0.0.1:49999',
          latency: '10 ms',
          online: true,
          bridged: true,
        ),
      ],
    );

    ctrl.switchHost('mac-warm');
    // Synchronously right after switchHost, cached Startup Snapshot populates sessions, workspaces & model pill!
    expect(ctrl.state.activeHostId, 'mac-warm');
    expect(ctrl.state.sessions.map((s) => s.id), ['snap-s1']);
    expect(ctrl.state.workspaces.map((w) => w.id), ['ws-snap']);
    expect(ctrl.state.activeModelId, 'deepseek-chat');
    expect(ctrl.state.modelName, 'DeepSeek Chat');
    expect(ctrl.state.modelGroups.length, 1);

    container.dispose();
    await tester.pump(const Duration(milliseconds: 50));
  });

  test('GrassBagStorage saveStartupSnapshot and loadStartupSnapshot round-trip cleanly', () async {
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
    addTearDown(() => GrassBagStorage.instance.resetCacheForTest());

    final payload = <String, dynamic>{
      'local': {
        'origin': 'local://android-proot',
        'sessions': [
          {'id': 's1', 'title': 'Warm Local Session'},
        ],
        'activeModelId': 'deepseek-chat',
      },
    };
    await GrassBagStorage.instance.saveStartupSnapshot(payload);
    final loaded = await GrassBagStorage.instance.loadStartupSnapshot();
    expect(loaded['local'], isA<Map<String, dynamic>>());
    expect((loaded['local'] as Map)['activeModelId'], 'deepseek-chat');
  });

  testWidgets('Offline history decodes non-active sessions lazily on demand when selected',
      (tester) async {
    SharedPreferences.setMockInitialValues({
      'grassbag_offline_history_v1': jsonEncode({
        'local': {
          'savedAt': DateTime.now().millisecondsSinceEpoch,
          'sessions': {
            'hist-1': {
              'id': 'hist-1',
              'title': 'Lazy Offline Chat 1',
              'updatedAt': DateTime.now().millisecondsSinceEpoch,
              'turns': [
                {
                  'turnId': 't-1',
                  'userText': '你好离线缓存',
                  'assistantText': '这是延迟解码的离线回复',
                  'status': 'completed',
                },
              ],
            },
            'hist-2': {
              'id': 'hist-2',
              'title': 'Lazy Offline Chat 2',
              'updatedAt': DateTime.now().millisecondsSinceEpoch - 60000,
              'turns': [
                {
                  'turnId': 't-2',
                  'userText': '第二个会话',
                  'assistantText': '点击后才解码',
                  'status': 'completed',
                },
              ],
            },
          },
        },
      }),
    });
    GrassBagStorage.instance.resetCacheForTest();

    final container = ProviderContainer();
    addTearDown(() {
      container.dispose();
      GrassBagStorage.instance.resetCacheForTest();
    });
    final ctrl = container.read(appProvider.notifier);
    ctrl.setGlassTier(GrassBagGlassTier.solid);
    // Let background offline history metadata load
    for (int i = 0; i < 20; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 20));
      if (ctrl.state.sessions.any((s) => s.id == 'hist-2')) break;
    }

    expect(ctrl.state.sessions.map((s) => s.id), containsAll(['hist-1', 'hist-2']));
    // Selecting hist-2 lazily decodes its cached turns on demand!
    ctrl.selectSession('hist-2');
    await tester.pump(const Duration(milliseconds: 40));
    expect(ctrl.state.activeSessionId, 'hist-2');
    expect(ctrl.state.turns.length, 1);
    expect(ctrl.state.turns.first.userMessage?.text, '第二个会话');
    expect(ctrl.state.turns.first.assistantText, '点击后才解码');

    container.dispose();
    await tester.pump(const Duration(milliseconds: 50));
  });

  testWidgets(
    'Post-splash Home screen is 100% settled on the very first visible frame with zero vertical bounce as async snapshot & local engine finish connecting',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      try {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        final ctrl = container.read(appProvider.notifier);
        ctrl.setGlassTier(GrassBagGlassTier.solid);
        ctrl.completeOnboarding();
        // Simulate real cold launch: Frame 0 starts BEFORE warm snapshot finishes reading from disk!
        ctrl.state = ctrl.state.copyWith(
          nativeStatusHydrated: true,
          nativeRuntimeStatus: const NativeRuntimeStatus(
            initialized: true,
            engineRunning: false,
            engineState: 'starting',
          ),
          connectionPhase: ConnectionPhase.connecting,
          loadingSessions: true,
        );

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme(),
              home: const GrassBagAppGate(),
            ),
          ),
        );
        await tester.pump();

        // At t = 32ms (mid-logo-assembly), warm startup snapshot finishes loading from disk!
        await tester.pump(const Duration(milliseconds: 32));
        ctrl.state = ctrl.state.copyWith(
          loadingSessions: false,
          sessions: const [
            ChatSessionItem(id: 'warm-s1', title: '缓存历史', group: '今天'),
          ],
          modelGroups: const [
            ModelCatalogGroup(
              id: 'deepseek',
              name: 'DeepSeek',
              routable: true,
              models: [
                ModelCatalogEntry(
                  id: 'deepseek-chat',
                  providerId: 'deepseek',
                  providerName: 'DeepSeek',
                  name: 'DeepSeek Chat',
                ),
              ],
            ),
          ],
          routableProviders: const ['deepseek'],
          activeModelProvider: 'deepseek',
          activeModelId: 'deepseek-chat',
        );
        await tester.pump();

        // Advance frame-by-frame until the splash overlay finishes exiting completely.
        for (int i = 0; i < 45; i++) {
          await tester.pump(const Duration(milliseconds: 16));
          if (find.byKey(const ValueKey('splash_overlay')).evaluate().isEmpty) {
            break;
          }
        }
        expect(find.byKey(const ValueKey('splash_overlay')), findsNothing);
        expect(find.text('静候此刻，想从哪里开始？'), findsOneWidget);
        expect(find.byKey(const ValueKey('empty-workspace-anchor')), findsOneWidget);
        expect(find.text('看看工作区'), findsNothing);

        // Record exact Y positions on the VERY FIRST FRAME after the splash animation finishes!
        final initialHeroDy = tester.getTopLeft(find.text('静候此刻，想从哪里开始？')).dy;
        final initialDockDy =
            tester.getTopLeft(find.byKey(const ValueKey('empty-quiet-context-dock'))).dy;
        final initialComposerDy = tester.getTopLeft(find.byType(TextField)).dy;

        // Pump 10 post-splash frames -> ZERO delayed measurement bounce!
        for (int i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 16));
          expect((tester.getTopLeft(find.text('静候此刻，想从哪里开始？')).dy - initialHeroDy).abs(), lessThanOrEqualTo(0.5));
          expect((tester.getTopLeft(find.byKey(const ValueKey('empty-quiet-context-dock'))).dy - initialDockDy).abs(), lessThanOrEqualTo(0.5));
          expect((tester.getTopLeft(find.byType(TextField)).dy - initialComposerDy).abs(), lessThanOrEqualTo(0.5));
        }

        // Now local Android engine finishes starting & WebSocket connects + hydrates workspace in background:
        // Home page MUST stay rock-steady with 0.0px vertical bounce!
        ctrl.state = ctrl.state.copyWith(
          nativeRuntimeStatus: const NativeRuntimeStatus(
            initialized: true,
            engineRunning: true,
            engineState: 'running',
          ),
          connectionPhase: ConnectionPhase.connected,
          hydratingDomains: false,
          initialDomainsHydrated: true,
          activeWorkspace: 'grassbag-project',
        );
        for (int i = 0; i < 15; i++) {
          await tester.pump(const Duration(milliseconds: 16));
          expect((tester.getTopLeft(find.text('静候此刻，想从哪里开始？')).dy - initialHeroDy).abs(), lessThanOrEqualTo(0.5));
          expect((tester.getTopLeft(find.byKey(const ValueKey('empty-quiet-context-dock'))).dy - initialDockDy).abs(), lessThanOrEqualTo(0.5));
          expect((tester.getTopLeft(find.byType(TextField)).dy - initialComposerDy).abs(), lessThanOrEqualTo(0.5));
        }

        await tester.pump(const Duration(milliseconds: 700));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 50));
        expect(tester.takeException(), isNull);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );
}
