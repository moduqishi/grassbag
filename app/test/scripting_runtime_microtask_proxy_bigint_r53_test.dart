import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/ui_adapter/scripting_runtime.dart';

ScriptingEngine _createBareEngine(
  String code, {
  Map<String, Object?> Function(ScriptingEngine)? hostBindingsBuilder,
}) {
  return ScriptingEngine(
    files: <String, String>{'index.ts': code},
    entryFile: 'index.ts',
    hostBindingsBuilder:
        hostBindingsBuilder ?? (_) => const <String, Object?>{},
  );
}

Future<Object?> _runExport(
  ScriptingEngine engine,
  String name, [
  List<Object?> args = const <Object?>[],
]) async {
  final res = await engine.callExport(name, args: args);
  expect(
    engine.lastError,
    isNull,
    reason: 'Unexpected script error: ${engine.lastError}',
  );
  return res;
}

void main() {
  group('R53-A2 (1): Microtask & Promise.then/catch/finally starvation guards & dispose short-circuit', () {
    test('queueMicrotask self-recursion trips circuit breaker without starving macrotask event loop', () async {
      final engine = _createBareEngine('''
let count = 0;
export function start() {
  function f() {
    count++;
    queueMicrotask(f);
  }
  f();
  return 'started';
}
export function getCount() {
  return count;
}
''');
      addTearDown(engine.dispose);

      final sw = Stopwatch()..start();
      final started = await engine.callExport('start');
      expect(started, 'started');

      // Macrotask must execute promptly (not starved by infinite microtasks).
      await Future<void>.delayed(const Duration(milliseconds: 20));
      sw.stop();

      expect(sw.elapsedMilliseconds, lessThan(2000));
      final count = await engine.callExport('getCount') as int;
      expect(count, greaterThan(0));
      expect(count, lessThanOrEqualTo(ScriptingEngine.maxMicrotasksPerTurn + 1));
      expect(engine.lastError, isNotNull);
      expect(engine.lastError, contains('微任务'));
      expect(engine.pendingMicrotaskCount, 0);
    });

    test('process.nextTick self-recursion trips circuit breaker without starving event loop', () async {
      final engine = _createBareEngine('''
let count = 0;
export function start() {
  function f() {
    count++;
    process.nextTick(f);
  }
  f();
  return 'started';
}
export function getCount() {
  return count;
}
''');
      addTearDown(engine.dispose);

      final sw = Stopwatch()..start();
      await engine.callExport('start');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      sw.stop();

      expect(sw.elapsedMilliseconds, lessThan(2000));
      final count = await engine.callExport('getCount') as int;
      expect(count, greaterThan(0));
      expect(count, lessThanOrEqualTo(ScriptingEngine.maxMicrotasksPerTurn + 1));
      expect(engine.lastError, contains('微任务'));
      expect(engine.pendingMicrotaskCount, 0);
    });

    test('queueMicrotask burst enqueue above maxPendingMicrotasks throws fatal ScriptingRuntimeError', () async {
      final engine = _createBareEngine('''
function syncBurst() {
  for (let i = 0; i < 6000; i++) {
    queueMicrotask(() => {});
  }
}

export function run() {
  try {
    syncBurst();
    return 'completed';
  } catch (e) {
    return 'swallowed:' + e;
  }
}
''');
      addTearDown(engine.dispose);

      final sw = Stopwatch()..start();
      await expectLater(
        engine.callExport('run'),
        throwsA(
          isA<ScriptingRuntimeError>().having(
            (e) => e.message,
            'message',
            contains('待执行微任务数量超过安全上限'),
          ),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      sw.stop();
      expect(sw.elapsedMilliseconds, lessThan(2000));
      expect(engine.pendingMicrotaskCount, 0);
    });

    test('Promise.resolve().then(p) self-recursion trips circuit breaker and rejects without starving event loop', () async {
      final engine = _createBareEngine('''
let awaitedCount = 0;
let detachedCount = 0;
let catchBypassCount = 0;
let finallyBypassCount = 0;

export async function runAwaited() {
  function p() {
    awaitedCount++;
    return Promise.resolve().then(p);
  }
  return await p();
}

export async function runCatchBypass() {
  function p() {
    catchBypassCount++;
    return Promise.reject('boom').catch(p);
  }
  return await p();
}

export async function runFinallyBypass() {
  function p() {
    finallyBypassCount++;
    return Promise.resolve().finally(p);
  }
  return await p();
}

export function startDetached() {
  function p() {
    detachedCount++;
    Promise.resolve().then(p);
  }
  p();
  return 'started';
}

export function getStats() {
  return { awaitedCount, detachedCount, catchBypassCount, finallyBypassCount };
}
''');
      addTearDown(engine.dispose);

      final sw = Stopwatch()..start();
      await expectLater(
        engine.callExport('runAwaited'),
        throwsA(
          isA<ScriptingRuntimeError>().having(
            (e) => e.message,
            'message',
            contains('单轮微任务执行次数超过安全上限'),
          ),
        ),
      );

      // Next macrotask resets the turn counter so subsequent tests run freshly.
      await Future<void>.delayed(const Duration(milliseconds: 20));

      await expectLater(
        engine.callExport('runCatchBypass'),
        throwsA(
          isA<ScriptingRuntimeError>().having(
            (e) => e.message,
            'message',
            contains('单轮微任务执行次数超过安全上限'),
          ),
        ),
      );

      await Future<void>.delayed(const Duration(milliseconds: 20));

      await expectLater(
        engine.callExport('runFinallyBypass'),
        throwsA(
          isA<ScriptingRuntimeError>().having(
            (e) => e.message,
            'message',
            contains('单轮微任务执行次数超过安全上限'),
          ),
        ),
      );

      await Future<void>.delayed(const Duration(milliseconds: 20));

      await engine.callExport('startDetached');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      sw.stop();

      expect(sw.elapsedMilliseconds, lessThan(3000));
      final stats = await engine.callExport('getStats') as Map;
      expect(stats['awaitedCount'], lessThanOrEqualTo(ScriptingEngine.maxMicrotasksPerTurn + 1));
      expect(stats['catchBypassCount'], lessThanOrEqualTo(ScriptingEngine.maxMicrotasksPerTurn + 1));
      expect(stats['finallyBypassCount'], lessThanOrEqualTo(ScriptingEngine.maxMicrotasksPerTurn + 1));
      expect(stats['detachedCount'], greaterThan(0));
      expect(stats['detachedCount'], lessThanOrEqualTo(ScriptingEngine.maxMicrotasksPerTurn + 1));
      expect(engine.pendingMicrotaskCount, 0);
    });

    test('dispose() short-circuits queued queueMicrotask, process.nextTick, and Promise callbacks', () async {
      final hits = <String>[];
      late final ScriptingEngine engine;
      engine = _createBareEngine(
        '''
function scheduleAndDisposeSync() {
  queueMicrotask(() => recordHit('queueMicrotask'));
  process.nextTick(() => recordHit('nextTick'));
  Promise.resolve(1).then(() => recordHit('promise.then'));
  Promise.reject('err').catch(() => recordHit('promise.catch'));
  Promise.resolve(2).finally(() => recordHit('promise.finally'));
  disposeNow();
  return 'scheduled';
}

export function scheduleAll() {
  return scheduleAndDisposeSync();
}
''',
        hostBindingsBuilder: (_) => <String, Object?>{
          'recordHit': ScriptingHostFunction.sync((a) {
            hits.add(a.firstOrNull?.toString() ?? '');
            return null;
          }),
          'disposeNow': ScriptingHostFunction.sync((_) {
            engine.dispose();
            return null;
          }),
        },
      );

      final res = await _runExport(engine, 'scheduleAll');
      expect(res, 'scheduled');

      // Let all already-enqueued Dart microtasks & timers flush.
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(hits, isEmpty);
      expect(engine.pendingMicrotaskCount, 0);
    });

    test('legitimate microtask & Promise chains work normally across multiple macrotask turns', () async {
      final engine = _createBareEngine('''
export async function runValidChains() {
  const order = [];
  await new Promise((resolve) => {
    queueMicrotask(() => {
      order.push('m1');
      queueMicrotask(() => {
        order.push('m2');
        resolve(null);
      });
    });
  });

  let chained = Promise.resolve(0);
  for (let i = 0; i < 100; i++) {
    chained = chained.then((v) => v + 1);
  }
  const chainSum = await chained;

  const recovered = await Promise.reject('oops')
    .catch((e) => 'caught:' + e)
    .finally(() => order.push('finally'));

  // Across 3 macrotask turns, run 1000 microtasks each (3000 total > 2048 per-turn cap).
  let totalCrossTurn = 0;
  for (let turn = 0; turn < 3; turn++) {
    await new Promise((resolve) => {
      setTimeout(() => {
        let p = Promise.resolve();
        for (let i = 0; i < 1000; i++) {
          p = p.then(() => { totalCrossTurn++; });
        }
        p.then(() => resolve(null));
      }, 0);
    });
  }

  return { order, chainSum, recovered, totalCrossTurn };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'runValidChains') as Map;
      expect(res['order'], ['m1', 'm2', 'finally']);
      expect(res['chainSum'], 100);
      expect(res['recovered'], 'caught:oops');
      expect(res['totalCrossTurn'], 3000);
      expect(engine.pendingMicrotaskCount, 0);
    });
  });

  group('R53-A2 (2): Deep _ScProxy chains & cyclic trap forwarding DoS guards', () {
    test('rejects Proxy nesting beyond depth 64 with JS RangeError while allowing valid chains up to 64', () async {
      final engine = _createBareEngine('''
function catchName(fn) {
  try {
    fn();
    return null;
  } catch (e) {
    return e && e.name ? e.name : String(e);
  }
}

export function run() {
  let obj = { a: 42, b: 1 };
  let p = obj;
  for (let i = 0; i < 64; i++) {
    p = new Proxy(p, {});
  }
  const okGet = p.a;
  p.c = 99;
  const okSet = obj.c;
  const okHas = 'a' in p;
  const okHasOwn = Object.hasOwn(p, 'a');
  const okKeys = Object.keys(p);
  const okReflectGet = Reflect.get(p, 'a');
  const okReflectSet = Reflect.set(p, 'd', 7);
  const okReflectHas = Reflect.has(p, 'd');
  const okDelete = Reflect.deleteProperty(p, 'b');
  const okDefine = Reflect.defineProperty(p, 'e', { value: 5, enumerable: true });
  const okDesc = Object.getOwnPropertyDescriptor(p, 'e')?.value;

  const errDepthTarget = catchName(() => new Proxy(p, {}));
  const errDepthRevocable = catchName(() => Proxy.revocable(p, {}));

  let h = {};
  for (let i = 0; i < 64; i++) {
    h = new Proxy(h, {});
  }
  const errDepthHandler = catchName(() => new Proxy({}, h));

  // Deep function proxy typeof unwrap remains safe
  let fn = (x) => x + 1;
  for (let i = 0; i < 16; i++) {
    fn = new Proxy(fn, {});
  }
  const okFnTypeof = typeof fn;
  const okFnCall = fn(10);

  return {
    okGet,
    okSet,
    okHas,
    okHasOwn,
    okKeys,
    okReflectGet,
    okReflectSet,
    okReflectHas,
    okDelete,
    okDefine,
    okDesc,
    errDepthTarget,
    errDepthRevocable,
    errDepthHandler,
    okFnTypeof,
    okFnCall,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['okGet'], 42);
      expect(res['okSet'], 99);
      expect(res['okHas'], isTrue);
      expect(res['okHasOwn'], isTrue);
      expect(res['okKeys'], ['a', 'b', 'c']);
      expect(res['okReflectGet'], 42);
      expect(res['okReflectSet'], isTrue);
      expect(res['okReflectHas'], isTrue);
      expect(res['okDelete'], isTrue);
      expect(res['okDefine'], isTrue);
      expect(res['okDesc'], 5);
      expect(res['errDepthTarget'], 'RangeError');
      expect(res['errDepthRevocable'], 'RangeError');
      expect(res['errDepthHandler'], 'RangeError');
      expect(res['okFnTypeof'], 'function');
      expect(res['okFnCall'], 11);
    });

    test('intercepts cyclic / self-recursive Proxy traps without host StackOverflowError', () async {
      final engine = _createBareEngine('''
function catchName(fn) {
  try {
    fn();
    return null;
  } catch (e) {
    return e && e.name ? e.name : String(e);
  }
}

export function run() {
  // Mutual get trap cycle
  let g2;
  const g1 = new Proxy({}, { get(t, k) { return g2[k]; } });
  g2 = new Proxy({}, { get(t, k) { return g1[k]; } });
  const errMutualGet = catchName(() => g1.x);

  // Self-recursive receiver get
  const selfGet = new Proxy({}, { get(t, k, r) { return Reflect.get(r, k); } });
  const errSelfGet = catchName(() => selfGet.x);

  // Mutual set trap cycle
  let s2;
  const s1 = new Proxy({}, { set(t, k, v) { s2[k] = v; return true; } });
  s2 = new Proxy({}, { set(t, k, v) { s1[k] = v; return true; } });
  const errMutualSet = catchName(() => { s1.x = 1; });

  // Mutual has / in trap cycle
  let h2;
  const h1 = new Proxy({}, { has(t, k) { return k in h2; } });
  h2 = new Proxy({}, { has(t, k) { return Reflect.has(h1, k); } });
  const errMutualHas = catchName(() => ('x' in h1));

  // Mutual deleteProperty trap cycle
  let d2;
  const d1 = new Proxy({}, { deleteProperty(t, k) { return Reflect.deleteProperty(d2, k); } });
  d2 = new Proxy({}, { deleteProperty(t, k) { return Reflect.deleteProperty(d1, k); } });
  const errMutualDelete = catchName(() => Reflect.deleteProperty(d1, 'x'));

  // Mutual ownKeys trap cycle
  let k2;
  const k1 = new Proxy({}, { ownKeys() { return Reflect.ownKeys(k2); } });
  k2 = new Proxy({}, { ownKeys() { return Reflect.ownKeys(k1); } });
  const errMutualOwnKeys = catchName(() => Object.keys(k1));

  // Mutual defineProperty trap cycle
  let dp2;
  const dp1 = new Proxy({}, { defineProperty(t, k, desc) { return Reflect.defineProperty(dp2, k, desc); } });
  dp2 = new Proxy({}, { defineProperty(t, k, desc) { return Reflect.defineProperty(dp1, k, desc); } });
  const errMutualDefine = catchName(() => Reflect.defineProperty(dp1, 'x', { value: 1 }));

  // Mutual getOwnPropertyDescriptor trap cycle
  let gd2;
  const gd1 = new Proxy({}, { getOwnPropertyDescriptor(t, k) { return Object.getOwnPropertyDescriptor(gd2, k); } });
  gd2 = new Proxy({}, { getOwnPropertyDescriptor(t, k) { return Object.getOwnPropertyDescriptor(gd1, k); } });
  const errMutualGetDesc = catchName(() => Object.getOwnPropertyDescriptor(gd1, 'x'));

  // Self-recursive apply trap
  const ap = new Proxy(() => {}, { apply(t, th, args) { return ap(...args); } });
  const errSelfApply = catchName(() => ap(1));

  // Self-recursive construct trap
  const Ctor = new Proxy(function() {}, { construct(t, args) { return new Ctor(...args); } });
  const errSelfConstruct = catchName(() => new Ctor());

  // Proxy-as-handler self-recursive get
  const selfHandler = new Proxy({}, { get(t, k) { return selfHandler[k]; } });
  const proxiedByHandler = new Proxy({}, selfHandler);
  const errHandlerCycle = catchName(() => proxiedByHandler.x);

  return {
    errMutualGet,
    errSelfGet,
    errMutualSet,
    errMutualHas,
    errMutualDelete,
    errMutualOwnKeys,
    errMutualDefine,
    errMutualGetDesc,
    errSelfApply,
    errSelfConstruct,
    errHandlerCycle,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      for (final entry in res.entries) {
        expect(entry.value, 'RangeError', reason: 'Expected RangeError for ${entry.key}');
      }
    });
  });

  group('R53-A2 (3): Proxy constructor semantics & Promise combinator bounds', () {
    test('Proxy and Proxy.revocable reject primitive targets/handlers and revoked proxies, and observe live handler mutations', () async {
      final engine = _createBareEngine('''
function catchName(fn) {
  try {
    fn();
    return null;
  } catch (e) {
    return e && e.name ? e.name : String(e);
  }
}

export function run() {
  // Primitive target rejections
  const errNullTarget = catchName(() => new Proxy(null, {}));
  const errUndefTarget = catchName(() => new Proxy(undefined, {}));
  const errNumTarget = catchName(() => new Proxy(123, {}));
  const errStrTarget = catchName(() => new Proxy('abc', {}));
  const errBoolTarget = catchName(() => new Proxy(true, {}));
  const errBigIntTarget = catchName(() => new Proxy(BigInt('18446744073709551616'), {}));

  // Primitive handler rejections
  const errNullHandler = catchName(() => new Proxy({}, null));
  const errNumHandler = catchName(() => new Proxy({}, 42));
  const errStrHandler = catchName(() => new Proxy({}, 'handler'));
  const errBoolHandler = catchName(() => new Proxy({}, false));
  const errBigIntHandler = catchName(() => new Proxy({}, BigInt('18446744073709551616')));

  // Proxy.revocable primitive rejections
  const errRevNumTarget = catchName(() => Proxy.revocable(123, {}));
  const errRevStrHandler = catchName(() => Proxy.revocable({}, 'bad'));

  // Revoked proxy as target or handler
  const r = Proxy.revocable({}, {});
  r.revoke();
  const errRevokedTarget = catchName(() => new Proxy(r.proxy, {}));
  const errRevokedHandler = catchName(() => new Proxy({}, r.proxy));

  // Non-primitive target/handler allowed (Array, Function)
  const arrProxy = new Proxy([10, 20], []);
  const fnProxy = new Proxy((x) => x * 2, () => {});
  const okArrHandler = arrProxy[1];
  const okFnHandler = fnProxy(7);

  // Live handler mutation on new Proxy
  const target = { a: 1, b: 2 };
  const handler = {};
  const p = new Proxy(target, handler);
  const beforeGet = p.a;
  handler.get = (t, k) => (k === 'a' ? 100 : t[k]);
  const afterAddGet = p.a;
  handler.set = (t, k, v) => {
    t[k] = v * 10;
    return true;
  };
  p.b = 3;
  const afterAddSet = target.b;
  handler.has = (t, k) => k === 'virtual';
  const afterAddHas = ('virtual' in p) && !('a' in p);
  handler.get = undefined;
  const afterRemoveGet = p.a;

  // Live handler mutation on Proxy.revocable
  const revHandler = {};
  const rev = Proxy.revocable({ x: 5 }, revHandler);
  const revBefore = rev.proxy.x;
  revHandler.get = () => 55;
  const revAfter = rev.proxy.x;
  rev.revoke();
  const revAfterRevoke = catchName(() => rev.proxy.x);

  return {
    errNullTarget,
    errUndefTarget,
    errNumTarget,
    errStrTarget,
    errBoolTarget,
    errBigIntTarget,
    errNullHandler,
    errNumHandler,
    errStrHandler,
    errBoolHandler,
    errBigIntHandler,
    errRevNumTarget,
    errRevStrHandler,
    errRevokedTarget,
    errRevokedHandler,
    okArrHandler,
    okFnHandler,
    beforeGet,
    afterAddGet,
    afterAddSet,
    afterAddHas,
    afterRemoveGet,
    revBefore,
    revAfter,
    revAfterRevoke,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      for (final key in [
        'errNullTarget',
        'errUndefTarget',
        'errNumTarget',
        'errStrTarget',
        'errBoolTarget',
        'errBigIntTarget',
        'errNullHandler',
        'errNumHandler',
        'errStrHandler',
        'errBoolHandler',
        'errBigIntHandler',
        'errRevNumTarget',
        'errRevStrHandler',
        'errRevokedTarget',
        'errRevokedHandler',
        'revAfterRevoke',
      ]) {
        expect(res[key], 'TypeError', reason: 'Expected TypeError for $key');
      }
      expect(res['okArrHandler'], 20);
      expect(res['okFnHandler'], 14);
      expect(res['beforeGet'], 1);
      expect(res['afterAddGet'], 100);
      expect(res['afterAddSet'], 30);
      expect(res['afterAddHas'], isTrue);
      expect(res['afterRemoveGet'], 1);
      expect(res['revBefore'], 5);
      expect(res['revAfter'], 55);
    });

    test('Promise.all / allSettled / race / any reject oversized iterables with JS RangeError without OOM', () async {
      final oversizedHostList = List<Object?>.filled(65537, 1);
      final engine = _createBareEngine(
        '''
async function catchAsyncName(p) {
  try {
    await p;
    return null;
  } catch (e) {
    return e && e.name ? e.name : String(e);
  }
}

export async function run() {
  const bigStr = 'a'.repeat(70000);
  const bigBytes = new Uint8Array(70000);
  const infiniteIterable = {
    [Symbol.iterator]() {
      return {
        next() { return { value: 1, done: false }; },
      };
    },
  };

  const errAllArr = await catchAsyncName(Promise.all(oversizedHostList));
  const errAllSettledArr = await catchAsyncName(Promise.allSettled(oversizedHostList));
  const errRaceArr = await catchAsyncName(Promise.race(oversizedHostList));
  const errAnyArr = await catchAsyncName(Promise.any(oversizedHostList));

  const errAllStr = await catchAsyncName(Promise.all(bigStr));
  const errAllBytes = await catchAsyncName(Promise.all(bigBytes));
  const errRaceIter = await catchAsyncName(Promise.race(infiniteIterable));

  // Valid combinators remain intact
  const okAll = await Promise.all([Promise.resolve(1), 2, Promise.resolve(3)]);
  const okSettled = await Promise.allSettled([Promise.resolve('ok'), Promise.reject('no')]);
  const okRace = await Promise.race([
    Promise.resolve('first'),
    new Promise((resolve) => setTimeout(() => resolve('second'), 20)),
  ]);
  const okAny = await Promise.any([Promise.reject('e1'), Promise.resolve('win')]);

  return {
    errAllArr,
    errAllSettledArr,
    errRaceArr,
    errAnyArr,
    errAllStr,
    errAllBytes,
    errRaceIter,
    okAll,
    okSettled,
    okRace,
    okAny,
  };
}
''',
        hostBindingsBuilder: (_) => <String, Object?>{
          'oversizedHostList': oversizedHostList,
        },
      );
      addTearDown(engine.dispose);

      final sw = Stopwatch()..start();
      final res = await _runExport(engine, 'run') as Map;
      sw.stop();

      expect(sw.elapsedMilliseconds, lessThan(3000));
      expect(res['errAllArr'], 'RangeError');
      expect(res['errAllSettledArr'], 'RangeError');
      expect(res['errRaceArr'], 'RangeError');
      expect(res['errAnyArr'], 'RangeError');
      expect(res['errAllStr'], 'RangeError');
      expect(res['errAllBytes'], 'RangeError');
      expect(res['errRaceIter'], 'RangeError');
      expect(res['okAll'], [1, 2, 3]);
      expect(res['okSettled'], [
        {'status': 'fulfilled', 'value': 'ok'},
        {'status': 'rejected', 'reason': 'no'},
      ]);
      expect(res['okRace'], 'first');
      expect(res['okAny'], 'win');
    });

    test('repeated Promise.all loops count steps and exhaust _maxSteps', () async {
      final hostBatch = List<Object?>.filled(5000, 1);
      final engine = _createBareEngine(
        '''
export function run() {
  for (let i = 0; i < 200; i++) {
    Promise.all(hostBatch);
  }
  return 'done';
}
''',
        hostBindingsBuilder: (_) => <String, Object?>{
          'hostBatch': hostBatch,
        },
      );
      addTearDown(engine.dispose);

      await expectLater(
        engine.callExport('run'),
        throwsA(
          isA<ScriptingRuntimeError>().having(
            (e) => e.message,
            'message',
            contains('脚本执行步数超过安全上限'),
          ),
        ),
      );
    });
  });

  group('R53-A2 (4): BigInt >64-bit parsing, SyntaxError, asUintN/asIntN & arithmetic', () {
    test('parses >64-bit decimal, 0x/0b/0o strings, whitespace, signs, and throws SyntaxError / RangeError properly', () async {
      final engine = _createBareEngine('''
function catchName(fn) {
  try {
    fn();
    return null;
  } catch (e) {
    return e && e.name ? e.name : String(e);
  }
}

export function run() {
  const pow64 = BigInt('18446744073709551616');
  const negPow64 = BigInt('  -18446744073709551616  ');
  const posDec = BigInt('  +123456789012345678901234567890  ');
  const emptyWs = BigInt('   \\t\\n ');
  const hexPow64 = BigInt('  0x10000000000000000  ');
  const hexUpper = BigInt('0XFF');
  const binVal = BigInt('0b101010');
  const binPow64 = BigInt('0B1' + '0'.repeat(64));
  const octVal = BigInt('0o777');
  const octPow64 = BigInt('0O2000000000000000000000');
  const boolTrue = BigInt(true);
  const boolFalse = BigInt(false);

  // Invalid strings -> SyntaxError (never silently 0!)
  const errAlpha = catchName(() => BigInt('abc'));
  const errFloat = catchName(() => BigInt('12.34'));
  const errSci = catchName(() => BigInt('1e5'));
  const errSuffixN = catchName(() => BigInt('123n'));
  const errEmptyHex = catchName(() => BigInt('0x'));
  const errEmptyBin = catchName(() => BigInt('0b'));
  const errEmptyOct = catchName(() => BigInt('0o'));
  const errBadBin = catchName(() => BigInt('0b102'));
  const errBadOct = catchName(() => BigInt('0o89'));
  const errBadHex = catchName(() => BigInt('0x1g'));
  const errSignedHex = catchName(() => BigInt('-0x10'));
  const errLonePlus = catchName(() => BigInt('+'));
  const errLoneMinus = catchName(() => BigInt('-'));

  // Bit-width DoS caps -> RangeError
  const errHugeDec = catchName(() => BigInt('9'.repeat(20000)));
  const errHugeHex = catchName(() => BigInt('0x' + 'f'.repeat(16385)));
  const errHugeBin = catchName(() => BigInt('0b' + '1'.repeat(65537)));

  // Exact arithmetic & operators on >64-bit BigInt
  const addRes = (pow64 + BigInt(1)).toString();
  const subRes = (pow64 - BigInt(1)).toString();
  const mulRes = (pow64 * BigInt(2)).toString();
  const divRes = (pow64 / BigInt(2)).toString();
  const modRes = pow64 % BigInt(10);
  const bitOrRes = (pow64 | BigInt(1)).toString();
  const bitAndRes = pow64 & BigInt('0xff');
  const bitXorRes = (pow64 ^ BigInt(1)).toString();
  const shrRes = (pow64 >> BigInt(1)).toString();
  const shlRes = (pow64 << BigInt(1)).toString();
  const negUnary = (-pow64).toString();
  const eqStrict = pow64 === hexPow64 && pow64 === binPow64 && pow64 === octPow64;
  const eqLoose = pow64 == '18446744073709551616';
  const cmpGt = pow64 > BigInt('9223372036854775807');
  const cmpLt = negPow64 < 0;
  const hexOut = pow64.toString(16);
  const typeOfBig = typeof pow64;
  const strConcat = pow64 + '!';
  const jsonErr = catchName(() => JSON.stringify(pow64));
  const divZeroErr = catchName(() => pow64 / BigInt(0));
  const hugePowErr = catchName(() => pow64 ** BigInt(2000));
  const hugeShiftErr = catchName(() => pow64 << BigInt(70000));

  return {
    pow64: pow64.toString(),
    negPow64: negPow64.toString(),
    posDec: posDec.toString(),
    emptyWs,
    hexUpper,
    binVal,
    octVal,
    boolTrue,
    boolFalse,
    errAlpha,
    errFloat,
    errSci,
    errSuffixN,
    errEmptyHex,
    errEmptyBin,
    errEmptyOct,
    errBadBin,
    errBadOct,
    errBadHex,
    errSignedHex,
    errLonePlus,
    errLoneMinus,
    errHugeDec,
    errHugeHex,
    errHugeBin,
    addRes,
    subRes,
    mulRes,
    divRes,
    modRes,
    bitOrRes,
    bitAndRes,
    bitXorRes,
    shrRes,
    shlRes,
    negUnary,
    eqStrict,
    eqLoose,
    cmpGt,
    cmpLt,
    hexOut,
    typeOfBig,
    strConcat,
    jsonErr,
    divZeroErr,
    hugePowErr,
    hugeShiftErr,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['pow64'], '18446744073709551616');
      expect(res['negPow64'], '-18446744073709551616');
      expect(res['posDec'], '123456789012345678901234567890');
      expect(res['emptyWs'], 0);
      expect(res['hexUpper'], 255);
      expect(res['binVal'], 42);
      expect(res['octVal'], 511);
      expect(res['boolTrue'], 1);
      expect(res['boolFalse'], 0);

      for (final key in [
        'errAlpha',
        'errFloat',
        'errSci',
        'errSuffixN',
        'errEmptyHex',
        'errEmptyBin',
        'errEmptyOct',
        'errBadBin',
        'errBadOct',
        'errBadHex',
        'errSignedHex',
        'errLonePlus',
        'errLoneMinus',
      ]) {
        expect(res[key], 'SyntaxError', reason: 'Expected SyntaxError for $key');
      }

      expect(res['errHugeDec'], 'RangeError');
      expect(res['errHugeHex'], 'RangeError');
      expect(res['errHugeBin'], 'RangeError');

      expect(res['addRes'], '18446744073709551617');
      expect(res['subRes'], '18446744073709551615');
      expect(res['mulRes'], '36893488147419103232');
      expect(res['divRes'], '9223372036854775808');
      expect(res['modRes'], 6);
      expect(res['bitOrRes'], '18446744073709551617');
      expect(res['bitAndRes'], 0);
      expect(res['bitXorRes'], '18446744073709551617');
      expect(res['shrRes'], '9223372036854775808');
      expect(res['shlRes'], '36893488147419103232');
      expect(res['negUnary'], '-18446744073709551616');
      expect(res['eqStrict'], isTrue);
      expect(res['eqLoose'], isTrue);
      expect(res['cmpGt'], isTrue);
      expect(res['cmpLt'], isTrue);
      expect(res['hexOut'], '10000000000000000');
      expect(res['typeOfBig'], 'bigint');
      expect(res['strConcat'], '18446744073709551616!');
      expect(res['jsonErr'], 'TypeError');
      expect(res['divZeroErr'], 'RangeError');
      expect(res['hugePowErr'], 'RangeError');
      expect(res['hugeShiftErr'], 'RangeError');
    });

    test('BigInt.asUintN and BigInt.asIntN support 0, 64, 128+ bits accurately without 63-bit clamp bug', () async {
      final engine = _createBareEngine('''
function catchName(fn) {
  try {
    fn();
    return null;
  } catch (e) {
    return e && e.name ? e.name : String(e);
  }
}

export function run() {
  const uint0 = BigInt.asUintN(0, -1);
  const uint1 = BigInt.asUintN(1, -1);
  const uint64Neg1 = BigInt.asUintN(64, -1);
  const uint64Wrap = BigInt.asUintN(64, BigInt('0x10000000000000001'));
  const uint128Neg1 = BigInt.asUintN(128, -1);

  const int0 = BigInt.asIntN(0, -1);
  const int1 = BigInt.asIntN(1, 1);
  const int64MaxUint = BigInt.asIntN(64, BigInt('0xffffffffffffffff'));
  const int64Min = BigInt.asIntN(64, BigInt('0x8000000000000000'));
  const int64Max = BigInt.asIntN(64, BigInt('0x7fffffffffffffff'));
  const int64Wrap = BigInt.asIntN(64, BigInt('0x10000000000000000'));
  const int128Neg1 = BigInt.asIntN(128, BigInt('0x' + 'f'.repeat(32)));
  const int128Min = BigInt.asIntN(128, BigInt('0x8' + '0'.repeat(31)));

  const errUintHugeBits = catchName(() => BigInt.asUintN(1000000, -1));
  const errIntHugeBits = catchName(() => BigInt.asIntN(1000000, -1));
  const errUintBadStr = catchName(() => BigInt.asUintN(64, 'not-a-bigint'));

  return {
    uint0,
    uint1,
    uint64Neg1Dec: uint64Neg1.toString(),
    uint64Neg1Hex: uint64Neg1.toString(16),
    uint64Wrap,
    uint128Neg1Dec: uint128Neg1.toString(),
    int0,
    int1,
    int64MaxUint,
    int64Min: int64Min.toString(),
    int64Max: int64Max.toString(),
    int64Wrap,
    int128Neg1,
    int128Min: int128Min.toString(),
    errUintHugeBits,
    errIntHugeBits,
    errUintBadStr,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['uint0'], 0);
      expect(res['uint1'], 1);
      expect(res['uint64Neg1Dec'], '18446744073709551615');
      expect(res['uint64Neg1Hex'], 'ffffffffffffffff');
      expect(res['uint64Wrap'], 1);
      expect(res['uint128Neg1Dec'], '340282366920938463463374607431768211455');
      expect(res['int0'], 0);
      expect(res['int1'], -1);
      expect(res['int64MaxUint'], -1);
      expect(res['int64Min'], '-9223372036854775808');
      expect(res['int64Max'], '9223372036854775807');
      expect(res['int64Wrap'], 0);
      expect(res['int128Neg1'], -1);
      expect(res['int128Min'], '-170141183460469231731687303715884105728');
      expect(res['errUintHugeBits'], 'RangeError');
      expect(res['errIntHugeBits'], 'RangeError');
      expect(res['errUintBadStr'], 'SyntaxError');
    });
  });
}
