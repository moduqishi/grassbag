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
  group('R32-A2: Timers & timers/promises & AbortSignal.timeout safe int coercion', () {
    test('setTimeout/clearTimeout/setInterval/clearInterval/clearImmediate handle NaN/Infinity/-Infinity/undefined/non-numeric', () async {
      final engine = _createBareEngine('''
export function run() {
  const id1 = setTimeout(() => {}, NaN);
  const id2 = setTimeout(() => {}, Infinity);
  const id3 = setTimeout(() => {}, -Infinity);
  const id4 = setTimeout(() => {}, undefined);
  const id5 = setTimeout(() => {}, 'abc');
  clearTimeout(id1);
  clearTimeout(id2);
  clearTimeout(id3);
  clearTimeout(id4);
  clearTimeout(id5);
  clearTimeout(NaN);
  clearTimeout(Infinity);
  clearTimeout(-Infinity);
  clearTimeout(undefined);
  clearTimeout('abc');

  const iv1 = setInterval(() => {}, NaN);
  const iv2 = setInterval(() => {}, Infinity);
  const iv3 = setInterval(() => {}, -Infinity);
  const iv4 = setInterval(() => {}, undefined);
  const iv5 = setInterval(() => {}, 'abc');
  clearInterval(iv1);
  clearInterval(iv2);
  clearInterval(iv3);
  clearInterval(iv4);
  clearInterval(iv5);
  clearInterval(NaN);
  clearInterval(Infinity);
  clearInterval(-Infinity);
  clearInterval(undefined);
  clearInterval('abc');

  const imm = setImmediate(() => {});
  clearImmediate(imm);
  clearImmediate(NaN);
  clearImmediate(Infinity);
  clearImmediate(-Infinity);
  clearImmediate(undefined);
  clearImmediate('abc');

  const sig1 = AbortSignal.timeout(NaN);
  const sig2 = AbortSignal.timeout(Infinity);
  const sig3 = AbortSignal.timeout(-Infinity);
  const sig4 = AbortSignal.timeout(undefined);
  const sig5 = AbortSignal.timeout('abc');

  return {
    idsPositive: id1 > 0 && id2 > 0 && id3 > 0 && id4 > 0 && id5 > 0,
    ivsPositive: iv1 > 0 && iv2 > 0 && iv3 > 0 && iv4 > 0 && iv5 > 0,
    signalsCreated: !sig1.aborted && !sig2.aborted && !sig3.aborted && !sig4.aborted && !sig5.aborted,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['idsPositive'], isTrue);
      expect(res['ivsPositive'], isTrue);
      expect(res['signalsCreated'], isTrue);
    });

    test('node:timers/promises setTimeout and scheduler.wait handle NaN/-Infinity/undefined/non-numeric', () async {
      final engine = _createBareEngine('''
import { setTimeout as delay, scheduler } from 'node:timers/promises';

export async function run() {
  const a = await delay(NaN, 'nan');
  const b = await delay(-Infinity, 'ninf');
  const c = await delay(undefined, 'undef');
  const d = await delay('abc', 'str');
  await scheduler.wait(NaN);
  await scheduler.wait(-Infinity);
  await scheduler.wait(undefined);
  await scheduler.wait('abc');
  return [a, b, c, d];
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run');
      expect(res, <Object?>['nan', 'ninf', 'undef', 'str']);
    });
  });

  group('R32-A2: TypedArray / DataView / ArrayBuffer / Buffer safe int & ToUint8 coercion', () {
    test('ArrayBuffer & Uint8Array handle NaN/Infinity/-Infinity/undefined/non-numeric without crashing', () async {
      final engine = _createBareEngine('''
export function run() {
  const abNan = new ArrayBuffer(NaN);
  const abNegInf = new ArrayBuffer(-Infinity);
  const abUndef = new ArrayBuffer(undefined);
  const abStr = new ArrayBuffer('abc');

  const u8 = new Uint8Array([NaN, Infinity, -Infinity, undefined, 'abc', -1, 256, 257.9, '0xff']);
  const initBytes = [u8[0], u8[1], u8[2], u8[3], u8[4], u8[5], u8[6], u8[7], u8[8]];

  // Bracket access with non-finite / invalid keys
  const badGets = [u8[NaN], u8[Infinity], u8[-Infinity], u8[1.5]];
  u8[NaN] = 99;
  u8[Infinity] = 99;
  u8[-Infinity] = 99;
  u8[0] = NaN;
  u8[1] = Infinity;
  u8[2] = -Infinity;
  u8[3] = 'abc';
  u8[4] = -1;

  // Uint8Array methods
  const u8b = new Uint8Array([10, 20, 30, 40]);
  u8b.fill(NaN, NaN, 'abc');
  const afterNoopFill = [u8b[0], u8b[1], u8b[2], u8b[3]];
  u8b.fill(-1, -Infinity, Infinity);
  const afterFullFill = [u8b[0], u8b[1], u8b[2], u8b[3]];

  const u8c = new Uint8Array([1, 2, 3, 4]);
  const slNan = u8c.slice(NaN, Infinity).toString();
  const slInf = u8c.slice(Infinity).toString();
  const slNegInf = u8c.slice(-Infinity, 2).toString();
  const subNan = u8c.subarray(NaN, 'abc').toString();
  const subInf = u8c.subarray(1, Infinity).toString();

  u8c.set([NaN, Infinity, -2, 'abc'], NaN);
  const afterSet = u8c.toString();

  const idxNan = u8c.indexOf(NaN, NaN);
  const idxInf = u8c.indexOf(0, Infinity);
  const incNan = u8c.includes(NaN);
  const mapped = u8c.map(() => NaN).toString();

  const atNan = u8c.at(NaN);
  const atInf = u8c.at(Infinity);
  const atNegInf = u8c.at(-Infinity);
  const atStr = u8c.at('abc');

  return {
    abLens: [abNan.byteLength, abNegInf.byteLength, abUndef.byteLength, abStr.byteLength],
    initBytes,
    badGets,
    afterBadSets: [u8[0], u8[1], u8[2], u8[3], u8[4]],
    afterNoopFill,
    afterFullFill,
    slNan,
    slInf,
    slNegInf,
    subNan,
    subInf,
    afterSet,
    idxNan,
    idxInf,
    incNan,
    mapped,
    atNan,
    atInf,
    atNegInf,
    atStr,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['abLens'], <int>[0, 0, 0, 0]);
      expect(res['initBytes'], <int>[0, 0, 0, 0, 0, 255, 0, 1, 255]);
      expect(res['badGets'], <Object?>[null, null, null, null]);
      expect(res['afterBadSets'], <int>[0, 0, 0, 0, 255]);
      expect(res['afterNoopFill'], <int>[10, 20, 30, 40]);
      expect(res['afterFullFill'], <int>[255, 255, 255, 255]);
      expect(res['slNan'], '1,2,3,4');
      expect(res['slInf'], '');
      expect(res['slNegInf'], '1,2');
      expect(res['subNan'], '');
      expect(res['subInf'], '2,3,4');
      expect(res['afterSet'], '0,0,254,0');
      expect(res['idxNan'], -1);
      expect(res['idxInf'], -1);
      expect(res['incNan'], isFalse);
      expect(res['mapped'], '0,0,0,0');
      expect(res['atNan'], 0);
      expect(res['atInf'], isNull);
      expect(res['atNegInf'], isNull);
      expect(res['atStr'], 0);
    });

    test('Int8/Uint16/Int16/Uint32/Int32/Float32/Float64Array & DataView & Buffer handle non-finite inputs', () async {
      final engine = _createBareEngine('''
import { Buffer } from 'node:buffer';

export function run() {
  const f32 = new Float32Array(NaN);
  const f64 = new Float64Array(-Infinity);
  const i32 = new Int32Array([NaN, Infinity, -Infinity, undefined, 'abc', -1]);
  const u32 = Uint32Array.from([NaN, Infinity, -Infinity, undefined, 'abc', -1]);
  const u16 = Uint16Array.from([NaN, Infinity, -Infinity, undefined, 'abc', -1]);
  const i16 = Int16Array.from([NaN, Infinity, -Infinity, undefined, 'abc', 32768]);
  const i8 = Int8Array.from([NaN, Infinity, -Infinity, undefined, 'abc', 128]);

  const ab = new ArrayBuffer(8);
  function catchName(fn) {
    try {
      fn();
      return null;
    } catch (e) {
      return e.name;
    }
  }
  const dvInfLenErr = catchName(() => new DataView(ab, NaN, Infinity));
  const dv = new DataView(ab, NaN);
  dv.setUint8(NaN, -1);
  const dvSetInfErr = catchName(() => dv.setUint8(Infinity, NaN));
  dv.setUint16(2, Infinity, true);
  dv.setUint32(4, NaN, false);
  const dvReads = [
    dv.getUint8(NaN),
    catchName(() => dv.getUint8(Infinity)),
    catchName(() => dv.getUint8(-Infinity)),
    dv.getUint16('abc'),
    catchName(() => dv.getUint32(Infinity)),
    catchName(() => dv.getInt32(-Infinity)),
  ];

  const b1 = Buffer.alloc(NaN);
  const b2 = Buffer.allocUnsafe(-Infinity);
  const b3 = Buffer.alloc('abc');
  const bc = Buffer.concat([[NaN, Infinity, -Infinity, undefined, 'abc', -1, 258]]);

  return {
    f32Len: f32.length,
    f64Len: f64.length,
    i32,
    u32,
    u16,
    i16,
    i8,
    dvOffset: dv.byteOffset,
    dvLen: dv.byteLength,
    dvInfLenErr,
    dvSetInfErr,
    dvReads,
    bufLens: [b1.byteLength, b2.byteLength, b3.byteLength],
    bcStr: bc.toString(),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['f32Len'], 0);
      expect(res['f64Len'], 0);
      expect(res['i32'], <int>[0, 0, 0, 0, 0, -1]);
      expect(res['u32'], <int>[0, 0, 0, 0, 0, 0xFFFFFFFF]);
      expect(res['u16'], <int>[0, 0, 0, 0, 0, 0xFFFF]);
      expect(res['i16'], <int>[0, 0, 0, 0, 0, -32768]);
      expect(res['i8'], <int>[0, 0, 0, 0, 0, -128]);
      expect(res['dvOffset'], 0);
      expect(res['dvLen'], 8);
      expect(res['dvInfLenErr'], 'RangeError');
      expect(res['dvSetInfErr'], 'RangeError');
      expect(res['dvReads'], <Object?>[255, 'RangeError', 'RangeError', 0xFF00, 'RangeError', 'RangeError']);
      expect(res['bufLens'], <int>[0, 0, 0]);
      expect(res['bcStr'], '0,0,0,0,0,255,2');
    });
  });

  group('R32-A2: RegExp.lastIndex, Array & String stdlib safe int coercion', () {
    test('RegExp.lastIndex handles NaN/Infinity/-Infinity/undefined/non-numeric', () async {
      final engine = _createBareEngine('''
export function run() {
  const re = /a/g;
  const results = [];
  re.lastIndex = NaN;
  results.push(re.lastIndex);
  re.lastIndex = Infinity;
  results.push(re.lastIndex > 0);
  re.lastIndex = -Infinity;
  results.push(re.lastIndex);
  re.lastIndex = undefined;
  results.push(re.lastIndex);
  re.lastIndex = 'abc';
  results.push(re.lastIndex);
  re.lastIndex = 2;
  results.push(re.lastIndex);
  return results;
}
''');
      addTearDown(engine.dispose);

      expect(await _runExport(engine, 'run'), <Object?>[0, true, 0, 0, 0, 2]);
    });

    test('Array fill/slice/splice/at/toSpliced/with/from & indexing handle NaN/Infinity/-Infinity/undefined/non-numeric', () async {
      final engine = _createBareEngine('''
export function run() {
  const base = [10, 20, 30, 40];
  const bracketGets = [base[NaN], base[Infinity], base[-Infinity], base[1.5]];
  const inChecks = [NaN in base, Infinity in base, -Infinity in base, 1 in base];
  base[NaN] = 999;
  base[Infinity] = 999;
  base[-Infinity] = 999;

  const filled1 = [1, 2, 3].fill(9, NaN, 'abc');
  const filled2 = [1, 2, 3].fill(9, -Infinity, Infinity);

  const sliced = {
    nan: base.slice(NaN),
    inf: base.slice(Infinity),
    negInf: base.slice(-Infinity),
    zeroInf: base.slice(0, Infinity),
    zeroNegInf: base.slice(0, -Infinity),
    zeroNan: base.slice(0, NaN),
    zeroUndef: base.slice(0, undefined),
    zeroStr: base.slice(0, 'abc'),
  };

  const sp1 = [1, 2, 3];
  const sp1Removed = sp1.splice(NaN, 'abc');
  const sp2 = [1, 2, 3];
  const sp2Removed = sp2.splice(-Infinity, Infinity, 9);
  const sp3 = [1, 2, 3];
  const sp3Removed = sp3.splice(Infinity, NaN);

  const ats = [base.at(NaN), base.at(Infinity), base.at(-Infinity), base.at(undefined), base.at('abc')];
  const toSp1 = [1, 2, 3].toSpliced(NaN, NaN, 99);
  const toSp2 = [1, 2, 3].toSpliced(-Infinity, Infinity);
  const catchErr = (fn) => {
    try {
      fn();
      return null;
    } catch (e) {
      return e && e.name ? e.name : String(e);
    }
  };
  const withNan = [1, 2, 3].with(NaN, 88);
  const withInf = catchErr(() => [1, 2, 3].with(Infinity, 88));
  const withNegInf = catchErr(() => [1, 2, 3].with(-Infinity, 88));
  const withStr = [1, 2, 3].with('abc', 77);
  const fromNan = Array.from({ length: NaN });
  const fromNegInf = Array.from({ length: -Infinity });

  return {
    baseLen: base.length,
    bracketGets,
    inChecks,
    filled1,
    filled2,
    sliced,
    sp1,
    sp1Removed,
    sp2,
    sp2Removed,
    sp3,
    sp3Removed,
    ats,
    toSp1,
    toSp2,
    withNan,
    withInf,
    withNegInf,
    withStr,
    fromNanLen: fromNan.length,
    fromNegInfLen: fromNegInf.length,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['baseLen'], 4);
      expect(res['bracketGets'], <Object?>[null, null, null, null]);
      expect(res['inChecks'], <bool>[false, false, false, true]);
      expect(res['filled1'], <int>[1, 2, 3]);
      expect(res['filled2'], <int>[9, 9, 9]);
      final sliced = res['sliced'] as Map;
      expect(sliced['nan'], <int>[10, 20, 30, 40]);
      expect(sliced['inf'], <int>[]);
      expect(sliced['negInf'], <int>[10, 20, 30, 40]);
      expect(sliced['zeroInf'], <int>[10, 20, 30, 40]);
      expect(sliced['zeroNegInf'], <int>[]);
      expect(sliced['zeroNan'], <int>[]);
      expect(sliced['zeroUndef'], <int>[10, 20, 30, 40]);
      expect(sliced['zeroStr'], <int>[]);
      expect(res['sp1'], <int>[1, 2, 3]);
      expect(res['sp1Removed'], <int>[]);
      expect(res['sp2'], <int>[9]);
      expect(res['sp2Removed'], <int>[1, 2, 3]);
      expect(res['sp3'], <int>[1, 2, 3]);
      expect(res['sp3Removed'], <int>[]);
      expect(res['ats'], <Object?>[10, null, null, 10, 10]);
      expect(res['toSp1'], <int>[99, 1, 2, 3]);
      expect(res['toSp2'], <int>[]);
      expect(res['withNan'], <int>[88, 2, 3]);
      expect(res['withInf'], 'RangeError');
      expect(res['withNegInf'], 'RangeError');
      expect(res['withStr'], <int>[77, 2, 3]);
      expect(res['fromNanLen'], 0);
      expect(res['fromNegInfLen'], 0);
    });

    test('String substr/repeat/charAt/charCodeAt/codePointAt/at & indexing obey ECMAScript semantics', () async {
      final engine = _createBareEngine('''
export function run() {
  const s = 'abcdef';
  const catchErr = (fn) => {
    try {
      fn();
      return null;
    } catch (e) {
      return e && e.name ? e.name : String(e);
    }
  };

  return {
    bracket: [s[NaN], s[Infinity], s[-Infinity], s[1.5]],
    substr: {
      nan: s.substr(NaN),
      inf: s.substr(Infinity),
      negInf: s.substr(-Infinity),
      oneNan: s.substr(1, NaN),
      oneInf: s.substr(1, Infinity),
      oneNegInf: s.substr(1, -Infinity),
      oneUndef: s.substr(1, undefined),
      strArgs: s.substr('abc', 'def'),
    },
    repeat: {
      emptyArg: 'ab'.repeat(),
      undef: 'ab'.repeat(undefined),
      nan: 'ab'.repeat(NaN),
      str: 'ab'.repeat('abc'),
      zero: 'ab'.repeat(0),
      negFrac: 'ab'.repeat(-0.5),
      normal: 'ab'.repeat(3),
      numStr: 'ab'.repeat('2'),
      negErr: catchErr(() => 'ab'.repeat(-1)),
      negInfErr: catchErr(() => 'ab'.repeat(-Infinity)),
      posInfErr: catchErr(() => 'ab'.repeat(Infinity)),
      emptyStrInfErr: catchErr(() => ''.repeat(Infinity)),
      emptyStrNegErr: catchErr(() => ''.repeat(-1)),
    },
    charAt: [s.charAt(NaN), s.charAt(Infinity), s.charAt(-Infinity), s.charAt(undefined), s.charAt('abc')],
    charCodeAt: [
      s.charCodeAt(NaN),
      Number.isNaN(s.charCodeAt(Infinity)),
      Number.isNaN(s.charCodeAt(-Infinity)),
      s.charCodeAt(undefined),
      s.charCodeAt('abc'),
    ],
    codePointAt: [
      s.codePointAt(NaN),
      s.codePointAt(Infinity),
      s.codePointAt(-Infinity),
      s.codePointAt(undefined),
      s.codePointAt('abc'),
    ],
    at: [s.at(NaN), s.at(Infinity), s.at(-Infinity), s.at(undefined), s.at('abc')],
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['bracket'], <Object?>[null, null, null, null]);

      final substr = res['substr'] as Map;
      expect(substr['nan'], 'abcdef');
      expect(substr['inf'], '');
      expect(substr['negInf'], 'abcdef');
      expect(substr['oneNan'], '');
      expect(substr['oneInf'], 'bcdef');
      expect(substr['oneNegInf'], '');
      expect(substr['oneUndef'], 'bcdef');
      expect(substr['strArgs'], '');

      final repeat = res['repeat'] as Map;
      expect(repeat['emptyArg'], '');
      expect(repeat['undef'], '');
      expect(repeat['nan'], '');
      expect(repeat['str'], '');
      expect(repeat['zero'], '');
      expect(repeat['negFrac'], '');
      expect(repeat['normal'], 'ababab');
      expect(repeat['numStr'], 'abab');
      expect(repeat['negErr'], 'RangeError');
      expect(repeat['negInfErr'], 'RangeError');
      expect(repeat['posInfErr'], 'RangeError');
      expect(repeat['emptyStrInfErr'], 'RangeError');
      expect(repeat['emptyStrNegErr'], 'RangeError');

      expect(res['charAt'], <String>['a', '', '', 'a', 'a']);
      expect(res['charCodeAt'], <Object?>[97, true, true, 97, 97]);
      expect(res['codePointAt'], <Object?>[97, null, null, 97, 97]);
      expect(res['at'], <Object?>['a', null, null, 'a', 'a']);
    });
  });

  group('R32-A2: BigInt, WebSocket.close, Animation.repeatCount, Response, Intl safe int coercion', () {
    test('BigInt, BigInt.asIntN, BigInt.asUintN handle NaN/Infinity/-Infinity/undefined/non-numeric', () async {
      final engine = _createBareEngine('''
export function run() {
  return {
    biNan: BigInt(NaN),
    biInf: typeof BigInt(Infinity),
    biNegInf: typeof BigInt(-Infinity),
    asUintNanBits: BigInt.asUintN(NaN, 255),
    asUintNanVal: BigInt.asUintN(8, NaN),
    asUintInfBits: BigInt.asUintN(Infinity, 42),
    asUintNegInfBits: BigInt.asUintN(-Infinity, 42),
    asUintUndef: BigInt.asUintN(undefined, undefined),
    asUintStr: BigInt.asUintN('abc', 'def'),
    asUintNormal: BigInt.asUintN(8, 257),
    asIntNanBits: BigInt.asIntN(NaN, 255),
    asIntNanVal: BigInt.asIntN(8, NaN),
    asIntInfBits: BigInt.asIntN(Infinity, -5),
    asIntNegInfBits: BigInt.asIntN(-Infinity, 42),
    asIntUndef: BigInt.asIntN(undefined, undefined),
    asIntStr: BigInt.asIntN('abc', 'def'),
    asIntNormal: BigInt.asIntN(8, 255),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['biNan'], 0);
      expect(res['biInf'], 'number');
      expect(res['biNegInf'], 'number');
      expect(res['asUintNanBits'], 0);
      expect(res['asUintNanVal'], 0);
      expect(res['asUintInfBits'], 42);
      expect(res['asUintNegInfBits'], 0);
      expect(res['asUintUndef'], 0);
      expect(res['asUintStr'], 0);
      expect(res['asUintNormal'], 1);
      expect(res['asIntNanBits'], 0);
      expect(res['asIntNanVal'], 0);
      expect(res['asIntInfBits'], -5);
      expect(res['asIntNegInfBits'], 0);
      expect(res['asIntUndef'], 0);
      expect(res['asIntStr'], 0);
      expect(res['asIntNormal'], -1);
    });

    test('WebSocket.close code & Animation.repeatCount & Response & Intl handle NaN/Infinity/-Infinity/undefined/non-numeric', () async {
      final engine = _createBareEngine('''
export async function run() {
  const codes = [];
  const ws = new WebSocket('wss://example.com');
  ws.onclose = (ev) => codes.push(ev.code);
  ws.close(NaN);
  ws.close(Infinity);
  ws.close(-Infinity);
  ws.close(undefined);
  ws.close('abc');
  ws.close(1001);

  await Promise.resolve();

  const a1 = Animation.default.repeatCount(NaN);
  const a2 = Animation.easeIn(0.2).repeatCount(-Infinity);
  const a3 = Animation.easeOut(0.2).repeatCount(Infinity);
  const a4 = Animation.easeInOut(0.2).repeatCount(undefined);
  const a5 = Animation.linear(0.2).repeatCount('abc');
  const a6 = Animation.linear(0.2).repeatCount(3);

  const r1 = new Response('ok', { status: NaN });
  const r2 = new Response('ok', { status: Infinity });
  const r3 = new Response('ok', { status: 'abc' });

  const nf = new Intl.NumberFormat('zh-CN', {
    maximumFractionDigits: NaN,
    minimumFractionDigits: -Infinity,
  });
  const dtf = new Intl.DateTimeFormat('zh-CN');

  return {
    codes,
    animCounts: [a1.repeatCount, a2.repeatCount, a3.repeatCount > 0, a4.repeatCount, a5.repeatCount, a6.repeatCount],
    respStatuses: [r1.status, r2.status > 0, r3.status],
    nfOut: nf.format(12.34),
    dtfNanLen: dtf.format(NaN).length > 0,
    dtfInfLen: dtf.format(Infinity).length > 0,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      final codes = res['codes'] as List;
      expect(codes[0], 1000);
      expect(codes[1], isA<int>());
      expect(codes[2], isA<int>());
      expect(codes[3], 1000);
      expect(codes[4], 1000);
      expect(codes[5], 1001);
      expect(res['animCounts'], <Object?>[1, 0, true, 1, 1, 3]);
      expect(res['respStatuses'], <Object?>[200, true, 200]);
      expect(res['nfOut'], '12.34');
      expect(res['dtfNanLen'], isTrue);
      expect(res['dtfInfLen'], isTrue);
    });
  });
}
