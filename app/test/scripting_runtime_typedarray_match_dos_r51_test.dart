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

Future<void> _expectStepLimitExceeded(
  String code, {
  Map<String, Object?> Function(ScriptingEngine)? hostBindingsBuilder,
  String? reason,
}) async {
  final engine = _createBareEngine(
    code,
    hostBindingsBuilder: hostBindingsBuilder,
  );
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
    reason: reason,
  );
  sw.stop();
  expect(sw.elapsedMilliseconds, lessThan(5000), reason: reason);
}

void main() {
  group('R51-A4 (1): TypedArray / ArrayBuffer / Buffer allocation & method DoS guards', () {
    test('enforces single-allocation caps with JS RangeError while allowing boundary sizes', () async {
      final engine = _createBareEngine('''
import { Buffer } from 'node:buffer';

export function run() {
  function catchName(fn) {
    try {
      fn();
      return null;
    } catch (e) {
      return e.name;
    }
  }

  // Exact numeric TypedArray upper bound (100000) succeeds
  const i32Cap = new Int32Array(100000);
  const f64Cap = new Float64Array(100000);

  // Over-limit single allocations throw catchable JS RangeError
  return {
    i32CapLen: i32Cap.length,
    f64CapLen: f64Cap.length,
    errI32Over: catchName(() => new Int32Array(100001)),
    errU32Over: catchName(() => new Uint32Array(1 << 18)),
    errI16Over: catchName(() => new Int16Array(100001)),
    errU16Over: catchName(() => new Uint16Array(100001)),
    errI8Over: catchName(() => new Int8Array(100001)),
    errF32Over: catchName(() => new Float32Array(100001)),
    errF64Over: catchName(() => new Float64Array(Infinity)),
    errI32FromOver: catchName(() => Int32Array.from(new Uint8Array(100001))),
    errU8Over: catchName(() => new Uint8Array(1048577)),
    errU8Inf: catchName(() => new Uint8Array(Infinity)),
    errU8cOver: catchName(() => new Uint8ClampedArray(1048577)),
    errAbOver: catchName(() => new ArrayBuffer(1048577)),
    errBufAllocOver: catchName(() => Buffer.alloc(1048577)),
    errBufUnsafeOver: catchName(() => Buffer.allocUnsafe(Infinity)),
  };
}
''');
      addTearDown(engine.dispose);

      final sw = Stopwatch()..start();
      final res = await _runExport(engine, 'run') as Map;
      sw.stop();

      expect(res['i32CapLen'], 100000);
      expect(res['f64CapLen'], 100000);
      expect(res['errI32Over'], 'RangeError');
      expect(res['errU32Over'], 'RangeError');
      expect(res['errI16Over'], 'RangeError');
      expect(res['errU16Over'], 'RangeError');
      expect(res['errI8Over'], 'RangeError');
      expect(res['errF32Over'], 'RangeError');
      expect(res['errF64Over'], 'RangeError');
      expect(res['errI32FromOver'], 'RangeError');
      expect(res['errU8Over'], 'RangeError');
      expect(res['errU8Inf'], 'RangeError');
      expect(res['errU8cOver'], 'RangeError');
      expect(res['errAbOver'], 'RangeError');
      expect(res['errBufAllocOver'], 'RangeError');
      expect(res['errBufUnsafeOver'], 'RangeError');
      expect(sw.elapsedMilliseconds, lessThan(5000));
    });

    test('repeated Uint8Array / ArrayBuffer / Buffer / Float64Array / Int32Array allocations exhaust _maxSteps', () async {
      final cases = <String, String>{
        'Uint8Array alloc loop': '''
export function run() {
  let n = 0;
  for (let i = 0; i < 200; i++) {
    n += new Uint8Array(262144).length;
  }
  return n;
}
''',
        'ArrayBuffer alloc loop': '''
export function run() {
  let n = 0;
  for (let i = 0; i < 200; i++) {
    n += new ArrayBuffer(262144).byteLength;
  }
  return n;
}
''',
        'Buffer.alloc loop': '''
import { Buffer } from 'node:buffer';
export function run() {
  let n = 0;
  for (let i = 0; i < 200; i++) {
    n += Buffer.alloc(262144).byteLength;
  }
  return n;
}
''',
        'Buffer.allocUnsafe loop': '''
import { Buffer } from 'node:buffer';
export function run() {
  let n = 0;
  for (let i = 0; i < 200; i++) {
    n += Buffer.allocUnsafe(262144).byteLength;
  }
  return n;
}
''',
        'Buffer.from utf8 loop': '''
import { Buffer } from 'node:buffer';
export function run() {
  const s = 'a'.repeat(200000);
  let n = 0;
  for (let i = 0; i < 200; i++) {
    n += Buffer.from(s).byteLength;
  }
  return n;
}
''',
        'Float64Array alloc loop': '''
export function run() {
  let n = 0;
  for (let i = 0; i < 400; i++) {
    n += new Float64Array(100000).length;
  }
  return n;
}
''',
        'Int32Array alloc loop': '''
export function run() {
  let n = 0;
  for (let i = 0; i < 400; i++) {
    n += new Int32Array(100000).length;
  }
  return n;
}
''',
      };

      for (final entry in cases.entries) {
        await _expectStepLimitExceeded(entry.value, reason: entry.key);
      }
    });

    test('repeated Uint8Array O(N) methods (fill/slice/subarray/set/map/filter/indexOf/includes) exhaust _maxSteps', () async {
      final cases = <String, String>{
        'Uint8Array.fill': '''
export function run() {
  const u = new Uint8Array(200000);
  for (let i = 0; i < 200; i++) u.fill(i);
  return u[0];
}
''',
        'Uint8Array.slice': '''
export function run() {
  const u = new Uint8Array(200000);
  let n = 0;
  for (let i = 0; i < 200; i++) n += u.slice(0).length;
  return n;
}
''',
        'Uint8Array.subarray': '''
export function run() {
  const u = new Uint8Array(200000);
  let n = 0;
  for (let i = 0; i < 200; i++) n += u.subarray(0).length;
  return n;
}
''',
        'Uint8Array.set': '''
export function run() {
  const src = new Uint8Array(200000);
  const dst = new Uint8Array(200000);
  for (let i = 0; i < 200; i++) dst.set(src, 0);
  return dst[0];
}
''',
        'Uint8Array.indexOf': '''
export function run() {
  const u = new Uint8Array(200000);
  let n = 0;
  for (let i = 0; i < 200; i++) n += u.indexOf(99);
  return n;
}
''',
        'Uint8Array.includes': '''
export function run() {
  const u = new Uint8Array(200000);
  let found = false;
  for (let i = 0; i < 200; i++) found = u.includes(99);
  return found;
}
''',
        'Uint8Array.map': '''
export function run() {
  const u = new Uint8Array(100000);
  let n = 0;
  for (let i = 0; i < 10; i++) n += u.map(Number).length;
  return n;
}
''',
        'Uint8Array.filter': '''
export function run() {
  const u = new Uint8Array(100000);
  let n = 0;
  for (let i = 0; i < 10; i++) n += u.filter(Boolean).length;
  return n;
}
''',
        'host Uint8Array.fill': '''
export function run() {
  for (let i = 0; i < 200; i++) hostBuf.fill(i);
  return hostBuf[0];
}
''',
      };

      for (final entry in cases.entries) {
        await _expectStepLimitExceeded(
          entry.value,
          hostBindingsBuilder: (_) => <String, Object?>{
            'hostBuf': ScriptingEngine.createJsUint8Array(200000),
          },
          reason: entry.key,
        );
      }
    });
  });

  group('R51-A4 (2): Non-Uint8 TypedArray safe writes, ECMA-262 coercion & no host crashes', () {
    test('coerces non-int/null/string/NaN/Infinity writes and safely ignores OOB/length mutation without Dart exceptions', () async {
      final engine = _createBareEngine('''
export function run() {
  function catchName(fn) {
    try {
      fn();
      return null;
    } catch (e) {
      return e && e.name ? e.name : String(e);
    }
  }

  const i32 = new Int32Array(7);
  i32[0] = 1.5;
  i32[1] = null;
  i32[2] = 'abc';
  i32[3] = NaN;
  i32[4] = Infinity;
  i32[5] = -Infinity;
  i32[6] = 2147483648; // wraps to -2147483648
  i32[10] = 99;
  i32[-1] = 99;
  i32.length = 10;
  const i32PushErr = catchName(() => i32.push(1));

  const u32 = new Uint32Array(6);
  u32[0] = 1.9;
  u32[1] = null;
  u32[2] = 'abc';
  u32[3] = NaN;
  u32[4] = Infinity;
  u32[5] = -1;
  u32[10] = 7;
  u32.length = 0;
  const u32PopErr = catchName(() => u32.pop());

  const f32 = new Float32Array(6);
  f32[0] = 1.5;
  f32[1] = null;
  f32[2] = 'abc';
  f32[3] = NaN;
  f32[4] = Infinity;
  f32[5] = -Infinity;
  f32[10] = 3.25;
  f32.length = 2;
  const f32PushErr = catchName(() => f32.push(1));

  const f64 = new Float64Array(4);
  f64[0] = '2.75';
  f64[1] = true;
  f64[2] = false;
  f64[3] = undefined;
  f64[99] = 123;
  f64.length = 99;

  const i16 = new Int16Array(5);
  i16[0] = 1.5;
  i16[1] = null;
  i16[2] = 'abc';
  i16[3] = 32768; // wraps to -32768
  i16[4] = -32769; // wraps to 32767
  i16[10] = 1;
  i16.length = 1;

  const u16 = new Uint16Array(5);
  u16[0] = 1.5;
  u16[1] = null;
  u16[2] = 'abc';
  u16[3] = -1; // wraps to 65535
  u16[4] = 65537; // wraps to 1
  u16[10] = 1;
  u16.length = 1;

  const i8 = new Int8Array(6);
  i8[0] = 1.5;
  i8[1] = null;
  i8[2] = 'abc';
  i8[3] = NaN;
  i8[4] = 128; // wraps to -128
  i8[5] = -129; // wraps to 127
  i8[10] = 1;
  i8.length = 1;

  // Methods & metadata checks
  const clonedI32 = structuredClone(i32);
  clonedI32[0] = 42;
  const slicedI32 = i32.slice(0, 2);
  const mappedI8 = new Int8Array([1, 2, 127]).map((v) => v + 1);
  const filteredU16 = new Uint16Array([0, 5, 10]).filter((v) => v > 0);
  const sortedI32 = new Int32Array([10, -2, 3, 1]).sort();
  const revI32 = new Int32Array([1, 2, 3]).reverse();
  const withI32 = new Int32Array([1, 2, 3]).with(1, 9.9);
  const withOobErr = catchName(() => new Int32Array([1, 2, 3]).with(10, 1));

  return {
    i32,
    i32Len: i32.length,
    i32ByteLen: i32.byteLength,
    i32Bpe: i32.BYTES_PER_ELEMENT,
    i32PushErr,
    u32,
    u32Len: u32.length,
    u32PopErr,
    f32Vals: [f32[0], Number.isNaN(f32[1]), Number.isNaN(f32[2]), Number.isNaN(f32[3]), f32[4] === Infinity, f32[5] === -Infinity],
    f32Len: f32.length,
    f32PushErr,
    f64Vals: [f64[0], f64[1], f64[2], Number.isNaN(f64[3])],
    f64Len: f64.length,
    i16,
    i16Len: i16.length,
    u16,
    u16Len: u16.length,
    i8,
    i8Len: i8.length,
    meta: {
      isI32: i32 instanceof Int32Array,
      isNotArray: !(i32 instanceof Array) && !Array.isArray(i32),
      isView: ArrayBuffer.isView(i32) && ArrayBuffer.isView(f32),
      toStrTag: Object.prototype.toString.call(i32),
      f32Tag: Object.prototype.toString.call(f32),
      clonedIndependent: clonedI32 instanceof Int32Array && clonedI32[0] === 42 && i32[0] === 1,
      slicedVals: [...slicedI32],
      mappedI8Vals: [...mappedI8],
      filteredU16Vals: [...filteredU16],
      sortedI32Vals: [...sortedI32],
      revI32Vals: [...revI32],
      withI32Vals: [...withI32],
      withOobErr,
    },
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;

      expect(res['i32'], <int>[1, 0, 0, 0, 0, 0, -2147483648]);
      expect(res['i32Len'], 7);
      expect(res['i32ByteLen'], 28);
      expect(res['i32Bpe'], 4);
      expect(res['i32PushErr'], isNotNull);

      expect(res['u32'], <int>[1, 0, 0, 0, 0, 0xFFFFFFFF]);
      expect(res['u32Len'], 6);
      expect(res['u32PopErr'], isNotNull);

      expect(res['f32Vals'], <Object?>[1.5, true, true, true, true, true]);
      expect(res['f32Len'], 6);
      expect(res['f32PushErr'], isNotNull);

      expect(res['f64Vals'], <Object?>[2.75, 1.0, 0.0, true]);
      expect(res['f64Len'], 4);

      expect(res['i16'], <int>[1, 0, 0, -32768, 32767]);
      expect(res['i16Len'], 5);

      expect(res['u16'], <int>[1, 0, 0, 65535, 1]);
      expect(res['u16Len'], 5);

      expect(res['i8'], <int>[1, 0, 0, 0, -128, 127]);
      expect(res['i8Len'], 6);

      final meta = res['meta'] as Map;
      expect(meta['isI32'], isTrue);
      expect(meta['isNotArray'], isTrue);
      expect(meta['isView'], isTrue);
      expect(meta['toStrTag'], '[object Int32Array]');
      expect(meta['f32Tag'], '[object Float32Array]');
      expect(meta['clonedIndependent'], isTrue);
      expect(meta['slicedVals'], <int>[1, 0]);
      expect(meta['mappedI8Vals'], <int>[2, 3, -128]);
      expect(meta['filteredU16Vals'], <int>[5, 10]);
      expect(meta['sortedI32Vals'], <int>[-2, 1, 3, 10]);
      expect(meta['revI32Vals'], <int>[3, 2, 1]);
      expect(meta['withI32Vals'], <int>[1, 9, 3]);
      expect(meta['withOobErr'], 'RangeError');
    });
  });

  group('R51-A4 (3): String match/matchAll & Array.from(string)/spread/Symbol.iterator DoS guards', () {
    test('enforces _maxArrayLength with JS RangeError while preserving valid boundary paths', () async {
      final engine = _createBareEngine('''
function catchName(fn) {
  try {
    fn();
    return null;
  } catch (e) {
    return e && e.name ? e.name : String(e);
  }
}

export function runValid() {
  const okMatch = 'ababa'.match(/a/g);
  const okStickyMatch = 'aaa'.match(/a/gy);
  const okMatchAll = Array.from('a1a2'.matchAll(/a(\\d)/g)).map((m) => m[1]);
  const okFromStr = Array.from('A😀B');
  const okSpreadStr = [...'A😀B'];
  const atCapFrom = Array.from('a'.repeat(100000)).length;
  const atCapMatch = 'a'.repeat(100000).match(/a/g).length;
  return {
    okMatch,
    okStickyMatch,
    okMatchAll,
    okFromStr,
    okSpreadStr,
    atCapFrom,
    atCapMatch,
  };
}

export function runMatchGlobalOver() {
  return catchName(() => 'a'.repeat(100001).match(/a/g));
}
export function runMatchStickyOver() {
  return catchName(() => 'a'.repeat(100001).match(/a/gy));
}
export function runMatchAllGlobalOver() {
  return catchName(() => 'a'.repeat(100001).matchAll(/a/g));
}
export function runMatchAllZeroWidthOver() {
  return catchName(() => 'b'.repeat(100001).matchAll(/a*/g));
}
export function runMatchAllStickyZeroWidthOver() {
  return catchName(() => 'b'.repeat(100001).matchAll(/a*/gy));
}
export function runMatchAllCoercedOver() {
  return catchName(() => 'a'.repeat(100001).matchAll('a'));
}
export function runIterOverflows() {
  const over = 'a'.repeat(100001);
  const overEmoji = '😀'.repeat(100001);
  const half = 'a'.repeat(60000);
  return {
    arrayFromStr: catchName(() => Array.from(over)),
    arrayFromEmoji: catchName(() => Array.from(overEmoji)),
    spreadStr: catchName(() => [...over]),
    spreadTwoHalves: catchName(() => [...half, ...half]),
    strSymbolIterator: catchName(() => over[Symbol.iterator]()),
  };
}
''');
      addTearDown(engine.dispose);

      final sw = Stopwatch()..start();
      final valid = await _runExport(engine, 'runValid') as Map;
      expect(valid['okMatch'], <Object?>['a', 'a', 'a']);
      expect(valid['okStickyMatch'], <Object?>['a', 'a', 'a']);
      expect(valid['okMatchAll'], <Object?>['1', '2']);
      expect(valid['okFromStr'], <Object?>['A', '😀', 'B']);
      expect(valid['okSpreadStr'], <Object?>['A', '😀', 'B']);
      expect(valid['atCapFrom'], 100000);
      expect(valid['atCapMatch'], 100000);

      expect(await _runExport(engine, 'runMatchGlobalOver'), 'RangeError');
      expect(await _runExport(engine, 'runMatchStickyOver'), 'RangeError');
      expect(await _runExport(engine, 'runMatchAllGlobalOver'), 'RangeError');
      expect(await _runExport(engine, 'runMatchAllZeroWidthOver'), 'RangeError');
      expect(await _runExport(engine, 'runMatchAllStickyZeroWidthOver'), 'RangeError');
      expect(await _runExport(engine, 'runMatchAllCoercedOver'), 'RangeError');

      final over = await _runExport(engine, 'runIterOverflows') as Map;
      sw.stop();

      expect(over['arrayFromStr'], 'RangeError');
      expect(over['arrayFromEmoji'], 'RangeError');
      expect(over['spreadStr'], 'RangeError');
      expect(over['spreadTwoHalves'], 'RangeError');
      expect(over['strSymbolIterator'], 'RangeError');
      expect(sw.elapsedMilliseconds, lessThan(5000));
    });

    test('repeated medium-size match/matchAll/Array.from/spread loops exhaust _maxSteps', () async {
      final cases = <String, String>{
        'match(/a/g) loop': '''
export function run() {
  const s = 'a'.repeat(50000);
  let n = 0;
  for (let i = 0; i < 20; i++) n += s.match(/a/g).length;
  return n;
}
''',
        'match(/a/gy) loop': '''
export function run() {
  const s = 'a'.repeat(50000);
  let n = 0;
  for (let i = 0; i < 20; i++) n += s.match(/a/gy).length;
  return n;
}
''',
        'matchAll(/a*/g) loop': '''
export function run() {
  const s = 'b'.repeat(50000);
  let n = 0;
  for (let i = 0; i < 20; i++) n += s.matchAll(/a*/g).length;
  return n;
}
''',
        'Array.from(string) loop': '''
export function run() {
  const s = 'a'.repeat(50000);
  let n = 0;
  for (let i = 0; i < 200; i++) n += Array.from(s).length;
  return n;
}
''',
        '[...string] loop': '''
export function run() {
  const s = 'a'.repeat(50000);
  let n = 0;
  for (let i = 0; i < 200; i++) n += [...s].length;
  return n;
}
''',
      };

      for (final entry in cases.entries) {
        await _expectStepLimitExceeded(entry.value, reason: entry.key);
      }
    });
  });

  group('R51-A4 (4): Array.prototype O(N) methods step-budget circuit breaker', () {
    test('repeated copyWithin/fill/slice/reverse/keys/values/entries/with on large arrays exhaust _maxSteps', () async {
      final cases = <String, String>{
        'Array.prototype.copyWithin': '''
export function run() {
  const a = 'x'.repeat(40000).split('');
  for (let i = 0; i < 300; i++) a.copyWithin(0, 1);
  return a.length;
}
''',
        'Array.prototype.fill': '''
export function run() {
  const a = 'x'.repeat(40000).split('');
  for (let i = 0; i < 300; i++) a.fill(i);
  return a[0];
}
''',
        'Array.prototype.slice': '''
export function run() {
  const a = 'x'.repeat(40000).split('');
  let n = 0;
  for (let i = 0; i < 300; i++) n += a.slice(0).length;
  return n;
}
''',
        'Array.prototype.reverse': '''
export function run() {
  const a = 'x'.repeat(40000).split('');
  for (let i = 0; i < 300; i++) a.reverse();
  return a[0];
}
''',
        'Array.prototype.keys': '''
export function run() {
  const a = 'x'.repeat(40000).split('');
  let n = 0;
  for (let i = 0; i < 300; i++) n += a.keys().length;
  return n;
}
''',
        'Array.prototype.values': '''
export function run() {
  const a = 'x'.repeat(40000).split('');
  let n = 0;
  for (let i = 0; i < 300; i++) n += a.values().length;
  return n;
}
''',
        'Array.prototype.entries': '''
export function run() {
  const a = 'x'.repeat(40000).split('');
  let n = 0;
  for (let i = 0; i < 300; i++) n += a.entries().length;
  return n;
}
''',
        'Array.prototype.with': '''
export function run() {
  const a = 'x'.repeat(40000).split('');
  let n = 0;
  for (let i = 0; i < 300; i++) n += a.with(0, i).length;
  return n;
}
''',
        'Array.prototype.toReversed': '''
export function run() {
  const a = 'x'.repeat(40000).split('');
  let n = 0;
  for (let i = 0; i < 300; i++) n += a.toReversed().length;
  return n;
}
''',
      };

      for (final entry in cases.entries) {
        await _expectStepLimitExceeded(entry.value, reason: entry.key);
      }
    });

    test('preserves normal Array.prototype copyWithin/fill/slice/reverse/keys/values/entries/with semantics', () async {
      final engine = _createBareEngine('''
export function run() {
  const cw = [1, 2, 3, 4, 5].copyWithin(0, 3);
  const fl = [1, 2, 3, 4].fill(9, 1, 3);
  const sl = [10, 20, 30, 40].slice(1, 3);
  const rv = [1, 2, 3, 4].reverse();
  const ks = [10, 20].keys();
  const vs = [10, 20].values();
  const es = [10, 20].entries();
  const wt = [1, 2, 3].with(-1, 99);
  return { cw, fl, sl, rv, ks, vs, es, wt };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['cw'], <int>[4, 5, 3, 4, 5]);
      expect(res['fl'], <int>[1, 9, 9, 4]);
      expect(res['sl'], <int>[20, 30]);
      expect(res['rv'], <int>[4, 3, 2, 1]);
      expect(res['ks'], <int>[0, 1]);
      expect(res['vs'], <int>[10, 20]);
      expect(res['es'], <Object?>[<Object?>[0, 10], <Object?>[1, 20]]);
      expect(res['wt'], <int>[1, 2, 99]);
    });
  });
}
