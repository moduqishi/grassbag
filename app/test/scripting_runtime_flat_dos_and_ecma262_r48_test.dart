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
  group('R48-A4 (1): Array.prototype.flat & flatMap step budget and length cap', () {
    test('self-referential a.push(a, a); a.flat(30) terminates fast with controlled RangeError', () async {
      final engine = _createBareEngine('''
export function run() {
  const a = [];
  a.push(a, a);
  try {
    a.flat(30);
    return { threw: false };
  } catch (e) {
    return { threw: true, name: e.name, message: e.message };
  }
}
''');
      addTearDown(engine.dispose);

      final sw = Stopwatch()..start();
      final res = await _runExport(engine, 'run') as Map;
      sw.stop();

      expect(res['threw'], isTrue);
      expect(res['name'], 'RangeError');
      expect(sw.elapsedMilliseconds, lessThan(5000));
    });

    test('exponential empty-array DAG in flat(Infinity) cannot bypass _maxSteps', () async {
      final engine = _createBareEngine('''
export function run() {
  let x = [];
  for (let i = 0; i < 25; i++) {
    x = [x, x];
  }
  try {
    x.flat(Infinity);
    return 'finished';
  } catch (e) {
    return 'caught:' + (e && e.name);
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
            contains('脚本执行步数超过安全上限'),
          ),
        ),
      );
      sw.stop();

      expect(sw.elapsedMilliseconds, lessThan(5000));
    });

    test('repeated flat() DoS attempts inside try/catch still exhaust _maxSteps', () async {
      final engine = _createBareEngine('''
export function run() {
  const a = [];
  a.push(a, a);
  for (let i = 0; i < 20; i++) {
    try {
      a.flat(30);
    } catch (_) {}
  }
  return 'escaped';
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
            contains('脚本执行步数超过安全上限'),
          ),
        ),
      );
      sw.stop();

      expect(sw.elapsedMilliseconds, lessThan(5000));
    });

    test('flatMap enforces output element cap with controlled RangeError and supports thisArg', () async {
      final engine = _createBareEngine('''
export function run() {
  const ctx = { mul: 10 };
  const ok = [1, 2, 3].flatMap(function (x) { return [x, x * this.mul]; }, ctx);

  const chunk = [];
  for (let i = 0; i < 1000; i++) chunk.push(i);
  const outer = [];
  for (let i = 0; i < 150; i++) outer.push(i);

  let errName = null;
  try {
    outer.flatMap(() => chunk);
  } catch (e) {
    errName = e.name;
  }

  return { ok, errName };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['ok'], <Object?>[1, 10, 2, 20, 3, 30]);
      expect(res['errName'], 'RangeError');
    });
  });

  group('R48-A4 (2): UTF-16 surrogate pair integrity across string iteration sites', () {
    test('sync/async for..of, destructuring, spread, call spread, Set, Map, groupBy, generators, Promise', () async {
      final engine = _createBareEngine(r'''
export async function run() {
  const s = '😀a🚀';

  // Array spread (sync & async contexts)
  const syncSpread = [...s];
  const asyncSpread = [...(await Promise.resolve(s))];

  // Function call spread (sync & async contexts) & new spread
  function collect(...args) { return args; }
  const syncCallSpread = collect(...s);
  const asyncCallSpread = collect(...(await Promise.resolve(s)));
  class Box {
    constructor(...args) { this.items = args; }
  }
  const newSpread = new Box(...(await Promise.resolve(s))).items;

  // Proxy call spread in async context
  const proxiedCollect = new Proxy(collect, {});
  const asyncProxySpread = proxiedCollect(...(await Promise.resolve(s)));

  // Sync and async for..of
  const forOfSync = [];
  for (const ch of s) forOfSync.push(ch);
  const forOfAsync = [];
  for (const ch of await Promise.resolve(s)) forOfAsync.push(ch);

  // Destructuring declarations and assignment (sync & async)
  const [d0, d1, ...dRest] = s;
  let a0, a1, aRest;
  [a0, a1, ...aRest] = await Promise.resolve(s);

  // new Set & Set operations with string-returning set-like
  const setFromStr = [...new Set('😀a😀🚀')];
  const setUnion = [...new Set(['x']).union({
    size: 3,
    has(v) { return v === '😀'; },
    keys() { return s; },
  })];

  // Object.groupBy & Map.groupBy
  const objGrouped = Object.groupBy(s, (ch) => ch === 'a' ? 'ascii' : 'emoji');
  const mapGrouped = Map.groupBy(s, (ch) => ch === 'a' ? 'ascii' : 'emoji');
  const mapGroupedEntries = [...mapGrouped.entries()];

  // Promise.all / Promise.allSettled / Promise.race / Promise.any on string
  const promiseAll = await Promise.all(s);
  const promiseSettled = (await Promise.allSettled(s)).map((r) => r.value);
  const promiseRace = await Promise.race(s);
  const promiseAny = await Promise.any(s);

  // Sync generator for..of and yield*
  function* genForOf() {
    for (const ch of s) yield ch;
  }
  function* genYieldStar() {
    yield* s;
  }
  const syncGenForOf = [...genForOf()];
  const syncGenYieldStar = [...genYieldStar()];

  // Async generator yield*
  async function* asyncGenYieldStar() {
    yield* s;
  }
  const asyncGenItems = [];
  for await (const ch of asyncGenYieldStar()) {
    asyncGenItems.push(ch);
  }

  // Object.fromEntries & new Map on empty string & non-entry emoji string
  const fromEmpty = Object.fromEntries('');
  const mapEmptySize = new Map('').size;
  let fromEntriesErr = null;
  try {
    Object.fromEntries('😀');
  } catch (e) {
    fromEntriesErr = e.name;
  }
  let mapErr = null;
  try {
    new Map('😀');
  } catch (e) {
    mapErr = e.name;
  }

  // Array.from still intact (R46) and String.raw keeps UTF-16 code unit indexing
  const arrayFrom = Array.from(s);
  const rawEmoji = String.raw({ raw: '😀x' }, '-');

  // Lone surrogate preservation
  const lone = '\uD83Dx\uDE00';
  const loneSpread = [...lone];
  const loneCodeUnits = loneSpread.map((ch) => ch.charCodeAt(0));

  // Symbol.iterator direct call on string
  const iter = s[Symbol.iterator]();
  const iterSteps = [iter.next().value, iter.next().value, iter.next().value, iter.next().done];

  return {
    syncSpread,
    asyncSpread,
    syncCallSpread,
    asyncCallSpread,
    newSpread,
    asyncProxySpread,
    forOfSync,
    forOfAsync,
    destructDecl: [d0, d1, dRest],
    destructAssign: [a0, a1, aRest],
    setFromStr,
    setUnion,
    objGrouped,
    mapGroupedEntries,
    promiseAll,
    promiseSettled,
    promiseRace,
    promiseAny,
    syncGenForOf,
    syncGenYieldStar,
    asyncGenItems,
    fromEmpty,
    mapEmptySize,
    fromEntriesErr,
    mapErr,
    arrayFrom,
    rawEmojiLen: rawEmoji.length,
    rawEmojiHasDashBetweenSurrogates: rawEmoji.charCodeAt(1) === 45,
    loneCodeUnits,
    iterSteps,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      const expected = <Object?>['😀', 'a', '🚀'];
      expect(res['syncSpread'], expected);
      expect(res['asyncSpread'], expected);
      expect(res['syncCallSpread'], expected);
      expect(res['asyncCallSpread'], expected);
      expect(res['newSpread'], expected);
      expect(res['asyncProxySpread'], expected);
      expect(res['forOfSync'], expected);
      expect(res['forOfAsync'], expected);
      expect(res['destructDecl'], <Object?>['😀', 'a', <Object?>['🚀']]);
      expect(res['destructAssign'], <Object?>['😀', 'a', <Object?>['🚀']]);
      expect(res['setFromStr'], expected);
      expect(res['setUnion'], <Object?>['x', '😀', 'a', '🚀']);
      expect(res['objGrouped'], <String, Object?>{
        'emoji': <Object?>['😀', '🚀'],
        'ascii': <Object?>['a'],
      });
      expect(res['mapGroupedEntries'], <Object?>[
        <Object?>['emoji', <Object?>['😀', '🚀']],
        <Object?>['ascii', <Object?>['a']],
      ]);
      expect(res['promiseAll'], expected);
      expect(res['promiseSettled'], expected);
      expect(res['promiseRace'], '😀');
      expect(res['promiseAny'], '😀');
      expect(res['syncGenForOf'], expected);
      expect(res['syncGenYieldStar'], expected);
      expect(res['asyncGenItems'], expected);
      expect(res['fromEmpty'], <String, Object?>{});
      expect(res['mapEmptySize'], 0);
      expect(res['fromEntriesErr'], 'TypeError');
      expect(res['mapErr'], 'TypeError');
      expect(res['arrayFrom'], expected);
      // String.raw indexes by UTF-16 code units: '\uD83D' + '-' + '\uDE00' + 'x' (length 4)
      expect(res['rawEmojiLen'], 4);
      expect(res['rawEmojiHasDashBetweenSurrogates'], isTrue);
      // Lone high surrogate, 'x', lone low surrogate preserved in order
      expect(res['loneCodeUnits'], <int>[0xD83D, 0x78, 0xDE00]);
      expect(res['iterSteps'], <Object?>['😀', 'a', '🚀', true]);
    });
  });

  group('R48-A4 (3): DataView strict byteLength bounds checking', () {
    test('throws RangeError on out-of-bounds reads/writes and protects adjacent ArrayBuffer slices', () async {
      final engine = _createBareEngine('''
export function run() {
  const ab = new ArrayBuffer(12);
  const full = new DataView(ab);
  for (let i = 0; i < 12; i++) {
    full.setUint8(i, 0xA0 + i);
  }

  // Sub-slice covering bytes [4, 8) (byteLength = 4)
  const slice = new DataView(ab, 4, 4);

  function catchName(fn) {
    try {
      fn();
      return null;
    } catch (e) {
      return e.name;
    }
  }

  // Valid in-bounds reads & writes (including NaN/undefined -> 0)
  const read0Undef = slice.getUint8(undefined);
  const read0Nan = slice.getUint8(NaN);
  const read0NegFrac = slice.getUint8(-0.5);
  slice.setUint16(0, 0x1234, false);
  slice.setInt16(2, -2, true);
  const inBoundsU16 = slice.getUint16(0, false);
  const inBoundsI16 = slice.getInt16(2, true);

  // Out-of-bounds reads must throw RangeError
  const readErrors = {
    negU8: catchName(() => slice.getUint8(-1)),
    oobU8: catchName(() => slice.getUint8(4)),
    infU8: catchName(() => slice.getUint8(Infinity)),
    negInfU8: catchName(() => slice.getUint8(-Infinity)),
    oobI8: catchName(() => slice.getInt8(4)),
    oobU16: catchName(() => slice.getUint16(3)),
    oobI16: catchName(() => slice.getInt16(3)),
    oobU32: catchName(() => slice.getUint32(1)),
    oobI32: catchName(() => slice.getInt32(1)),
    oobF32: catchName(() => slice.getFloat32(1)),
    oobF64: catchName(() => slice.getFloat64(0)),
  };

  // Out-of-bounds writes must throw RangeError AND NOT corrupt adjacent or partial bytes
  const writeErrors = {
    negU8: catchName(() => slice.setUint8(-1, 0xFF)),
    oobU8: catchName(() => slice.setUint8(4, 0xFF)),
    oobI8: catchName(() => slice.setInt8(4, -1)),
    oobU16: catchName(() => slice.setUint16(3, 0xFFFF)),
    oobI16: catchName(() => slice.setInt16(3, -1)),
    oobU32: catchName(() => slice.setUint32(1, 0xDEADBEEF)),
    oobI32: catchName(() => slice.setInt32(1, -1)),
    oobF32: catchName(() => slice.setFloat32(1, 3.5)),
    oobF64: catchName(() => slice.setFloat64(0, 3.5)),
  };

  // Verify adjacent bytes [0..3] and [8..11] and slice byte 3 were untouched by failed writes
  const snapshot = [];
  for (let i = 0; i < 12; i++) {
    snapshot.push(full.getUint8(i));
  }

  // Float32 & Float64 round-trip on full view
  const fAb = new ArrayBuffer(12);
  const fView = new DataView(fAb);
  fView.setFloat32(0, 1.5, true);
  fView.setFloat64(4, -123.456, false);
  const f32Val = fView.getFloat32(0, true);
  const f64Val = fView.getFloat64(4, false);

  return {
    read0Undef,
    read0Nan,
    read0NegFrac,
    inBoundsU16,
    inBoundsI16,
    readErrors,
    writeErrors,
    snapshot,
    f32Val,
    f64Val,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['read0Undef'], 0xA4);
      expect(res['read0Nan'], 0xA4);
      expect(res['read0NegFrac'], 0xA4);
      expect(res['inBoundsU16'], 0x1234);
      expect(res['inBoundsI16'], -2);

      for (final entry in (res['readErrors'] as Map).entries) {
        expect(entry.value, 'RangeError', reason: 'Expected RangeError for read ${entry.key}');
      }
      for (final entry in (res['writeErrors'] as Map).entries) {
        expect(entry.value, 'RangeError', reason: 'Expected RangeError for write ${entry.key}');
      }
      // Bytes 0..3 untouched (0xA0..0xA3), bytes 4..7 = [0x12, 0x34, 0xFE, 0xFF], bytes 8..11 untouched (0xA8..0xAB)
      expect(res['snapshot'], <int>[
        0xA0, 0xA1, 0xA2, 0xA3,
        0x12, 0x34, 0xFE, 0xFF,
        0xA8, 0xA9, 0xAA, 0xAB,
      ]);
      expect(res['f32Val'], closeTo(1.5, 1e-6));
      expect(res['f64Val'], closeTo(-123.456, 1e-12));
    });
  });

  group('R48-A4 (4): Uint8ClampedArray ECMA-262 ToUint8Clamp semantics', () {
    test('clamps and banker-rounds across constructor, index assign, set, fill, of, from, map, slice', () async {
      final engine = _createBareEngine('''
export function run() {
  // Constructor clamping + NaN + banker's rounding (.5 -> nearest even)
  const ctor = new Uint8ClampedArray([
    -5, -0.1, 0, 0.4, 0.5, 0.6, 1.5, 2.5, 3.5, 4.5, 254.5, 254.6, 255, 300,
    Infinity, -Infinity, NaN, undefined, 'abc',
  ]);

  // Index assignment
  const idxArr = new Uint8ClampedArray(6);
  idxArr[0] = -10;
  idxArr[1] = 300;
  idxArr[2] = 0.5;
  idxArr[3] = 1.5;
  idxArr[4] = 2.5;
  idxArr[5] = NaN;

  // set()
  const setArr = new Uint8ClampedArray(5);
  setArr.set([-99, 3.5, 2.5, 999, NaN], 0);

  // fill()
  const fillHigh = new Uint8ClampedArray(3).fill(500);
  const fillLow = new Uint8ClampedArray(3).fill(-50);
  const fillHalfEven = new Uint8ClampedArray(3).fill(2.5);
  const fillHalfOdd = new Uint8ClampedArray(3).fill(3.5);

  // of() and from() (with and without mapper)
  const ofArr = Uint8ClampedArray.of(-1, 0.5, 1.5, 2.5, 3.5, 300, NaN);
  const fromArr = Uint8ClampedArray.from([-5, 1.5, 2.5, 400]);
  const fromMapped = Uint8ClampedArray.from([0, 1, 2, 3], (v) => v * 100 - 50);

  // map(), slice(), subarray() preserve clamped behavior
  const mapped = ofArr.map((v) => v * 2);
  const sliced = ofArr.slice(0, 3);
  sliced[0] = 999;
  sliced[1] = -20;

  // instanceof & Object.prototype.toString & ArrayBuffer.isView & structuredClone
  const cloned = structuredClone(fromArr);
  cloned[0] = 500;
  cloned[1] = -5;

  // Regular Uint8Array still wraps modulo 256 (no regression)
  const regularU8 = new Uint8Array([-5, 300]);

  return {
    ctor: [...ctor],
    idxArr: [...idxArr],
    setArr: [...setArr],
    fillHigh: [...fillHigh],
    fillLow: [...fillLow],
    fillHalfEven: [...fillHalfEven],
    fillHalfOdd: [...fillHalfOdd],
    ofArr: [...ofArr],
    fromArr: [...fromArr],
    fromMapped: [...fromMapped],
    mapped: [...mapped],
    sliced: [...sliced],
    cloned: [...cloned],
    regularU8: [...regularU8],
    isClamped: ctor instanceof Uint8ClampedArray,
    isNotPlainU8: !(ctor instanceof Uint8Array),
    isView: ArrayBuffer.isView(ctor),
    toStrTag: Object.prototype.toString.call(ctor),
    clonedIsClamped: cloned instanceof Uint8ClampedArray,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['ctor'], <int>[
        0, 0, 0, 0, 0, 1, 2, 2, 4, 4, 254, 255, 255, 255,
        255, 0, 0, 0, 0,
      ]);
      expect(res['idxArr'], <int>[0, 255, 0, 2, 2, 0]);
      expect(res['setArr'], <int>[0, 4, 2, 255, 0]);
      expect(res['fillHigh'], <int>[255, 255, 255]);
      expect(res['fillLow'], <int>[0, 0, 0]);
      expect(res['fillHalfEven'], <int>[2, 2, 2]);
      expect(res['fillHalfOdd'], <int>[4, 4, 4]);
      expect(res['ofArr'], <int>[0, 0, 2, 2, 4, 255, 0]);
      expect(res['fromArr'], <int>[0, 2, 2, 255]);
      expect(res['fromMapped'], <int>[0, 50, 150, 250]);
      expect(res['mapped'], <int>[0, 0, 4, 4, 8, 255, 0]);
      expect(res['sliced'], <int>[255, 0, 2]);
      expect(res['cloned'], <int>[255, 0, 2, 255]);
      expect(res['regularU8'], <int>[251, 44]);
      expect(res['isClamped'], isTrue);
      expect(res['isNotPlainU8'], isTrue);
      expect(res['isView'], isTrue);
      expect(res['toStrTag'], '[object Uint8ClampedArray]');
      expect(res['clonedIsClamped'], isTrue);
    });
  });

  group('R48-A4 (5): Math.asinh numerical stability and special values', () {
    test('handles -Infinity, +Infinity, -1e200, 1e200, -0.0, +0.0, NaN, and regular values', () async {
      final engine = _createBareEngine('''
export function run() {
  const negInf = Math.asinh(-Infinity);
  const posInf = Math.asinh(Infinity);
  const negZero = Math.asinh(-0);
  const posZero = Math.asinh(0);
  const nanVal = Math.asinh(NaN);
  const hugeNeg = Math.asinh(-1e200);
  const hugePos = Math.asinh(1e200);
  const one = Math.asinh(1);
  const negOne = Math.asinh(-1);
  const tinyNeg = Math.asinh(-1e-12);

  return {
    negInfIsNegInf: negInf === -Infinity,
    posInfIsPosInf: posInf === Infinity,
    negZeroPreserved: Object.is(negZero, -0),
    posZeroPreserved: Object.is(posZero, 0),
    nanIsNaN: Number.isNaN(nanVal),
    hugeNeg,
    hugePos,
    hugeSymmetric: hugeNeg === -hugePos,
    one,
    negOne,
    oneSymmetric: negOne === -one,
    tinyNeg,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['negInfIsNegInf'], isTrue);
      expect(res['posInfIsPosInf'], isTrue);
      expect(res['negZeroPreserved'], isTrue);
      expect(res['posZeroPreserved'], isTrue);
      expect(res['nanIsNaN'], isTrue);
      // ln(1e200) + ln(2) ≈ 461.2101657793691
      final expectedHuge = math.log(1e200) + math.ln2;
      expect(res['hugePos'], closeTo(expectedHuge, 1e-12));
      expect(res['hugeNeg'], closeTo(-expectedHuge, 1e-12));
      expect(res['hugeSymmetric'], isTrue);
      expect(res['one'], closeTo(0.881373587019543, 1e-12));
      expect(res['negOne'], closeTo(-0.881373587019543, 1e-12));
      expect(res['oneSymmetric'], isTrue);
      expect(res['tinyNeg'], closeTo(-1e-12, 1e-24));
    });
  });
}
