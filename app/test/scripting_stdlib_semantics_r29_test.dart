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
  group('R29-A2: Array.prototype.sort / toSorted & flat semantics', () {
    test('sort and toSorted handle small float diffs, NaN, and Infinity without crashing', () async {
      final engine = _createBareEngine('''
export function run() {
  const floats = [0.3, 0.1, 0.25, 0.05, 0.2];
  const asc = floats.toSorted((a, b) => a - b);
  const desc = floats.toSorted((a, b) => b - a);
  const mutated = [0.3, 0.1, 0.2];
  mutated.sort((a, b) => a - b);

  // Comparator returning NaN / Infinity / -Infinity must not throw UnsupportedError
  const withNan = [3, 1, 2].toSorted(() => NaN);
  const withInf = [1, 2, 3].toSorted((a, b) => (a < b ? -Infinity : a > b ? Infinity : 0));
  const withNegInf = [1, 2, 3].sort((a, b) => (a < b ? Infinity : a > b ? -Infinity : 0));

  return {
    originalUntouched: floats,
    asc,
    desc,
    mutated,
    withNanLen: withNan.length,
    withInf,
    withNegInf,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['originalUntouched'], [0.3, 0.1, 0.25, 0.05, 0.2]);
      expect(res['asc'], [0.05, 0.1, 0.2, 0.25, 0.3]);
      expect(res['desc'], [0.3, 0.25, 0.2, 0.1, 0.05]);
      expect(res['mutated'], [0.1, 0.2, 0.3]);
      expect(res['withNanLen'], 3);
      expect(res['withInf'], [1, 2, 3]);
      expect(res['withNegInf'], [3, 2, 1]);
    });

    test('flat handles Infinity, NaN, negative, zero, fractional, and default depths', () async {
      final engine = _createBareEngine('''
export function run() {
  // Build 15-level nested array to exceed previous cap of 10
  let deep = [42];
  for (let i = 0; i < 15; i++) {
    deep = [deep];
  }
  const nested = [1, [2, [3, [4]]]];

  return {
    defaultFlat: nested.flat(),
    undefFlat: nested.flat(undefined),
    zeroFlat: nested.flat(0),
    negFlat: nested.flat(-2),
    negInfFlat: nested.flat(-Infinity),
    nanFlat: nested.flat(NaN),
    fracFlat: nested.flat(2.9),
    infFlat: nested.flat(Infinity),
    deepInfFlat: deep.flat(Infinity),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['defaultFlat'], [
        1,
        2,
        [
          3,
          [4],
        ],
      ]);
      expect(res['undefFlat'], [
        1,
        2,
        [
          3,
          [4],
        ],
      ]);
      expect(res['zeroFlat'], [
        1,
        [
          2,
          [
            3,
            [4],
          ],
        ],
      ]);
      expect(res['negFlat'], [
        1,
        [
          2,
          [
            3,
            [4],
          ],
        ],
      ]);
      expect(res['negInfFlat'], [
        1,
        [
          2,
          [
            3,
            [4],
          ],
        ],
      ]);
      expect(res['nanFlat'], [
        1,
        [
          2,
          [
            3,
            [4],
          ],
        ],
      ]);
      expect(res['fracFlat'], [
        1,
        2,
        3,
        [4],
      ]);
      expect(res['infFlat'], [1, 2, 3, 4]);
      expect(res['deepInfFlat'], [42]);
    });
  });

  group('R29-A2: Map / Set SameValueZero and null-value deletion', () {
    test('Map supports SameValueZero (NaN, -0/+0) and deletes keys whose value is null/undefined', () async {
      final engine = _createBareEngine('''
export function run() {
  const m = new Map([[NaN, 'init'], [-0, 'negZero']]);
  const nanInit = m.get(0 / 0);
  const hasNan = m.has(NaN);
  m.set(NaN, 'updated');
  const nanUpdated = m.get(NaN);

  // -0 and +0 are equivalent and stored key is normalized to +0
  const hasPosZero = m.has(0);
  const hasNegZero = m.has(-0);
  const zeroVal = m.get(0);
  m.set(0, 'posZero');
  const sizeAfterZeroOverwrite = m.size;

  const keys = m.keys();
  const entries = m.entries();
  const spread = [...m];
  const forEachKeys = [];
  m.forEach((v, k) => forEachKeys.push([Number.isNaN(k) ? 'NaN' : k, v]));

  // Delete NaN
  const delNan1 = m.delete(NaN);
  const delNan2 = m.delete(NaN);
  const hasNanAfterDel = m.has(NaN);

  // Delete key with null / undefined value must return true
  m.set('nullVal', null);
  m.set('undefVal', undefined);
  const hasNullKey = m.has('nullVal');
  const delNull1 = m.delete('nullVal');
  const delNull2 = m.delete('nullVal');
  const hasNullAfter = m.has('nullVal');
  const delUndef1 = m.delete('undefVal');
  const delUndef2 = m.delete('undefVal');

  // Return the stored zero key so Dart can verify it was normalized to +0 (not -0.0)
  const storedZeroKey = keys[1];

  return {
    nanInit,
    hasNan,
    nanUpdated,
    hasPosZero,
    hasNegZero,
    zeroVal,
    sizeAfterZeroOverwrite,
    firstKeyIsNaN: Number.isNaN(keys[0]),
    entryKeyIsNaN: Number.isNaN(entries[0][0]),
    spreadKeyIsNaN: Number.isNaN(spread[0][0]),
    forEachKeys,
    delNan1,
    delNan2,
    hasNanAfterDel,
    hasNullKey,
    delNull1,
    delNull2,
    hasNullAfter,
    delUndef1,
    delUndef2,
    storedZeroKey,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['nanInit'], 'init');
      expect(res['hasNan'], isTrue);
      expect(res['nanUpdated'], 'updated');
      expect(res['hasPosZero'], isTrue);
      expect(res['hasNegZero'], isTrue);
      expect(res['zeroVal'], 'negZero');
      expect(res['sizeAfterZeroOverwrite'], 2);
      expect(res['firstKeyIsNaN'], isTrue);
      expect(res['entryKeyIsNaN'], isTrue);
      expect(res['spreadKeyIsNaN'], isTrue);
      expect(res['forEachKeys'], [
        ['NaN', 'updated'],
        [0, 'posZero'],
      ]);
      expect(res['delNan1'], isTrue);
      expect(res['delNan2'], isFalse);
      expect(res['hasNanAfterDel'], isFalse);
      expect(res['hasNullKey'], isTrue);
      expect(res['delNull1'], isTrue);
      expect(res['delNull2'], isFalse);
      expect(res['hasNullAfter'], isFalse);
      expect(res['delUndef1'], isTrue);
      expect(res['delUndef2'], isFalse);
      expect(res['storedZeroKey'], 0);
      expect((res['storedZeroKey'] as num).isNegative, isFalse);
    });

    test('Set supports SameValueZero for NaN and -0/+0', () async {
      final engine = _createBareEngine('''
export function run() {
  const s = new Set([NaN, 0 / 0, -0, 0, null, undefined]);
  const sizeInit = s.size;
  const hasNan = s.has(NaN);
  const hasPosZero = s.has(0);
  const hasNegZero = s.has(-0);
  const vals = s.values();
  const storedZeroVal = vals[1];

  s.add(NaN);
  s.add(-0);
  const sizeAfterReAdd = s.size;

  const delNan1 = s.delete(NaN);
  const delNan2 = s.delete(NaN);
  const delZero = s.delete(-0);
  const hasZeroAfter = s.has(0);

  return {
    sizeInit,
    hasNan,
    hasPosZero,
    hasNegZero,
    firstIsNaN: Number.isNaN(vals[0]),
    storedZeroVal,
    sizeAfterReAdd,
    delNan1,
    delNan2,
    delZero,
    hasZeroAfter,
    finalSize: s.size,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['sizeInit'], 3); // NaN, +0, null/undefined
      expect(res['hasNan'], isTrue);
      expect(res['hasPosZero'], isTrue);
      expect(res['hasNegZero'], isTrue);
      expect(res['firstIsNaN'], isTrue);
      expect(res['storedZeroVal'], 0);
      expect((res['storedZeroVal'] as num).isNegative, isFalse);
      expect(res['sizeAfterReAdd'], 3);
      expect(res['delNan1'], isTrue);
      expect(res['delNan2'], isFalse);
      expect(res['delZero'], isTrue);
      expect(res['hasZeroAfter'], isFalse);
      expect(res['finalSize'], 1);
    });
  });

  group('R29-A2: String.prototype ECMAScript semantics', () {
    test('split supports limit and preserves RegExp capturing groups', () async {
      final engine = _createBareEngine('''
export function run() {
  return {
    strLimit: 'a,b,c,d'.split(',', 2),
    strLimitZero: 'a,b,c'.split(',', 0),
    strLimitNaN: 'a,b,c'.split(',', NaN),
    undefSepLimitZero: 'abc'.split(undefined, 0),
    undefSep: 'abc'.split(),
    captureGroup: 'a1b2c'.split(/(\\d)/),
    captureGroupLimit2: 'a1b2c'.split(/(\\d)/, 2),
    captureGroupLimit3: 'a1b2c'.split(/(\\d)/, 3),
    optionalGroup: 'a1b'.split(/(\\d)|(x)/),
    edgeDelims: ',a,b,'.split(/(,)/),
    zeroWidth: 'abc'.split(/(?:)/),
    lookahead: 'ab'.split(/(?=b)/),
    emptyMatch: ''.split(/a?/),
    emptyNoMatch: ''.split(/a/),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['strLimit'], ['a', 'b']);
      expect(res['strLimitZero'], isEmpty);
      expect(res['strLimitNaN'], isEmpty);
      expect(res['undefSepLimitZero'], isEmpty);
      expect(res['undefSep'], ['abc']);
      expect(res['captureGroup'], ['a', '1', 'b', '2', 'c']);
      expect(res['captureGroupLimit2'], ['a', '1']);
      expect(res['captureGroupLimit3'], ['a', '1', 'b']);
      expect(res['optionalGroup'], ['a', '1', null, 'b']);
      expect(res['edgeDelims'], ['', ',', 'a', ',', 'b', ',', '']);
      expect(res['zeroWidth'], ['a', 'b', 'c']);
      expect(res['lookahead'], ['a', 'b']);
      expect(res['emptyMatch'], isEmpty);
      expect(res['emptyNoMatch'], ['']);
    });

    test('substring swaps bounds when start > end and handles NaN/Infinity/negatives', () async {
      final engine = _createBareEngine('''
export function run() {
  return {
    swapped: 'abcdef'.substring(4, 2),
    swappedZero: 'abcdef'.substring(2, 0),
    swappedNeg: 'abcdef'.substring(3, -5),
    withNaN: 'abcdef'.substring(NaN, 3),
    withInf: 'abcdef'.substring(4, Infinity),
    sliceNoSwap: 'abcdef'.slice(4, 2),
    sliceNeg: 'abcdef'.slice(-3, -1),
    sliceNaN: 'abcdef'.slice(NaN, 2),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['swapped'], 'cd');
      expect(res['swappedZero'], 'ab');
      expect(res['swappedNeg'], 'abc');
      expect(res['withNaN'], 'abc');
      expect(res['withInf'], 'ef');
      expect(res['sliceNoSwap'], '');
      expect(res['sliceNeg'], 'de');
      expect(res['sliceNaN'], 'ab');
    });

    test('padStart and padEnd truncate multi-char padString and handle NaN safely', () async {
      final engine = _createBareEngine('''
export function run() {
  return {
    startTrunc: 'abc'.padStart(6, '12345'),
    startRepeatTrunc: 'abc'.padStart(8, '01'),
    endTrunc: 'abc'.padEnd(6, '12345'),
    endRepeatTrunc: 'abc'.padEnd(8, '01'),
    startNaN: 'abc'.padStart(NaN, '0'),
    endNaN: 'abc'.padEnd(NaN, '0'),
    startNeg: 'abc'.padStart(-5, '0'),
    startEmptyPad: 'abc'.padStart(6, ''),
    endEmptyPad: 'abc'.padEnd(6, ''),
    startDefaultSpace: 'a'.padStart(4),
    endDefaultSpace: 'a'.padEnd(4),
    startNumericPad: '5'.padStart(3, 0),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['startTrunc'], '123abc');
      expect(res['startRepeatTrunc'], '01010abc');
      expect(res['endTrunc'], 'abc123');
      expect(res['endRepeatTrunc'], 'abc01010');
      expect(res['startNaN'], 'abc');
      expect(res['endNaN'], 'abc');
      expect(res['startNeg'], 'abc');
      expect(res['startEmptyPad'], 'abc');
      expect(res['endEmptyPad'], 'abc');
      expect(res['startDefaultSpace'], '   a');
      expect(res['endDefaultSpace'], 'a   ');
      expect(res['startNumericPad'], '005');
    });

    test('startsWith / endsWith / indexOf / lastIndexOf support second position argument', () async {
      final engine = _createBareEngine('''
export function run() {
  return {
    swHit: 'hello world'.startsWith('world', 6),
    swMiss: 'hello world'.startsWith('world', 5),
    swNeg: 'hello'.startsWith('he', -10),
    swNaN: 'hello'.startsWith('he', NaN),
    swEmptyEnd: 'hello'.startsWith('', 100),
    swPastEnd: 'hello'.startsWith('o', 100),

    ewHit: 'hello world'.endsWith('hello', 5),
    ewMiss: 'hello world'.endsWith('hello', 4),
    ewPastEnd: 'hello'.endsWith('lo', 100),
    ewNaN: 'hello'.endsWith('h', NaN),
    ewZeroEmpty: 'hello'.endsWith('', 0),

    ioSecond: 'ababa'.indexOf('ba', 2),
    ioNeg: 'ababa'.indexOf('ba', -5),
    ioNaN: 'ababa'.indexOf('ba', NaN),
    ioPastEnd: 'abc'.indexOf('a', 100),
    ioEmptyPastEnd: 'abc'.indexOf('', 100),

    lioMid: 'canal'.lastIndexOf('a', 2),
    lioZero: 'canal'.lastIndexOf('a', 0),
    lioZeroHit: 'canal'.lastIndexOf('c', 0),
    lioNeg: 'canal'.lastIndexOf('a', -5),
    lioNaN: 'canal'.lastIndexOf('a', NaN),
    lioInf: 'canal'.lastIndexOf('a', Infinity),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['swHit'], isTrue);
      expect(res['swMiss'], isFalse);
      expect(res['swNeg'], isTrue);
      expect(res['swNaN'], isTrue);
      expect(res['swEmptyEnd'], isTrue);
      expect(res['swPastEnd'], isFalse);

      expect(res['ewHit'], isTrue);
      expect(res['ewMiss'], isFalse);
      expect(res['ewPastEnd'], isTrue);
      expect(res['ewNaN'], isFalse);
      expect(res['ewZeroEmpty'], isTrue);

      expect(res['ioSecond'], 3);
      expect(res['ioNeg'], 1);
      expect(res['ioNaN'], 1);
      expect(res['ioPastEnd'], -1);
      expect(res['ioEmptyPastEnd'], 3);

      expect(res['lioMid'], 1);
      expect(res['lioZero'], -1);
      expect(res['lioZeroHit'], 0);
      expect(res['lioNeg'], -1);
      expect(res['lioNaN'], 3);
      expect(res['lioInf'], 3);
    });

    test('codePointAt combines UTF-16 surrogate pairs and returns undefined out of bounds', () async {
      final engine = _createBareEngine('''
export function run() {
  const s = 'A😀B';
  return {
    ascii: s.codePointAt(0),
    emojiFull: s.codePointAt(1),
    emojiLowSurrogate: s.codePointAt(2),
    afterEmoji: s.codePointAt(3),
    oobHigh: s.codePointAt(4),
    oobNeg: s.codePointAt(-1),
    oobInf: s.codePointAt(Infinity),
    nanIdx: s.codePointAt(NaN),
    defaultIdx: '😀'.codePointAt(),
    oobIsUndefined: s.codePointAt(99) === undefined,
    oobNotNaN: !Number.isNaN(s.codePointAt(99)),
    charCodeOobIsNaN: Number.isNaN(s.charCodeAt(99)),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['ascii'], 65);
      expect(res['emojiFull'], 0x1F600);
      expect(res['emojiLowSurrogate'], 0xDE00);
      expect(res['afterEmoji'], 66);
      expect(res['oobHigh'], isNull);
      expect(res['oobNeg'], isNull);
      expect(res['oobInf'], isNull);
      expect(res['nanIdx'], 65);
      expect(res['defaultIdx'], 0x1F600);
      expect(res['oobIsUndefined'], isTrue);
      expect(res['oobNotNaN'], isTrue);
      expect(res['charCodeOobIsNaN'], isTrue);
    });

    test('replaceAll and matchAll throw TypeError on non-global RegExp and succeed on global RegExp/strings', () async {
      final engine = _createBareEngine('''
export function run() {
  let replaceAllErr = null;
  try {
    'aabb'.replaceAll(/a/, 'x');
  } catch (e) {
    replaceAllErr = { name: e.name, isTypeError: e instanceof TypeError };
  }

  let matchAllErr = null;
  try {
    'aabb'.matchAll(new RegExp('a', 'i'));
  } catch (e) {
    matchAllErr = { name: e.name, isTypeError: e instanceof TypeError };
  }

  const replaceAllGlobal = 'aAbB'.replaceAll(/a/gi, 'x');
  const replaceAllStr = 'aabb'.replaceAll('a', 'x');
  const matchAllGlobal = [...'a1b2'.matchAll(/(\\w)(\\d)/g)].map((m) => [m[0], m[1], m[2]]);
  const matchAllStr = [...'aba'.matchAll('a')].map((m) => m[0]);

  return {
    replaceAllErr,
    matchAllErr,
    replaceAllGlobal,
    replaceAllStr,
    matchAllGlobal,
    matchAllStr,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['replaceAllErr'], {'name': 'TypeError', 'isTypeError': true});
      expect(res['matchAllErr'], {'name': 'TypeError', 'isTypeError': true});
      expect(res['replaceAllGlobal'], 'xxbB');
      expect(res['replaceAllStr'], 'xxbb');
      expect(res['matchAllGlobal'], [
        ['a1', 'a', '1'],
        ['b2', 'b', '2'],
      ]);
      expect(res['matchAllStr'], ['a', 'a']);
    });
  });
}
