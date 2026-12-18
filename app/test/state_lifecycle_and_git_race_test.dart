import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';

import 'support/loopback_http.dart';

class _MockBridgeServer {
  _MockBridgeServer._(this.server, this.hostName);

  final HttpServer server;
  final String hostName;
  final List<WebSocket> sockets = <WebSocket>[];
  final List<String> recordedPaths = <String>[];

  int diffRequests = 0;
  int dirRequests = 0;
  int pluginCheckRequests = 0;

  Map<String, dynamic> gitStatusResponse = const {
    'v': 1,
    'status': {'isRepo': true, 'branch': 'main', 'ahead': 0, 'behind': 0},
  };
  int gitStatusHttpCode = 200;
  Completer<void>? gitStatusGate;
  Completer<void>? gitStatusArrived;

  Completer<void>? gitWriteGate;
  Completer<void>? gitWriteArrived;
  int gitWriteHttpCode = 200;
  Map<String, dynamic> gitWriteResponse = const {'v': 1, 'ok': true, 'sha': 'abc1234'};
  int nonGatedInFlightRequests = 0;

  int schedulesHttpCode = 200;
  List<Map<String, dynamic>> schedulesList = <Map<String, dynamic>>[];
  int scheduleHistoryHttpCode = 200;
  List<Map<String, dynamic>> scheduleHistory = <Map<String, dynamic>>[];

  List<Map<String, dynamic>> sessions = <Map<String, dynamic>>[];
  List<Map<String, dynamic>> workspaces = <Map<String, dynamic>>[];
  Map<String, List<Map<String, dynamic>>> turnsBySession = <String, List<Map<String, dynamic>>>{};
  Map<String, List<Map<String, dynamic>>> queueBySession = <String, List<Map<String, dynamic>>>{};

  int get port => server.port;
  String get baseUrl => 'http://127.0.0.1:$port';

  void sendWsFrame(Map<String, dynamic> frame) {
    final encoded = jsonEncode(frame);
    for (final ws in List<WebSocket>.of(sockets)) {
      if (ws.readyState == WebSocket.open) {
        ws.add(encoded);
      }
    }
  }

  Future<void> close() async {
    for (final ws in List<WebSocket>.of(sockets)) {
      unawaited(ws.close());
    }
    sockets.clear();
    await server.close(force: true);
  }

  static Future<_MockBridgeServer> start({
    required String hostName,
    List<Map<String, dynamic>>? sessions,
    List<Map<String, dynamic>>? workspaces,
    Map<String, List<Map<String, dynamic>>>? turnsBySession,
    Map<String, List<Map<String, dynamic>>>? queueBySession,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final mock = _MockBridgeServer._(server, hostName);
    mock.sessions = sessions ??
        [
          {
            'sessionId': 'sess-$hostName-1',
            'title': 'Session $hostName',
            'workspaceId': 'ws-$hostName-1',
            'workspaceName': 'Workspace $hostName',
            'cwd': '/repo/$hostName/ws1',
            'updatedAt': DateTime.now().millisecondsSinceEpoch,
            'running': false,
          },
        ];
    mock.workspaces = workspaces ??
        [
          {
            'workspaceId': 'ws-$hostName-1',
            'title': 'Workspace $hostName',
            'rootPath': '/repo/$hostName/ws1',
            'explicit': true,
            'sessionIds': [mock.sessions.first['sessionId']],
            'sessionCount': 1,
          },
        ];
    if (turnsBySession != null) {
      mock.turnsBySession.addAll(turnsBySession);
    }
    if (queueBySession != null) {
      mock.queueBySession.addAll(queueBySession);
    }

    server.listen((req) async {
      final path = req.uri.path;
      mock.recordedPaths.add('${req.method} $path');

      if (path == '/gbridge/v1/stream' && WebSocketTransformer.isUpgradeRequest(req)) {
        final ws = await WebSocketTransformer.upgrade(req);
        mock.sockets.add(ws);
        ws.add(jsonEncode({
          'op': 'welcome',
          'type': 'welcome',
          'v': 1,
          'bootId': 'boot-$hostName',
          'currentSeq': 1,
          'resumed': false,
          'heartbeatMs': 30000,
          'pendingInteractions': const [],
        }));
        ws.listen(
          (_) {},
          onDone: () => mock.sockets.remove(ws),
          onError: (_) => mock.sockets.remove(ws),
        );
        return;
      }

      await utf8.decoder.bind(req).join();

      Future<void> reply(int status, Map<String, dynamic> data) async {
        req.response
          ..statusCode = status
          ..headers.contentType = ContentType.json
          ..write(jsonEncode(data));
        await req.response.close();
      }

      if (path == '/gbridge/v1/capabilities' || path == '/gbridge/v1/bootstrap') {
        final caps = {
          'v': 1,
          'bridgeVersion': '0.2.12',
          'bridgeMode': 'lan',
          'dshVersion': '0.3.0',
          'bootId': 'boot-$hostName',
          'host': {
            'name': hostName,
            'platform': 'darwin',
            'arch': 'arm64',
            'isLocalAndroid': false,
          },
          'transport': {
            'wsPath': '/gbridge/v1/stream',
            'coalesceMs': 25,
            'replayCapacity': 200,
          },
          'domains': {
            'chat': {'ok': true, 'features': ['streaming', 'turns', 'queue']},
            'workspaces': {'ok': true, 'features': ['list', 'files', 'git']},
            'schedules': {'ok': true, 'features': ['list', 'history']},
            'plugins': {'ok': true, 'features': ['list', 'updates']},
          },
          'endpointsCount': 60,
        };
        if (path == '/gbridge/v1/bootstrap') {
          await reply(200, {
            'v': 1,
            'capabilities': caps,
            'sessions': mock.sessions,
            'workspaces': mock.workspaces,
            'schedules': mock.schedulesList,
          });
          return;
        }
        await reply(200, caps);
        return;
      }

      if (path == '/gbridge/v1/sessions') {
        await reply(200, {'v': 1, 'sessions': mock.sessions});
        return;
      }

      if (path == '/gbridge/v1/workspaces') {
        await reply(200, {'v': 1, 'workspaces': mock.workspaces});
        return;
      }

      if (path == '/gbridge/v1/plugins/updates' || path == '/gbridge/v1/plugins') {
        mock.pluginCheckRequests++;
        await reply(200, {'v': 1, 'plugins': const [], 'updates': const []});
        return;
      }

      if (path == '/gbridge/v1/schedules') {
        if (mock.schedulesHttpCode != 200) {
          await reply(mock.schedulesHttpCode, {
            'error': {'code': 'internal_error', 'message': 'schedules service unavailable'},
          });
          return;
        }
        await reply(200, {'v': 1, 'schedules': mock.schedulesList});
        return;
      }

      if (path.startsWith('/gbridge/v1/schedules/') && path.endsWith('/history')) {
        if (mock.scheduleHistoryHttpCode != 200) {
          await reply(mock.scheduleHistoryHttpCode, {
            'error': {'code': 'internal_error', 'message': 'history fetch failed'},
          });
          return;
        }
        await reply(200, {'v': 1, 'history': mock.scheduleHistory});
        return;
      }

      if (path.startsWith('/gbridge/v1/sessions/') && path.endsWith('/turns')) {
        final sid = Uri.decodeComponent(
          path.substring('/gbridge/v1/sessions/'.length, path.length - '/turns'.length),
        );
        await reply(200, {
          'v': 1,
          'sessionId': sid,
          'hasMore': false,
          'turns': mock.turnsBySession[sid] ?? const [],
          'queue': mock.queueBySession[sid] ?? const [],
        });
        return;
      }

      if (path.startsWith('/gbridge/v1/sessions/') && path.endsWith('/queue')) {
        final sid = Uri.decodeComponent(
          path.substring('/gbridge/v1/sessions/'.length, path.length - '/queue'.length),
        );
        if (req.method == 'PATCH') {
          await reply(200, {
            'v': 1,
            'result': {'accepted': true},
          });
          return;
        }
        await reply(200, {'v': 1, 'queue': mock.queueBySession[sid] ?? const []});
        return;
      }

      if (path.startsWith('/gbridge/v1/workspaces/') && path.endsWith('/git/status')) {
        final arrived = mock.gitStatusArrived;
        if (arrived != null && !arrived.isCompleted) {
          arrived.complete();
        }
        final gate = mock.gitStatusGate;
        if (gate != null && !gate.isCompleted) {
          await gate.future;
        }
        if (mock.gitStatusHttpCode != 200) {
          await reply(mock.gitStatusHttpCode, {
            'error': {'code': 'git_status_failed', 'message': 'git status rpc failed'},
          });
          return;
        }
        await reply(200, mock.gitStatusResponse);
        return;
      }

      if (path.startsWith('/gbridge/v1/workspaces/') &&
          (path.endsWith('/git/stage') ||
              path.endsWith('/git/unstage') ||
              path.endsWith('/git/discard') ||
              path.endsWith('/git/commit') ||
              path.endsWith('/git/push') ||
              path.endsWith('/git/checkout'))) {
        final arrived = mock.gitWriteArrived;
        if (arrived != null && !arrived.isCompleted) {
          arrived.complete();
        }
        final gate = mock.gitWriteGate;
        if (gate != null && !gate.isCompleted) {
          await gate.future;
        }
        if (mock.gitWriteHttpCode != 200) {
          await reply(mock.gitWriteHttpCode, {
            'error': {'code': 'git_op_failed', 'message': 'git write rpc failed'},
          });
          return;
        }
        await reply(200, mock.gitWriteResponse);
        return;
      }

      mock.nonGatedInFlightRequests++;
      try {
        if (path.startsWith('/gbridge/v1/workspaces/') && path.endsWith('/files/changes')) {
          mock.diffRequests++;
          await reply(200, {'v': 1, 'changes': const []});
          return;
        }

        if (path.startsWith('/gbridge/v1/workspaces/') &&
            (path.endsWith('/files') || path.endsWith('/files/tree'))) {
          mock.dirRequests++;
          await reply(200, {'v': 1, 'entries': const [], 'path': '.'});
          return;
        }

        await reply(200, {'v': 1, 'ok': true});
      } finally {
        mock.nonGatedInFlightRequests--;
      }
    });

    return mock;
  }
}

class _ManualTimer implements Timer {
  _ManualTimer(this._callback);

  final void Function() _callback;
  bool _active = true;
  int _tick = 0;

  @override
  bool get isActive => _active;

  @override
  int get tick => _tick;

  @override
  void cancel() {
    _active = false;
  }

  void fire() {
    if (!_active) return;
    _active = false;
    _tick++;
    _callback();
  }
}

Future<void> _drainEventLoop({int turns = 4}) async {
  for (var i = 0; i < turns; i++) {
    final c = Completer<void>();
    Timer.run(c.complete);
    await c.future;
  }
}

Future<void> _waitUntil(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 5),
  String? reason,
}) async {
  if (predicate()) return;
  final sw = Stopwatch()..start();
  while (sw.elapsed < timeout) {
    final c = Completer<void>();
    Timer(const Duration(milliseconds: 5), c.complete);
    await c.future;
    if (predicate()) return;
  }
  if (!predicate()) {
    fail(reason ?? 'Timed out waiting for condition after ${timeout.inMilliseconds}ms');
  }
}

Future<String> _addAndConnectHost(
  GrassBagController controller,
  _MockBridgeServer server, {
  bool connect = true,
}) async {
  final host = controller.addRemoteHost(
    server.baseUrl,
    name: server.hostName,
    autoProbe: false,
    silent: true,
  )!;
  if (connect) {
    await controller.switchHost(host.id, awaitConnect: true, announce: false);
    await _waitUntil(() => controller.state.activeHostId == host.id && controller.state.isDshConnected);
  }
  return host.id;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    GrassBagController.disableAutoAppUpdateCheck = true;
    GrassBagController.allowLoopbackRemoteForTest = true;
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagStorage.instance.resetCacheForTest();
    final prev = HttpOverrides.current;
    HttpOverrides.global = LoopbackHttpOverrides();
    addTearDown(() {
      HttpOverrides.global = prev;
      debugDefaultTargetPlatformOverride = null;
    });
  });

  tearDown(() {
    GrassBagController.allowLoopbackRemoteForTest = false;
    GrassBagController.disableAutoAppUpdateCheck = true;
    GrassBagStorage.instance.resetCacheForTest();
  });

  group('1. GrassBagController.dispose() cancels all active timers cleanly', () {
    test(
      'cancels _remotePluginUpdateTimer, _removedQueuedUndoTimer, and _backgroundStreamFlushTimer on dispose',
      () async {
        final server = await _MockBridgeServer.start(
          hostName: 'DisposeHost',
          sessions: [
            {
              'sessionId': 's-stream',
              'title': 'Streaming Session',
              'workspaceId': 'ws-1',
              'workspaceName': 'Repo',
              'cwd': '/repo/ws1',
              'updatedAt': DateTime.now().millisecondsSinceEpoch,
              'running': true,
            },
            {
              'sessionId': 's-idle',
              'title': 'Idle Session',
              'workspaceId': 'ws-1',
              'workspaceName': 'Repo',
              'cwd': '/repo/ws1',
              'updatedAt': DateTime.now().millisecondsSinceEpoch - 1000,
              'running': false,
            },
          ],
          workspaces: [
            {
              'workspaceId': 'ws-1',
              'title': 'Repo',
              'rootPath': '/repo/ws1',
              'explicit': true,
              'sessionIds': ['s-stream', 's-idle'],
              'sessionCount': 2,
            },
          ],
          turnsBySession: {
            's-stream': [
              {
                'turnId': 't-1',
                'status': 'streaming',
                'userMessage': {'id': 'u-1', 'text': 'hi'},
                'assistantText': 'start',
                'steps': const [],
              },
            ],
            's-idle': const [],
          },
          queueBySession: {
            's-idle': [
              {
                'id': 'q-server-1',
                'text': 'queued followup',
                'mode': 'queue',
                'createdAt': DateTime.now().millisecondsSinceEpoch,
              },
            ],
          },
        );
        addTearDown(server.close);

        // Enable auto check so connecting a remote host arms `_remotePluginUpdateTimer` (4s).
        GrassBagController.disableAutoAppUpdateCheck = false;

        bool isControllerDirectTimer(String stack) {
          final lines = stack.split('\n');
          return lines.length > 3 && lines[3].contains('app_state.dart');
        }

        final trackedTimers = <({Duration duration, Timer timer, String stack})>[];
        late GrassBagController controller;

        await runZoned(
          () async {
            controller = GrassBagController();
            await _drainEventLoop();
            await _addAndConnectHost(controller, server);
            await _waitUntil(() => server.sockets.isNotEmpty);

            // Switch to s-stream, then to s-idle so s-stream enters `_backgroundSessionReducers`.
            controller.selectSession('s-stream');
            await _waitUntil(() => controller.state.activeSessionId == 's-stream' && controller.state.isStreaming);

            controller.selectSession('s-idle');
            await _waitUntil(() => controller.state.activeSessionId == 's-idle');
            server.sendWsFrame({
              'op': 'event',
              'type': 'queue.updated',
              'channel': 'session:s-idle',
              'seq': 5,
              'data': {
                'queue': [
                  {
                    'id': 'q-server-1',
                    'text': 'queued followup',
                    'mode': 'queue',
                    'createdAt': DateTime.now().millisecondsSinceEpoch,
                  },
                ],
              },
            });
            await _waitUntil(
              () => controller.state.queuedMessages.any((q) => q.id == 'q-server-1'),
            );

            // Arm `_removedQueuedUndoTimer` (6s).
            final removed = await controller.removeQueuedMessage('q-server-1');
            expect(removed, isTrue);
            expect(controller.state.lastRemovedQueuedMessage?.id, 'q-server-1');

            // Arm `_backgroundStreamFlushTimer` (250ms) with a background delta frame.
            server.sendWsFrame({
              'op': 'event',
              'type': 'text.delta',
              'channel': 'session:s-stream',
              'seq': 10,
              'data': {'turnId': 't-1', 'delta': ' more'},
            });
            await _waitUntil(
              () => trackedTimers.any(
                (entry) =>
                    isControllerDirectTimer(entry.stack) &&
                    entry.duration == const Duration(milliseconds: 250) &&
                    entry.timer.isActive,
              ),
            );

            final controllerTimersBefore = trackedTimers
                .where((entry) => isControllerDirectTimer(entry.stack) && entry.timer.isActive)
                .toList();

            // Confirm all three target timers are armed inside GrassBagController before dispose.
            expect(
              controllerTimersBefore.any((entry) => entry.duration == const Duration(seconds: 4)),
              isTrue,
              reason: '_remotePluginUpdateTimer (4s) should be active before dispose',
            );
            expect(
              controllerTimersBefore.any((entry) => entry.duration == const Duration(seconds: 6)),
              isTrue,
              reason: '_removedQueuedUndoTimer (6s) should be active before dispose',
            );
            expect(
              controllerTimersBefore.any((entry) => entry.duration == const Duration(milliseconds: 250)),
              isTrue,
              reason: '_backgroundStreamFlushTimer (250ms) should be active before dispose',
            );

            controller.dispose();
          },
          zoneSpecification: ZoneSpecification(
            createTimer: (self, parent, zone, duration, f) {
              final t = parent.createTimer(zone, duration, f);
              trackedTimers.add((duration: duration, timer: t, stack: StackTrace.current.toString()));
              return t;
            },
            createPeriodicTimer: (self, parent, zone, period, f) {
              final t = parent.createPeriodicTimer(zone, period, f);
              trackedTimers.add((duration: period, timer: t, stack: StackTrace.current.toString()));
              return t;
            },
          ),
        );

        final leakedControllerTimers = trackedTimers
            .where((entry) => isControllerDirectTimer(entry.stack) && entry.timer.isActive)
            .toList();
        expect(
          leakedControllerTimers.map((e) => '${e.duration}: ${e.stack.split('\n').take(4).join(' | ')}').toList(),
          isEmpty,
          reason: 'No GrassBagController timer may remain active after dispose()',
        );
      },
    );
  });

  group('2. Background session stream coalescing eliminates per-frame bgReducer.turns flushes', () {
    test(
      'batches burst delta frames into a single 250ms flush and flushes immediately on session return',
      () async {
        final server = await _MockBridgeServer.start(
          hostName: 'BgPerfHost',
          sessions: [
            {
              'sessionId': 's-bg',
              'title': 'BG Stream',
              'workspaceId': 'ws-bg',
              'workspaceName': 'BG Repo',
              'cwd': '/repo/bg',
              'updatedAt': DateTime.now().millisecondsSinceEpoch,
              'running': true,
            },
            {
              'sessionId': 's-fg',
              'title': 'FG Idle',
              'workspaceId': 'ws-bg',
              'workspaceName': 'BG Repo',
              'cwd': '/repo/bg',
              'updatedAt': DateTime.now().millisecondsSinceEpoch - 1000,
              'running': false,
            },
          ],
          workspaces: [
            {
              'workspaceId': 'ws-bg',
              'title': 'BG Repo',
              'rootPath': '/repo/bg',
              'explicit': true,
              'sessionIds': ['s-bg', 's-fg'],
              'sessionCount': 2,
            },
          ],
          turnsBySession: {
            's-bg': [
              {
                'turnId': 't-bg-1',
                'status': 'streaming',
                'userMessage': {'id': 'u-bg-1', 'text': 'generate long reply'},
                'assistantText': '',
                'steps': const [],
              },
            ],
            's-fg': const [],
          },
        );
        addTearDown(server.close);

        bool isBgFlushTimer(Duration duration, String stack) {
          final lines = stack.split('\n');
          return duration == const Duration(milliseconds: 250) &&
              lines.length > 3 &&
              lines[3].contains('app_state.dart');
        }

        final capturedFlushTimers = <_ManualTimer>[];
        late GrassBagController controller;

        await runZoned(
          () async {
            controller = GrassBagController();
            addTearDown(controller.dispose);
            await _drainEventLoop();

            await _addAndConnectHost(controller, server);
            await _waitUntil(() => server.sockets.isNotEmpty);

            controller.selectSession('s-bg');
            await _waitUntil(() => controller.state.activeSessionId == 's-bg' && controller.state.isStreaming);

            // Move s-bg into background reducer by switching to s-fg.
            controller.selectSession('s-fg');
            await _waitUntil(() => controller.state.activeSessionId == 's-fg');

            final baselineFlushes = controller.debugBackgroundStreamFlushCountForTest;

            // Burst 200 text.delta tokens to the background session within a single event loop tick,
            // followed by an in-order sentinel frame on the active session so we know all 200 frames
            // have been delivered over loopback WebSocket without a wall-clock sleep.
            for (var i = 0; i < 200; i++) {
              server.sendWsFrame({
                'type': 'text.delta',
                'channel': 'session:s-bg',
                'seq': 100 + i,
                'data': {'turnId': 't-bg-1', 'delta': 'w$i '},
              });
            }
            server.sendWsFrame({
              'op': 'event',
              'type': 'queue.updated',
              'channel': 'session:s-fg',
              'seq': 300,
              'data': {
                'queue': [
                  {
                    'id': 'sync-burst-1',
                    'text': 'ws-order-fence-1',
                    'mode': 'queue',
                    'createdAt': DateTime.now().millisecondsSinceEpoch,
                  },
                ],
              },
            });
            await _waitUntil(
              () => controller.state.queuedMessages.any((q) => q.id == 'sync-burst-1'),
            );

            // All 200 frames have been processed, and the 250ms coalesce timer is armed but not yet fired:
            // must NOT flush per-frame!
            expect(capturedFlushTimers, hasLength(1));
            expect(capturedFlushTimers.single.isActive, isTrue);
            expect(
              controller.debugBackgroundStreamFlushCountForTest - baselineFlushes,
              0,
              reason: '200 hot delta frames must be coalesced instead of flushing bgReducer.turns per frame',
            );

            // Deterministically fire the 250ms coalesce timer: all 200 frames are flushed in ONE batch.
            capturedFlushTimers.single.fire();
            expect(controller.debugBackgroundStreamFlushCountForTest - baselineFlushes, 1);

            // Send 50 more deltas and immediately switch back before the 250ms window expires:
            // returning to s-bg must flush immediately with all 250 chunks intact.
            for (var i = 200; i < 250; i++) {
              server.sendWsFrame({
                'type': 'text.delta',
                'channel': 'session:s-bg',
                'seq': 301 + (i - 200),
                'data': {'turnId': 't-bg-1', 'delta': 'w$i '},
              });
            }
            server.sendWsFrame({
              'op': 'event',
              'type': 'queue.updated',
              'channel': 'session:s-fg',
              'seq': 360,
              'data': {
                'queue': [
                  {
                    'id': 'sync-burst-2',
                    'text': 'ws-order-fence-2',
                    'mode': 'queue',
                    'createdAt': DateTime.now().millisecondsSinceEpoch,
                  },
                ],
              },
            });
            await _waitUntil(
              () => controller.state.queuedMessages.any((q) => q.id == 'sync-burst-2'),
            );
            expect(capturedFlushTimers, hasLength(2));
            expect(capturedFlushTimers.last.isActive, isTrue);

            controller.selectSession('s-bg');

            final restoredText = controller.state.turns.last.assistantText;
            expect(restoredText, startsWith('w0 w1 '));
            expect(restoredText, endsWith('w248 w249 '));
          },
          zoneSpecification: ZoneSpecification(
            createTimer: (self, parent, zone, duration, f) {
              if (isBgFlushTimer(duration, StackTrace.current.toString())) {
                final manual = _ManualTimer(f);
                capturedFlushTimers.add(manual);
                return manual;
              }
              return parent.createTimer(zone, duration, f);
            },
          ),
        );
      },
    );

    test(
      'flushes background reducer immediately on structural tool.call and terminal turn.completed events',
      () async {
        final server = await _MockBridgeServer.start(
          hostName: 'BgTerminalHost',
          sessions: [
            {
              'sessionId': 's-bg2',
              'title': 'BG Terminal',
              'workspaceId': 'ws-bg2',
              'workspaceName': 'BG2',
              'cwd': '/repo/bg2',
              'updatedAt': DateTime.now().millisecondsSinceEpoch,
              'running': true,
            },
            {
              'sessionId': 's-fg2',
              'title': 'FG2',
              'workspaceId': 'ws-bg2',
              'workspaceName': 'BG2',
              'cwd': '/repo/bg2',
              'updatedAt': DateTime.now().millisecondsSinceEpoch - 1000,
              'running': false,
            },
          ],
          workspaces: [
            {
              'workspaceId': 'ws-bg2',
              'title': 'BG2',
              'rootPath': '/repo/bg2',
              'explicit': true,
              'sessionIds': ['s-bg2', 's-fg2'],
              'sessionCount': 2,
            },
          ],
          turnsBySession: {
            's-bg2': [
              {
                'turnId': 't-term-1',
                'status': 'streaming',
                'userMessage': {'id': 'u-term-1', 'text': 'run tool'},
                'assistantText': '',
                'steps': const [],
              },
            ],
            's-fg2': const [],
          },
        );
        addTearDown(server.close);

        bool isBgFlushTimer(Duration duration, String stack) {
          final lines = stack.split('\n');
          return duration == const Duration(milliseconds: 250) &&
              lines.length > 3 &&
              lines[3].contains('app_state.dart');
        }

        await runZoned(
          () async {
            final controller = GrassBagController();
            addTearDown(controller.dispose);
            await _drainEventLoop();

            await _addAndConnectHost(controller, server);
            await _waitUntil(() => server.sockets.isNotEmpty);

            controller.selectSession('s-bg2');
            await _waitUntil(() => controller.state.activeSessionId == 's-bg2' && controller.state.isStreaming);
            controller.selectSession('s-fg2');
            await _waitUntil(() => controller.state.activeSessionId == 's-fg2');

            final baseFlushes = controller.debugBackgroundStreamFlushCountForTest;

            // Send 30 deltas followed immediately by a structural `tool.call` frame.
            // Because the 250ms coalesce timer is held as a manual timer and never fired,
            // any flush proves immediate structural flushing without a fragile 200ms wall-clock race.
            for (var i = 0; i < 30; i++) {
              server.sendWsFrame({
                'type': 'text.delta',
                'channel': 'session:s-bg2',
                'seq': 10 + i,
                'data': {'turnId': 't-term-1', 'delta': 'a'},
              });
            }
            server.sendWsFrame({
              'type': 'tool.call',
              'channel': 'session:s-bg2',
              'seq': 50,
              'data': {'turnId': 't-term-1', 'callId': 'c-1', 'name': 'shell', 'summary': 'ls'},
            });

            await _waitUntil(
              () => controller.debugBackgroundStreamFlushCountForTest - baseFlushes == 1,
            );
            expect(controller.debugBackgroundStreamFlushCountForTest - baseFlushes, 1);

            // Send 30 more deltas followed immediately by `turn.completed`.
            for (var i = 0; i < 30; i++) {
              server.sendWsFrame({
                'type': 'text.delta',
                'channel': 'session:s-bg2',
                'seq': 60 + i,
                'data': {'turnId': 't-term-1', 'delta': 'b'},
              });
            }
            server.sendWsFrame({
              'type': 'turn.completed',
              'channel': 'session:s-bg2',
              'seq': 100,
              'data': {'turnId': 't-term-1'},
            });

            await _waitUntil(
              () => controller.debugBackgroundStreamFlushCountForTest - baseFlushes == 2,
            );
            expect(controller.debugBackgroundStreamFlushCountForTest - baseFlushes, 2);
          },
          zoneSpecification: ZoneSpecification(
            createTimer: (self, parent, zone, duration, f) {
              if (isBgFlushTimer(duration, StackTrace.current.toString())) {
                return _ManualTimer(f);
              }
              return parent.createTimer(zone, duration, f);
            },
          ),
        );
      },
    );
  });

  group('3. Workspace Git cross-host/workspace scope guard & getWorkspaceGitStatus error reporting', () {
    test(
      'all 6 Git write ops suppress stale refreshes and toasts after switching host (both success and failure)',
      () async {
        final hostA = await _MockBridgeServer.start(hostName: 'GitHostA');
        final hostB = await _MockBridgeServer.start(hostName: 'GitHostB');
        addTearDown(hostA.close);
        addTearDown(hostB.close);

        final controller = GrassBagController();
        addTearDown(controller.dispose);
        await _drainEventLoop();

        final hostAId = await _addAndConnectHost(controller, hostA);
        final hostBId = await _addAndConnectHost(controller, hostB, connect: false);

        final operations = <({String name, Future<bool> Function() invoke})>[
          (name: 'stageWorkspaceGit', invoke: () => controller.stageWorkspaceGit(all: true)),
          (name: 'unstageWorkspaceGit', invoke: () => controller.unstageWorkspaceGit(all: true)),
          (name: 'discardWorkspaceGit', invoke: () => controller.discardWorkspaceGit(const ['a.dart'])),
          (name: 'commitWorkspaceGit', invoke: () => controller.commitWorkspaceGit('feat: test')),
          (name: 'pushWorkspaceGit', invoke: () => controller.pushWorkspaceGit()),
          (name: 'checkoutWorkspaceGit', invoke: () => controller.checkoutWorkspaceGit('dev')),
        ];

        for (final httpCode in const [200, 500]) {
          for (final op in operations) {
            await controller.switchHost(hostAId, awaitConnect: true, announce: false);
            await _waitUntil(
              () => controller.state.activeHostId == hostAId && controller.state.isDshConnected,
            );
            controller.selectSession('sess-GitHostA-1');
            await _waitUntil(() => controller.state.activeSessionId == 'sess-GitHostA-1');

            final gate = Completer<void>();
            final arrived = Completer<void>();
            hostA.gitWriteGate = gate;
            hostA.gitWriteArrived = arrived;
            hostA.gitWriteHttpCode = httpCode;

            final pending = op.invoke();
            // Deterministically wait until the HTTP request reaches Host A before switching.
            await arrived.future.timeout(const Duration(seconds: 5));

            await controller.switchHost(hostBId, awaitConnect: true, announce: false);
            await _waitUntil(
              () => controller.state.activeHostId == hostBId && controller.state.isDshConnected,
            );
            controller.dismissToast();
            final errorsBefore = controller.state.recentErrors.length;
            final hostBDiffsBefore = hostB.diffRequests;
            final hostBDirsBefore = hostB.dirRequests;

            // Release the stale Host A response.
            gate.complete();
            final result = await pending;
            await _drainEventLoop();

            expect(
              result,
              isFalse,
              reason: '${op.name} (HTTP $httpCode) must return false after host switch',
            );
            expect(
              hostB.diffRequests,
              hostBDiffsBefore,
              reason: '${op.name} must not refresh diffs on Host B after host switch',
            );
            expect(
              hostB.dirRequests,
              hostBDirsBefore,
              reason: '${op.name} must not refresh directory on Host B after host switch',
            );
            expect(
              controller.state.toast,
              isNull,
              reason: '${op.name} (HTTP $httpCode) must not pop stale toast on Host B',
            );
            expect(
              controller.state.recentErrors.length,
              errorsBefore,
              reason: '${op.name} (HTTP $httpCode) must not record stale error on Host B',
            );
          }
        }
      },
    );

    test(
      'Git write op suppresses stale refresh and toast after switching workspace on the same host',
      () async {
        final host = await _MockBridgeServer.start(
          hostName: 'DualWsHost',
          sessions: [
            {
              'sessionId': 's-ws1',
              'title': 'WS1 Session',
              'workspaceId': 'ws-1',
              'workspaceName': 'WS1',
              'cwd': '/repo/ws1',
              'updatedAt': DateTime.now().millisecondsSinceEpoch,
              'running': false,
            },
            {
              'sessionId': 's-ws2',
              'title': 'WS2 Session',
              'workspaceId': 'ws-2',
              'workspaceName': 'WS2',
              'cwd': '/repo/ws2',
              'updatedAt': DateTime.now().millisecondsSinceEpoch - 1000,
              'running': false,
            },
          ],
          workspaces: [
            {
              'workspaceId': 'ws-1',
              'title': 'WS1',
              'rootPath': '/repo/ws1',
              'explicit': true,
              'sessionIds': ['s-ws1'],
              'sessionCount': 1,
            },
            {
              'workspaceId': 'ws-2',
              'title': 'WS2',
              'rootPath': '/repo/ws2',
              'explicit': true,
              'sessionIds': ['s-ws2'],
              'sessionCount': 1,
            },
          ],
        );
        addTearDown(host.close);

        final controller = GrassBagController();
        addTearDown(controller.dispose);
        await _drainEventLoop();

        await _addAndConnectHost(controller, host);
        controller.selectSession('s-ws1');
        await _waitUntil(() => controller.state.activeSessionId == 's-ws1');

        final gate = Completer<void>();
        final arrived = Completer<void>();
        host.gitWriteGate = gate;
        host.gitWriteArrived = arrived;
        host.gitWriteHttpCode = 200;

        final pending = controller.checkoutWorkspaceGit('feature/x');
        await arrived.future.timeout(const Duration(seconds: 5));

        // Switch to a different workspace/session on the same host while checkout is in flight.
        controller.selectSession('s-ws2');
        await _waitUntil(
          () =>
              controller.state.activeSessionId == 's-ws2' &&
              !controller.state.loadingSession &&
              host.recordedPaths.any((p) => p.contains('/sessions/s-ws2/turns')) &&
              host.nonGatedInFlightRequests == 0,
        );
        await _drainEventLoop();
        controller.dismissToast();
        final diffsBefore = host.diffRequests;
        final dirsBefore = host.dirRequests;

        gate.complete();
        final ok = await pending;
        await _drainEventLoop();

        expect(ok, isFalse);
        expect(host.diffRequests, diffsBefore);
        expect(host.dirRequests, dirsBefore);
        expect(controller.state.toast, isNull);
      },
    );

    test(
      'getWorkspaceGitStatus distinguishes confirmed non-repo from RPC errors and stale host switches',
      () async {
        final hostA = await _MockBridgeServer.start(hostName: 'GitStatusA');
        final hostB = await _MockBridgeServer.start(hostName: 'GitStatusB');
        addTearDown(hostA.close);
        addTearDown(hostB.close);

        final controller = GrassBagController();
        addTearDown(controller.dispose);
        await _drainEventLoop();

        await _addAndConnectHost(controller, hostA);
        final hostBId = await _addAndConnectHost(controller, hostB, connect: false);
        controller.selectSession('sess-GitStatusA-1');
        await _waitUntil(() => controller.state.activeSessionId == 'sess-GitStatusA-1');

        // 1. Confirmed Git repo
        hostA.gitStatusHttpCode = 200;
        hostA.gitStatusResponse = const {
          'v': 1,
          'status': {'isRepo': true, 'branch': 'main'},
        };
        final repoStatus = await controller.getWorkspaceGitStatus();
        expect(repoStatus['isRepo'], isTrue);
        expect(repoStatus['branch'], 'main');
        expect(repoStatus['error'], isNull);

        // 2. Confirmed non-Git workspace
        hostA.gitStatusResponse = const {
          'v': 1,
          'status': {'isRepo': false},
        };
        final nonRepoStatus = await controller.getWorkspaceGitStatus();
        expect(nonRepoStatus['isRepo'], isFalse);
        expect(nonRepoStatus['error'], isNull);

        // 3. RPC / network error must NOT disguise itself as confirmed {'isRepo': false}
        hostA.gitStatusHttpCode = 500;
        final errorStatus = await controller.getWorkspaceGitStatus();
        expect(errorStatus['error'], isA<String>());
        expect((errorStatus['error'] as String).trim(), isNotEmpty);
        expect(errorStatus['isRepo'], isNull);

        // 4. Stale response after host switch
        hostA.gitStatusHttpCode = 200;
        final gate = Completer<void>();
        final arrived = Completer<void>();
        hostA.gitStatusGate = gate;
        hostA.gitStatusArrived = arrived;
        final pendingStatus = controller.getWorkspaceGitStatus();
        await arrived.future.timeout(const Duration(seconds: 5));
        await controller.switchHost(hostBId, awaitConnect: true, announce: false);
        gate.complete();
        final staleStatus = await pendingStatus;
        expect(staleStatus['stale'], isTrue);
        expect(staleStatus['isRepo'], isNull);
      },
    );
  });

  group('4. Schedule refresh & history surface errors honestly instead of swallowing them', () {
    test(
      'refreshSchedules reports error when listSchedules fails and shows success toast only when it succeeds',
      () async {
        final server = await _MockBridgeServer.start(hostName: 'ScheduleHost');
        addTearDown(server.close);

        final controller = GrassBagController();
        addTearDown(controller.dispose);
        await _drainEventLoop();

        await _addAndConnectHost(controller, server);

        // Failure case: must NOT lie with "已刷新定时任务"
        server.schedulesHttpCode = 500;
        controller.dismissToast();
        await controller.refreshSchedules();

        expect(controller.state.toast, isNotNull);
        expect(controller.state.toast!.tone, ToastTone.error);
        expect(controller.state.toast!.text, isNot(contains('已刷新定时任务')));
        expect(controller.state.recentErrors, isNotEmpty);
        expect(controller.state.recentErrors.first.summary, '刷新定时任务失败');

        // Success case: updates schedules and shows accurate success toast
        controller.dismissToast();
        server.schedulesHttpCode = 200;
        server.schedulesList = [
          {
            'id': 'sch-1',
            'name': 'Daily Digest',
            'cronExpr': '0 9 * * *',
            'prompt': 'summarize',
            'enabled': true,
          },
          {
            'id': 'sch-2',
            'name': 'Weekly Audit',
            'cronExpr': '0 10 * * 1',
            'prompt': 'audit',
            'enabled': true,
          },
        ];
        await controller.refreshSchedules();

        expect(controller.state.schedules, hasLength(2));
        expect(controller.state.toast?.text, '已刷新定时任务（2 个）');
        expect(controller.state.toast?.tone, ToastTone.info);
      },
    );

    test(
      'loadScheduleHistory gives lightweight warning toast on failure unless silent',
      () async {
        final server = await _MockBridgeServer.start(hostName: 'ScheduleHistHost');
        server.schedulesList = [
          {
            'id': 'sch-hist-1',
            'name': 'Hourly Ping',
            'cronExpr': '0 * * * *',
            'prompt': 'ping',
            'enabled': true,
          },
        ];
        addTearDown(server.close);

        final controller = GrassBagController();
        addTearDown(controller.dispose);
        await _drainEventLoop();

        await _addAndConnectHost(controller, server);
        await controller.refreshSchedules(silent: true);

        // Non-silent failure surfaces a warning toast
        server.scheduleHistoryHttpCode = 500;
        controller.dismissToast();
        final okFail = await controller.loadScheduleHistory('sch-hist-1');
        expect(okFail, isFalse);
        expect(controller.state.toast, isNotNull);
        expect(controller.state.toast!.tone, ToastTone.warn);
        expect(controller.state.toast!.text, contains('加载定时任务执行记录失败'));

        // Silent failure does not clobber existing UI with a toast
        controller.dismissToast();
        final okSilentFail = await controller.loadScheduleHistory('sch-hist-1', silent: true);
        expect(okSilentFail, isFalse);
        expect(controller.state.toast, isNull);

        // Recovery succeeds and populates history
        server.scheduleHistoryHttpCode = 200;
        server.scheduleHistory = [
          {
            'deliveredAt': '2026-12-18T09:00:00Z',
            'outcome': 'ok',
            'targetSessionId': 'sess-hist-target',
          },
        ];
        final okSuccess = await controller.loadScheduleHistory('sch-hist-1');
        expect(okSuccess, isTrue);
        expect(
          controller.state.schedules.firstWhere((s) => s.id == 'sch-hist-1').history,
          hasLength(1),
        );
      },
    );
  });
}
