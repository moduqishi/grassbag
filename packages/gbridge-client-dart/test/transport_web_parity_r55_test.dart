import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

/// Regression suite for Patrol R55-A5 (`packages/gbridge-client-dart/lib/src/transport_web.dart`).
///
/// Because `transport_web.dart` depends on `dart:js_interop` and cannot be imported
/// directly on the Dart VM, this suite verifies all 6 parity fixes at TWO levels:
/// 1. Static source-contract invariants on `lib/src/transport_web.dart`.
/// 2. Real `dart compile js` compilation of `lib/src/transport_web.dart` executed
///    live under Node.js with deterministic mock browser globals (`WebSocket`,
///    `fetch`, `AbortController`, `DOMException`, `ReadableStream` reader, and
///    controllable virtual timers/clock).
void main() {
  final packageRoot = _resolvePackageRoot();
  final webFile = File('${packageRoot.path}/lib/src/transport_web.dart');

  group('transport_web.dart static parity invariants (R55-A5)', () {
    late String source;

    setUpAll(() {
      expect(webFile.existsSync(), isTrue, reason: 'transport_web.dart must exist');
      source = webFile.readAsStringSync();
    });

    test('1. welcome reconciles channels and updates _sentHelloChannels BEFORE _setPhase(connected)', () {
      final welcomeStart = source.indexOf("if (frame.op == 'welcome')");
      expect(welcomeStart, greaterThan(-1));
      final welcomeBlock = source.substring(welcomeStart, welcomeStart + 1800);

      final subLoopIdx = welcomeBlock.indexOf("_sendJson({'op': 'sub', 'channel': ch})");
      final unsubLoopIdx = welcomeBlock.indexOf("_sendJson({'op': 'unsub', 'channel': ch})");
      final updateSentIdx = welcomeBlock.indexOf('_sentHelloChannels = Set<String>.of(_channels);');
      final setConnectedIdx = welcomeBlock.indexOf('_setPhase(ConnectionPhase.connected);');

      expect(subLoopIdx, greaterThan(-1));
      expect(unsubLoopIdx, greaterThan(subLoopIdx));
      expect(updateSentIdx, greaterThan(unsubLoopIdx));
      expect(setConnectedIdx, greaterThan(updateSentIdx),
          reason: '_setPhase(ConnectionPhase.connected) must happen AFTER channel reconciliation');
    });

    test('2. coalesced checkLiveness timeout cleans up probe state and triggers _handleDisconnect(epoch)', () {
      final livenessStart = source.indexOf('Future<bool> checkLiveness(');
      expect(livenessStart, greaterThan(-1));
      final livenessBlock = source.substring(livenessStart, livenessStart + 2000);

      final coalescedPattern = RegExp(
        r'if\s*\(existingProbe\s*!=\s*null\s*&&\s*!existingProbe\.isCompleted\)\s*\{'
        r'.*?existingProbe\.future\.timeout\(timeout,\s*onTimeout:\s*\(\)\s*=>\s*false\)'
        r'.*?if\s*\(!ok\s*&&\s*epoch\s*==\s*_connEpoch\s*&&\s*!_disposed\s*&&\s*!_manualDisconnect\)\s*\{'
        r'.*?_livenessProbe\s*=\s*null;'
        r'.*?_handleDisconnect\(epoch\);',
        dotAll: true,
      );
      expect(coalescedPattern.hasMatch(livenessBlock), isTrue,
          reason: 'coalesced checkLiveness timeout must clear probe state and disconnect half-open socket');
    });

    test('3. phase getter delegates to _vanillaMux?.phase ?? _phase', () {
      expect(
        source.contains('ConnectionPhase get phase => _vanillaMux?.phase ?? _phase;'),
        isTrue,
        reason: 'GbridgeStreamClient.phase must delegate to _vanillaMux when attached',
      );
    });

    test('4. _pendingImmediateReconnect is reset in pauseReconnect/disconnect and skips redundant _scheduleReconnect in catch', () {
      final pauseStart = source.indexOf('void pauseReconnect()');
      final pauseEnd = source.indexOf('void resumeReconnect()', pauseStart);
      expect(pauseStart, greaterThan(-1));
      expect(pauseEnd, greaterThan(pauseStart));
      final pauseBlock = source.substring(pauseStart, pauseEnd);
      expect(
        RegExp(r'_reconnectPaused\s*=\s*true;\s*_pendingImmediateReconnect\s*=\s*false;').hasMatch(pauseBlock),
        isTrue,
        reason: 'pauseReconnect() must clear _pendingImmediateReconnect',
      );

      final disconnectStart = source.indexOf('Future<void> disconnect() async');
      final disconnectEnd = source.indexOf('Future<void> dispose() async', disconnectStart);
      expect(disconnectStart, greaterThan(-1));
      expect(disconnectEnd, greaterThan(disconnectStart));
      final disconnectBlock = source.substring(disconnectStart, disconnectEnd);
      expect(
        disconnectBlock.contains('_pendingImmediateReconnect = false;'),
        isTrue,
        reason: 'disconnect() must clear _pendingImmediateReconnect',
      );

      final catchGuardPattern = RegExp(
        r'if\s*\(willReconnect\)\s*\{\s*_setPhase\(ConnectionPhase\.reconnecting\);\s*'
        r'if\s*\(!_pendingImmediateReconnect\s*&&\s*_reconnectTimer\s*==\s*null\)\s*\{\s*_scheduleReconnect\(\);\s*\}',
        dotAll: true,
      );
      expect(catchGuardPattern.hasMatch(source), isTrue,
          reason: 'connect() catch must skip redundant _scheduleReconnect() when _pendingImmediateReconnect is set');
    });

    test('5. downloadToSink maps cancellation/closed JS AbortError/DOMException to structured GbridgeException', () {
      final dlStart = source.indexOf('Future<int> downloadToSink(');
      final dlEnd = source.indexOf('Future<PreviewHttpResult> requestPreview(', dlStart);
      expect(dlStart, greaterThan(-1));
      expect(dlEnd, greaterThan(dlStart));
      final dlBlock = source.substring(dlStart, dlEnd);

      expect(dlBlock.contains('cancelSignal: cancelSignal'), isTrue,
          reason: 'downloadToSink must forward cancelSignal to _fetchWithAbort and fallback reader');
      expect(
        RegExp(
          r'catch\s*\(_\)\s*\{[^}]*if\s*\(cancelled\s*\|\|\s*_closed\)\s*\{[^}]*'
          r"gbridge/client_closed[^}]*gbridge/cancelled",
          dotAll: true,
        ).hasMatch(dlBlock),
        isTrue,
        reason: 'downloadToSink catch must map cancelled/_closed errors to structured GbridgeException',
      );
    });

    test('6. _startHeartbeat tracks _lastInboundAtMs and uses recent-inbound exemption + 2-strike grace retry', () {
      expect(source.contains('int _lastInboundAtMs = 0;'), isTrue);
      expect(source.contains('int _missedHeartbeats = 0;'), isTrue);

      final hbStart = source.indexOf('void _startHeartbeat(int heartbeatMs)');
      final hbEnd = source.indexOf('void _handleDisconnect(', hbStart);
      expect(hbStart, greaterThan(-1));
      expect(hbEnd, greaterThan(hbStart));
      final hbBlock = source.substring(hbStart, hbEnd);

      expect(hbBlock.contains('sinceLastInbound < pongTimeoutMs'), isTrue);
      expect(hbBlock.contains('_missedHeartbeats++'), isTrue);
      expect(hbBlock.contains('if (_missedHeartbeats >= 2)'), isTrue);
      expect(hbBlock.contains("sendPing('retry-"), isTrue);
      expect(hbBlock.contains('retryTimeoutMs'), isTrue);
    });
  });

  group('transport_web.dart compiled JS live runtime verification (R55-A5)', () {
    late Directory tempDir;
    late String compiledJsPath;
    late String runnerJsPath;

    setUpAll(() {
      final nodeCheck = Process.runSync('node', const ['--version']);
      expect(
        nodeCheck.exitCode,
        0,
        reason: 'Node.js is required to execute compiled transport_web.dart runtime tests: ${nodeCheck.stderr}',
      );

      tempDir = Directory.systemTemp.createTempSync('gbridge_web_parity_r55_');
      final harnessDartPath = '${tempDir.path}/web_parity_harness.dart';
      compiledJsPath = '${tempDir.path}/web_parity_harness.js';
      runnerJsPath = '${tempDir.path}/run_scenario.mjs';

      File(harnessDartPath).writeAsStringSync(_dartWebHarnessSource);
      File(runnerJsPath).writeAsStringSync(_nodeRunnerScript);

      final pkgConfig = File('${packageRoot.path}/.dart_tool/package_config.json');
      expect(pkgConfig.existsSync(), isTrue, reason: 'package_config.json must exist');

      final compileResult = Process.runSync(
        Platform.resolvedExecutable,
        [
          'compile',
          'js',
          '-O1',
          '--packages=${pkgConfig.path}',
          '-o',
          compiledJsPath,
          harnessDartPath,
        ],
        workingDirectory: packageRoot.path,
      );
      expect(
        compileResult.exitCode,
        0,
        reason: 'dart compile js of transport_web.dart failed:\n'
            'stdout: ${compileResult.stdout}\nstderr: ${compileResult.stderr}',
      );
    });

    tearDownAll(() {
      try {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      } catch (_) {}
    });

    Map<String, dynamic> runJsScenario(String scenario) {
      final res = Process.runSync(
        'node',
        [runnerJsPath, compiledJsPath, scenario],
        workingDirectory: tempDir.path,
      );
      final stdoutStr = (res.stdout as String).trim();
      final stderrStr = (res.stderr as String).trim();
      expect(
        res.exitCode,
        0,
        reason: 'Scenario "$scenario" failed (exit ${res.exitCode}):\n'
            'stdout: $stdoutStr\nstderr: $stderrStr',
      );
      final markerLine = stdoutStr
          .split('\n')
          .map((l) => l.trim())
          .lastWhere((l) => l.startsWith('RESULT_JSON:'), orElse: () => '');
      expect(markerLine, isNotEmpty, reason: 'Missing RESULT_JSON in stdout:\n$stdoutStr\nstderr:\n$stderrStr');
      return jsonDecode(markerLine.substring('RESULT_JSON:'.length)) as Map<String, dynamic>;
    }

    test('1. welcome reconciles channels before entering connected so phase listener never duplicates sub', () {
      final result = runJsScenario('welcome_no_duplicate_sub');
      expect(result['ok'], isTrue, reason: 'Result: $result');
      expect(result['duringSubCount'], 1);
      expect(result['onConnectedSubCount'], 1);
      expect(result['duringBeforeOnConnected'], isTrue);
    });

    test('2. coalesced checkLiveness shorter timeout clears probe state and tears down dead socket', () {
      final result = runJsScenario('coalesced_check_liveness_teardown');
      expect(result['ok'], isTrue, reason: 'Result: $result');
      expect(result['pingCount'], 1);
      expect(result['shortResult'], isFalse);
      expect(result['longResult'], isFalse);
      expect(result['closeCount'], greaterThanOrEqualTo(1));
      expect(result['phaseAfterNoAutoReconnect'], 'disconnected');
      expect(result['phaseAfterAutoReconnect'], 'reconnecting');
    });

    test('3. phase getter reflects attached VanillaDshMuxEngine phase synchronously', () {
      final result = runJsScenario('vanilla_mux_phase_getter');
      expect(result['ok'], isTrue, reason: 'Result: $result');
      expect(result['beforeConnect'], 'disconnected');
      expect(result['afterConnectSync'], 'connected');
      expect(result['afterDisconnectSync'], 'disconnected');
    });

    test('4. _pendingImmediateReconnect resets on pauseReconnect/disconnect and skips redundant backoff timer in catch', () {
      final result = runJsScenario('pending_immediate_reconnect_lifecycle');
      expect(result['ok'], isTrue, reason: 'Result: $result');
      expect(result['pauseWsCount'], 1);
      expect(result['pausePhase'], 'disconnected');
      expect(result['disconnectWsCount'], 1);
      expect(result['disconnectPhase'], 'disconnected');
      expect(result['catchBackoffTimersArmed'], 0);
      expect(result['catchReconnectAttemptAfterCatch'], 0);
      expect(result['catchFinalPhase'], 'connected');
      expect(result['catchWsAttempts'], 2);
      expect(result['catchReconnectAttempt'], 0);
    });

    test('5. downloadToSink maps cancel/close AbortError/DOMException to GbridgeException without masking 413', () {
      final result = runJsScenario('download_to_sink_cancel_and_closed_mapping');
      expect(result['ok'], isTrue, reason: 'Result: $result');
      expect(result['readCancelCode'], 'gbridge/cancelled');
      expect(result['readCancelStatus'], 0);
      expect(result['fetchCancelCode'], 'gbridge/cancelled');
      expect(result['fetchCancelStatus'], 0);
      expect(result['readClosedCode'], 'gbridge/client_closed');
      expect(result['readClosedStatus'], 0);
      expect(result['readDoneAfterCancelCode'], 'gbridge/cancelled');
      expect(result['maxBytesCode'], 'gbridge/response_too_large');
      expect(result['maxBytesStatus'], 413);
    });

    test('6. heartbeat exempts recent valid inbound activity, ignores malformed frames, retries once, and drops blackholed sockets', () {
      final result = runJsScenario('heartbeat_inbound_activity_and_grace_retry');
      expect(result['ok'], isTrue, reason: 'Result: $result');
      expect(result['periodMs'], 8000);
      expect(result['primaryPongMs'], 4800);
      expect(result['retryGraceMs'], 2700);
      expect(result['coalescedExemptPhase'], 'connected');
      expect(result['coalescedExemptRetryPings'], 0);
      expect(result['afterMalformedStillConnectedOnFirstMiss'], isTrue);
      expect(result['retryPingSent'], isTrue);
      expect(result['rescuedByInboundPhase'], 'connected');
      expect(result['phaseBeforeGraceExpiry'], 'connected');
      expect(result['phaseAfterGraceExpiry'], 'disconnected');
      expect(result['closeCountAfterBlackhole'], greaterThanOrEqualTo(1));
    });
  });
}

Directory _resolvePackageRoot() {
  final cwd = Directory.current;
  if (File('${cwd.path}/lib/src/transport_web.dart').existsSync()) {
    return cwd;
  }
  final nested = Directory('${cwd.path}/packages/gbridge-client-dart');
  if (File('${nested.path}/lib/src/transport_web.dart').existsSync()) {
    return nested;
  }
  throw StateError('Unable to locate packages/gbridge-client-dart from ${cwd.path}');
}

/// Node.js host runner that provides `globalThis.self = globalThis`,
/// scenario argument passing (`globalThis.__TEST_SCENARIO__`), and a controllable
/// virtual clock + mock browser API (`WebSocket`, `fetch`, `AbortController`)
/// before loading the `dart2js`-compiled harness.
const String _nodeRunnerScript = r'''
import fs from 'node:fs';
import vm from 'node:vm';

const [, , compiledJsPath, scenario] = process.argv;
if (!compiledJsPath || !scenario) {
  console.error('Usage: node run_scenario.mjs <compiled.js> <scenario>');
  process.exit(2);
}

globalThis.self = globalThis;
globalThis.__TEST_SCENARIO__ = scenario;
globalThis.location = { origin: 'https://app.example.test' };

// Install mockable browser harness controller used by Dart tests via globalContext.
const realSetTimeout = globalThis.setTimeout.bind(globalThis);
const realClearTimeout = globalThis.clearTimeout.bind(globalThis);
const realSetInterval = globalThis.setInterval.bind(globalThis);
const realClearInterval = globalThis.clearInterval.bind(globalThis);
const realDateNow = Date.now.bind(Date);

let virtualClockEnabled = false;
let virtualNow = 1700000000000;
let nextTimerId = 1;
const virtualTimers = new Map();
const recordedTimeoutDelays = [];

globalThis.__HARNESS__ = {
  wsInstances: [],
  wsFactory: null,
  fetchHandler: null,
  recordedTimeoutDelays,
  reset() {
    this.wsInstances = [];
    this.wsFactory = null;
    this.fetchHandler = null;
    recordedTimeoutDelays.length = 0;
  },
  enableVirtualClock(startMs = 1700000000000) {
    virtualClockEnabled = true;
    virtualNow = startMs;
    virtualTimers.clear();
  },
  disableVirtualClock() {
    virtualClockEnabled = false;
    virtualTimers.clear();
  },
  now() {
    return virtualClockEnabled ? virtualNow : realDateNow();
  },
  advanceClock(ms) {
    virtualNow += ms;
  },
  listVirtualTimers() {
    return Array.from(virtualTimers.values()).map((t) => ({
      id: t.id,
      delay: t.delay,
      periodic: t.periodic,
      dueAt: t.dueAt,
      cancelled: t.cancelled,
    }));
  },
  fireVirtualTimer(id) {
    const entry = virtualTimers.get(id);
    if (!entry) return false;
    if (!entry.periodic) {
      virtualTimers.delete(id);
    } else {
      entry.dueAt = virtualNow + entry.delay;
    }
    entry.fn();
    return true;
  },
  fireCallbackEvenIfCancelled(id) {
    const entry = this._allTimersHistory.get(id);
    if (!entry) return false;
    entry.fn();
    return true;
  },
  _allTimersHistory: new Map(),
  drainDueTimers() {
    let fired = 0;
    while (true) {
      let earliest = null;
      for (const t of virtualTimers.values()) {
        if (t.dueAt <= virtualNow && (!earliest || t.dueAt < earliest.dueAt)) {
          earliest = t;
        }
      }
      if (!earliest) break;
      if (!earliest.periodic) {
        virtualTimers.delete(earliest.id);
      } else {
        earliest.dueAt = earliest.dueAt + earliest.delay;
      }
      fired++;
      earliest.fn();
    }
    return fired;
  },
};

Date.now = () => (virtualClockEnabled ? virtualNow : realDateNow());

globalThis.setTimeout = (fn, delay = 0, ...args) => {
  const ms = Number(delay) || 0;
  recordedTimeoutDelays.push(ms);
  if (virtualClockEnabled) {
    const id = nextTimerId++;
    const entry = {
      id,
      delay: ms,
      periodic: false,
      dueAt: virtualNow + ms,
      cancelled: false,
      fn: () => fn(...args),
    };
    virtualTimers.set(id, entry);
    globalThis.__HARNESS__._allTimersHistory.set(id, entry);
    return id;
  }
  return realSetTimeout(fn, ms, ...args);
};

globalThis.clearTimeout = (id) => {
  if (virtualClockEnabled) {
    const entry = virtualTimers.get(id);
    if (entry) entry.cancelled = true;
    virtualTimers.delete(id);
    return;
  }
  return realClearTimeout(id);
};

globalThis.setInterval = (fn, delay = 0, ...args) => {
  const ms = Number(delay) || 0;
  if (virtualClockEnabled) {
    const id = nextTimerId++;
    const entry = {
      id,
      delay: ms,
      periodic: true,
      dueAt: virtualNow + ms,
      cancelled: false,
      fn: () => fn(...args),
    };
    virtualTimers.set(id, entry);
    globalThis.__HARNESS__._allTimersHistory.set(id, entry);
    return id;
  }
  return realSetInterval(fn, ms, ...args);
};

globalThis.clearInterval = (id) => {
  if (virtualClockEnabled) {
    const entry = virtualTimers.get(id);
    if (entry) entry.cancelled = true;
    virtualTimers.delete(id);
    return;
  }
  return realClearInterval(id);
};

class MockWebSocket {
  constructor(url) {
    this.url = url;
    this.readyState = 0; // CONNECTING
    this.sent = [];
    this.closeCalls = [];
    this.onopen = null;
    this.onmessage = null;
    this.onerror = null;
    this.onclose = null;
    globalThis.__HARNESS__.wsInstances.push(this);
    if (typeof globalThis.__HARNESS__.wsFactory === 'function') {
      globalThis.__HARNESS__.wsFactory(this);
    }
  }
  send(data) {
    this.sent.push(String(data));
  }
  close(code, reason) {
    this.closeCalls.push({ code, reason });
    this.readyState = 3;
  }
  emitOpen() {
    this.readyState = 1;
    if (typeof this.onopen === 'function') this.onopen({});
  }
  emitMessage(data) {
    if (typeof this.onmessage === 'function') this.onmessage({ data });
  }
  emitClose(code = 1006) {
    this.readyState = 3;
    if (typeof this.onclose === 'function') this.onclose({ code });
  }
}

globalThis.WebSocket = MockWebSocket;
globalThis.fetch = (url, init) => {
  if (typeof globalThis.__HARNESS__.fetchHandler === 'function') {
    return globalThis.__HARNESS__.fetchHandler(url, init);
  }
  return Promise.reject(new Error('unexpected fetch: ' + url));
};

globalThis.__FINISH__ = (payloadJson) => {
  console.log('RESULT_JSON:' + payloadJson);
  process.exit(0);
};

globalThis.__FAIL__ = (errText) => {
  console.error('HARNESS_ERROR:' + errText);
  process.exit(1);
};

// Safety guard against hanging scenarios.
realSetTimeout(() => {
  console.error('HARNESS_TIMEOUT for scenario ' + scenario);
  process.exit(1);
}, 15000).unref();

const code = fs.readFileSync(compiledJsPath, 'utf8');
vm.runInThisContext(code, { filename: compiledJsPath });
''';

/// Dart entrypoint compiled by `dart compile js` to run real `transport_web.dart`
/// classes (`GbridgeHttpTransport`, `GbridgeStreamClient`) against the Node mock browser.
const String _dartWebHarnessSource = r"""
import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:gbridge_client/src/models.dart';
import 'package:gbridge_client/src/raw_ws.dart';
import 'package:gbridge_client/src/transport_web.dart';
import 'package:gbridge_client/src/vanilla_mux.dart';
import 'package:gbridge_client/src/vanilla_normalizer.dart';

JSObject get _harness => globalContext.getProperty<JSObject>('__HARNESS__'.toJS);

void _finish(Map<String, Object?> payload) {
  globalContext.callMethod<JSAny?>('__FINISH__'.toJS, jsonEncode(payload).toJS);
}

void _fail(Object err, StackTrace st) {
  globalContext.callMethod<JSAny?>('__FAIL__'.toJS, '$err\n$st'.toJS);
}

List<JSObject> _wsInstances() {
  final arr = _harness.getProperty<JSArray<JSObject>>('wsInstances'.toJS);
  return arr.toDart;
}

List<String> _wsSent(JSObject ws) {
  final arr = ws.getProperty<JSArray<JSString>>('sent'.toJS);
  return arr.toDart.map((s) => s.toDart).toList();
}

int _wsCloseCount(JSObject ws) {
  final arr = ws.getProperty<JSArray<JSAny?>>('closeCalls'.toJS);
  return arr.toDart.length;
}

Future<void> _pumpMicrotasks([int count = 6]) async {
  for (var i = 0; i < count; i++) {
    await Future<void>.value();
  }
}

class _CollectingSink implements Sink<List<int>> {
  final BytesBuilder _b = BytesBuilder(copy: false);
  @override
  void add(List<int> data) => _b.add(data);
  @override
  void close() {}
  Uint8List takeBytes() => _b.toBytes();
}

class _FakeMuxRawWs implements GbridgeRawWebSocket {
  final _messages = StreamController<String>.broadcast();
  final _done = Completer<void>();

  @override
  Stream<String> get messages => _messages.stream;

  @override
  Future<void> get done => _done.future;

  @override
  void sendText(String text) {
    final msg = jsonDecode(text) as Map<String, dynamic>;
    if (msg['type'] == 'open' && msg['endpoint'] == r'$events') {
      scheduleMicrotask(() {
        if (!_messages.isClosed) {
          _messages.add(jsonEncode({
            'type': 'item',
            'streamId': msg['streamId'],
            'value': {
              'type': 'ready',
              'clientId': 'web-mux-client',
              'host': {'home': '/tmp/web-mux'},
            },
          }));
        }
      });
    }
  }

  @override
  Future<void> close([int? code, String? reason]) async {
    if (!_messages.isClosed) await _messages.close();
    if (!_done.isCompleted) _done.complete();
  }
}

Future<void> main() async {
  final scenario =
      (globalContext.getProperty<JSString>('__TEST_SCENARIO__'.toJS)).toDart;
  try {
    switch (scenario) {
      case 'welcome_no_duplicate_sub':
        await _runWelcomeNoDuplicateSub();
        break;
      case 'coalesced_check_liveness_teardown':
        await _runCoalescedCheckLivenessTeardown();
        break;
      case 'vanilla_mux_phase_getter':
        await _runVanillaMuxPhaseGetter();
        break;
      case 'pending_immediate_reconnect_lifecycle':
        await _runPendingImmediateReconnectLifecycle();
        break;
      case 'download_to_sink_cancel_and_closed_mapping':
        await _runDownloadToSinkCancelMapping();
        break;
      case 'heartbeat_inbound_activity_and_grace_retry':
        await _runHeartbeatInboundActivityAndGraceRetry();
        break;
      default:
        throw StateError('Unknown scenario: $scenario');
    }
  } catch (err, st) {
    _fail(err, st);
  }
}

Future<void> _runWelcomeNoDuplicateSub() async {
  _harness.callMethod<JSAny?>('reset'.toJS);
  final transport = GbridgeHttpTransport(
    HostEndpoint.http(baseUri: Uri.parse('https://app.example.test')),
  );
  final stream = GbridgeStreamClient(transport, autoReconnect: false);
  stream.subscribe('session:pre');

  final connectFuture = stream.connect();
  await _pumpMicrotasks();
  final ws = _wsInstances().single;
  ws.callMethod<JSAny?>('emitOpen'.toJS);

  // Subscribe a channel AFTER hello was sent, BEFORE welcome arrives.
  stream.subscribe('session:during');

  // Phase listener mirrors UI re-subscribing current channel + subscribing a fresh channel on connected.
  final sub = stream.phases.listen((phase) {
    if (phase == ConnectionPhase.connected) {
      stream.subscribe('session:during');
      stream.subscribe('session:on_connected');
    }
  });

  ws.callMethod<JSAny?>(
    'emitMessage'.toJS,
    jsonEncode({
      'op': 'welcome',
      'v': 1,
      'bootId': 'boot-web-1',
      'latestSeq': 0,
      'resumed': false,
      'heartbeatMs': 20000,
      'pendingInteractions': const <Object>[],
    }).toJS,
  );

  await connectFuture;
  await Future<void>.delayed(const Duration(milliseconds: 20));

  final sent = _wsSent(ws)
      .map((raw) => jsonDecode(raw) as Map<String, dynamic>)
      .toList();
  final subFrames = sent.where((m) => m['op'] == 'sub').toList();
  final duringSubs = subFrames.where((m) => m['channel'] == 'session:during').toList();
  final onConnectedSubs = subFrames.where((m) => m['channel'] == 'session:on_connected').toList();
  final duringIdx = subFrames.indexWhere((m) => m['channel'] == 'session:during');
  final onConnectedIdx = subFrames.indexWhere((m) => m['channel'] == 'session:on_connected');

  await sub.cancel();
  await stream.dispose();
  transport.close();

  _finish({
    'ok': duringSubs.length == 1 &&
        onConnectedSubs.length == 1 &&
        duringIdx >= 0 &&
        onConnectedIdx > duringIdx,
    'duringSubCount': duringSubs.length,
    'onConnectedSubCount': onConnectedSubs.length,
    'duringBeforeOnConnected': duringIdx >= 0 && onConnectedIdx > duringIdx,
  });
}

Future<void> _runCoalescedCheckLivenessTeardown() async {
  Future<(int, bool, bool, int, String)> runCase({required bool autoReconnect}) async {
    _harness.callMethod<JSAny?>('reset'.toJS);
    final transport = GbridgeHttpTransport(
      HostEndpoint.http(baseUri: Uri.parse('https://app.example.test')),
    );
    final stream = GbridgeStreamClient(transport, autoReconnect: autoReconnect);
    final connectFuture = stream.connect();
    await _pumpMicrotasks();
    final ws = _wsInstances().single;
    ws.callMethod<JSAny?>('emitOpen'.toJS);
    ws.callMethod<JSAny?>(
      'emitMessage'.toJS,
      jsonEncode({
        'op': 'welcome',
        'v': 1,
        'bootId': 'boot-live',
        'latestSeq': 0,
        'resumed': false,
        'heartbeatMs': 20000,
        'pendingInteractions': const <Object>[],
      }).toJS,
    );
    await connectFuture;

    // First probe has a long timeout; second coalesced probe has a short timeout.
    final longFuture = stream.checkLiveness(timeout: const Duration(seconds: 5), force: true);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    final shortResult = await stream.checkLiveness(
      timeout: const Duration(milliseconds: 60),
      force: true,
    );
    // First probe must also wake up promptly with false instead of hanging 5s.
    final longResult = await longFuture.timeout(const Duration(milliseconds: 500));
    final phaseAfter = stream.phase.name;
    final sentPings = _wsSent(ws)
        .map((r) => jsonDecode(r) as Map<String, dynamic>)
        .where((m) => m['op'] == 'ping')
        .length;
    final closeCount = _wsCloseCount(ws);

    await stream.dispose();
    transport.close();
    return (sentPings, shortResult, longResult, closeCount, phaseAfter);
  }

  final c1 = await runCase(autoReconnect: false);
  final c2 = await runCase(autoReconnect: true);

  _finish({
    'ok': c1.$1 == 1 &&
        c1.$2 == false &&
        c1.$3 == false &&
        c1.$4 >= 1 &&
        c1.$5 == 'disconnected' &&
        c2.$5 == 'reconnecting',
    'pingCount': c1.$1,
    'shortResult': c1.$2,
    'longResult': c1.$3,
    'closeCount': c1.$4,
    'phaseAfterNoAutoReconnect': c1.$5,
    'phaseAfterAutoReconnect': c2.$5,
  });
}

Future<void> _runVanillaMuxPhaseGetter() async {
  _harness.callMethod<JSAny?>('reset'.toJS);
  final transport = GbridgeHttpTransport(
    HostEndpoint.http(baseUri: Uri.parse('https://app.example.test')),
  );
  final stream = GbridgeStreamClient(transport, autoReconnect: false);
  final mux = VanillaDshMuxEngine(
    normalizer: VanillaDshNormalizer(),
    autoReconnect: false,
    openSocket: (_) async => _FakeMuxRawWs(),
  );
  stream.attachVanillaMux(mux);

  final beforeConnect = stream.phase.name;
  await stream.connect();
  // Read immediately (synchronously after mux.connect() resolves) to prove delegation.
  final afterConnectSync = stream.phase.name;
  await mux.disconnect();
  final afterDisconnectSync = stream.phase.name;

  await stream.dispose();
  transport.close();

  _finish({
    'ok': beforeConnect == 'disconnected' &&
        afterConnectSync == 'connected' &&
        afterDisconnectSync == 'disconnected',
    'beforeConnect': beforeConnect,
    'afterConnectSync': afterConnectSync,
    'afterDisconnectSync': afterDisconnectSync,
  });
}

Future<void> _runPendingImmediateReconnectLifecycle() async {
  // Sub-case A: pauseReconnect() clears _pendingImmediateReconnect.
  _harness.callMethod<JSAny?>('reset'.toJS);
  final tPause = GbridgeHttpTransport(
    HostEndpoint.http(baseUri: Uri.parse('https://app.example.test')),
  );
  final sPause = GbridgeStreamClient(tPause, autoReconnect: true);
  final pauseConn = sPause.connect().then<void>((_) {}, onError: (_) {});
  await _pumpMicrotasks();
  final wsPause = _wsInstances().single;
  // Queue _pendingImmediateReconnect while connect() is in flight.
  sPause.reconnectNow();
  // Now pauseReconnect() must clear _pendingImmediateReconnect.
  sPause.pauseReconnect();
  wsPause.callMethod<JSAny?>('emitClose'.toJS, 1006.toJS);
  await pauseConn;
  await Future<void>.delayed(const Duration(milliseconds: 60));
  final pauseWsCount = _wsInstances().length;
  final pausePhase = sPause.phase.name;
  await sPause.dispose();
  tPause.close();

  // Sub-case B: disconnect() clears _pendingImmediateReconnect.
  _harness.callMethod<JSAny?>('reset'.toJS);
  final tDisc = GbridgeHttpTransport(
    HostEndpoint.http(baseUri: Uri.parse('https://app.example.test')),
  );
  final sDisc = GbridgeStreamClient(tDisc, autoReconnect: true);
  final discConn = sDisc.connect().then<void>((_) {}, onError: (_) {});
  await _pumpMicrotasks();
  sDisc.reconnectNow();
  await sDisc.disconnect();
  await discConn;
  await Future<void>.delayed(const Duration(milliseconds: 60));
  final disconnectWsCount = _wsInstances().length;
  final disconnectPhase = sDisc.phase.name;
  await sDisc.dispose();
  tDisc.close();

  // Sub-case C: connect() catch skips redundant _scheduleReconnect() when _pendingImmediateReconnect is set.
  _harness.callMethod<JSAny?>('reset'.toJS);
  var fetchAttempt = 0;
  _harness.setProperty(
    'fetchHandler'.toJS,
    ((JSAny? _url, JSAny? _init) {
      fetchAttempt++;
      final isFirst = fetchAttempt == 1;
      return globalContext.callMethod<JSAny?>(
        'eval'.toJS,
        (isFirst
                ? 'new Promise(r => setTimeout(() => r({ status: 200, headers: { get: () => null } }), 35))'
                : 'Promise.resolve({ status: 200, headers: { get: () => null } })')
            .toJS,
      );
    }).toJS,
  );

  var wsAttempt = 0;
  var backoffTimersDuringCatch = -1;
  var reconnectAttemptRightAfterCatch = -1;
  _harness.setProperty(
    'wsFactory'.toJS,
    ((JSObject ws) {
      wsAttempt++;
      if (wsAttempt == 1) {
        // Clear recorded timers right before throwing out of WebSocket ctor -> enters connect() catch directly!
        final delays = _harness.getProperty<JSArray<JSNumber>>('recordedTimeoutDelays'.toJS);
        delays.callMethod<JSAny?>('splice'.toJS, 0.toJS);
        globalContext.callMethod<JSAny?>('eval'.toJS, '(() => { throw new Error("boom-attempt-1"); })()'.toJS);
      } else if (wsAttempt == 2) {
        scheduleMicrotask(() {
          ws.callMethod<JSAny?>('emitOpen'.toJS);
          ws.callMethod<JSAny?>(
            'emitMessage'.toJS,
            jsonEncode({
              'op': 'welcome',
              'v': 1,
              'bootId': 'boot-catch-ok',
              'latestSeq': 0,
              'resumed': false,
              'heartbeatMs': 20000,
              'pendingInteractions': const <Object>[],
            }).toJS,
          );
        });
      }
    }).toJS,
  );

  final tCatch = GbridgeHttpTransport(
    HostEndpoint.http(baseUri: Uri.parse('https://app.example.test'), token: 'tok-1'),
  );
  final sCatch = GbridgeStreamClient(tCatch, autoReconnect: true);
  final firstConnect = sCatch.connect().then<void>(
    (_) {},
    onError: (_) {
      // Runs right after connect() catch + finally (before scheduleMicrotask(reconnectNow)).
      final delays = _harness.getProperty<JSArray<JSNumber>>('recordedTimeoutDelays'.toJS).toDart;
      backoffTimersDuringCatch = delays.length;
      reconnectAttemptRightAfterCatch = sCatch.reconnectAttempt;
    },
  );
  await Future<void>.delayed(const Duration(milliseconds: 10));
  // While attempt #1 is in-flight (awaiting exchangeAuthToken), request immediate reconnect.
  sCatch.reconnectNow();
  await firstConnect;
  await sCatch.welcomes.first.timeout(const Duration(seconds: 2));
  final catchFinalPhase = sCatch.phase.name;
  final catchReconnectAttempt = sCatch.reconnectAttempt;
  await sCatch.dispose();
  tCatch.close();

  _finish({
    'ok': pauseWsCount == 1 &&
        pausePhase == 'disconnected' &&
        disconnectWsCount == 1 &&
        disconnectPhase == 'disconnected' &&
        backoffTimersDuringCatch == 0 &&
        reconnectAttemptRightAfterCatch == 0 &&
        catchFinalPhase == 'connected' &&
        wsAttempt == 2 &&
        catchReconnectAttempt == 0,
    'pauseWsCount': pauseWsCount,
    'pausePhase': pausePhase,
    'disconnectWsCount': disconnectWsCount,
    'disconnectPhase': disconnectPhase,
    'catchBackoffTimersArmed': backoffTimersDuringCatch,
    'catchReconnectAttemptAfterCatch': reconnectAttemptRightAfterCatch,
    'catchFinalPhase': catchFinalPhase,
    'catchWsAttempts': wsAttempt,
    'catchReconnectAttempt': catchReconnectAttempt,
  });
}

Future<void> _runDownloadToSinkCancelMapping() async {
  _harness.callMethod<JSAny?>('reset'.toJS);
  final transport = GbridgeHttpTransport(
    HostEndpoint.http(baseUri: Uri.parse('https://app.example.test')),
  );

  // Case A: cancelSignal interrupts reader.read() which rejects with raw JS DOMException(AbortError).
  _harness.setProperty(
    'fetchHandler'.toJS,
    globalContext.callMethod<JSAny?>(
      'eval'.toJS,
      r'''
      ((url, init) => {
        let calls = 0;
        let rejectPending = null;
        if (init && init.signal) {
          init.signal.addEventListener('abort', () => {
            if (rejectPending) rejectPending(new DOMException('The operation was aborted', 'AbortError'));
          });
        }
        return Promise.resolve({
          status: 200,
          headers: { get: () => null },
          body: {
            getReader() {
              return {
                read() {
                  calls++;
                  if (calls === 1) {
                    return Promise.resolve({ done: false, value: new Uint8Array([1, 2, 3, 4]) });
                  }
                  return new Promise((_, reject) => { rejectPending = reject; });
                },
                cancel() {
                  if (rejectPending) rejectPending(new DOMException('The operation was aborted', 'AbortError'));
                  return Promise.resolve();
                },
              };
            },
          },
        });
      })
      '''.toJS,
    ),
  );

  String? readCancelCode;
  int? readCancelStatus;
  final cancelA = Completer<void>();
  try {
    await transport.downloadToSink(
      'GET',
      '/gbridge/v1/dl/read-cancel',
      _CollectingSink(),
      cancelSignal: cancelA.future,
      onProgress: (r, _) {
        if (r >= 4 && !cancelA.isCompleted) cancelA.complete();
      },
    );
  } on GbridgeException catch (e) {
    readCancelCode = e.code;
    readCancelStatus = e.status;
  }

  // Case B: cancelSignal interrupts fetch() itself which rejects with raw JS DOMException(AbortError).
  _harness.setProperty(
    'fetchHandler'.toJS,
    globalContext.callMethod<JSAny?>(
      'eval'.toJS,
      r'''
      ((url, init) => new Promise((_, reject) => {
        if (init && init.signal) {
          init.signal.addEventListener('abort', () => {
            reject(new DOMException('The user aborted a request.', 'AbortError'));
          });
        }
      }))
      '''.toJS,
    ),
  );

  String? fetchCancelCode;
  int? fetchCancelStatus;
  final cancelB = Completer<void>();
  Timer(const Duration(milliseconds: 20), () {
    if (!cancelB.isCompleted) cancelB.complete();
  });
  try {
    await transport.downloadToSink(
      'GET',
      '/gbridge/v1/dl/fetch-cancel',
      _CollectingSink(),
      cancelSignal: cancelB.future,
    );
  } on GbridgeException catch (e) {
    fetchCancelCode = e.code;
    fetchCancelStatus = e.status;
  }

  // Case D: reader.read() resolves {done: true} on cancel (Chrome/Safari behavior) -> still gbridge/cancelled!
  _harness.setProperty(
    'fetchHandler'.toJS,
    globalContext.callMethod<JSAny?>(
      'eval'.toJS,
      r'''
      (() => {
        let calls = 0;
        let resolvePending = null;
        return Promise.resolve({
          status: 200,
          headers: { get: () => null },
          body: {
            getReader() {
              return {
                read() {
                  calls++;
                  if (calls === 1) {
                    return Promise.resolve({ done: false, value: new Uint8Array([9, 8, 7]) });
                  }
                  return new Promise((resolve) => { resolvePending = resolve; });
                },
                cancel() {
                  if (resolvePending) resolvePending({ done: true, value: undefined });
                  return Promise.resolve();
                },
              };
            },
          },
        });
      })
      '''.toJS,
    ),
  );
  String? readDoneAfterCancelCode;
  final cancelD = Completer<void>();
  try {
    await transport.downloadToSink(
      'GET',
      '/gbridge/v1/dl/read-done-cancel',
      _CollectingSink(),
      cancelSignal: cancelD.future,
      onProgress: (r, _) {
        if (r >= 3 && !cancelD.isCompleted) cancelD.complete();
      },
    );
  } on GbridgeException catch (e) {
    readDoneAfterCancelCode = e.code;
  }

  // Case E: maxBytes overflow without cancel MUST still throw 413 gbridge/response_too_large.
  _harness.setProperty(
    'fetchHandler'.toJS,
    globalContext.callMethod<JSAny?>(
      'eval'.toJS,
      r'''
      (() => Promise.resolve({
        status: 200,
        headers: { get: () => null },
        body: {
          getReader() {
            return {
              read() {
                return Promise.resolve({ done: false, value: new Uint8Array(20) });
              },
              cancel() { return Promise.resolve(); },
            };
          },
        },
      }))
      '''.toJS,
    ),
  );
  String? maxBytesCode;
  int? maxBytesStatus;
  try {
    await transport.downloadToSink(
      'GET',
      '/gbridge/v1/dl/too-large',
      _CollectingSink(),
      maxBytes: 10,
    );
  } on GbridgeException catch (e) {
    maxBytesCode = e.code;
    maxBytesStatus = e.status;
  }

  // Case C: transport.close() while reader.read() rejects with raw JS DOMException -> gbridge/client_closed.
  _harness.setProperty(
    'fetchHandler'.toJS,
    globalContext.callMethod<JSAny?>(
      'eval'.toJS,
      r'''
      (() => {
        let calls = 0;
        let rejectPending = null;
        globalThis.__REJECT_READER_FOR_CLOSE__ = () => {
          if (rejectPending) rejectPending(new DOMException('Stream aborted on close', 'AbortError'));
        };
        return Promise.resolve({
          status: 200,
          headers: { get: () => null },
          body: {
            getReader() {
              return {
                read() {
                  calls++;
                  if (calls === 1) {
                    return Promise.resolve({ done: false, value: new Uint8Array([5, 6]) });
                  }
                  return new Promise((_, reject) => { rejectPending = reject; });
                },
                cancel() { return Promise.resolve(); },
              };
            },
          },
        });
      })
      '''.toJS,
    ),
  );
  String? readClosedCode;
  int? readClosedStatus;
  try {
    await transport.downloadToSink(
      'GET',
      '/gbridge/v1/dl/read-closed',
      _CollectingSink(),
      onProgress: (r, _) {
        if (r >= 2) {
          transport.close();
          scheduleMicrotask(() {
            globalContext.callMethod<JSAny?>('__REJECT_READER_FOR_CLOSE__'.toJS);
          });
        }
      },
    );
  } on GbridgeException catch (e) {
    readClosedCode = e.code;
    readClosedStatus = e.status;
  }

  _finish({
    'ok': readCancelCode == 'gbridge/cancelled' &&
        readCancelStatus == 0 &&
        fetchCancelCode == 'gbridge/cancelled' &&
        fetchCancelStatus == 0 &&
        readClosedCode == 'gbridge/client_closed' &&
        readClosedStatus == 0 &&
        readDoneAfterCancelCode == 'gbridge/cancelled' &&
        maxBytesCode == 'gbridge/response_too_large' &&
        maxBytesStatus == 413,
    'readCancelCode': readCancelCode,
    'readCancelStatus': readCancelStatus,
    'fetchCancelCode': fetchCancelCode,
    'fetchCancelStatus': fetchCancelStatus,
    'readClosedCode': readClosedCode,
    'readClosedStatus': readClosedStatus,
    'readDoneAfterCancelCode': readDoneAfterCancelCode,
    'maxBytesCode': maxBytesCode,
    'maxBytesStatus': maxBytesStatus,
  });
}

Future<void> _runHeartbeatInboundActivityAndGraceRetry() async {
  _harness.callMethod<JSAny?>('reset'.toJS);
  _harness.callMethod<JSAny?>('enableVirtualClock'.toJS, 1700000000000.toJS);

  List<Map<String, Object?>> listTimers() {
    final raw = _harness.callMethod<JSArray<JSObject>>('listVirtualTimers'.toJS).toDart;
    return raw.map((t) {
      return <String, Object?>{
        'id': (t.getProperty<JSNumber>('id'.toJS)).toDartInt,
        'delay': (t.getProperty<JSNumber>('delay'.toJS)).toDartInt,
        'periodic': (t.getProperty<JSBoolean>('periodic'.toJS)).toDart,
      };
    }).toList();
  }

  final transport = GbridgeHttpTransport(
    HostEndpoint.http(baseUri: Uri.parse('https://app.example.test')),
  );
  final stream = GbridgeStreamClient(transport, autoReconnect: false);
  final connectFuture = stream.connect();
  await _pumpMicrotasks();
  final ws = _wsInstances().single;
  ws.callMethod<JSAny?>('emitOpen'.toJS);
  ws.callMethod<JSAny?>(
    'emitMessage'.toJS,
    jsonEncode({
      'op': 'welcome',
      'v': 1,
      'bootId': 'boot-hb',
      'latestSeq': 0,
      'resumed': false,
      'heartbeatMs': 8000,
      'pendingInteractions': const <Object>[],
    }).toJS,
  );
  await connectFuture;

  final periodicTimers = listTimers().where((t) => t['periodic'] == true).toList();
  final periodMs = periodicTimers.single['delay'] as int;

  // Step 1: Advance 8000ms -> heartbeat fires, sends ping, arms primary pong timer (4800ms).
  _harness.callMethod<JSAny?>('advanceClock'.toJS, 8000.toJS);
  _harness.callMethod<JSAny?>('drainDueTimers'.toJS);
  final pongTimer1 = listTimers().firstWhere((t) => t['periodic'] == false && t['delay'] == 4800);
  final primaryPongMs = pongTimer1['delay'] as int;
  final pongTimer1Id = pongTimer1['id'] as int;

  // Step 2: Deliver a valid inbound frame at +2000ms (recent inbound activity!),
  // then simulate browser background-tab timer coalescing by invoking the captured primary pong callback at +2800ms.
  _harness.callMethod<JSAny?>('advanceClock'.toJS, 2000.toJS);
  ws.callMethod<JSAny?>(
    'emitMessage'.toJS,
    jsonEncode({'op': 'event', 'seq': 1, 'channel': 'host', 'type': 'noop', 'data': {}}).toJS,
  );
  _harness.callMethod<JSAny?>('advanceClock'.toJS, 2800.toJS);
  _harness.callMethod<JSAny?>('fireCallbackEvenIfCancelled'.toJS, pongTimer1Id.toJS);
  final coalescedExemptPhase = stream.phase.name;
  final coalescedExemptRetryPings = _wsSent(ws)
      .map((r) => jsonDecode(r) as Map<String, dynamic>)
      .where((m) => m['op'] == 'ping' && (m['id']?.toString().startsWith('retry-') ?? false))
      .length;

  // Step 3: Next heartbeat at +3200ms (total 16000ms). Send malformed non-JSON frame at +2000ms.
  // Malformed frame MUST NOT update _lastInboundAtMs or cancel the pong timer!
  _harness.callMethod<JSAny?>('advanceClock'.toJS, 3200.toJS);
  _harness.callMethod<JSAny?>('drainDueTimers'.toJS);
  _harness.callMethod<JSAny?>('advanceClock'.toJS, 2000.toJS);
  ws.callMethod<JSAny?>('emitMessage'.toJS, 'not-valid-json{'.toJS);
  _harness.callMethod<JSAny?>('advanceClock'.toJS, 2800.toJS);
  _harness.callMethod<JSAny?>('drainDueTimers'.toJS);

  // First miss after malformed frame: must stay connected and send retry-... ping + arm 2700ms grace timer.
  final afterMalformedStillConnectedOnFirstMiss = stream.phase == ConnectionPhase.connected;
  final retryPingsAfterFirstMiss = _wsSent(ws)
      .map((r) => jsonDecode(r) as Map<String, dynamic>)
      .where((m) => m['op'] == 'ping' && (m['id']?.toString().startsWith('retry-') ?? false))
      .length;
  final retryTimer = listTimers().firstWhere((t) => t['periodic'] == false && t['delay'] == 2700);
  final retryGraceMs = retryTimer['delay'] as int;

  // Step 4: Valid inbound pong arrives during grace window -> rescues connection!
  _harness.callMethod<JSAny?>('advanceClock'.toJS, 1000.toJS);
  ws.callMethod<JSAny?>('emitMessage'.toJS, jsonEncode({'op': 'pong'}).toJS);
  _harness.callMethod<JSAny?>('advanceClock'.toJS, 2000.toJS);
  _harness.callMethod<JSAny?>('drainDueTimers'.toJS);
  final rescuedByInboundPhase = stream.phase.name;

  // Step 5: Blackholed socket (no inbound frame across primary 4800ms + grace 2700ms) -> disconnects!
  _harness.callMethod<JSAny?>('advanceClock'.toJS, 200.toJS); // reach t=24000 (next heartbeat tick)
  _harness.callMethod<JSAny?>('drainDueTimers'.toJS);
  _harness.callMethod<JSAny?>('advanceClock'.toJS, 4800.toJS); // primary pong timeout -> grace retry armed
  _harness.callMethod<JSAny?>('drainDueTimers'.toJS);
  final phaseBeforeGraceExpiry = stream.phase.name;
  _harness.callMethod<JSAny?>('advanceClock'.toJS, 2700.toJS); // grace timeout expires -> disconnect!
  _harness.callMethod<JSAny?>('drainDueTimers'.toJS);
  final phaseAfterGraceExpiry = stream.phase.name;
  final closeCountAfterBlackhole = _wsCloseCount(ws);

  _harness.callMethod<JSAny?>('disableVirtualClock'.toJS);
  await stream.dispose();
  transport.close();

  _finish({
    'ok': periodMs == 8000 &&
        primaryPongMs == 4800 &&
        retryGraceMs == 2700 &&
        coalescedExemptPhase == 'connected' &&
        coalescedExemptRetryPings == 0 &&
        afterMalformedStillConnectedOnFirstMiss &&
        retryPingsAfterFirstMiss == 1 &&
        rescuedByInboundPhase == 'connected' &&
        phaseBeforeGraceExpiry == 'connected' &&
        phaseAfterGraceExpiry == 'disconnected' &&
        closeCountAfterBlackhole >= 1,
    'periodMs': periodMs,
    'primaryPongMs': primaryPongMs,
    'retryGraceMs': retryGraceMs,
    'coalescedExemptPhase': coalescedExemptPhase,
    'coalescedExemptRetryPings': coalescedExemptRetryPings,
    'afterMalformedStillConnectedOnFirstMiss': afterMalformedStillConnectedOnFirstMiss,
    'retryPingSent': retryPingsAfterFirstMiss == 1,
    'rescuedByInboundPhase': rescuedByInboundPhase,
    'phaseBeforeGraceExpiry': phaseBeforeGraceExpiry,
    'phaseAfterGraceExpiry': phaseAfterGraceExpiry,
    'closeCountAfterBlackhole': closeCountAfterBlackhole,
  });
}
""";
