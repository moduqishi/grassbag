import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/ui_adapter/scripting_runtime.dart';

ScriptingEngine _createBareEngine(String code) {
  return ScriptingEngine(
    files: <String, String>{'index.ts': code},
    entryFile: 'index.ts',
    hostBindingsBuilder: (_) => const <String, Object?>{},
  );
}

Future<Object?> _runExport(
  ScriptingEngine engine,
  String name, [
  List<Object?> args = const <Object?>[],
]) async {
  final res = await engine.callExport(name, args: args);
  expect(engine.lastError, isNull, reason: 'Unexpected script error: ${engine.lastError}');
  return res;
}

void main() {
  group('R38-A2 (1): Math.* ECMA-262 ToNumber, atan2, tanh & hypot semantics', () {
    test('Math.* uses ToNumber coercion (NaN for missing/non-numeric strings) and preserves imul/clz32/min/max bounds', () async {
      final engine = _createBareEngine('''
export function run() {
  return {
    absEmpty: Number.isNaN(Math.abs()),
    absStr: Number.isNaN(Math.abs("abc")),
    absNumStr: Math.abs("-42.5"),
    floorStr: Number.isNaN(Math.floor("xyz")),
    ceilStr: Number.isNaN(Math.ceil("xyz")),
    roundStr: Number.isNaN(Math.round("xyz")),
    truncStr: Number.isNaN(Math.trunc("xyz")),
    sqrtStr: Number.isNaN(Math.sqrt("xyz")),
    cbrtStr: Number.isNaN(Math.cbrt("xyz")),
    cbrtNeg8: Math.cbrt(-8),
    cbrtNegZero: Object.is(Math.cbrt(-0), -0),
    minEmpty: Math.min(),
    maxEmpty: Math.max(),
    minStr: Number.isNaN(Math.min(1, "abc")),
    maxStr: Number.isNaN(Math.max(-5, "abc")),
    minNumericStr: Math.min("3", "2"),
    maxNumericStr: Math.max("-5", "-2"),
    sinStr: Number.isNaN(Math.sin("abc")),
    cosStr: Number.isNaN(Math.cos("abc")),
    tanStr: Number.isNaN(Math.tan("abc")),
    asinStr: Number.isNaN(Math.asin("abc")),
    acosStr: Number.isNaN(Math.acos("abc")),
    atanStr: Number.isNaN(Math.atan("abc")),
    sinhStr: Number.isNaN(Math.sinh("abc")),
    coshStr: Number.isNaN(Math.cosh("abc")),
    tanhStr: Number.isNaN(Math.tanh("abc")),
    asinhStr: Number.isNaN(Math.asinh("abc")),
    acoshStr: Number.isNaN(Math.acosh("abc")),
    atanhStr: Number.isNaN(Math.atanh("abc")),
    expStr: Number.isNaN(Math.exp("abc")),
    expm1Str: Number.isNaN(Math.expm1("abc")),
    logStr: Number.isNaN(Math.log("abc")),
    log1pStr: Number.isNaN(Math.log1p("abc")),
    log10Str: Number.isNaN(Math.log10("abc")),
    log2Str: Number.isNaN(Math.log2("abc")),
    froundStr: Number.isNaN(Math.fround("abc")),
    signStr: Number.isNaN(Math.sign("abc")),
    signNegStr: Math.sign("-5"),
    imulEmpty: Math.imul(),
    imulStr: Math.imul("abc", 2),
    imulNormal: Math.imul(0xffffffff, 5),
    clz32Empty: Math.clz32(),
    clz32Str: Math.clz32("abc"),
    clz32One: Math.clz32(1),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['absEmpty'], isTrue);
      expect(res['absStr'], isTrue);
      expect(res['absNumStr'], 42.5);
      expect(res['floorStr'], isTrue);
      expect(res['ceilStr'], isTrue);
      expect(res['roundStr'], isTrue);
      expect(res['truncStr'], isTrue);
      expect(res['sqrtStr'], isTrue);
      expect(res['cbrtStr'], isTrue);
      expect(res['cbrtNeg8'], closeTo(-2.0, 1e-12));
      expect(res['cbrtNegZero'], isTrue);
      expect(res['minEmpty'], double.infinity);
      expect(res['maxEmpty'], double.negativeInfinity);
      expect(res['minStr'], isTrue);
      expect(res['maxStr'], isTrue);
      expect(res['minNumericStr'], 2);
      expect(res['maxNumericStr'], -2);
      expect(res['sinStr'], isTrue);
      expect(res['cosStr'], isTrue);
      expect(res['tanStr'], isTrue);
      expect(res['asinStr'], isTrue);
      expect(res['acosStr'], isTrue);
      expect(res['atanStr'], isTrue);
      expect(res['sinhStr'], isTrue);
      expect(res['coshStr'], isTrue);
      expect(res['tanhStr'], isTrue);
      expect(res['asinhStr'], isTrue);
      expect(res['acoshStr'], isTrue);
      expect(res['atanhStr'], isTrue);
      expect(res['expStr'], isTrue);
      expect(res['expm1Str'], isTrue);
      expect(res['logStr'], isTrue);
      expect(res['log1pStr'], isTrue);
      expect(res['log10Str'], isTrue);
      expect(res['log2Str'], isTrue);
      expect(res['froundStr'], isTrue);
      expect(res['signStr'], isTrue);
      expect(res['signNegStr'], -1);
      expect(res['imulEmpty'], 0);
      expect(res['imulStr'], 0);
      expect(res['imulNormal'], -5);
      expect(res['clz32Empty'], 32);
      expect(res['clz32Str'], 32);
      expect(res['clz32One'], 31);
    });

    test('Math.atan2 missing 2nd arg returns NaN, Math.tanh avoids overflow at |x| >= 710, and Math.hypot scales & prioritizes Infinity', () async {
      final engine = _createBareEngine('''
export function run() {
  return {
    atan2OneArg: Number.isNaN(Math.atan2(1)),
    atan2ZeroArgs: Number.isNaN(Math.atan2()),
    atan2BadSecond: Number.isNaN(Math.atan2(1, "abc")),
    atan2Valid: Math.atan2(1, 0),
    tanh710: Math.tanh(710),
    tanhNeg710: Math.tanh(-710),
    tanhInf: Math.tanh(Infinity),
    tanhNegInf: Math.tanh(-Infinity),
    tanhPosZero: Object.is(Math.tanh(0), 0),
    tanhNegZero: Object.is(Math.tanh(-0), -0),
    hypotEmpty: Math.hypot(),
    hypotNegZeros: Object.is(Math.hypot(-0, -0), 0),
    hypot34: Math.hypot(3, 4),
    hypotLarge: Math.hypot(1e200, 1e200),
    hypotSmall: Math.hypot(1e-200, 1e-200),
    hypotNaNInf: Math.hypot(NaN, Infinity),
    hypotNaNNegInf: Math.hypot(NaN, -Infinity),
    hypotBadStrInf: Math.hypot("abc", -Infinity),
    hypotBadStr: Number.isNaN(Math.hypot(1, "abc")),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['atan2OneArg'], isTrue);
      expect(res['atan2ZeroArgs'], isTrue);
      expect(res['atan2BadSecond'], isTrue);
      expect(res['atan2Valid'], closeTo(math.pi / 2, 1e-12));
      expect(res['tanh710'], 1.0);
      expect(res['tanhNeg710'], -1.0);
      expect(res['tanhInf'], 1.0);
      expect(res['tanhNegInf'], -1.0);
      expect(res['tanhPosZero'], isTrue);
      expect(res['tanhNegZero'], isTrue);
      expect(res['hypotEmpty'], 0.0);
      expect(res['hypotNegZeros'], isTrue);
      expect(res['hypot34'], 5.0);
      expect(res['hypotLarge'], closeTo(1e200 * math.sqrt2, 1e186));
      expect(res['hypotSmall'], closeTo(1e-200 * math.sqrt2, 1e-214));
      expect(res['hypotNaNInf'], double.infinity);
      expect(res['hypotNaNNegInf'], double.infinity);
      expect(res['hypotBadStrInf'], double.infinity);
      expect(res['hypotBadStr'], isTrue);
    });
  });

  group('R38-A2 (2): Object.assign & Object.fromEntries semantics', () {
    test('Object.assign copies enumerable own properties from String and Array sources', () async {
      final engine = _createBareEngine('''
export function run() {
  const fromStr = Object.assign({}, "ab");
  const fromArr = Object.assign({}, [10, 20]);
  const merged = Object.assign({ a: 1 }, "xy", ["z"], { b: 2 }, null, 123, true);
  return { fromStr, fromArr, merged };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['fromStr'], <String, Object?>{'0': 'a', '1': 'b'});
      expect(res['fromArr'], <String, Object?>{'0': 10, '1': 20});
      expect(res['merged'], <String, Object?>{'a': 1, '0': 'z', '1': 'y', 'b': 2});
    });

    test('Object.fromEntries supports array-like entries and throws TypeError on non-iterable or non-object entries', () async {
      final engine = _createBareEngine('''
function captureErrorName(fn) {
  try {
    fn();
    return null;
  } catch (e) {
    return e && e.name ? e.name : String(e);
  }
}

export function run() {
  const fromArrayLike = Object.fromEntries([{ 0: "k", 1: "v" }, { 0: "only" }]);
  const fromPairs = Object.fromEntries([["a", 1], ["b"]]);
  const fromMap = Object.fromEntries(new Map([["x", 10]]));
  const fromEmptyStr = Object.fromEntries("");

  return {
    fromArrayLike,
    fromPairs,
    fromMap,
    fromEmptyStr,
    errNoArg: captureErrorName(() => Object.fromEntries()),
    errNull: captureErrorName(() => Object.fromEntries(null)),
    errNum: captureErrorName(() => Object.fromEntries(123)),
    errPlainObj: captureErrorName(() => Object.fromEntries({})),
    errNonObjEntryNum: captureErrorName(() => Object.fromEntries([123])),
    errNonObjEntryNull: captureErrorName(() => Object.fromEntries([null])),
    errNonObjEntryStr: captureErrorName(() => Object.fromEntries("ab")),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['fromArrayLike'], <String, Object?>{'k': 'v', 'only': null});
      expect(res['fromPairs'], <String, Object?>{'a': 1, 'b': null});
      expect(res['fromMap'], <String, Object?>{'x': 10});
      expect(res['fromEmptyStr'], <String, Object?>{});
      expect(res['errNoArg'], 'TypeError');
      expect(res['errNull'], 'TypeError');
      expect(res['errNum'], 'TypeError');
      expect(res['errPlainObj'], 'TypeError');
      expect(res['errNonObjEntryNum'], 'TypeError');
      expect(res['errNonObjEntryNull'], 'TypeError');
      expect(res['errNonObjEntryStr'], 'TypeError');
    });
  });

  group('R38-A2 (3): Promise constructor, withResolvers, combinators & ES2025 Promise.try', () {
    test('new Promise throws TypeError synchronously for non-function executor and preserves empty/null rejection reasons', () async {
      final engine = _createBareEngine('''
function captureSyncErrorName(fn) {
  try {
    fn();
    return null;
  } catch (e) {
    return e && e.name ? e.name : String(e);
  }
}

export async function run() {
  const errNoArg = captureSyncErrorName(() => new Promise());
  const errNum = captureSyncErrorName(() => new Promise(123));
  const errNull = captureSyncErrorName(() => new Promise(null));

  let ctorEmptyReason = "sentinel";
  try {
    await new Promise((_, reject) => reject());
  } catch (e) {
    ctorEmptyReason = e;
  }

  let ctorNullReason = "sentinel";
  try {
    await new Promise((_, reject) => reject(null));
  } catch (e) {
    ctorNullReason = e;
  }

  const wr = Promise.withResolvers();
  wr.reject();
  let wrEmptyReason = "sentinel";
  try {
    await wr.promise;
  } catch (e) {
    wrEmptyReason = e;
  }

  const wr2 = Promise.withResolvers();
  wr2.reject(null);
  let wrNullReason = "sentinel";
  try {
    await wr2.promise;
  } catch (e) {
    wrNullReason = e;
  }

  return {
    errNoArg,
    errNum,
    errNull,
    ctorEmptyReason,
    ctorNullReason,
    wrEmptyReason,
    wrNullReason,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['errNoArg'], 'TypeError');
      expect(res['errNum'], 'TypeError');
      expect(res['errNull'], 'TypeError');
      expect(res['ctorEmptyReason'], isNull);
      expect(res['ctorNullReason'], isNull);
      expect(res['wrEmptyReason'], isNull);
      expect(res['wrNullReason'], isNull);
    });

    test('Promise.all / allSettled / race / any reject with TypeError on non-iterable and support String iterables', () async {
      final engine = _createBareEngine('''
async function captureRejectedName(p) {
  try {
    await p;
    return null;
  } catch (e) {
    return e && e.name ? e.name : String(e);
  }
}

export async function run() {
  const allStr = await Promise.all("ab");
  const allSettledStr = await Promise.allSettled("ab");
  const raceStr = await Promise.race("ab");
  const anyStr = await Promise.any("ab");

  const allErrNoArg = await captureRejectedName(Promise.all());
  const allErrNum = await captureRejectedName(Promise.all(123));
  const allErrObj = await captureRejectedName(Promise.all({}));
  const allSettledErr = await captureRejectedName(Promise.allSettled(123));
  const raceErr = await captureRejectedName(Promise.race(null));
  const anyErr = await captureRejectedName(Promise.any(123));
  const anyEmptyStrErr = await captureRejectedName(Promise.any(""));

  return {
    allStr,
    allSettledStr,
    raceStr,
    anyStr,
    allErrNoArg,
    allErrNum,
    allErrObj,
    allSettledErr,
    raceErr,
    anyErr,
    anyEmptyStrErr,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['allStr'], <Object?>['a', 'b']);
      expect(res['allSettledStr'], <Object?>[
        <String, Object?>{'status': 'fulfilled', 'value': 'a'},
        <String, Object?>{'status': 'fulfilled', 'value': 'b'},
      ]);
      expect(res['raceStr'], 'a');
      expect(res['anyStr'], 'a');
      expect(res['allErrNoArg'], 'TypeError');
      expect(res['allErrNum'], 'TypeError');
      expect(res['allErrObj'], 'TypeError');
      expect(res['allSettledErr'], 'TypeError');
      expect(res['raceErr'], 'TypeError');
      expect(res['anyErr'], 'TypeError');
      expect(res['anyEmptyStrErr'], 'AggregateError');
    });

    test('ES2025 Promise.try executes synchronously, forwards args, wraps sync/async throws and rejects non-callable', () async {
      final engine = _createBareEngine('''
export async function run() {
  const order = [];
  const syncP = Promise.try((a, b) => {
    order.push("sync-body");
    return a + b;
  }, 10, 32);
  order.push("after-call");
  const syncVal = await syncP;

  let syncThrowDidNotEscape = true;
  let syncThrowMsg = null;
  let syncThrowP = null;
  try {
    syncThrowP = Promise.try(() => {
      throw new Error("sync-boom");
    });
  } catch (_) {
    syncThrowDidNotEscape = false;
  }
  try {
    await syncThrowP;
  } catch (e) {
    syncThrowMsg = e && e.message ? e.message : String(e);
  }

  const asyncVal = await Promise.try(async (x) => x * 2, 21);

  let asyncThrowReason = null;
  try {
    await Promise.try(async () => {
      throw "async-boom";
    });
  } catch (e) {
    asyncThrowReason = e;
  }

  const innerPromiseVal = await Promise.try(() => Promise.resolve("inner"));

  let innerRejectReason = null;
  try {
    await Promise.try(() => Promise.reject("inner-err"));
  } catch (e) {
    innerRejectReason = e;
  }

  let nonCallableErrName = null;
  try {
    await Promise.try(123);
  } catch (e) {
    nonCallableErrName = e && e.name ? e.name : String(e);
  }

  let missingCallbackErrName = null;
  try {
    await Promise.try();
  } catch (e) {
    missingCallbackErrName = e && e.name ? e.name : String(e);
  }

  return {
    order,
    syncVal,
    syncThrowDidNotEscape,
    syncThrowMsg,
    asyncVal,
    asyncThrowReason,
    innerPromiseVal,
    innerRejectReason,
    nonCallableErrName,
    missingCallbackErrName,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['order'], <Object?>['sync-body', 'after-call']);
      expect(res['syncVal'], 42);
      expect(res['syncThrowDidNotEscape'], isTrue);
      expect(res['syncThrowMsg'], 'sync-boom');
      expect(res['asyncVal'], 42);
      expect(res['asyncThrowReason'], 'async-boom');
      expect(res['innerPromiseVal'], 'inner');
      expect(res['innerRejectReason'], 'inner-err');
      expect(res['nonCallableErrName'], 'TypeError');
      expect(res['missingCallbackErrName'], 'TypeError');
    });
  });
}
