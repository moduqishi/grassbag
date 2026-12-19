import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/ui_adapter/mini_app_capabilities.dart';
import 'package:grassbag/ui_adapter/mini_app_permissions.dart';
import 'package:grassbag/ui_adapter/scripting_runtime.dart';
import 'package:grassbag/ui_adapter/ui_protocol.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeGbridgeStreamClient implements GbridgeStreamClient {
  final StreamController<StreamFrame> _controller =
      StreamController<StreamFrame>.broadcast();

  final List<String> subscribeLog = <String>[];
  final List<String> unsubscribeLog = <String>[];

  bool get hasListener => _controller.hasListener;

  void emit(StreamFrame frame) {
    if (!_controller.isClosed) {
      _controller.add(frame);
    }
  }

  Future<void> close() => _controller.close();

  @override
  Stream<StreamFrame> get frames => _controller.stream;

  @override
  void subscribe(String channel, {bool force = false}) {
    subscribeLog.add(channel);
  }

  @override
  void unsubscribe(String channel) {
    unsubscribeLog.add(channel);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeGbridgeClient implements GbridgeClient {
  _FakeGbridgeClient({
    this.onCreateSession,
    this.onGetSessionTurns,
  });

  final _FakeGbridgeStreamClient fakeStream = _FakeGbridgeStreamClient();
  final Future<SessionSummary> Function(String? title)? onCreateSession;
  final Future<TurnsPage> Function(String sessionId)? onGetSessionTurns;

  int sessionSeq = 0;
  final List<String> createdSessionIds = <String>[];
  final List<String> sentSessionIds = <String>[];
  final List<String> deletedSessionIds = <String>[];
  int getSessionTurnsCalls = 0;

  @override
  GbridgeStreamClient get stream => fakeStream;

  @override
  Future<SessionSummary> createSession({
    String? title,
    String? workspaceId,
    String? cwd,
    String? presetId,
    String? provider,
    String? model,
    String? reasoningEffort,
    String? permission,
    TemporaryModelChoice? temporaryModel,
    bool ephemeral = false,
  }) async {
    if (onCreateSession != null) {
      final summary = await onCreateSession!(title);
      createdSessionIds.add(summary.id);
      return summary;
    }
    final id = 'ephem-${++sessionSeq}';
    createdSessionIds.add(id);
    return SessionSummary(
      id: id,
      title: title ?? 'MiniApp AI',
      ephemeral: ephemeral,
    );
  }

  @override
  Future<Map<String, dynamic>> sendMessage(
    String sessionId, {
    required String text,
    String mode = 'auto',
    List<Map<String, dynamic>>? attachments,
    List<Map<String, dynamic>>? references,
    String? clientRequestId,
    bool? clearQueue,
    bool ephemeral = false,
    String? ephemeralLease,
  }) async {
    sentSessionIds.add(sessionId);
    return const <String, dynamic>{'ok': true};
  }

  @override
  Future<TurnsPage> getSessionTurns(
    String sessionId, {
    int limit = 40,
    String? before,
    bool withProjections = true,
    Set<String> checkRequestIds = const {},
  }) async {
    getSessionTurnsCalls++;
    if (onGetSessionTurns != null) {
      return onGetSessionTurns!(sessionId);
    }
    return TurnsPage(sessionId: sessionId, turns: const [], hasMore: false);
  }

  @override
  Future<Map<String, dynamic>> deleteSession(
    String sessionId, {
    bool ephemeral = false,
    String? ephemeralLease,
  }) async {
    deletedSessionIds.add(sessionId);
    return const <String, dynamic>{'ok': true};
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeGrassBagController implements GrassBagController {
  _FakeGrassBagController(this._client);

  final GbridgeClient _client;

  @override
  GbridgeClient? get liveClient => _client;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

GbMiniAppPackage _makePackage(String id) {
  return GbMiniAppPackage(
    id: id,
    name: 'Ephemeral AI Test App',
    runtimeKind: GbMiniAppRuntimeKind.scripting,
    initialPage: 'home',
    pages: const {},
    entryFile: 'index.tsx',
    files: const {'index.tsx': 'export default function App() { return null; }'},
  );
}

GrassBagAppState _connectedState() {
  return const GrassBagAppState(
    connectionPhase: ConnectionPhase.connected,
    activePresetId: 'standard',
  );
}

Future<void> _pumpMicrotasks() async {
  for (var i = 0; i < 6; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

Future<({MiniAppHostBridge bridge, ScriptingHostFunction askFn})> _buildBridge({
  required String appId,
  required _FakeGbridgeClient client,
}) async {
  await GbMiniAppPermissionManager.instance.setGrant(
    appId,
    GbMiniAppPermission.ai,
    GbPermissionGrant.granted,
  );
  final pkg = _makePackage(appId);
  final bridge = MiniAppHostBridge(
    package: pkg,
    persistKv: false,
    readAppState: _connectedState,
    readAppController: () => _FakeGrassBagController(client),
  );
  final engine = ScriptingEngine(
    entryFile: pkg.entryFile,
    files: pkg.files,
    hostBindingsBuilder: bridge.buildBindings,
  );
  final bindings = bridge.buildBindings(engine);
  final gb = bindings['GrassBag']! as Map<String, Object?>;
  final ai = gb['ai']! as Map<String, Object?>;
  final askFn = ai['ask']! as ScriptingHostFunction;
  return (bridge: bridge, askFn: askFn);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    GbMiniAppPermissionManager.instance.resetForTest();
  });

  group('MiniAppHostBridge._runEphemeralAiQuery lifecycle & event names', () {
    test('converges immediately on canonical turn.end, turn.completed, and legacy turn_end', () async {
      final client = _FakeGbridgeClient();
      final (:bridge, :askFn) = await _buildBridge(appId: 'ai-turn-end', client: client);
      addTearDown(() async {
        bridge.dispose();
        await client.fakeStream.close();
      });

      // 1. Canonical turn.start + turn.delta + turn.end
      final future1 = askFn.callAsync(['hello 1']);
      await _pumpMicrotasks();
      expect(bridge.activeEphemeralAiQueryCount, 1);
      expect(client.fakeStream.hasListener, isTrue);

      final sid1 = client.createdSessionIds.last;
      final ch1 = 'session:$sid1';
      client.fakeStream.emit(StreamFrame(
        op: 'event',
        seq: 1,
        channel: ch1,
        type: 'turn.start',
        data: const {'turnId': 't1'},
      ));
      client.fakeStream.emit(StreamFrame(
        op: 'event',
        seq: 2,
        channel: ch1,
        type: 'turn.delta',
        data: const {
          'turnId': 't1',
          'chunk': {'type': 'text-delta', 'text': 'Hello canonical'},
        },
      ));
      client.fakeStream.emit(StreamFrame(
        op: 'event',
        seq: 3,
        channel: ch1,
        type: 'turn.end',
        data: const {'turnId': 't1', 'reason': 'completed'},
      ));

      final result1 = await future1;
      expect(result1, 'Hello canonical');
      expect(bridge.activeEphemeralAiQueryCount, 0);
      expect(client.fakeStream.hasListener, isFalse);
      expect(client.fakeStream.unsubscribeLog, contains(ch1));
      expect(client.deletedSessionIds, contains(sid1));

      // 2. Canonical turn.completed without prior turn.start still converges
      final future2 = askFn.callAsync(['hello 2']);
      await _pumpMicrotasks();
      final sid2 = client.createdSessionIds.last;
      final ch2 = 'session:$sid2';
      client.fakeStream.emit(StreamFrame(
        op: 'event',
        seq: 4,
        channel: ch2,
        type: 'turn.completed',
        data: const {'turnId': 't2'},
      ));

      final result2 = await future2;
      expect(result2, '');
      expect(bridge.activeEphemeralAiQueryCount, 0);
      expect(client.fakeStream.hasListener, isFalse);
      expect(client.deletedSessionIds, contains(sid2));

      // 3. Legacy underscore alias turn_end remains compatible
      final future3 = askFn.callAsync(['hello 3']);
      await _pumpMicrotasks();
      final sid3 = client.createdSessionIds.last;
      final ch3 = 'session:$sid3';
      client.fakeStream.emit(StreamFrame(
        op: 'event',
        seq: 5,
        channel: ch3,
        type: 'turn_end',
        data: const {'turnId': 't3'},
      ));

      final result3 = await future3;
      expect(result3, '');
      expect(bridge.activeEphemeralAiQueryCount, 0);
      expect(client.fakeStream.hasListener, isFalse);
      expect(client.deletedSessionIds, contains(sid3));
    });

    test('converges immediately with StateError on canonical turn.error and legacy turn_error', () async {
      final client = _FakeGbridgeClient();
      final (:bridge, :askFn) = await _buildBridge(appId: 'ai-turn-error', client: client);
      addTearDown(() async {
        bridge.dispose();
        await client.fakeStream.close();
      });

      // Canonical turn.error
      final future1 = askFn.callAsync(['cause canonical error']);
      final err1 = expectLater(
        future1,
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('quota exceeded'),
          ),
        ),
      );
      await _pumpMicrotasks();
      final sid1 = client.createdSessionIds.last;
      client.fakeStream.emit(StreamFrame(
        op: 'event',
        seq: 1,
        channel: 'session:$sid1',
        type: 'turn.error',
        data: const {'turnId': 't1', 'message': 'quota exceeded'},
      ));
      await err1;
      expect(bridge.activeEphemeralAiQueryCount, 0);
      expect(client.fakeStream.hasListener, isFalse);
      expect(client.deletedSessionIds, contains(sid1));

      // Legacy turn_error
      final future2 = askFn.callAsync(['cause legacy error']);
      final err2 = expectLater(
        future2,
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('legacy failure'),
          ),
        ),
      );
      await _pumpMicrotasks();
      final sid2 = client.createdSessionIds.last;
      client.fakeStream.emit(StreamFrame(
        op: 'event',
        seq: 2,
        channel: 'session:$sid2',
        type: 'turn_error',
        data: const {'message': 'legacy failure'},
      ));
      await err2;
      expect(bridge.activeEphemeralAiQueryCount, 0);
      expect(client.fakeStream.hasListener, isFalse);
      expect(client.deletedSessionIds, contains(sid2));
    });

    test('converges immediately on turn.cancelled, cancelled turn.end, and polled cancelled/aborted', () async {
      var pollStatus = 'streaming';
      final client = _FakeGbridgeClient(
        onGetSessionTurns: (sid) async => TurnsPage(
          sessionId: sid,
          hasMore: false,
          turns: [
            NormalizedTurn(
              turnId: 't-poll',
              status: pollStatus,
            ),
          ],
        ),
      );
      final (:bridge, :askFn) = await _buildBridge(appId: 'ai-turn-cancel', client: client);
      bridge.ephemeralAiPollInterval = const Duration(milliseconds: 20);
      addTearDown(() async {
        bridge.dispose();
        await client.fakeStream.close();
      });

      // 1. Streaming turn.cancelled frame converges immediately (no 90s hang)
      final future1 = askFn.callAsync(['cancel via frame']);
      final err1 = expectLater(future1, throwsA(isA<StateError>()));
      await _pumpMicrotasks();
      final sid1 = client.createdSessionIds.last;
      client.fakeStream.emit(StreamFrame(
        op: 'event',
        seq: 1,
        channel: 'session:$sid1',
        type: 'turn.cancelled',
        data: const {'turnId': 't1', 'message': '用户取消了本轮生成'},
      ));
      await err1;
      expect(bridge.activeEphemeralAiQueryCount, 0);
      expect(client.fakeStream.hasListener, isFalse);
      expect(client.deletedSessionIds, contains(sid1));

      // 2. Streaming turn.end with reason: 'cancelled' converges immediately
      final future2 = askFn.callAsync(['cancel via turn.end']);
      final err2 = expectLater(future2, throwsA(isA<StateError>()));
      await _pumpMicrotasks();
      final sid2 = client.createdSessionIds.last;
      client.fakeStream.emit(StreamFrame(
        op: 'event',
        seq: 2,
        channel: 'session:$sid2',
        type: 'turn.end',
        data: const {'turnId': 't2', 'reason': 'cancelled'},
      ));
      await err2;
      expect(bridge.activeEphemeralAiQueryCount, 0);
      expect(client.fakeStream.hasListener, isFalse);
      expect(client.deletedSessionIds, contains(sid2));

      // 3. Polling fallback converges immediately on 'cancelled'
      pollStatus = 'cancelled';
      final future3 = askFn.callAsync(['cancel via poll']);
      await expectLater(future3, throwsA(isA<StateError>()));
      expect(bridge.activeEphemeralAiQueryCount, 0);
      expect(client.fakeStream.hasListener, isFalse);

      // 4. Polling fallback converges immediately on 'aborted'
      pollStatus = 'aborted';
      final future4 = askFn.callAsync(['abort via poll']);
      await expectLater(future4, throwsA(isA<StateError>()));
      expect(bridge.activeEphemeralAiQueryCount, 0);
      expect(client.fakeStream.hasListener, isFalse);
    });

    test('dispose() immediately aborts in-flight query and prevents timer/subscription leaks', () async {
      final client = _FakeGbridgeClient();
      final (:bridge, :askFn) = await _buildBridge(appId: 'ai-dispose-inflight', client: client);
      bridge.ephemeralAiPollInterval = const Duration(milliseconds: 20);
      bridge.ephemeralAiTimeout = const Duration(milliseconds: 60);
      addTearDown(() async {
        await client.fakeStream.close();
      });

      final future = askFn.callAsync(['long running query']);
      final errExpectation = expectLater(
        future,
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('小程序已关闭'),
          ),
        ),
      );
      await _pumpMicrotasks();

      expect(bridge.activeEphemeralAiQueryCount, 1);
      expect(client.fakeStream.hasListener, isTrue);
      final sid = client.createdSessionIds.single;
      final channel = 'session:$sid';
      expect(client.fakeStream.subscribeLog, [channel]);
      expect(client.getSessionTurnsCalls, 0);

      // Dispose while query is still waiting for stream/poll/timeout
      bridge.dispose();

      // Immediately aborted & cleaned up
      expect(bridge.activeEphemeralAiQueryCount, 0);
      expect(client.fakeStream.hasListener, isFalse);
      expect(client.fakeStream.unsubscribeLog, [channel]);
      expect(client.deletedSessionIds, [sid]);

      await errExpectation;

      // Wait past both poll interval (20ms) and timeout (60ms): zero leaked timer firings
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(client.getSessionTurnsCalls, 0);
      expect(client.fakeStream.hasListener, isFalse);
    });

    test('dispose() during createSession cleans up ephemeral session and skips subscribe', () async {
      final createCompleter = Completer<SessionSummary>();
      final client = _FakeGbridgeClient(
        onCreateSession: (_) => createCompleter.future,
      );
      final (:bridge, :askFn) = await _buildBridge(appId: 'ai-dispose-create', client: client);
      bridge.ephemeralAiPollInterval = const Duration(milliseconds: 20);
      bridge.ephemeralAiTimeout = const Duration(milliseconds: 60);
      addTearDown(() async {
        await client.fakeStream.close();
      });

      final future = askFn.callAsync(['query during createSession']);
      final errExpectation = expectLater(
        future,
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('小程序已关闭'),
          ),
        ),
      );
      await _pumpMicrotasks();

      // Dispose BEFORE createSession resolves
      bridge.dispose();

      // Now createSession resolves with a newly created ephemeral session
      createCompleter.complete(
        const SessionSummary(
          id: 'ephem-late-1',
          title: 'MiniApp AI',
          ephemeral: true,
        ),
      );

      await errExpectation;
      await Future<void>.delayed(const Duration(milliseconds: 120));

      expect(client.fakeStream.subscribeLog, isEmpty);
      expect(client.fakeStream.hasListener, isFalse);
      expect(client.sentSessionIds, isEmpty);
      expect(client.getSessionTurnsCalls, 0);
      expect(client.deletedSessionIds, ['ephem-late-1']);
      expect(bridge.activeEphemeralAiQueryCount, 0);
    });
  });
}
