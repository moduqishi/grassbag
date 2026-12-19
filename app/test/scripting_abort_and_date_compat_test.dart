import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/ui_adapter/mini_app_io_io.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<({ScriptingEngine engine, MiniAppHostBridge bridge})> _createRuntime(
  String code, {
  String id = 'test-abort-date-compat',
  List<GbMiniAppPermission> grantedPermissions = const <GbMiniAppPermission>[
    GbMiniAppPermission.network,
  ],
  Future<bool> Function(GbMiniAppPermission perm, String? reason)?
      permissionOverrideForTest,
}) async {
  final pkg = GbMiniAppPackage(
    id: id,
    name: 'Abort & Date Compat Test',
    runtimeKind: GbMiniAppRuntimeKind.scripting,
    initialPage: 'index',
    pages: const {},
    entryFile: 'index.ts',
    files: <String, String>{'index.ts': code},
  );
  await GbMiniAppPermissionManager.instance.ensureLoaded();
  for (final p in grantedPermissions) {
    await GbMiniAppPermissionManager.instance.setGrant(id, p, GbPermissionGrant.granted);
  }
  final bridge = MiniAppHostBridge(
    package: pkg,
    persistKv: false,
    permissionOverrideForTest: permissionOverrideForTest,
  );
  final engine = ScriptingEngine(
    files: pkg.files,
    entryFile: pkg.entryFile,
    hostBindingsBuilder: bridge.buildBindings,
  );
  await bridge.hydrate();
  return (engine: engine, bridge: bridge);
}

Future<Object?> _invokeExported(
  ScriptingEngine engine,
  String fnName, [
  List<Object?> args = const <Object?>[],
]) async {
  final res = await engine.callExport(fnName, args: args);
  expect(engine.lastError, isNull);
  return res;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues({});
  });

  group('1. fetch(url, { signal }) true abort', () {
    test('pre-aborted signal rejects immediately without permission prompt or HTTP hit', () async {
      var serverHits = 0;
      var permCalls = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        serverHits++;
        req.response
          ..statusCode = 200
          ..write('ok');
        await req.response.close();
      });

      final url = 'http://127.0.0.1:${server.port}/pre-aborted';
      final rt = await _createRuntime(
        '''
export async function run(url: string) {
  let defaultErrName = '';
  try {
    await fetch(url, { signal: AbortSignal.abort() });
  } catch (e: any) {
    defaultErrName = e?.name ?? String(e);
  }

  let customReason = '';
  try {
    await fetch(url, { signal: AbortSignal.abort('custom-pre-abort') });
  } catch (e: any) {
    customReason = String(e);
  }

  return { defaultErrName, customReason };
}
''',
        id: 'test-fetch-pre-abort',
        grantedPermissions: const [],
        permissionOverrideForTest: (_, __) async {
          permCalls++;
          return true;
        },
      );
      addTearDown(() {
        rt.engine.dispose();
        rt.bridge.dispose();
      });

      final result = await _invokeExported(rt.engine, 'run', [url]) as Map;
      expect(result['defaultErrName'], 'AbortError');
      expect(result['customReason'], 'custom-pre-abort');
      expect(permCalls, 0);
      expect(serverHits, 0);
    });

    test('abort while awaiting permission confirmation immediately rejects fetch', () async {
      var serverHits = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        serverHits++;
        req.response
          ..statusCode = 200
          ..write('ok');
        await req.response.close();
      });

      final permPromptStarted = Completer<void>();
      final permDecision = Completer<bool>();
      final url = 'http://127.0.0.1:${server.port}/perm-wait';
      final rt = await _createRuntime(
        '''
export async function run(url: string) {
  const controller = new AbortController();
  setTimeout(() => controller.abort('cancelled-during-permission'), 40);
  const start = Date.now();
  try {
    await fetch(url, { signal: controller.signal });
    return { aborted: false };
  } catch (e: any) {
    return {
      aborted: true,
      reason: String(e),
      elapsedMs: Date.now() - start,
    };
  }
}
''',
        id: 'test-fetch-perm-abort',
        grantedPermissions: const [],
        permissionOverrideForTest: (_, __) {
          if (!permPromptStarted.isCompleted) permPromptStarted.complete();
          return permDecision.future;
        },
      );
      addTearDown(() {
        if (!permDecision.isCompleted) permDecision.complete(false);
        rt.engine.dispose();
        rt.bridge.dispose();
      });

      final result = await _invokeExported(rt.engine, 'run', [url]) as Map;
      expect(permPromptStarted.isCompleted, isTrue);
      expect(result['aborted'], isTrue);
      expect(result['reason'], 'cancelled-during-permission');
      expect((result['elapsedMs'] as num), lessThan(2000));
      expect(serverHits, 0);
    });

    test('in-flight hanging HTTP request is immediately aborted by controller.abort()', () async {
      final serverReceived = Completer<void>();
      final releaseServer = Completer<void>();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() {
        if (!releaseServer.isCompleted) releaseServer.complete();
        return server.close(force: true);
      });
      server.listen((req) async {
        if (!serverReceived.isCompleted) serverReceived.complete();
        // Hang without sending headers until test finishes.
        await releaseServer.future;
        try {
          req.response
            ..statusCode = 200
            ..write('too-late');
          await req.response.close();
        } catch (_) {}
      });

      final url = 'http://127.0.0.1:${server.port}/hang-headers';
      final rt = await _createRuntime(
        '''
export async function run(url: string) {
  const controller = new AbortController();
  setTimeout(() => controller.abort(), 80);
  const start = Date.now();
  try {
    await fetch(url, { signal: controller.signal, timeout: 15000 });
    return { aborted: false };
  } catch (e: any) {
    return {
      aborted: true,
      name: e?.name ?? '',
      elapsedMs: Date.now() - start,
      signalAborted: controller.signal.aborted,
    };
  }
}
''',
        id: 'test-fetch-inflight-abort',
      );
      addTearDown(() {
        rt.engine.dispose();
        rt.bridge.dispose();
      });

      final sw = Stopwatch()..start();
      final result = await _invokeExported(rt.engine, 'run', [url]) as Map;
      sw.stop();

      expect(serverReceived.isCompleted, isTrue);
      expect(result['aborted'], isTrue);
      expect(result['name'], 'AbortError');
      expect(result['signalAborted'], isTrue);
      expect(sw.elapsedMilliseconds, lessThan(3000));
    });

    test('in-flight hanging response body is immediately aborted with custom reason', () async {
      final releaseBody = Completer<void>();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() {
        if (!releaseBody.isCompleted) releaseBody.complete();
        return server.close(force: true);
      });
      server.listen((req) async {
        req.response.statusCode = 200;
        req.response.bufferOutput = false;
        req.response.write('partial-chunk-');
        await req.response.flush();
        await releaseBody.future;
        try {
          await req.response.close();
        } catch (_) {}
      });

      final url = 'http://127.0.0.1:${server.port}/hang-body';
      final rt = await _createRuntime(
        '''
export async function run(url: string) {
  const controller = new AbortController();
  setTimeout(() => controller.abort('body-stalled'), 80);
  try {
    await fetch(url, { signal: controller.signal, timeout: 15000 });
    return { aborted: false };
  } catch (e: any) {
    return { aborted: true, reason: String(e) };
  }
}
''',
        id: 'test-fetch-inflight-body-abort',
      );
      addTearDown(() {
        rt.engine.dispose();
        rt.bridge.dispose();
      });

      final sw = Stopwatch()..start();
      final result = await _invokeExported(rt.engine, 'run', [url]) as Map;
      sw.stop();

      expect(result['aborted'], isTrue);
      expect(result['reason'], 'body-stalled');
      expect(sw.elapsedMilliseconds, lessThan(3000));
    });

    test('in-flight hanging HTTP request is immediately aborted by AbortSignal.timeout(ms)', () async {
      final releaseServer = Completer<void>();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() {
        if (!releaseServer.isCompleted) releaseServer.complete();
        return server.close(force: true);
      });
      server.listen((req) async {
        await releaseServer.future;
        try {
          await req.response.close();
        } catch (_) {}
      });

      final url = 'http://127.0.0.1:${server.port}/hang-timeout';
      final rt = await _createRuntime(
        '''
export async function run(url: string) {
  const signal = AbortSignal.timeout(90);
  try {
    await fetch(url, { signal, timeout: 15000 });
    return { aborted: false };
  } catch (e: any) {
    return {
      aborted: true,
      name: e?.name ?? '',
      signalAborted: signal.aborted,
      reasonName: signal.reason?.name ?? '',
    };
  }
}
''',
        id: 'test-fetch-timeout-signal',
      );
      addTearDown(() {
        rt.engine.dispose();
        rt.bridge.dispose();
      });

      final sw = Stopwatch()..start();
      final result = await _invokeExported(rt.engine, 'run', [url]) as Map;
      sw.stop();

      expect(result['aborted'], isTrue);
      expect(result['name'], 'TimeoutError');
      expect(result['signalAborted'], isTrue);
      expect(result['reasonName'], 'TimeoutError');
      expect(sw.elapsedMilliseconds, lessThan(3000));
    });

    test('miniAppHttpFetch direct Dart API supports MiniAppAbortSignal in-flight abort', () async {
      final releaseServer = Completer<void>();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() {
        if (!releaseServer.isCompleted) releaseServer.complete();
        return server.close(force: true);
      });
      server.listen((req) async {
        await releaseServer.future;
        try {
          await req.response.close();
        } catch (_) {}
      });

      final signal = MiniAppAbortSignal();
      Timer(const Duration(milliseconds: 60), () => signal.abort(StateError('AbortError: manual-io-cancel')));

      final sw = Stopwatch()..start();
      await expectLater(
        miniAppHttpFetch(
          'http://127.0.0.1:${server.port}/direct-io',
          timeout: const Duration(seconds: 15),
          signal: signal,
        ),
        throwsA(isA<StateError>().having((e) => e.message, 'message', contains('manual-io-cancel'))),
      );
      sw.stop();
      expect(sw.elapsedMilliseconds, lessThan(3000));
    });
  });

  group('2. AbortSignal standard API & exception isolation', () {
    test('throwIfAborted, onabort, listener exception isolation, deduplication, and idempotency', () async {
      final rt = await _createRuntime(
        '''
export function run() {
  const controller = new AbortController();
  const { signal } = controller;

  // Not aborted yet -> throwIfAborted is a no-op
  signal.throwIfAborted();

  const order: string[] = [];
  const onabortHandler = (ev: any) => {
    order.push('onabort:' + ev.type + ':' + String(ev.reason));
    throw new Error('onabort boom');
  };
  signal.onabort = onabortHandler;
  const onabortReadable = signal.onabort === onabortHandler;

  const throwingListener = () => {
    order.push('listener1-throw');
    throw new Error('listener1 boom');
  };
  const dedupListener = (ev: any) => {
    order.push('listener2:' + String(ev.target === signal));
  };
  const removedListener = () => {
    order.push('should-not-run');
  };

  signal.addEventListener('abort', throwingListener);
  signal.addEventListener('abort', dedupListener);
  signal.addEventListener('abort', dedupListener); // duplicate must be ignored
  signal.addEventListener('abort', removedListener);
  signal.removeEventListener('abort', removedListener);

  controller.abort('stop-now');
  // Second abort must be a no-op (no duplicate firing, reason unchanged)
  controller.abort('second-reason');

  let thrownReason = '';
  try {
    signal.throwIfAborted();
  } catch (e: any) {
    thrownReason = String(e);
  }

  // Already-aborted signal: addEventListener does not retroactively fire
  let lateFired = false;
  signal.addEventListener('abort', () => { lateFired = true; });

  return {
    aborted: signal.aborted,
    reason: signal.reason,
    onabortReadable,
    order,
    thrownReason,
    lateFired,
  };
}
''',
        id: 'test-abort-signal-api',
      );
      addTearDown(() {
        rt.engine.dispose();
        rt.bridge.dispose();
      });

      final result = await _invokeExported(rt.engine, 'run') as Map;
      expect(result['aborted'], isTrue);
      expect(result['reason'], 'stop-now');
      expect(result['onabortReadable'], isTrue);
      expect(result['order'], <Object?>[
        'onabort:abort:stop-now',
        'listener1-throw',
        'listener2:true',
      ]);
      expect(result['thrownReason'], 'stop-now');
      expect(result['lateFired'], isFalse);
    });

    test('AbortSignal.any short-circuits pre-aborted signals and links live signals without leaking', () async {
      final rt = await _createRuntime(
        '''
export async function run() {
  // 1. Short-circuit when a source is already aborted
  const c0 = new AbortController();
  const preAborted = AbortSignal.abort('already-dead');
  const shortCircuit = AbortSignal.any([c0.signal, preAborted]);
  let shortThrown = '';
  try {
    shortCircuit.throwIfAborted();
  } catch (e: any) {
    shortThrown = String(e);
  }

  // 2. Live linking: first source to abort wins, subsequent source aborts are ignored
  const c1 = new AbortController();
  const c2 = new AbortController();
  const combined = AbortSignal.any([c1.signal, c2.signal]);
  let combinedFireCount = 0;
  combined.addEventListener('abort', () => { combinedFireCount++; });

  const beforeAborted = combined.aborted;
  c2.abort('c2-won');
  c1.abort('c1-late');

  // 3. AbortSignal.any with AbortSignal.timeout
  const c3 = new AbortController();
  const withTimeout = AbortSignal.any([c3.signal, AbortSignal.timeout(50)]);
  await new Promise((resolve) => setTimeout(resolve, 120));

  return {
    shortAborted: shortCircuit.aborted,
    shortReason: shortCircuit.reason,
    shortThrown,
    beforeAborted,
    combinedAborted: combined.aborted,
    combinedReason: combined.reason,
    combinedFireCount,
    timeoutAnyAborted: withTimeout.aborted,
    timeoutAnyReasonName: withTimeout.reason?.name ?? '',
  };
}
''',
        id: 'test-abort-signal-any',
      );
      addTearDown(() {
        rt.engine.dispose();
        rt.bridge.dispose();
      });

      final result = await _invokeExported(rt.engine, 'run') as Map;
      expect(result['shortAborted'], isTrue);
      expect(result['shortReason'], 'already-dead');
      expect(result['shortThrown'], 'already-dead');
      expect(result['beforeAborted'], isFalse);
      expect(result['combinedAborted'], isTrue);
      expect(result['combinedReason'], 'c2-won');
      expect(result['combinedFireCount'], 1);
      expect(result['timeoutAnyAborted'], isTrue);
      expect(result['timeoutAnyReasonName'], 'TimeoutError');
    });
  });

  group('3. Date standard API', () {
    test('UTC getters, UTC & local setters, getTimezoneOffset, and string/JSON formatters', () async {
      final rt = await _createRuntime(
        '''
export function run() {
  const d = new Date('2025-03-15T14:25:36.789Z');
  const utcGetters = {
    year: d.getUTCFullYear(),
    month: d.getUTCMonth(),
    date: d.getUTCDate(),
    day: d.getUTCDay(),
    hours: d.getUTCHours(),
    minutes: d.getUTCMinutes(),
    seconds: d.getUTCSeconds(),
    ms: d.getUTCMilliseconds(),
    time: d.getTime(),
    valueOf: d.valueOf(),
    tzOffset: d.getTimezoneOffset(),
    iso: d.toISOString(),
    json: d.toJSON(),
    jsonStringified: JSON.stringify({ d }),
    utcString: d.toUTCString(),
    gmtString: d.toGMTString(),
    dateString: d.toDateString(),
    timeString: d.toTimeString(),
    str: d.toString(),
  };

  // Mutable UTC setters (including multi-arg & rollover)
  d.setUTCFullYear(2026, 0, 31);
  d.setUTCMonth(1, 28); // Feb 28, 2026
  d.setUTCDate(29); // rolls over to Mar 1, 2026
  d.setUTCHours(23, 59, 58, 500);
  d.setUTCMinutes(59, 59, 999);
  d.setUTCSeconds(60, 0); // rolls over to Mar 2, 2026 00:00:00.000Z
  d.setUTCMilliseconds(123);
  const afterUtcSetters = d.toISOString();

  // Mutable local setters
  const local = new Date(2025, 4, 10, 8, 15, 30, 250);
  local.setFullYear(2027, 11, 25);
  local.setMonth(10, 20);
  local.setDate(21);
  local.setHours(9, 10, 11, 12);
  local.setMinutes(22, 33, 44);
  local.setSeconds(55, 66);
  local.setMilliseconds(77);
  const afterLocalSetters = {
    year: local.getFullYear(),
    month: local.getMonth(),
    date: local.getDate(),
    hours: local.getHours(),
    minutes: local.getMinutes(),
    seconds: local.getSeconds(),
    ms: local.getMilliseconds(),
  };

  // setTime & Date.parse round-trip
  const t = new Date(0);
  const retMs = t.setTime(Date.parse('Thu, 01 Jan 1970 00:00:01 GMT'));
  const copy = new Date(t);

  return {
    utcGetters,
    afterUtcSetters,
    afterLocalSetters,
    retMs,
    copyTime: copy.getTime(),
    dateOnlyUtcHour: new Date('2025-01-15').getUTCHours(),
  };
}
''',
        id: 'test-date-standard-api',
      );
      addTearDown(() {
        rt.engine.dispose();
        rt.bridge.dispose();
      });

      final result = await _invokeExported(rt.engine, 'run') as Map;
      final utc = result['utcGetters'] as Map;
      final expectedLocal = DateTime.utc(2025, 3, 15, 14, 25, 36, 789).toLocal();

      expect(utc['year'], 2025);
      expect(utc['month'], 2); // March is 2
      expect(utc['date'], 15);
      expect(utc['day'], 6); // Saturday
      expect(utc['hours'], 14);
      expect(utc['minutes'], 25);
      expect(utc['seconds'], 36);
      expect(utc['ms'], 789);
      expect(utc['time'], expectedLocal.millisecondsSinceEpoch);
      expect(utc['valueOf'], expectedLocal.millisecondsSinceEpoch);
      expect(utc['tzOffset'], -expectedLocal.timeZoneOffset.inMinutes);
      expect(utc['iso'], '2025-03-15T14:25:36.789Z');
      expect(utc['json'], '2025-03-15T14:25:36.789Z');
      expect(utc['jsonStringified'], '{"d":"2025-03-15T14:25:36.789Z"}');
      expect(utc['utcString'], 'Sat, 15 Mar 2025 14:25:36 GMT');
      expect(utc['gmtString'], 'Sat, 15 Mar 2025 14:25:36 GMT');
      expect(utc['dateString'], matches(RegExp(r'^[A-Z][a-z]{2} [A-Z][a-z]{2} \d{2} 2025$')));
      expect(utc['timeString'], matches(RegExp(r'^\d{2}:\d{2}:\d{2} GMT[+-]\d{4}')));
      expect(utc['str'], '${utc['dateString']} ${utc['timeString']}');

      expect(result['afterUtcSetters'], '2026-03-02T00:00:00.123Z');

      final local = result['afterLocalSetters'] as Map;
      expect(local['year'], 2027);
      expect(local['month'], 10);
      expect(local['date'], 21);
      expect(local['hours'], 9);
      expect(local['minutes'], 22);
      expect(local['seconds'], 55);
      expect(local['ms'], 77);

      expect(result['retMs'], 1000);
      expect(result['copyTime'], 1000);
      expect(result['dateOnlyUtcHour'], 0);
    });

    test('Invalid Date (NaN / unparseable string / out-of-range) edge cases', () async {
      final rt = await _createRuntime(
        '''
export function run() {
  const inv1 = new Date(NaN);
  const inv2 = new Date('not-a-valid-date');
  const inv3 = new Date(8.65e15);
  const parseBad = Date.parse('garbage');
  const utcBad = Date.UTC(2025, NaN);

  let isoErrorName = '';
  try {
    inv1.toISOString();
  } catch (e: any) {
    isoErrorName = e?.name ?? String(e);
  }

  // setDate on Invalid Date stays Invalid Date; setUTCFullYear recovers from Invalid Date
  const stayNan = inv2.setDate(10);
  const recoveredMs = inv2.setUTCFullYear(2025, 0, 2);

  return {
    timeIsNaN: Number.isNaN(inv1.getTime()),
    valueOfIsNaN: Number.isNaN(inv1.valueOf()),
    utcYearIsNaN: Number.isNaN(inv1.getUTCFullYear()),
    utcMonthIsNaN: Number.isNaN(inv1.getUTCMonth()),
    utcHoursIsNaN: Number.isNaN(inv1.getUTCHours()),
    tzOffsetIsNaN: Number.isNaN(inv1.getTimezoneOffset()),
    outOfRangeIsNaN: Number.isNaN(inv3.getTime()),
    parseBadIsNaN: Number.isNaN(parseBad),
    utcBadIsNaN: Number.isNaN(utcBad),
    toJson: inv1.toJSON(),
    jsonStringified: JSON.stringify({ d: inv1 }),
    toDateString: inv1.toDateString(),
    toTimeString: inv1.toTimeString(),
    toUTCString: inv1.toUTCString(),
    toStringVal: inv1.toString(),
    isoErrorName,
    stayNanIsNaN: Number.isNaN(stayNan),
    recoveredIso: inv2.toISOString(),
    recoveredValid: !Number.isNaN(recoveredMs),
  };
}
''',
        id: 'test-date-invalid-edge-cases',
      );
      addTearDown(() {
        rt.engine.dispose();
        rt.bridge.dispose();
      });

      final result = await _invokeExported(rt.engine, 'run') as Map;
      expect(result['timeIsNaN'], isTrue);
      expect(result['valueOfIsNaN'], isTrue);
      expect(result['utcYearIsNaN'], isTrue);
      expect(result['utcMonthIsNaN'], isTrue);
      expect(result['utcHoursIsNaN'], isTrue);
      expect(result['tzOffsetIsNaN'], isTrue);
      expect(result['outOfRangeIsNaN'], isTrue);
      expect(result['parseBadIsNaN'], isTrue);
      expect(result['utcBadIsNaN'], isTrue);
      expect(result['toJson'], isNull);
      expect(result['jsonStringified'], '{"d":null}');
      expect(result['toDateString'], 'Invalid Date');
      expect(result['toTimeString'], 'Invalid Date');
      expect(result['toUTCString'], 'Invalid Date');
      expect(result['toStringVal'], 'Invalid Date');
      expect(result['isoErrorName'], 'RangeError');
      expect(result['stayNanIsNaN'], isTrue);
      expect(result['recoveredValid'], isTrue);
      expect(result['recoveredIso'], '2025-01-02T00:00:00.000Z');
    });
  });
}
