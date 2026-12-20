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
  group('R42-A2 (1): Remaining _toNum -> _jsToNumber ECMA-262 ToNumber semantics', () {
    test('sync and async ++/-- update expressions use ECMA-262 ToNumber', () async {
      final engine = _createBareEngine('''
export function runSync() {
  let bad = 'abc';
  const badPre = ++bad;

  let badPostVar = 'xyz';
  const badPost = badPostVar--;

  let undef = undefined;
  const undefPre = ++undef;

  let obj = {};
  const objPost = obj++;

  let bin = '0b101';
  const binPre = ++bin;

  let oct = '0o10';
  const octPost = oct--;

  let hex = '0x10';
  const hexPre = ++hex;

  let custom = { valueOf() { return 10; } };
  const customPost = custom++;

  let customStr = { toString() { return '4'; } };
  const customStrPre = --customStr;

  let empty = '';
  const emptyPre = ++empty;

  let negZero = '-0';
  const negZeroPost = negZero++;

  const box = { v: '0b11', bad: 'nope' };
  const boxPre = ++box.v;
  const boxBad = box.bad++;

  return {
    badPreNaN: Number.isNaN(badPre),
    badAfterNaN: Number.isNaN(bad),
    badPostNaN: Number.isNaN(badPost),
    badPostAfterNaN: Number.isNaN(badPostVar),
    undefPreNaN: Number.isNaN(undefPre),
    objPostNaN: Number.isNaN(objPost),
    binPre,
    bin,
    octPost,
    oct,
    hexPre,
    customPost,
    custom,
    customStrPre,
    emptyPre,
    negZeroPostIsNegZero: Object.is(negZeroPost, -0),
    negZeroAfter: negZero,
    boxPre,
    boxBadNaN: Number.isNaN(boxBad),
    boxBadAfterNaN: Number.isNaN(box.bad),
  };
}

export async function runAsync() {
  await Promise.resolve();
  let bad = 'abc';
  const badPre = ++bad;

  let undef = undefined;
  const undefPost = undef--;

  let bin = '0b101';
  const binPost = bin++;

  let oct = '0o10';
  const octPre = --oct;

  let custom = { valueOf() { return 20; } };
  const customPre = ++custom;

  const arr = ['0x10', 'bad'];
  const arrPost = arr[0]++;
  const arrBadPre = ++arr[1];

  return {
    badPreNaN: Number.isNaN(badPre),
    badAfterNaN: Number.isNaN(bad),
    undefPostNaN: Number.isNaN(undefPost),
    binPost,
    bin,
    octPre,
    oct,
    customPre,
    arrPost,
    arr0After: arr[0],
    arrBadPreNaN: Number.isNaN(arrBadPre),
  };
}
''');
      addTearDown(engine.dispose);

      final syncRes = await _runExport(engine, 'runSync') as Map;
      expect(syncRes['badPreNaN'], isTrue);
      expect(syncRes['badAfterNaN'], isTrue);
      expect(syncRes['badPostNaN'], isTrue);
      expect(syncRes['badPostAfterNaN'], isTrue);
      expect(syncRes['undefPreNaN'], isTrue);
      expect(syncRes['objPostNaN'], isTrue);
      expect(syncRes['binPre'], 6);
      expect(syncRes['bin'], 6);
      expect(syncRes['octPost'], 8);
      expect(syncRes['oct'], 7);
      expect(syncRes['hexPre'], 17);
      expect(syncRes['customPost'], 10);
      expect(syncRes['custom'], 11);
      expect(syncRes['customStrPre'], 3);
      expect(syncRes['emptyPre'], 1);
      expect(syncRes['negZeroPostIsNegZero'], isTrue);
      expect(syncRes['negZeroAfter'], 1);
      expect(syncRes['boxPre'], 4);
      expect(syncRes['boxBadNaN'], isTrue);
      expect(syncRes['boxBadAfterNaN'], isTrue);

      final asyncRes = await _runExport(engine, 'runAsync') as Map;
      expect(asyncRes['badPreNaN'], isTrue);
      expect(asyncRes['badAfterNaN'], isTrue);
      expect(asyncRes['undefPostNaN'], isTrue);
      expect(asyncRes['binPost'], 5);
      expect(asyncRes['bin'], 6);
      expect(asyncRes['octPre'], 7);
      expect(asyncRes['oct'], 7);
      expect(asyncRes['customPre'], 21);
      expect(asyncRes['arrPost'], 16);
      expect(asyncRes['arr0After'], 17);
      expect(asyncRes['arrBadPreNaN'], isTrue);
    });

    test('String.prototype.startsWith / endsWith / indexOf / lastIndexOf / split use ECMA-262 ToNumber', () async {
      final engine = _createBareEngine('''
export function run() {
  const v2 = { valueOf() { return 2; } };
  const v4 = { valueOf() { return 4; } };
  return {
    startsBin: 'abcdef'.startsWith('cd', '0b10'),
    startsObj: 'abcdef'.startsWith('cd', v2),
    startsBadStr: 'abcdef'.startsWith('ab', 'abc'),
    endsBin: 'abcdef'.endsWith('cd', '0b100'),
    endsObj: 'abcdef'.endsWith('cd', v4),
    endsBadStr: 'abcdef'.endsWith('cd', 'abc'),
    indexBin: 'ababa'.indexOf('a', '0b11'),
    indexObj: 'ababa'.indexOf('a', v2),
    indexBadStr: 'ababa'.indexOf('a', 'abc'),
    lastIndexBin: 'ababa'.lastIndexOf('a', '0b11'),
    lastIndexObj: 'ababa'.lastIndexOf('a', v2),
    lastIndexBadStr: 'ababa'.lastIndexOf('a', 'abc'),
    lastIndexObjNaN: 'ababa'.lastIndexOf('a', {}),
    splitBin: 'a,b,c,d'.split(',', '0b10'),
    splitObj: 'a,b,c,d'.split(',', v2),
    splitBadStr: 'a,b,c,d'.split(',', 'abc'),
    splitOct: 'a,b,c,d'.split(',', '0o3'),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['startsBin'], isTrue);
      expect(res['startsObj'], isTrue);
      expect(res['startsBadStr'], isTrue);
      expect(res['endsBin'], isTrue);
      expect(res['endsObj'], isTrue);
      expect(res['endsBadStr'], isFalse);
      expect(res['indexBin'], 4);
      expect(res['indexObj'], 2);
      expect(res['indexBadStr'], 0);
      expect(res['lastIndexBin'], 2);
      expect(res['lastIndexObj'], 2);
      expect(res['lastIndexBadStr'], 4);
      expect(res['lastIndexObjNaN'], 4);
      expect(res['splitBin'], <Object?>['a', 'b']);
      expect(res['splitObj'], <Object?>['a', 'b']);
      expect(res['splitBadStr'], <Object?>[]);
      expect(res['splitOct'], <Object?>['a', 'b', 'c']);
    });

    test('String.fromCharCode and parseInt radix use ECMA-262 ToNumber', () async {
      final engine = _createBareEngine('''
export function run() {
  const v68 = { valueOf() { return 68; } };
  const radix2 = { valueOf() { return 2; } };
  return {
    fromCharCodeRadices: String.fromCharCode('0b1000001', '0o102', '0x43', v68),
    fromCharCodeNaNCode: String.fromCharCode('abc').charCodeAt(0),
    fromCharCodeUndefCode: String.fromCharCode(undefined).charCodeAt(0),
    fromCharCodeInfCode: String.fromCharCode(Infinity).charCodeAt(0),
    parseIntBinRadix: parseInt('10', '0b10000'),
    parseIntOctRadix: parseInt('10', '0o20'),
    parseIntObjRadix: parseInt('101', radix2),
    parseIntBadRadixDec: parseInt('42', 'abc'),
    parseIntBadRadixHex: parseInt('0x10', 'abc'),
    parseIntObjBadRadix: parseInt('0x20', {}),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['fromCharCodeRadices'], 'ABCD');
      expect(res['fromCharCodeNaNCode'], 0);
      expect(res['fromCharCodeUndefCode'], 0);
      expect(res['fromCharCodeInfCode'], 0);
      expect(res['parseIntBinRadix'], 16);
      expect(res['parseIntOctRadix'], 16);
      expect(res['parseIntObjRadix'], 5);
      expect(res['parseIntBadRadixDec'], 42);
      expect(res['parseIntBadRadixHex'], 16);
      expect(res['parseIntObjBadRadix'], 32);
    });

    test('Array.prototype.sort and toSorted comparator return values use ECMA-262 ToNumber', () async {
      final engine = _createBareEngine('''
export function run() {
  const a1 = [1, 3, 2];
  a1.sort((x, y) => (x < y ? { valueOf() { return -1; } } : x > y ? '0b1' : 0));

  const a2 = [1, 3, 2];
  const s2 = a2.toSorted((x, y) => (x < y ? '0b1' : x > y ? { valueOf() { return -1; } } : 0));

  const a3 = [3, 1, 2];
  const s3 = a3.toSorted(() => 'not-a-number');

  return {
    a1,
    a2Original: a2,
    s2Desc: s2,
    s3NaNStable: s3,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['a1'], <Object?>[1, 2, 3]);
      expect(res['a2Original'], <Object?>[1, 3, 2]);
      expect(res['s2Desc'], <Object?>[3, 2, 1]);
      expect(res['s3NaNStable'], <Object?>[3, 1, 2]);
    });

    test('Float32Array and Float64Array constructors and .from use ECMA-262 ToNumber', () async {
      final engine = _createBareEngine('''
export function run() {
  const inputs = ['0b101', '0o10', '0x10', 'abc', undefined, {}, { valueOf() { return 2.5; } }, [3.5]];
  const f32Ctor = new Float32Array(inputs);
  const f32From = Float32Array.from(inputs);
  const f64Ctor = new Float64Array(inputs);
  const f64From = Float64Array.from(inputs);

  function summarize(arr) {
    return {
      len: arr.length,
      v0: arr[0],
      v1: arr[1],
      v2: arr[2],
      v3NaN: Number.isNaN(arr[3]),
      v4NaN: Number.isNaN(arr[4]),
      v5NaN: Number.isNaN(arr[5]),
      v6: arr[6],
      v7: arr[7],
    };
  }

  return {
    f32Ctor: summarize(f32Ctor),
    f32From: summarize(f32From),
    f64Ctor: summarize(f64Ctor),
    f64From: summarize(f64From),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      for (final key in const <String>['f32Ctor', 'f32From', 'f64Ctor', 'f64From']) {
        final s = res[key] as Map;
        expect(s['len'], 8, reason: key);
        expect(s['v0'], 5.0, reason: key);
        expect(s['v1'], 8.0, reason: key);
        expect(s['v2'], 16.0, reason: key);
        expect(s['v3NaN'], isTrue, reason: key);
        expect(s['v4NaN'], isTrue, reason: key);
        expect(s['v5NaN'], isTrue, reason: key);
        expect(s['v6'], 2.5, reason: key);
        expect(s['v7'], 3.5, reason: key);
      }
    });

    test('Date.UTC / new Date / Blob.slice / Response.redirect respect ECMA-262 ToNumber', () async {
      final engine = _createBareEngine('''
export async function run() {
  const utcBad = Date.UTC(2024, 'abc');
  const dUndef = new Date(undefined);
  const blob = new Blob(['abcdef']);
  const sliced = await blob.slice('0b10', { valueOf() { return 5; } }).text();
  const slicedNaN = await blob.slice('abc', '0b11').text();
  const redir = Response.redirect('https://example.com', '0x12d');
  let badRedirErr = '';
  try {
    Response.redirect('https://example.com', 'abc');
  } catch (e) {
    badRedirErr = e.name;
  }
  return {
    utcBadNaN: Number.isNaN(utcBad),
    dUndefNaN: Number.isNaN(dUndef.getTime()),
    sliced,
    slicedNaN,
    redirStatus: redir.status,
    badRedirErr,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['utcBadNaN'], isTrue);
      expect(res['dUndefNaN'], isTrue);
      expect(res['sliced'], 'cde');
      expect(res['slicedNaN'], 'abc');
      expect(res['redirStatus'], 301);
      expect(res['badRedirErr'], 'RangeError');
    });
  });

  group('R42-A2 (2): Number.prototype.toFixed scientific notation protection (ECMA-262 21.1.3.3)', () {
    test('|n| >= 1e21 returns base-10 string without corrupting exponent with trailing zeros', () async {
      final engine = _createBareEngine('''
export function run() {
  function catchName(fn) {
    try {
      fn();
      return '';
    } catch (e) {
      return e.name;
    }
  }
  return {
    e21_0: (1e21).toFixed(0),
    e21_2: (1e21).toFixed(2),
    e21_20: (1e21).toFixed(20),
    e21_25: (1e21).toFixed(25),
    e21_100: (1e21).toFixed(100),
    negE21_25: (-1e21).toFixed(25),
    fracE21_30: (1.23e21).toFixed(30),
    e25_50: (1e25).toFixed(50),
    e20_25: (1e20).toFixed(25),
    normal_25: (1.5).toFixed(25),
    negZero_2: (-0).toFixed(2),
    nanFixed: (NaN).toFixed(25),
    infFixed: (Infinity).toFixed(25),
    negInfFixed: (-Infinity).toFixed(25),
    rangeErrNeg: catchName(() => (1e21).toFixed(-1)),
    rangeErrHigh: catchName(() => (1e21).toFixed(101)),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['e21_0'], '1e+21');
      expect(res['e21_2'], '1e+21');
      expect(res['e21_20'], '1e+21');
      expect(res['e21_25'], '1e+21');
      expect(res['e21_100'], '1e+21');
      expect(res['negE21_25'], '-1e+21');
      expect(res['fracE21_30'], '1.23e+21');
      expect(res['e25_50'], '1e+25');
      expect(res['e20_25'], '100000000000000000000.${'0' * 25}');
      expect(res['normal_25'], '1.5${'0' * 24}');
      expect(res['negZero_2'], '0.00');
      expect(res['nanFixed'], 'NaN');
      expect(res['infFixed'], 'Infinity');
      expect(res['negInfFixed'], '-Infinity');
      expect(res['rangeErrNeg'], 'RangeError');
      expect(res['rangeErrHigh'], 'RangeError');
    });
  });

  group('R42-A2 (3): String.prototype.replace resets global RegExp lastIndex (ECMA-262 22.2.5.10)', () {
    test('global RegExp lastIndex is reset to 0 before replacing, even on no match; non-global is untouched', () async {
      final engine = _createBareEngine('''
export function run() {
  const reGlobal = /a/g;
  reGlobal.lastIndex = 5;
  const seenInsideCallback = [];
  const replaced = 'aba'.replace(reGlobal, (m) => {
    seenInsideCallback.push(reGlobal.lastIndex);
    return 'x';
  });
  const afterReplace = reGlobal.lastIndex;

  const reAfterExec = /a/g;
  const exec1 = reAfterExec.exec('aba');
  const beforeReplaceFromExec = reAfterExec.lastIndex;
  const replaced2 = 'aba'.replace(reAfterExec, 'y');
  const afterReplaceFromExec = reAfterExec.lastIndex;
  const exec2 = reAfterExec.exec('aba');

  const reNoMatch = /z/g;
  reNoMatch.lastIndex = 7;
  const noMatchRes = 'aba'.replace(reNoMatch, 'x');
  const afterNoMatch = reNoMatch.lastIndex;

  const reNonGlobal = /a/;
  reNonGlobal.lastIndex = 5;
  const nonGlobalRes = 'aba'.replace(reNonGlobal, 'x');
  const afterNonGlobal = reNonGlobal.lastIndex;

  const reReplaceAll = /a/g;
  reReplaceAll.lastIndex = 4;
  const replaceAllRes = 'aba'.replaceAll(reReplaceAll, 'k');
  const afterReplaceAll = reReplaceAll.lastIndex;

  return {
    replaced,
    seenInsideCallback,
    afterReplace,
    exec1Index: exec1 ? exec1.index : -1,
    beforeReplaceFromExec,
    replaced2,
    afterReplaceFromExec,
    exec2Index: exec2 ? exec2.index : -1,
    noMatchRes,
    afterNoMatch,
    nonGlobalRes,
    afterNonGlobal,
    replaceAllRes,
    afterReplaceAll,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['replaced'], 'xbx');
      expect(res['seenInsideCallback'], <Object?>[0, 0]);
      expect(res['afterReplace'], 0);
      expect(res['exec1Index'], 0);
      expect(res['beforeReplaceFromExec'], 1);
      expect(res['replaced2'], 'yby');
      expect(res['afterReplaceFromExec'], 0);
      expect(res['exec2Index'], 0);
      expect(res['noMatchRes'], 'aba');
      expect(res['afterNoMatch'], 0);
      expect(res['nonGlobalRes'], 'xba');
      expect(res['afterNonGlobal'], 5);
      expect(res['replaceAllRes'], 'kbk');
      expect(res['afterReplaceAll'], 0);
    });
  });
}
