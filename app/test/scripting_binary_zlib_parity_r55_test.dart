import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/ui_adapter/scripting_runtime.dart';
import 'package:grassbag/ui_adapter/scripting_zlib_stub.dart' as zlib_stub;

ScriptingEngine _createBareEngine(
  String code, {
  Map<String, Object?> Function(ScriptingEngine engine)? hostBindingsBuilder,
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
  group('R55-A4 (1): ArrayBuffer / TypedArray / DataView shared backing buffer views', () {
    test('ArrayBuffer, DataView, Uint8Array, Uint8ClampedArray, Int32Array, Float64Array share memory with non-zero byteOffset', () async {
      final engine = _createBareEngine('''
import { Buffer } from 'node:buffer';

export function run() {
  const ab = new ArrayBuffer(24);
  const dv = new DataView(ab);
  const u8Full = new Uint8Array(ab);
  const u8Mid = new Uint8Array(ab, 4, 8);
  const u8c = new Uint8ClampedArray(ab, 4, 4);
  const i32 = new Int32Array(ab, 4, 2);
  const f64 = new Float64Array(ab, 16, 1);

  // Detect host endianness dynamically via shared ArrayBuffer
  const probeAb = new ArrayBuffer(4);
  new Uint32Array(probeAb)[0] = 0x01020304;
  const isLittleEndian = new Uint8Array(probeAb)[0] === 0x04;

  // 1) Write via DataView -> immediately visible in Uint8Array, Uint8ClampedArray, Int32Array, Float64Array
  dv.setInt32(4, 0x11223344, isLittleEndian);
  dv.setInt32(8, -1234567, isLittleEndian);
  dv.setFloat64(16, 3.141592653589793, isLittleEndian);

  const i32FromDv = [i32[0], i32[1]];
  const f64FromDv = f64[0];
  const u8MidFirst = u8Mid[0];
  const u8cFirst = u8c[0];

  // 2) Write via Int32Array and Float64Array -> immediately visible in DataView and Uint8Array
  i32[0] = -42;
  i32[1] = 0x7F00AA55;
  f64[0] = -9876.54321;

  const dvI32_0 = dv.getInt32(4, isLittleEndian);
  const dvI32_1 = dv.getInt32(8, isLittleEndian);
  const dvF64 = dv.getFloat64(16, isLittleEndian);

  // 3) Write via Uint8ClampedArray -> clamps to [0, 255] and mutates shared buffer
  u8c[0] = 500;
  u8c[1] = -20;
  const u8AfterClamped = [u8Mid[0], u8Mid[1], u8Full[4], u8Full[5], dv.getUint8(4), dv.getUint8(5)];

  // 4) Other numeric TypedArray types share the same buffer too (Int8, Int16, Uint16, Uint32, Float32)
  const ab2 = new ArrayBuffer(12);
  const i8 = new Int8Array(ab2, 0, 4);
  const u16 = new Uint16Array(ab2, 0, 2);
  const i16 = new Int16Array(ab2, 0, 2);
  const u32 = new Uint32Array(ab2, 4, 1);
  const f32 = new Float32Array(ab2, 8, 1);
  const dv2 = new DataView(ab2);
  u16[0] = 0xFF80;
  u32[0] = 0xDEADBEEF;
  f32[0] = 1.5;

  // 5) Synthetic __gb_arraybuffer__ object is explicitly recognized as ArrayBuffer
  const rawAb = { __gb_arraybuffer__: [10, 20, 30, 40, 50, 60, 70, 80] };
  const rawU8 = new Uint8Array(rawAb, 2, 4);
  const rawI16 = new Int16Array(rawAb, 2, 2);
  rawU8[0] = 0x34;
  rawU8[1] = 0x12;
  const rawI16Expected = isLittleEndian ? 0x1234 : 0x3412;

  // 6) ArrayBuffer.prototype.slice returns an independent copy
  const abSliced = ab.slice(4, 12);
  const abSlicedU8 = new Uint8Array(abSliced);
  abSlicedU8[0] = 0x99;

  // 7) Buffer.from(ab, byteOffset, length) shares backing buffer
  const nodeBuf = Buffer.from(ab, 0, 4);
  nodeBuf[0] = 0xAB;
  nodeBuf[3] = 0xCD;

  return {
    abTag: Object.prototype.toString.call(ab),
    dvTag: Object.prototype.toString.call(dv),
    abIsAb: ab instanceof ArrayBuffer,
    abIsNotU8: !(ab instanceof Uint8Array),
    abIsNotView: !ArrayBuffer.isView(ab),
    abIsNotNodeBuf: !Buffer.isBuffer(ab),
    u8IsNodeBuf: Buffer.isBuffer(u8Full),
    bufferIdentity: u8Mid.buffer === ab && u8c.buffer === ab && i32.buffer === ab && f64.buffer === ab && dv.buffer === ab,
    offsets: [u8Mid.byteOffset, u8Mid.byteLength, i32.byteOffset, i32.byteLength, f64.byteOffset, f64.byteLength],
    i32FromDv,
    f64FromDv,
    u8MidFirstMatch: u8MidFirst === (isLittleEndian ? 0x44 : 0x11) && u8cFirst === u8MidFirst,
    dvI32_0,
    dvI32_1,
    dvF64,
    u8AfterClamped,
    i16Signed: i16[0],
    i8Check: isLittleEndian ? i8[0] === -128 && i8[1] === -1 : i8[0] === -1 && i8[1] === -128,
    dv2U32: dv2.getUint32(4, isLittleEndian),
    dv2F32: dv2.getFloat32(8, isLittleEndian),
    rawAbShared: rawI16[0] === rawI16Expected && rawU8.buffer === rawAb,
    abSliceIndependent: abSliced instanceof ArrayBuffer && abSliced.byteLength === 8 && u8Full[4] !== 0x99,
    nodeBufShared: u8Full[0] === 0xAB && u8Full[3] === 0xCD && dv.getUint8(0) === 0xAB,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['abTag'], '[object ArrayBuffer]');
      expect(res['dvTag'], '[object DataView]');
      expect(res['abIsAb'], isTrue);
      expect(res['abIsNotU8'], isTrue);
      expect(res['abIsNotView'], isTrue);
      expect(res['abIsNotNodeBuf'], isTrue);
      expect(res['u8IsNodeBuf'], isTrue);
      expect(res['bufferIdentity'], isTrue);
      expect(res['offsets'], <int>[4, 8, 4, 8, 16, 8]);
      expect(res['i32FromDv'], <int>[0x11223344, -1234567]);
      expect(res['f64FromDv'], closeTo(3.141592653589793, 1e-12));
      expect(res['u8MidFirstMatch'], isTrue);
      expect(res['dvI32_0'], -42);
      expect(res['dvI32_1'], 0x7F00AA55);
      expect(res['dvF64'], closeTo(-9876.54321, 1e-12));
      expect(res['u8AfterClamped'], <int>[255, 0, 255, 0, 255, 0]);
      expect(res['i16Signed'], -128);
      expect(res['i8Check'], isTrue);
      expect(res['dv2U32'], 0xDEADBEEF);
      expect(res['dv2F32'], closeTo(1.5, 1e-6));
      expect(res['rawAbShared'], isTrue);
      expect(res['abSliceIndependent'], isTrue);
      expect(res['nodeBufShared'], isTrue);
    });

    test('subarray() shares underlying buffer with exact byteOffset/byteLength while slice() creates an independent copy', () async {
      final engine = _createBareEngine('''
export function run() {
  // Uint8Array subarray vs slice (including nested subarray)
  const u8 = new Uint8Array([10, 20, 30, 40, 50, 60, 70, 80]);
  const sub1 = u8.subarray(2, 7);       // [30, 40, 50, 60, 70], byteOffset = 2
  const sub2 = sub1.subarray(1, 4);     // [40, 50, 60], byteOffset = 3
  const sliced = u8.slice(2, 6);        // independent copy [30, 40, 50, 60], byteOffset = 0

  sub2[1] = 222; // mutates index 4 of u8
  sliced[0] = 99; // must NOT affect u8

  // Uint8ClampedArray subarray vs slice
  const u8c = new Uint8ClampedArray([1, 2, 3, 4, 5]);
  const u8cSub = u8c.subarray(1, 4);
  const u8cSlice = u8c.slice(1, 4);
  u8cSub[0] = 300; // clamps to 255 and updates u8c[1]
  u8cSlice[0] = 77; // must NOT update u8c[1]

  // Int32Array subarray vs slice
  const i32 = new Int32Array([100, 200, 300, 400, 500]);
  const i32Sub = i32.subarray(1, 4);    // [200, 300, 400], byteOffset = 4, byteLength = 12
  const i32Nested = i32Sub.subarray(1); // [300, 400], byteOffset = 8, byteLength = 8
  const i32Slice = i32.slice(1, 4);     // independent copy

  i32Nested[0] = -777; // updates i32[2] and i32Sub[1]
  i32Slice[1] = 9999;  // must NOT affect i32[2]

  // Float64Array subarray vs slice
  const f64 = new Float64Array([1.25, 2.5, 3.75, 5.0]);
  const f64Sub = f64.subarray(2);       // byteOffset = 16, byteLength = 16
  const f64Slice = f64.slice(2);
  f64Sub[0] = 42.5;
  f64Slice[0] = -1.0;

  // TextDecoder respects subarray view bounds
  const textU8 = new TextEncoder().encode('hello world');
  const decodedSub = new TextDecoder().decode(textU8.subarray(6, 11));

  return {
    u8Vals: [...u8],
    sub1Meta: [sub1.byteOffset, sub1.byteLength, sub1.length, sub1.buffer === u8.buffer],
    sub2Meta: [sub2.byteOffset, sub2.byteLength, sub2.length, sub2.buffer === u8.buffer],
    slicedMeta: [sliced.byteOffset, sliced.byteLength, sliced.length, sliced.buffer !== u8.buffer],
    slicedVals: [...sliced],
    u8cMutated: u8c[1],
    u8cSubShared: u8cSub.buffer === u8c.buffer && u8cSub.byteOffset === 1,
    u8cSliceIndependent: u8cSlice.buffer !== u8c.buffer && u8cSlice[0] === 77,
    i32Vals: [...i32],
    i32SubMeta: [i32Sub.byteOffset, i32Sub.byteLength, i32Sub.length, i32Sub.buffer === i32.buffer],
    i32NestedMeta: [i32Nested.byteOffset, i32Nested.byteLength, i32Nested.length, i32Nested.buffer === i32.buffer],
    i32SliceMeta: [i32Slice.byteOffset, i32Slice.byteLength, i32Slice.buffer !== i32.buffer, i32Slice[1]],
    f64Vals: [...f64],
    f64SubMeta: [f64Sub.byteOffset, f64Sub.byteLength, f64Sub.buffer === f64.buffer],
    f64SliceIndependent: f64Slice.buffer !== f64.buffer && f64Slice[0] === -1.0,
    decodedSub,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['u8Vals'], <int>[10, 20, 30, 40, 222, 60, 70, 80]);
      expect(res['sub1Meta'], <Object?>[2, 5, 5, true]);
      expect(res['sub2Meta'], <Object?>[3, 3, 3, true]);
      expect(res['slicedMeta'], <Object?>[0, 4, 4, true]);
      expect(res['slicedVals'], <int>[99, 40, 50, 60]);
      expect(res['u8cMutated'], 255);
      expect(res['u8cSubShared'], isTrue);
      expect(res['u8cSliceIndependent'], isTrue);
      expect(res['i32Vals'], <int>[100, 200, -777, 400, 500]);
      expect(res['i32SubMeta'], <Object?>[4, 12, 3, true]);
      expect(res['i32NestedMeta'], <Object?>[8, 8, 2, true]);
      expect(res['i32SliceMeta'], <Object?>[0, 12, true, 9999]);
      expect(res['f64Vals'], <double>[1.25, 2.5, 42.5, 5.0]);
      expect(res['f64SubMeta'], <Object?>[16, 16, true]);
      expect(res['f64SliceIndependent'], isTrue);
      expect(res['decodedSub'], 'world');
    });

    test('u8.buffer and numeric TypedArray .buffer round-trip through DataView and Uint8Array', () async {
      final engine = _createBareEngine('''
export function run() {
  const u8 = new Uint8Array([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08]);
  const u8BufIsAb = u8.buffer instanceof ArrayBuffer;
  const dvFull = new DataView(u8.buffer);
  const bigEndianU32 = dvFull.getUint32(0, false);

  const sub = u8.subarray(2, 6);
  const dvSub = new DataView(sub.buffer, sub.byteOffset, sub.byteLength);
  const subView = new Uint8Array(sub.buffer, sub.byteOffset, sub.byteLength);
  dvSub.setUint16(0, 0xCAFE, false);

  // Numeric TypedArray .buffer -> DataView & Uint8Array
  const i32 = new Int32Array([0, 0]);
  const i32BufIsAb = i32.buffer instanceof ArrayBuffer;
  const i32Dv = new DataView(i32.buffer, i32.byteOffset, i32.byteLength);
  i32Dv.setUint8(0, 0x11);
  i32Dv.setUint8(1, 0x22);
  i32Dv.setUint8(2, 0x33);
  i32Dv.setUint8(3, 0x44);
  const i32Bytes = [...new Uint8Array(i32.buffer, 0, 4)];

  // structuredClone preserves ArrayBuffer / DataView independence
  const clonedAb = structuredClone(u8.buffer);
  new Uint8Array(clonedAb)[0] = 0xFF;
  const clonedDv = structuredClone(dvSub);
  clonedDv.setUint8(0, 0x00);

  return {
    u8BufIsAb,
    u8BufLen: u8.buffer.byteLength,
    bigEndianU32,
    subAfterDvWrite: [...sub],
    subViewAfterDvWrite: [...subView],
    u8AfterDvWrite: [...u8],
    i32BufIsAb,
    i32BufLen: i32.buffer.byteLength,
    i32Bytes,
    clonedAbOk: clonedAb instanceof ArrayBuffer && u8[0] === 0x01,
    clonedDvOk: clonedDv instanceof DataView && clonedDv.byteLength === 4 && sub[0] === 0xCA,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['u8BufIsAb'], isTrue);
      expect(res['u8BufLen'], 8);
      expect(res['bigEndianU32'], 0x01020304);
      expect(res['subAfterDvWrite'], <int>[0xCA, 0xFE, 0x05, 0x06]);
      expect(res['subViewAfterDvWrite'], <int>[0xCA, 0xFE, 0x05, 0x06]);
      expect(res['u8AfterDvWrite'], <int>[0x01, 0x02, 0xCA, 0xFE, 0x05, 0x06, 0x07, 0x08]);
      expect(res['i32BufIsAb'], isTrue);
      expect(res['i32BufLen'], 8);
      expect(res['i32Bytes'], <int>[0x11, 0x22, 0x33, 0x44]);
      expect(res['clonedAbOk'], isTrue);
      expect(res['clonedDvOk'], isTrue);
    });
  });

  group('R55-A4 (2): Uint8Array.from(src, mapFn, thisArg) & strict RangeError checks', () {
    test('Uint8Array.from and Uint8ClampedArray.from support mapFn, thisArg, strings, array-likes, and step accounting', () async {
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

  const ctx = { base: 10 };
  const mappedU8 = Uint8Array.from([1, 2, 3, 250], function (v, i) {
    return this.base + v + i;
  }, ctx);

  const mappedClamped = Uint8ClampedArray.from([-5, 10, 250], function (v, i) {
    return v * this.base + i;
  }, ctx);

  const fromStr = Uint8Array.from('123', (ch) => Number(ch) * 10);
  const fromArrayLike = Uint8Array.from({ length: 4, 0: 5, 1: 15, 2: 25, 3: 35 }, (v, i) => v + i);
  const fromSet = Uint8Array.from(new Set([7, 8, 9]), (v) => v * 2);
  const badMapFnErr = catchName(() => Uint8Array.from([1, 2], 123));

  return {
    mappedU8: [...mappedU8],
    mappedClamped: [...mappedClamped],
    fromStr: [...fromStr],
    fromArrayLike: [...fromArrayLike],
    fromSet: [...fromSet],
    badMapFnErr,
    u8Bpe: Uint8Array.BYTES_PER_ELEMENT,
    u8InstBpe: mappedU8.BYTES_PER_ELEMENT,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['mappedU8'], <int>[11, 13, 15, 7]);
      expect(res['mappedClamped'], <int>[0, 101, 255]);
      expect(res['fromStr'], <int>[10, 20, 30]);
      expect(res['fromArrayLike'], <int>[5, 16, 27, 38]);
      expect(res['fromSet'], <int>[14, 16, 18]);
      expect(res['badMapFnErr'], 'TypeError');
      expect(res['u8Bpe'], 1);
      expect(res['u8InstBpe'], 1);

      // Step accounting DoS guard on Uint8Array.from(src, mapFn)
      await _expectStepLimitExceeded(
        '''
export function run() {
  const src = new Uint8Array(60000);
  let total = 0;
  for (let i = 0; i < 20; i++) {
    total += Uint8Array.from(src, (v) => v + 1).length;
  }
  return total;
}
''',
        reason: 'Uint8Array.from with mapFn must charge step budget per iteration',
      );
    });

    test('DataView and TypedArray constructors strictly throw RangeError on negative, non-finite, unaligned, or OOB args', () async {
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

  const ab10 = new ArrayBuffer(10);
  const ab8 = new ArrayBuffer(8);

  return {
    // DataView constructor validation
    dvNegOff: catchName(() => new DataView(ab8, -1)),
    dvNegLen: catchName(() => new DataView(ab8, 0, -1)),
    dvInfOff: catchName(() => new DataView(ab8, Infinity)),
    dvNegInfOff: catchName(() => new DataView(ab8, -Infinity)),
    dvInfLen: catchName(() => new DataView(ab8, 0, Infinity)),
    dvOobOff: catchName(() => new DataView(ab8, 9)),
    dvOobLen: catchName(() => new DataView(ab8, 4, 5)),
    dvBadBuf: catchName(() => new DataView(123)),
    dvValidEdge: new DataView(ab8, 8, 0).byteLength,
    dvValidNanOff: new DataView(ab8, NaN).byteOffset,

    // Uint8Array / Uint8ClampedArray over ArrayBuffer validation
    u8NegOff: catchName(() => new Uint8Array(ab8, -1)),
    u8NegLen: catchName(() => new Uint8Array(ab8, 0, -1)),
    u8InfOff: catchName(() => new Uint8Array(ab8, Infinity)),
    u8InfLen: catchName(() => new Uint8Array(ab8, 0, Infinity)),
    u8OobOff: catchName(() => new Uint8Array(ab8, 9)),
    u8OobLen: catchName(() => new Uint8Array(ab8, 5, 4)),
    u8cNegOff: catchName(() => new Uint8ClampedArray(ab8, -2)),
    u8cOobLen: catchName(() => new Uint8ClampedArray(ab8, 6, 3)),
    u8ValidEdge: new Uint8Array(ab8, 8).length,

    // Numeric TypedArray alignment & bounds validation
    i16UnalignedOff: catchName(() => new Int16Array(ab8, 1)),
    u16UnalignedOff: catchName(() => new Uint16Array(ab8, 3)),
    i32UnalignedOff: catchName(() => new Int32Array(ab8, 2)),
    i32UnalignedRem: catchName(() => new Int32Array(ab10)),
    i32UnalignedRemOff: catchName(() => new Int32Array(ab10, 4)),
    i32ValidSub: new Int32Array(ab10, 4, 1).length,
    i32OobLen: catchName(() => new Int32Array(ab10, 4, 2)),
    i32NegOff: catchName(() => new Int32Array(ab8, -4)),
    i32NegLen: catchName(() => new Int32Array(ab8, 0, -1)),
    i32InfLen: catchName(() => new Int32Array(ab8, 0, Infinity)),
    u32OobOff: catchName(() => new Uint32Array(ab8, 12)),
    f32UnalignedOff: catchName(() => new Float32Array(ab8, 2)),
    f64UnalignedOff: catchName(() => new Float64Array(ab10, 4)),
    f64UnalignedRem: catchName(() => new Float64Array(ab10)),
    f64OobLen: catchName(() => new Float64Array(ab10, 0, 2)),
    f64ValidSub: new Float64Array(ab10, 0, 1).length,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      for (final key in const <String>[
        'dvNegOff',
        'dvNegLen',
        'dvInfOff',
        'dvNegInfOff',
        'dvInfLen',
        'dvOobOff',
        'dvOobLen',
        'u8NegOff',
        'u8NegLen',
        'u8InfOff',
        'u8InfLen',
        'u8OobOff',
        'u8OobLen',
        'u8cNegOff',
        'u8cOobLen',
        'i16UnalignedOff',
        'u16UnalignedOff',
        'i32UnalignedOff',
        'i32UnalignedRem',
        'i32UnalignedRemOff',
        'i32OobLen',
        'i32NegOff',
        'i32NegLen',
        'i32InfLen',
        'u32OobOff',
        'f32UnalignedOff',
        'f64UnalignedOff',
        'f64UnalignedRem',
        'f64OobLen',
      ]) {
        expect(res[key], 'RangeError', reason: 'Expected RangeError for $key');
      }
      expect(res['dvBadBuf'], 'TypeError');
      expect(res['dvValidEdge'], 0);
      expect(res['dvValidNanOff'], 0);
      expect(res['u8ValidEdge'], 0);
      expect(res['i32ValidSub'], 1);
      expect(res['f64ValidSub'], 1);
    });
  });

  group('R55-A4 (3): node:zlib real gzip/gunzip/deflate/inflate & decompression bomb protection', () {
    test('gzipSync/gunzipSync and deflateSync/inflateSync perform real compression with valid headers and lossless round-trip', () async {
      final engine = _createBareEngine('''
import zlib from 'node:zlib';
import { Buffer } from 'node:buffer';

export function run() {
  const sampleText = 'Grassbag Scripting Runtime 你好世界 🚀 '.repeat(40);
  const sampleBytes = new TextEncoder().encode(sampleText);

  // GZIP round-trip from String & Uint8Array
  const gzFromStr = zlib.gzipSync(sampleText);
  const gzFromU8 = zlib.gzipSync(sampleBytes);
  const gunzipped = zlib.gunzipSync(gzFromStr);
  const gunzippedText = new TextDecoder().decode(gunzipped);

  // DEFLATE / INFLATE round-trip (RFC 1950 zlib format)
  const defFromBuf = zlib.deflateSync(Buffer.from(sampleText));
  const inflated = zlib.inflateSync(defFromBuf);
  const inflatedText = new TextDecoder().decode(inflated);

  // Binary payload via subarray & DataView
  const bin = new Uint8Array(256);
  for (let i = 0; i < 256; i++) bin[i] = i;
  const sub = bin.subarray(32, 160);
  const gzSub = zlib.gzipSync(sub);
  const ungzSub = zlib.gunzipSync(gzSub);
  const dv = new DataView(bin.buffer, 32, 128);
  const defDv = zlib.deflateSync(dv);
  const infDv = zlib.inflateSync(defDv);

  // Empty input round-trip
  const gzEmpty = zlib.gzipSync('');
  const ungzEmpty = zlib.gunzipSync(gzEmpty);
  const defEmpty = zlib.deflateSync(new Uint8Array(0));
  const infEmpty = zlib.inflateSync(defEmpty);

  // Check zlib header checksum: CM == 8 (deflate) and (CMF * 256 + FLG) % 31 == 0
  const zlibHeaderValid =
    defFromBuf.length >= 2 &&
    (defFromBuf[0] & 0x0f) === 8 &&
    (((defFromBuf[0] << 8) | defFromBuf[1]) % 31) === 0;

  return {
    gzIsU8: gzFromStr instanceof Uint8Array,
    gzBufIsAb: gzFromStr.buffer instanceof ArrayBuffer,
    gzMagic: [gzFromStr[0], gzFromStr[1]],
    gzActuallyCompressed: gzFromStr.length < sampleBytes.length / 4,
    gzSameFromU8: gzFromStr.length === gzFromU8.length,
    gunzippedMatch: gunzippedText === sampleText,
    zlibHeaderValid,
    defActuallyCompressed: defFromBuf.length < sampleBytes.length / 4,
    inflatedMatch: inflatedText === sampleText,
    subRoundTripMatch: ungzSub.length === 128 && ungzSub[0] === 32 && ungzSub[127] === 159,
    dvRoundTripMatch: infDv.length === 128 && infDv[0] === 32 && infDv[127] === 159,
    gzEmptyLen: gzEmpty.length,
    ungzEmptyLen: ungzEmpty.length,
    defEmptyLen: defEmpty.length,
    infEmptyLen: infEmpty.length,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['gzIsU8'], isTrue);
      expect(res['gzBufIsAb'], isTrue);
      expect(res['gzMagic'], <int>[0x1F, 0x8B]);
      expect(res['gzActuallyCompressed'], isTrue);
      expect(res['gzSameFromU8'], isTrue);
      expect(res['gunzippedMatch'], isTrue);
      expect(res['zlibHeaderValid'], isTrue);
      expect(res['defActuallyCompressed'], isTrue);
      expect(res['inflatedMatch'], isTrue);
      expect(res['subRoundTripMatch'], isTrue);
      expect(res['dvRoundTripMatch'], isTrue);
      expect(res['gzEmptyLen'], greaterThan(0));
      expect(res['ungzEmptyLen'], 0);
      expect(res['defEmptyLen'], greaterThan(0));
      expect(res['infEmptyLen'], 0);
    });

    test('rejects corrupted streams, invalid input types, and high-compression-ratio decompression bombs without OOM', () async {
      // Craft real 4 MiB all-zero gzip & zlib bombs (~4 KiB compressed) on host
      final rawZeros = Uint8List(4 * 1024 * 1024);
      final gzipBomb = Uint8List.fromList(GZipCodec().encode(rawZeros));
      final zlibBomb = Uint8List.fromList(ZLibCodec().encode(rawZeros));
      expect(gzipBomb.length, lessThan(32 * 1024));
      expect(zlibBomb.length, lessThan(32 * 1024));

      final engine = _createBareEngine(
        '''
import zlib from 'node:zlib';

export function run() {
  function catchName(fn) {
    try {
      fn();
      return null;
    } catch (e) {
      return e && e.name ? e.name : String(e);
    }
  }

  // Corrupted / truncated / empty streams
  const corruptGunzip = catchName(() => zlib.gunzipSync(new Uint8Array([1, 2, 3, 4, 5])));
  const corruptInflate = catchName(() => zlib.inflateSync(new Uint8Array([0xFF, 0xEE, 0xDD])));
  const emptyGunzip = catchName(() => zlib.gunzipSync(new Uint8Array(0)));
  const emptyInflate = catchName(() => zlib.inflateSync(new Uint8Array(0)));
  const invalidType = catchName(() => zlib.gzipSync(12345));

  // Decompression bomb exceeding default _maxBufferLength (1 MiB)
  const gzipBombErr = catchName(() => zlib.gunzipSync(hostGzipBomb));
  const zlibBombErr = catchName(() => zlib.inflateSync(hostZlibBomb));

  // Explicit smaller maxOutputLength option
  const smallCompressed = zlib.gzipSync('A'.repeat(256));
  const maxOutErr = catchName(() => zlib.gunzipSync(smallCompressed, { maxOutputLength: 64 }));
  const maxOutOk = zlib.gunzipSync(smallCompressed, { maxOutputLength: 256 }).length;

  return {
    corruptGunzip,
    corruptInflate,
    emptyGunzip,
    emptyInflate,
    invalidType,
    gzipBombErr,
    zlibBombErr,
    maxOutErr,
    maxOutOk,
  };
}
''',
        hostBindingsBuilder: (_) => <String, Object?>{
          'hostGzipBomb': ScriptingEngine.createJsUint8Array(gzipBomb),
          'hostZlibBomb': ScriptingEngine.createJsUint8Array(zlibBomb),
        },
      );
      addTearDown(engine.dispose);

      final sw = Stopwatch()..start();
      final res = await _runExport(engine, 'run') as Map;
      sw.stop();

      expect(res['corruptGunzip'], 'Error');
      expect(res['corruptInflate'], 'Error');
      expect(res['emptyGunzip'], 'Error');
      expect(res['emptyInflate'], 'Error');
      expect(res['invalidType'], 'TypeError');
      expect(res['gzipBombErr'], 'RangeError');
      expect(res['zlibBombErr'], 'RangeError');
      expect(res['maxOutErr'], 'RangeError');
      expect(res['maxOutOk'], 256);
      expect(sw.elapsedMilliseconds, lessThan(5000));
    });

    test('web stub throws explicit UnsupportedError instead of silently passing bytes through', () {
      final sample = Uint8List.fromList([1, 2, 3]);
      expect(
        () => zlib_stub.scriptingGzipSync(sample, maxOutputBytes: 1024),
        throwsUnsupportedError,
      );
      expect(
        () => zlib_stub.scriptingGunzipSync(sample, maxOutputBytes: 1024),
        throwsUnsupportedError,
      );
      expect(
        () => zlib_stub.scriptingDeflateSync(sample, maxOutputBytes: 1024),
        throwsUnsupportedError,
      );
      expect(
        () => zlib_stub.scriptingInflateSync(sample, maxOutputBytes: 1024),
        throwsUnsupportedError,
      );
    });
  });
}
