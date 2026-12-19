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
  group('R30-A1 (1): Math.floor / ceil / round / trunc semantics', () {
    test('handles NaN, Infinity, -Infinity without throwing and fixes Math.round(-0.5)', () async {
      final engine = _createBareEngine('''
export function run() {
  return {
    floorNaN: Number.isNaN(Math.floor(NaN)),
    floorInf: Math.floor(Infinity),
    floorNegInf: Math.floor(-Infinity),
    ceilNaN: Number.isNaN(Math.ceil(NaN)),
    ceilInf: Math.ceil(Infinity),
    ceilNegInf: Math.ceil(-Infinity),
    roundNaN: Number.isNaN(Math.round(NaN)),
    roundInf: Math.round(Infinity),
    roundNegInf: Math.round(-Infinity),
    truncNaN: Number.isNaN(Math.trunc(NaN)),
    truncInf: Math.trunc(Infinity),
    truncNegInf: Math.trunc(-Infinity),
    roundNegHalf: Math.round(-0.5),
    roundNegHalfIsNegZero: Object.is(Math.round(-0.5), -0),
    roundNegOneHalf: Math.round(-1.5),
    roundNegOneHalfLow: Math.round(-1.5001),
    roundPosHalf: Math.round(0.5),
    roundJustBelowHalf: Math.round(0.49999999999999994),
    ceilNegHalfIsNegZero: Object.is(Math.ceil(-0.5), -0),
    truncNegHalfIsNegZero: Object.is(Math.trunc(-0.5), -0),
    largeFloor: Math.floor(1e25),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['floorNaN'], isTrue);
      expect(res['floorInf'], double.infinity);
      expect(res['floorNegInf'], double.negativeInfinity);
      expect(res['ceilNaN'], isTrue);
      expect(res['ceilInf'], double.infinity);
      expect(res['ceilNegInf'], double.negativeInfinity);
      expect(res['roundNaN'], isTrue);
      expect(res['roundInf'], double.infinity);
      expect(res['roundNegInf'], double.negativeInfinity);
      expect(res['truncNaN'], isTrue);
      expect(res['truncInf'], double.infinity);
      expect(res['truncNegInf'], double.negativeInfinity);
      expect(res['roundNegHalf'], 0);
      expect((res['roundNegHalf'] as num).isNegative, isTrue);
      expect(res['roundNegHalfIsNegZero'], isTrue);
      expect(res['roundNegOneHalf'], -1);
      expect(res['roundNegOneHalfLow'], -2);
      expect(res['roundPosHalf'], 1);
      expect(res['roundJustBelowHalf'], 0);
      expect(res['ceilNegHalfIsNegZero'], isTrue);
      expect(res['truncNegHalfIsNegZero'], isTrue);
      expect(res['largeFloor'], 1e25);
    });
  });

  group('R30-A1 (2): Math.min / Math.max semantics', () {
    test('returns NaN when any argument (including first) is NaN and handles zero args & -0/+0', () async {
      final engine = _createBareEngine('''
export function run() {
  return {
    minEmpty: Math.min(),
    maxEmpty: Math.max(),
    minFirstNaN: Number.isNaN(Math.min(NaN, 1, 2)),
    minMidNaN: Number.isNaN(Math.min(1, NaN, 2)),
    minLastNaN: Number.isNaN(Math.min(1, 2, NaN)),
    maxFirstNaN: Number.isNaN(Math.max(NaN, 1, 2)),
    maxMidNaN: Number.isNaN(Math.max(1, NaN, 2)),
    maxLastNaN: Number.isNaN(Math.max(1, 2, NaN)),
    minNormal: Math.min(3, -1, 5),
    maxNormal: Math.max(3, -1, 5),
    minZeroNegZero: Object.is(Math.min(0, -0), -0),
    maxZeroNegZero: Object.is(Math.max(-0, 0), 0),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['minEmpty'], double.infinity);
      expect(res['maxEmpty'], double.negativeInfinity);
      expect(res['minFirstNaN'], isTrue);
      expect(res['minMidNaN'], isTrue);
      expect(res['minLastNaN'], isTrue);
      expect(res['maxFirstNaN'], isTrue);
      expect(res['maxMidNaN'], isTrue);
      expect(res['maxLastNaN'], isTrue);
      expect(res['minNormal'], -1);
      expect(res['maxNormal'], 5);
      expect(res['minZeroNegZero'], isTrue);
      expect(res['maxZeroNegZero'], isTrue);
    });
  });

  group('R30-A1 (3): Bitwise ops, parseInt radix, String.fromCharCode / fromCodePoint', () {
    test('bitwise ops and parseInt radix safely coerce NaN and Infinity via Int32/Uint32', () async {
      final engine = _createBareEngine('''
export function run() {
  return {
    orNaN: NaN | 5,
    orInf: Infinity | 5,
    xorNaN: NaN ^ 3,
    andInf: Infinity & 7,
    shlNaN: 1 << NaN,
    shlInf: 1 << Infinity,
    shrNaN: -8 >> NaN,
    ushrNeg: -1 >>> 0,
    ushrNaN: NaN >>> 0,
    ushrInf: Infinity >>> 0,
    bitNotNaN: ~NaN,
    bitNotInf: ~Infinity,
    parseIntNanRadix: parseInt('42', NaN),
    parseIntInfRadix: parseInt('42', Infinity),
    parseIntHexNanRadix: parseInt('0x10', NaN),
    parseIntInvalidRadix: Number.isNaN(parseInt('10', 37)),
    fromCharCodeSafe: String.fromCharCode(65, NaN, Infinity, 0x10042),
    fromCodePointValid: String.fromCodePoint(65, 0x1F600, 66),
    fromCodePointEmpty: String.fromCodePoint(),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['orNaN'], 5);
      expect(res['orInf'], 5);
      expect(res['xorNaN'], 3);
      expect(res['andInf'], 0);
      expect(res['shlNaN'], 1);
      expect(res['shlInf'], 1);
      expect(res['shrNaN'], -8);
      expect(res['ushrNeg'], 4294967295);
      expect(res['ushrNaN'], 0);
      expect(res['ushrInf'], 0);
      expect(res['bitNotNaN'], -1);
      expect(res['bitNotInf'], -1);
      expect(res['parseIntNanRadix'], 42);
      expect(res['parseIntInfRadix'], 42);
      expect(res['parseIntHexNanRadix'], 16);
      expect(res['parseIntInvalidRadix'], isTrue);
      expect(res['fromCharCodeSafe'], 'A\u0000\u0000B');
      expect(res['fromCodePointValid'], 'A😀B');
      expect(res['fromCodePointEmpty'], '');
    });

    test('String.fromCodePoint throws catchable JS RangeError for invalid code points', () async {
      final engine = _createBareEngine('''
export function run() {
  const cases = [-1, 1.5, NaN, Infinity, -Infinity, 0x110000];
  const errors = [];
  for (const cp of cases) {
    try {
      String.fromCodePoint(cp);
      errors.push('NO_THROW');
    } catch (e) {
      errors.push(e.name);
    }
  }
  return errors;
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as List;
      expect(res, List<String>.filled(6, 'RangeError'));
    });
  });

  group('R30-A1 (4): IEEE 754 division operator semantics', () {
    test('1/0 -> Infinity, -1/0 -> -Infinity, 0/0 -> NaN, signed zero divisor', () async {
      final engine = _createBareEngine('''
export function run() {
  return {
    posDivZero: 1 / 0,
    negDivZero: -1 / 0,
    zeroDivZeroIsNaN: Number.isNaN(0 / 0),
    posDivNegZero: 1 / -0,
    negDivNegZero: -1 / -0,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['posDivZero'], double.infinity);
      expect(res['negDivZero'], double.negativeInfinity);
      expect(res['zeroDivZeroIsNaN'], isTrue);
      expect(res['posDivNegZero'], double.negativeInfinity);
      expect(res['negDivNegZero'], double.infinity);
    });
  });

  group('R30-A1 (5): JSON.parse & JSON.stringify semantics', () {
    test('JSON.parse throws catchable JS SyntaxError and supports reviver(key, value)', () async {
      final engine = _createBareEngine('''
export function run() {
  let emptyErr = '';
  try {
    JSON.parse();
  } catch (e) {
    emptyErr = e.name;
  }

  let badErr = '';
  try {
    JSON.parse('{bad json');
  } catch (e) {
    badErr = e.name;
  }

  const revived = JSON.parse('{"a":1,"b":2,"drop":99,"keepNull":null,"nested":{"x":3}}', (k, v) => {
    if (k === 'drop') return undefined;
    if (typeof v === 'number') return v * 10;
    return v;
  });

  return {
    emptyErr,
    badErr,
    revived,
    hasDrop: Object.hasOwn(revived, 'drop'),
    hasKeepNull: Object.hasOwn(revived, 'keepNull'),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['emptyErr'], 'SyntaxError');
      expect(res['badErr'], 'SyntaxError');
      expect(res['revived'], <String, Object?>{
        'a': 10,
        'b': 20,
        'keepNull': null,
        'nested': <String, Object?>{'x': 30},
      });
      expect(res['hasDrop'], isFalse);
      expect(res['hasKeepNull'], isTrue);
    });

    test('JSON.stringify supports replacer fn/array, safe space, and undefined/fn top-level', () async {
      final engine = _createBareEngine('''
export function run() {
  const obj = { b: 2, a: 1, secret: 'hide', nested: { a: 10, c: 30 } };
  return {
    noArgs: JSON.stringify(),
    topFn: JSON.stringify(() => 1),
    fnInArray: JSON.stringify([1, () => 2, 3]),
    replacerFn: JSON.stringify(obj, (k, v) => {
      if (k === 'secret') return undefined;
      if (typeof v === 'number') return v * 2;
      return v;
    }),
    replacerTopOmit: JSON.stringify({ a: 1 }, (k, v) => (k === '' ? undefined : v)),
    replacerArray: JSON.stringify(obj, ['a', 'nested', 'a']),
    spaceNum: JSON.stringify({ a: 1 }, null, 2),
    spaceStr: JSON.stringify({ a: 1 }, null, '\t'),
    spaceLongStr: JSON.stringify({ a: 1 }, null, '1234567890ABCDEF'),
    spaceNaN: JSON.stringify({ a: 1 }, null, NaN),
    spaceInf: JSON.stringify({ a: 1 }, null, Infinity),
    spaceNegInf: JSON.stringify({ a: 1 }, null, -Infinity),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['noArgs'], isNull);
      expect(res['topFn'], isNull);
      expect(res['fnInArray'], '[1,null,3]');
      expect(res['replacerFn'], '{"b":4,"a":2,"nested":{"a":20,"c":60}}');
      expect(res['replacerTopOmit'], isNull);
      expect(res['replacerArray'], '{"a":1,"nested":{"a":10}}');
      expect(res['spaceNum'], '{\n  "a": 1\n}');
      expect(res['spaceStr'], '{\n\t"a": 1\n}');
      expect(res['spaceLongStr'], '{\n1234567890"a": 1\n}');
      expect(res['spaceNaN'], '{"a":1}');
      expect(res['spaceInf'], '{\n          "a": 1\n}');
      expect(res['spaceNegInf'], '{"a":1}');
    });
  });

  group('R30-A1 (6): RegExp constructor & zero-width execMatch lastIndex', () {
    test('extracts pattern/flags from _ScRegExp, throws SyntaxError on invalid, preserves zero-width lastIndex', () async {
      final engine = _createBareEngine('''
export function run() {
  const r1 = new RegExp(/abc/i);
  const r2 = RegExp(/abc/i, 'g');
  const r3 = new RegExp(/abc/i, 'gm');
  const orig = /xyz/i;
  const r4 = RegExp(orig);

  let badPatternErr = '';
  try {
    new RegExp('[unclosed');
  } catch (e) {
    badPatternErr = e.name;
  }

  let badFlagErr = '';
  try {
    new RegExp('abc', 'z');
  } catch (e) {
    badFlagErr = e.name;
  }

  let dupFlagErr = '';
  try {
    new RegExp('abc', 'gg');
  } catch (e) {
    dupFlagErr = e.name;
  }

  // Zero-width global exec must NOT artificially bump lastIndex to m.end + 1
  const zw = /(?:)/g;
  const m1 = zw.exec('ab');
  const lastIndexAfterZw = zw.lastIndex;

  return {
    r1Source: r1.source,
    r1Flags: r1.flags,
    r1Match: r1.test('ABC'),
    r2Source: r2.source,
    r2Flags: r2.flags,
    r2IgnoreCase: r2.ignoreCase,
    r2Global: r2.global,
    r3Source: r3.source,
    r3Flags: r3.flags,
    r4Same: r4 === orig,
    badPatternErr,
    badFlagErr,
    dupFlagErr,
    zwMatched: m1 !== null ? m1[0] : 'NULL',
    zwIndex: m1 !== null ? m1.index : -1,
    lastIndexAfterZw,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['r1Source'], 'abc');
      expect(res['r1Flags'], 'i');
      expect(res['r1Match'], isTrue);
      expect(res['r2Source'], 'abc');
      expect(res['r2Flags'], 'g');
      expect(res['r2IgnoreCase'], isFalse);
      expect(res['r2Global'], isTrue);
      expect(res['r3Source'], 'abc');
      expect(res['r3Flags'], 'gm');
      expect(res['r4Same'], isTrue);
      expect(res['badPatternErr'], 'SyntaxError');
      expect(res['badFlagErr'], 'SyntaxError');
      expect(res['dupFlagErr'], 'SyntaxError');
      expect(res['zwMatched'], '');
      expect(res['zwIndex'], 0);
      expect(res['lastIndexAfterZw'], 0);
    });
  });

  group('R30-A1 (7): Object.is(+0, -0) & ES2024 Object.groupBy', () {
    test('Object.is distinguishes +0 and -0 and matches NaN with NaN', () async {
      final engine = _createBareEngine('''
export function run() {
  return {
    posNegZero: Object.is(+0, -0),
    posFloatNegFloatZero: Object.is(+0.0, -0.0),
    negNegZero: Object.is(-0, -0),
    posPosZero: Object.is(0, +0),
    nanNan: Object.is(NaN, NaN),
    nanZeroDivZero: Object.is(NaN, 0 / 0),
    sameNum: Object.is(42, 42),
    diffObj: Object.is({}, {}),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['posNegZero'], isFalse);
      expect(res['posFloatNegFloatZero'], isFalse);
      expect(res['negNegZero'], isTrue);
      expect(res['posPosZero'], isTrue);
      expect(res['nanNan'], isTrue);
      expect(res['nanZeroDivZero'], isTrue);
      expect(res['sameNum'], isTrue);
      expect(res['diffObj'], isFalse);
    });

    test('Object.groupBy groups iterables and throws TypeError on invalid inputs', () async {
      final engine = _createBareEngine('''
export function run() {
  const byParity = Object.groupBy([1, 2, 3, 4, 5], (n) => (n % 2 === 0 ? 'even' : 'odd'));
  const byIndex = Object.groupBy(new Set(['a', 'b', 'c']), (_v, i) => (i < 2 ? 'head' : 'tail'));
  const byChar = Object.groupBy('aba', (ch) => ch);
  const empty = Object.groupBy([], (x) => x);

  let nonIterableErr = '';
  try {
    Object.groupBy(null, (x) => x);
  } catch (e) {
    nonIterableErr = e.name;
  }

  let nonCallableErr = '';
  try {
    Object.groupBy([1, 2], 'not-a-fn');
  } catch (e) {
    nonCallableErr = e.name;
  }

  return {
    byParity,
    byIndex,
    byChar,
    empty,
    nonIterableErr,
    nonCallableErr,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['byParity'], <String, Object?>{
        'odd': [1, 3, 5],
        'even': [2, 4],
      });
      expect(res['byIndex'], <String, Object?>{
        'head': ['a', 'b'],
        'tail': ['c'],
      });
      expect(res['byChar'], <String, Object?>{
        'a': ['a', 'a'],
        'b': ['b'],
      });
      expect(res['empty'], <String, Object?>{});
      expect(res['nonIterableErr'], 'TypeError');
      expect(res['nonCallableErr'], 'TypeError');
    });
  });
}
