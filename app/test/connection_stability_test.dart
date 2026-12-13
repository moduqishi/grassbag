import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/services/native_bridge.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/chat_empty_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/loopback_http.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues(const {});
  });

  group('Android keepalive plan & native grace preservation', () {
    test('holds WakeLock for pendingInteractions, sendStage != idle, installing toolkits, and active plugin installs',
        () {
      const pendingPlanState = GrassBagAppState(
        pendingInteractions: [
          PendingInteraction(
            id: 'int-bg-1',
            kind: 'approval',
            sessionId: 's-other',
            payload: {'command': 'rm -rf /tmp/foo'},
          ),
        ],
      );
      final pendingPlan = GrassBagController.computeAndroidKeepalivePlan(
        pendingPlanState,
        runningSessionsCount: 0,
      );
      expect(pendingPlan.shouldRun, isTrue);
      expect(pendingPlan.needsWakeLock, isTrue);
      expect(pendingPlan.title, contains('授权确认'));

      const uploadState = GrassBagAppState(
        sendStage: SendStage.uploadingAttachments,
      );
      final uploadPlan = GrassBagController.computeAndroidKeepalivePlan(
        uploadState,
        runningSessionsCount: 0,
      );
      expect(uploadPlan.shouldRun, isTrue);
      expect(uploadPlan.needsWakeLock, isTrue);
      expect(uploadPlan.title, contains('上传附件'));

      const toolkitState = GrassBagAppState(
        containerToolkits: [
          ContainerToolkitItem(
            id: 'python',
            name: 'Python 3',
            desc: 'Python toolchain',
            sizeLabel: '80 MB',
            packages: ['python3'],
            installing: true,
          ),
        ],
      );
      final toolkitPlan = GrassBagController.computeAndroidKeepalivePlan(
        toolkitState,
        runningSessionsCount: 0,
      );
      expect(toolkitPlan.shouldRun, isTrue);
      expect(toolkitPlan.needsWakeLock, isTrue);
      expect(toolkitPlan.title, contains('安装组件'));

      const pluginInstallState = GrassBagAppState(
        activeInstallRequestId: 'req-plug-1',
        activeInstallState: 'running',
      );
      final pluginPlan = GrassBagController.computeAndroidKeepalivePlan(
        pluginInstallState,
        runningSessionsCount: 0,
      );
      expect(pluginPlan.shouldRun, isTrue);
      expect(pluginPlan.needsWakeLock, isTrue);
      expect(pluginPlan.title, contains('安装组件'));

      const finishedPluginState = GrassBagAppState(
        activeInstallRequestId: 'req-plug-1',
        activeInstallState: 'succeeded',
      );
      final finishedPlan = GrassBagController.computeAndroidKeepalivePlan(
        finishedPluginState,
        runningSessionsCount: 0,
      );
      expect(finishedPlan.shouldRun, isFalse);
    });

    test('handleAppInactivating and handleAppPaused preserve native Android grace locks (releaseWakeLock is not true)',
        () async {
      final serviceStartCalls = <Map<String, dynamic>>[];
      const channel = MethodChannel('dev.grassbag/native');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'service.start') {
          final args = Map<String, dynamic>.from(call.arguments as Map? ?? const {});
          serviceStartCalls.add(args);
          return true;
        }
        return null;
      });
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
        debugDefaultTargetPlatformOverride = null;
      });

      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);
      ctrl.state = ctrl.state.copyWith(
        nativeRuntimeStatus: const NativeRuntimeStatus(
          initialized: true,
          engineRunning: true,
          engineState: 'running',
          dshVersion: '0.2.4',
        ),
      );
      await Future<void>.delayed(Duration.zero);
      serviceStartCalls.clear();

      ctrl.handleAppInactivating();
      ctrl.handleAppPaused();
      await Future<void>.delayed(Duration.zero);

      expect(serviceStartCalls.length, greaterThanOrEqualTo(2));
      for (final args in serviceStartCalls) {
        expect(
          args['releaseWakeLock'],
          isNot(isTrue),
          reason: 'backgrounding must preserve Android 120s/90s native grace wake locks',
        );
      }
    });
  });

  group('Native status generation coalescing & error clearing', () {
    test('NativeRuntimeStatus.copyWith(clearEngineError: true) clears stale error', () {
      const errStatus = NativeRuntimeStatus(
        initialized: true,
        engineRunning: false,
        engineState: 'error',
        engineError: 'proot exited 139',
      );
      final okStatus = errStatus.copyWith(
        engineRunning: true,
        engineState: 'running',
        clearEngineError: true,
      );
      expect(okStatus.engineError, isNull);
      expect(okStatus.engineRunning, isTrue);
    });

    test('refreshNativeStatus does not drop a newer connectGen when an older status request is in flight',
        () async {
      var statusCalls = 0;
      final firstCallCompleter = Completer<Map<String, dynamic>>();
      const channel = MethodChannel('dev.grassbag/native');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'runtime.status') {
          statusCalls++;
          if (statusCalls == 1) {
            return firstCallCompleter.future;
          }
          return {
            'initialized': true,
            'engineRunning': false,
            'engineState': 'stopped',
            'dshVersion': '0.2.4',
          };
        }
        return null;
      });
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
        debugDefaultTargetPlatformOverride = null;
      });

      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);
      // Let any cold-init boot probe settle before measuring our two distinct connectGens.
      await Future<void>.delayed(Duration.zero);
      statusCalls = 0;

      final f1 = ctrl.refreshNativeStatus(connectGen: 10, skipAutoConnect: true);
      final f2 = ctrl.refreshNativeStatus(connectGen: 11, skipAutoConnect: true);
      expect(statusCalls, 2, reason: 'distinct connectGen must not coalesce onto stale generation');

      firstCallCompleter.complete({
        'initialized': true,
        'engineRunning': false,
        'engineState': 'starting',
        'dshVersion': '0.2.3',
      });
      await Future.wait([f1, f2]);
      expect(ctrl.state.nativeRuntimeStatus.engineState, 'stopped');
      expect(ctrl.state.nativeRuntimeStatus.dshVersion, '0.2.4');
    });
  });

  group('Authoritative stream recovery & zombie isStreaming cleanup', () {
    test('syncStalledStream clears zombie isStreaming and finalizes dangling running tool step when session is no longer running',
        () async {
      final prevOverrides = HttpOverrides.current;
      HttpOverrides.global = LoopbackHttpOverrides();
      addTearDown(() => HttpOverrides.global = prevOverrides);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      WebSocket? activeWs;
      var sessionRunningOnServer = true;
      var returnCompletedTurn = false;
      final sessionSubscribed = Completer<void>();

      server.listen((req) async {
        if (req.uri.path == '/gbridge/v1/stream') {
          final ws = await WebSocketTransformer.upgrade(req);
          activeWs = ws;
          ws.listen((raw) {
            final msg = jsonDecode(raw as String) as Map<String, dynamic>;
            if (msg['op'] == 'hello') {
              ws.add(jsonEncode({
                'op': 'welcome',
                'v': 1,
                'bootId': 'boot-zombie',
                'latestSeq': 0,
                'resumed': false,
                'pendingInteractions': const <Object>[],
              }));
              final chs = msg['channels'];
              if (chs is List && chs.contains('session:s-zombie')) {
                if (!sessionSubscribed.isCompleted) sessionSubscribed.complete();
              }
            } else if (msg['op'] == 'sub' && msg['channel'] == 'session:s-zombie') {
              if (!sessionSubscribed.isCompleted) sessionSubscribed.complete();
            } else if (msg['op'] == 'ping') {
              ws.add(jsonEncode({'op': 'pong', 'id': msg['id']}));
            }
          });
          return;
        }
        req.response.headers.contentType = ContentType.json;
        if (req.uri.path == '/gbridge/v1/bootstrap') {
          req.response.write(jsonEncode({
            'v': 1,
            'capabilities': {
              'bridgeVersion': '0.2.0',
              'dshVersion': '0.2.4',
              'protocolVersion': 1,
              'authMode': 'none',
              'domains': {'chat': {'ok': true}, 'workspaces': {'ok': true}},
            },
            'sessionsOk': true,
            'sessions': [
              {'id': 's-zombie', 'title': 'Zombie Test', 'running': sessionRunningOnServer, 'updatedAt': 1700000000000},
            ],
            'workspacesOk': true,
            'workspaces': const <Object>[],
            'modelsOk': true,
            'models': {'catalog': {'groups': const <Object>[]}},
          }));
        } else if (req.uri.path == '/gbridge/v1/sessions') {
          req.response.write(jsonEncode({
            'sessions': [
              {'id': 's-zombie', 'title': 'Zombie Test', 'running': sessionRunningOnServer, 'updatedAt': 1700000000000},
            ],
          }));
        } else if (req.uri.path == '/gbridge/v1/sessions/s-zombie/turns') {
          // Server persisted turn as completed with EMPTY assistantText while client had streamed partial text + dangling running tool!
          req.response.write(jsonEncode({
            'turns': returnCompletedTurn
                ? [
                    {
                      'turnId': 't-1',
                      'status': 'completed',
                      'userMessage': {'id': 'u-1', 'text': 'run check'},
                      'assistantText': '',
                      'steps': [
                        {
                          'kind': 'tool',
                          'callId': 'call-1',
                          'name': 'bash',
                          'title': 'bash',
                          'status': 'running',
                        },
                      ],
                    },
                  ]
                : const <Object>[],
            'hasMore': false,
          }));
        } else {
          req.response.write(jsonEncode(const <String, Object?>{}));
        }
        await req.response.close();
      });

      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);

      // Connect local desktop-style HTTP host to our test server
      ctrl.state = ctrl.state.copyWith(
        hosts: [
          for (final h in ctrl.state.hosts)
            h.isLocal ? h.copyWith(address: 'http://127.0.0.1:${server.port}') : h,
        ],
      );
      await ctrl.switchHost('local', awaitConnect: true, announce: false);
      ctrl.selectSession('s-zombie');
      await sessionSubscribed.future.timeout(const Duration(seconds: 3));

      // Stream real WS turn.start + turn.delta + tool.start frames into TurnStreamReducer, then drop turn.completed!
      activeWs!.add(jsonEncode({
        'op': 'event',
        'seq': 1,
        'channel': 'session:s-zombie',
        'type': 'turn.start',
        'data': {
          'sessionId': 's-zombie',
          'turnId': 't-1',
          'userMessage': {'id': 'u-1', 'text': 'run check'},
        },
      }));
      activeWs!.add(jsonEncode({
        'op': 'delta',
        'seq': 2,
        'channel': 'session:s-zombie',
        'type': 'turn.delta',
        'data': {
          'sessionId': 's-zombie',
          'turnId': 't-1',
          'chunk': {'type': 'text', 'delta': 'Already streamed prose before disconnect'},
        },
      }));
      activeWs!.add(jsonEncode({
        'op': 'event',
        'seq': 3,
        'channel': 'session:s-zombie',
        'type': 'tool.start',
        'data': {
          'sessionId': 's-zombie',
          'turnId': 't-1',
          'callId': 'call-1',
          'name': 'bash',
          'title': 'bash',
        },
      }));

      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while (DateTime.now().isBefore(deadline) &&
          (!ctrl.state.isStreaming || ctrl.state.turns.isEmpty)) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      expect(ctrl.state.isStreaming, isTrue);
      expect(ctrl.state.turns.last.assistantText, 'Already streamed prose before disconnect');

      // Server finishes session without delivering `turn.completed` over WS; authoritative sync MUST recover!
      sessionRunningOnServer = false;
      returnCompletedTurn = true;
      await ctrl.syncStalledStream(showFeedback: false);

      expect(ctrl.state.isStreaming, isFalse, reason: 'authoritative sync must clear zombie isStreaming');
      expect(ctrl.state.streamStalled, isFalse);
      expect(ctrl.state.turns.length, 1);
      final turn = ctrl.state.turns.first;
      expect(turn.isStreaming, isFalse);
      expect(turn.assistantText, 'Already streamed prose before disconnect');
      final toolStep = turn.steps.whereType<ToolStep>().single;
      expect(toolStep.status, 'cancelled');
    });
  });

  group('Local Android token rotation & reconnect banner UX', () {
    test('refreshNativeStatus detects rotated local bridgeToken and forces rebind to new token',
        () async {
      final prevOverrides = HttpOverrides.current;
      HttpOverrides.global = LoopbackHttpOverrides();
      addTearDown(() => HttpOverrides.global = prevOverrides);
      final seenTokens = <String>[];
      var activeToken = 'tok-v1';
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        final auth = req.headers.value('authorization') ?? '';
        final tok = auth.startsWith('Bearer ') ? auth.substring(7) : '';
        if (tok.isNotEmpty) seenTokens.add(tok);
        if (tok != activeToken) {
          req.response.statusCode = HttpStatus.unauthorized;
          await req.response.close();
          return;
        }
        if (req.uri.path == '/gbridge/v1/stream') {
          final ws = await WebSocketTransformer.upgrade(req);
          ws.listen((raw) {
            final msg = jsonDecode(raw as String) as Map<String, dynamic>;
            if (msg['op'] == 'hello') {
              ws.add(jsonEncode({
                'op': 'welcome',
                'v': 1,
                'bootId': 'boot-$activeToken',
                'latestSeq': 0,
                'resumed': false,
                'pendingInteractions': const <Object>[],
              }));
            }
          });
          return;
        }
        req.response.headers.contentType = ContentType.json;
        if (req.uri.path == '/gbridge/v1/bootstrap') {
          req.response.write(jsonEncode({
            'v': 1,
            'capabilities': {
              'bridgeVersion': '0.2.0',
              'dshVersion': '0.2.4',
              'protocolVersion': 1,
              'authMode': 'bearer',
              'domains': {'chat': {'ok': true}, 'workspaces': {'ok': true}},
            },
            'sessionsOk': true,
            'sessions': const <Object>[],
            'workspacesOk': true,
            'workspaces': const <Object>[],
            'modelsOk': true,
            'models': {'catalog': {'groups': const <Object>[]}},
          }));
        } else {
          req.response.write(jsonEncode(const <String, Object?>{}));
        }
        await req.response.close();
      });

      const channel = MethodChannel('dev.grassbag/native');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'runtime.status') {
          return {
            'initialized': true,
            'engineRunning': true,
            'engineState': 'running',
            'udsReady': false,
            'bridgeSocketPath': '',
            'bridgeHttpUrl': 'http://127.0.0.1:${server.port}',
            'bridgeToken': activeToken,
            'dshVersion': '0.2.4',
          };
        }
        if (call.method == 'service.start') return true;
        return null;
      });
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
        debugDefaultTargetPlatformOverride = null;
      });

      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);

      // First bind with tok-v1
      await ctrl.refreshNativeStatus(forceFresh: true);
      final deadline1 = DateTime.now().add(const Duration(seconds: 3));
      while (DateTime.now().isBefore(deadline1) &&
          ctrl.state.connectionPhase != ConnectionPhase.connected) {
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }
      expect(ctrl.state.connectionPhase, ConnectionPhase.connected);
      expect(seenTokens, contains('tok-v1'));

      // Rotate local token to tok-v2 (simulating local container restart with fresh token)
      activeToken = 'tok-v2';
      await ctrl.refreshNativeStatus(forceFresh: true);
      final deadline2 = DateTime.now().add(const Duration(seconds: 3));
      while (DateTime.now().isBefore(deadline2) && !seenTokens.contains('tok-v2')) {
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }
      expect(seenTokens, contains('tok-v2'));
      expect(ctrl.state.connectionPhase, ConnectionPhase.connected);
    });

    testWidgets('Local Android empty-state banner displays host.lastError fallback and Reconnect CTA when engine is running',
        (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      try {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        final ctrl = container.read(appProvider.notifier);
        ctrl.setGlassTier(GrassBagGlassTier.solid);
        ctrl.state = ctrl.state.copyWith(
          nativeStatusHydrated: true,
          connectionPhase: ConnectionPhase.error,
          nativeRuntimeStatus: const NativeRuntimeStatus(
            initialized: true,
            engineRunning: true,
            engineState: 'running',
            engineError: null,
            hasBundledRuntimePayloads: true,
          ),
          hosts: [
            for (final h in ctrl.state.hosts)
              h.isLocal
                  ? h.copyWith(online: false, lastError: '本地桥接 Socket 连接超时')
                  : h,
          ],
        );

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme(),
              home: Scaffold(
                body: SingleChildScrollView(
                  child: ChatEmptyState(onSuggestionTap: (_) {}),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('本地桥接 Socket 连接超时'), findsOneWidget);
        expect(find.text('重试连接'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  });
}
