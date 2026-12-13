import 'dart:convert';
import 'dart:io';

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
  testWidgets('GrassBagAnimatedLogo assembles cleanly through full timeline without errors',
      (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme(),
        home: const Scaffold(
          body: Center(
            child: GrassBagAnimatedLogo(
              size: 120,
              duration: Duration(milliseconds: 800),
            ),
          ),
        ),
      ),
    );
    for (int i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 120));
    }
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Luxury 3-step OnboardingPage flows smoothly across all 3 pages and completes',
      (tester) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    container.read(appProvider.notifier).setGlassTier(GrassBagGlassTier.solid);

    var finished = false;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme(),
          home: OnboardingPage(
            isFirstLaunch: true,
            onFinished: () => finished = true,
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('欢迎使用 GrassBag'), findsOneWidget);
    expect(find.text('开始配置'), findsOneWidget);

    // Step 1 -> Step 2 (Mode selection)
    await tester.tap(find.text('开始配置'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('选择你的运行方式'), findsOneWidget);
    expect(find.text('连接远程电脑'), findsOneWidget);

    // Toggle Remote mode and confirm unified "连接电脑" pairing card is visible
    await tester.tap(find.text('连接远程电脑'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byKey(const ValueKey('pair-link-input')), findsOneWidget);
    expect(find.byKey(const ValueKey('pair-prepare-guide-btn')), findsOneWidget);

    // Step 2 -> Step 3 (When host is not connected yet, shows honest "先连接主机" + "先进入首页" instead of bouncing model buttons!)
    await tester.tap(find.textContaining('下一步'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('先连接主机'), findsOneWidget);
    expect(find.text('先进入首页'), findsOneWidget);
    expect(find.text('登录 DeepSeek'), findsNothing);

    // Finish onboarding cleanly via "先进入首页"
    await tester.tap(find.text('先进入首页'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(finished, isTrue);
    expect(container.read(appProvider).onboardingCompleted, isTrue);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.takeException(), isNull);
  });

  testWidgets('GrassBagAppGate plays kinetic logo splash on both first launch and returning launch without flashes',
      (tester) async {
    // 1) First-launch state -> plays kinetic opening logo beat (860ms), then cross-dissolves into OnboardingPage
    final firstContainer = ProviderContainer();
    addTearDown(firstContainer.dispose);
    firstContainer.read(appProvider.notifier).setGlassTier(GrassBagGlassTier.solid);
    firstContainer.read(appProvider.notifier).state =
        firstContainer.read(appProvider).copyWith(onboardingCompleted: false);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: firstContainer,
        child: MaterialApp(
          theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme(),
          home: const GrassBagAppGate(),
        ),
      ),
    );
    // Advance past post-frame start + 860ms logo assembly + 160ms hold + 260ms dissolve
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 920));
    await tester.pump(const Duration(milliseconds: 220));
    await tester.pump(const Duration(milliseconds: 320));
    await tester.pump(const Duration(milliseconds: 80));
    expect(find.byType(OnboardingPage), findsOneWidget);
    expect(find.text('欢迎使用 GrassBag'), findsOneWidget);

    // Skip completes onboarding and reveals GrassBagShell
    await tester.tap(find.text('跳过'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(firstContainer.read(appProvider).onboardingCompleted, isTrue);
    expect(find.byType(GrassBagShell), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 100));

    // 2) Returning-launch state -> plays kinetic splash overlay (NOT OnboardingPage), holds while
    //    boot/hydration is in flight so zero error banners flash, then dissolves cleanly into GrassBagShell
    final returnContainer = ProviderContainer();
    addTearDown(returnContainer.dispose);
    returnContainer.read(appProvider.notifier).setGlassTier(GrassBagGlassTier.solid);
    returnContainer.read(appProvider.notifier).completeOnboarding();
    returnContainer.read(appProvider.notifier).state = returnContainer.read(appProvider).copyWith(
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
        container: returnContainer,
        child: MaterialApp(
          theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark).toMaterialTheme(),
          home: const GrassBagAppGate(),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 420));
    expect(find.byType(OnboardingPage), findsNothing);
    expect(find.byType(GrassBagAnimatedLogo), findsOneWidget);
    // GrassBagShell stays deferred while kinetic logo assembles at 120fps
    expect(find.byType(GrassBagShell), findsNothing);

    // Once logo finishes assembling, GrassBagShell mounts invisibly underneath while splash
    // stays up until startup hydration settles (preventing raw half-booted error flashes!).
    await tester.pump(const Duration(milliseconds: 540));
    expect(find.byType(GrassBagShell), findsOneWidget);
    expect(find.byType(GrassBagAnimatedLogo), findsOneWidget);

    // Mark local engine & startup hydration settled -> splash dissolves cleanly into live Home!
    returnContainer.read(appProvider.notifier).state = returnContainer.read(appProvider).copyWith(
      nativeStatusHydrated: true,
      nativeRuntimeStatus: const NativeRuntimeStatus(
        initialized: true,
        engineRunning: true,
        engineState: 'running',
      ),
      connectionPhase: ConnectionPhase.connected,
      loadingSessions: false,
      hydratingDomains: false,
      initialDomainsHydrated: true,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 180));
    await tester.pump(const Duration(milliseconds: 340));
    await tester.pump(const Duration(milliseconds: 60));
    expect(find.byType(GrassBagAnimatedLogo), findsNothing);
    expect(find.byType(GrassBagShell), findsOneWidget);

    // Flush post-frame lazy drawer pre-warm timer cleanly before tearing down
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.takeException(), isNull);
  });

  test('Remote connect preserves minted cookie for single-use token and never marks 401 :3081 as bridged',
      () async {
    final prevHttpOverrides = HttpOverrides.current;
    HttpOverrides.global = LoopbackHttpOverrides();
    addTearDown(() => HttpOverrides.global = prevHttpOverrides);

    var tokenRedeemCount = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    server.listen((req) async {
      final path = req.uri.path;
      // Single-use launch token -> 30-day session cookie (burns on first exchange!)
      if (path == '/' && req.uri.queryParameters['token'] == 'one-time-tok-2026') {
        tokenRedeemCount++;
        if (tokenRedeemCount == 1) {
          req.response.statusCode = 303;
          req.response.headers.set('location', './');
          req.response.headers.add(
            'set-cookie',
            'dsh-auth-once=v1.freshcookie; Path=/; HttpOnly',
          );
        } else {
          req.response.statusCode = 401;
          req.response.write('token already consumed');
        }
        await req.response.close();
        return;
      }
      if (path.startsWith('/gbridge/v1')) {
        req.response.statusCode = 404;
        await req.response.close();
        return;
      }
      final cookie = req.headers.value(HttpHeaders.cookieHeader) ?? '';
      if (!cookie.contains('dsh-auth-once=v1.freshcookie')) {
        req.response.statusCode = 401;
        req.response.write('auth required');
        await req.response.close();
        return;
      }
      if (path == '/api/remote.mux' && WebSocketTransformer.isUpgradeRequest(req)) {
        final ws = await WebSocketTransformer.upgrade(req);
        ws.listen((_) {});
        return;
      }
      if (path == '/api/session/list') {
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({'result': {'sessions': const []}}));
        await req.response.close();
        return;
      }
      if (path == '/api/workspace/list') {
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({'result': {'workspaces': const []}}));
        await req.response.close();
        return;
      }
      req.response.statusCode = 200;
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({'result': const <String, dynamic>{}}));
      await req.response.close();
    });

    final container = ProviderContainer();
    addTearDown(container.dispose);
    final ctrl = container.read(appProvider.notifier);

    // 1) Production guard rejects loopback 127.0.0.1 as selfDevice before test override is enabled
    final loopbackDiag =
        await ctrl.diagnoseRemoteHost('http://127.0.0.1:${server.port}/?token=one-time-tok-2026');
    expect(loopbackDiag.kind, RemoteDiagnosisKind.selfDevice);
    expect(tokenRedeemCount, 0);

    // 2) Enable test loopback hook and genuinely exercise single-use token -> cookie exchange!
    GrassBagController.allowLoopbackRemoteForTest = true;
    addTearDown(() => GrassBagController.allowLoopbackRemoteForTest = false);

    final outcome = await ctrl.connectRemoteInput(
      'http://127.0.0.1:${server.port}/?token=one-time-tok-2026',
      name: 'Loopback Vanilla Host',
    );
    expect(tokenRedeemCount, 1, reason: 'Single-use launch token must only be exchanged once');
    expect(outcome.connected, isTrue);
    expect(outcome.diagnosis.kind, RemoteDiagnosisKind.readyDirect);
    expect(outcome.diagnosis.capturedCookie, contains('dsh-auth-once=v1.freshcookie'));
    expect(outcome.host, isNotNull);
    expect(outcome.host!.hasSavedCookie, isTrue);

    // 3) Spin up a mock Desktop LAN Bridge returning HTTP 401 on /gbridge/v1/capabilities
    //    and verify diagnoseRemoteHost / connectRemoteInput NEVER marks 401 as bridged or online!
    final bridge401Server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => bridge401Server.close(force: true));
    bridge401Server.listen((req) async {
      if (req.uri.path == '/plugins/events') {
        req.response.statusCode = 200;
        req.response.headers.set('content-type', 'text/event-stream; charset=utf-8');
        req.response.write(
          'data: ${jsonEncode({"graph": {"release": {"version": "0.2.2-rc.5"}}, "surface": "desktop", "hasGbridge": true, "requiresAuth": true})}\n\n',
        );
        await req.response.close();
        return;
      }
      req.response.statusCode = 401;
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({
        'error': {'code': 'gbridge/unauthorized', 'message': 'invalid token'},
      }));
      await req.response.close();
    });

    final diag401 = await ctrl.diagnoseRemoteHost(
      'http://127.0.0.1:${bridge401Server.port}/?token=wrong-token',
    );
    expect(diag401.kind, RemoteDiagnosisKind.needsAuth);
    final outcome401 = await ctrl.connectRemoteInput(
      'http://127.0.0.1:${bridge401Server.port}/?token=wrong-token',
      saveIfNeedsAuth: true,
    );
    expect(outcome401.connected, isFalse);
    expect(outcome401.host, isNotNull);
    expect(outcome401.host!.bridged, isFalse);
    expect(outcome401.host!.online, isFalse);

    // 4) awaitConnect: false still starts a background probe. Use two
    // independently owned ports to simulate a changed DHCP origin.
    Future<String> fixtureOrigin() async {
      final host = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => host.close(force: true));
      host.listen((req) async {
        req.response.statusCode = HttpStatus.serviceUnavailable;
        await req.response.close();
      });
      return 'http://127.0.0.1:${host.port}';
    }
    final oldOrigin = await fixtureOrigin();
    final newOrigin = await fixtureOrigin();
    expect(oldOrigin, isNot(newOrigin));
    final added = ctrl.addRemoteHost(
      oldOrigin,
      name: 'Office Mac',
      cookie: 'stale-old-cookie',
      autoProbe: false,
      silent: true,
    );
    expect(added, isNotNull);
    expect(added!.hasSavedCookie, isTrue);

    await ctrl.updateHostToken(
      added.id,
      'dsh web: $newOrigin/?token=fresh_dhcp_tok',
      awaitConnect: false,
    );
    final updated = container.read(appProvider).hosts.firstWhere((h) => h.id == added.id);
    expect(updated.address, newOrigin);
    expect(updated.token, 'fresh_dhcp_tok');
    expect(updated.hasSavedCookie, isFalse);

    // 5) Verify ManagedHost.isDesktopLanBridge detection
    final bridgeHost = ManagedHost(
      id: 'rem-bridge',
      isLocal: false,
      name: 'Desktop Bridge',
      address: 'http://192.168.1.20:3081',
      latency: '--',
      online: false,
      bridged: false,
    );
    expect(bridgeHost.isDesktopLanBridge, isTrue);
    expect(updated.isDesktopLanBridge, isFalse);
  });

  test('Cold-start fast path: getSecretsBatch & startup UI snapshot hydrate cached sessions immediately',
      () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
    final prevWebSecret = GrassBagNativeBridge.useWebSecretFallbackForTest;
    GrassBagNativeBridge.useWebSecretFallbackForTest = true;
    addTearDown(() {
      GrassBagNativeBridge.useWebSecretFallbackForTest = prevWebSecret;
      GrassBagStorage.instance.resetCacheForTest();
    });

    await GrassBagNativeBridge.instance.putSecret('host_token_h1', 'tok_alpha');
    await GrassBagNativeBridge.instance.putSecret('host_cookie_h1', 'ck_alpha');
    await GrassBagNativeBridge.instance.putSecret('host_token_h2', 'tok_beta');

    final batch = await GrassBagNativeBridge.instance.getSecretsBatch([
      'host_token_h1',
      'host_cookie_h1',
      'host_token_h2',
      'host_cookie_missing',
    ]);
    expect(batch['host_token_h1'], 'tok_alpha');
    expect(batch['host_cookie_h1'], 'ck_alpha');
    expect(batch['host_token_h2'], 'tok_beta');
    expect(batch['host_cookie_missing'], isNull);

    await GrassBagStorage.instance.saveStartupSnapshot({
      'local': {
        'origin': '',
        'activeWorkspace': 'ws-main',
        'sessions': [
          {
            'id': 'sess-warm-1',
            'title': '上次分析启动速度',
            'workspaceId': 'ws-main',
            'workspaceName': 'workspace',
            'cwd': '/root/workspace',
            'updatedAt': DateTime.now().millisecondsSinceEpoch,
          },
        ],
        'workspaces': [
          {
            'id': 'ws-main',
            'name': 'workspace',
            'path': '/root/workspace',
            'sessionCount': 1,
          },
        ],
      },
    });

    final container = ProviderContainer();
    addTearDown(container.dispose);
    // Instantiate appProvider so GrassBagController kicks off cold-start hydration
    container.read(appProvider);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    final hydrated = container.read(appProvider);
    expect(hydrated.sessions.any((s) => s.id == 'sess-warm-1'), isTrue);
    expect(hydrated.workspaces.any((w) => w.id == 'ws-main'), isTrue);
    expect(hydrated.activeWorkspace, 'ws-main');
  });
}
