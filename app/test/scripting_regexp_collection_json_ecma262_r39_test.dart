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
  group('R39-A2 (1): RegExp ECMA-262 & ES2025 RegExp.escape alignment', () {
    test('normalizes empty source to (?:), sorts flags dgimsuvy, rejects u+v, exposes hasIndices/unicodeSets/toString', () async {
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
  const emptyNew = new RegExp('');
  const emptyOmitted = new RegExp();
  const emptyCall = RegExp('');
  const emptyWithFlags = new RegExp('', 'ig');
  const sortedU = new RegExp('abc', 'yusmigd');
  const sortedV = new RegExp('abc', 'vsmigd');
  const plain = /hello/gi;
  return {
    emptyNewSource: emptyNew.source,
    emptyOmittedSource: emptyOmitted.source,
    emptyCallSource: emptyCall.source,
    emptyNewToString: emptyNew.toString(),
    emptyWithFlagsToString: emptyWithFlags.toString(),
    emptyMatches: emptyNew.test('abc'),
    sortedUFlags: sortedU.flags,
    sortedUToString: sortedU.toString(),
    sortedUHasIndices: sortedU.hasIndices,
    sortedUUnicode: sortedU.unicode,
    sortedUUnicodeSets: sortedU.unicodeSets,
    sortedVFlags: sortedV.flags,
    sortedVToString: sortedV.toString(),
    sortedVHasIndices: sortedV.hasIndices,
    sortedVUnicode: sortedV.unicode,
    sortedVUnicodeSets: sortedV.unicodeSets,
    plainHasIndices: plain.hasIndices,
    plainUnicodeSets: plain.unicodeSets,
    plainToString: plain.toString(),
    uvErr: catchName(() => new RegExp('a', 'uv')),
    vuErr: catchName(() => new RegExp('a', 'vu')),
    guvErr: catchName(() => new RegExp('a', 'guv')),
    dupFlagErr: catchName(() => new RegExp('a', 'gg')),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['emptyNewSource'], '(?:)');
      expect(res['emptyOmittedSource'], '(?:)');
      expect(res['emptyCallSource'], '(?:)');
      expect(res['emptyNewToString'], '/(?:)/');
      expect(res['emptyWithFlagsToString'], '/(?:)/gi');
      expect(res['emptyMatches'], isTrue);
      expect(res['sortedUFlags'], 'dgimsuy');
      expect(res['sortedUToString'], '/abc/dgimsuy');
      expect(res['sortedUHasIndices'], isTrue);
      expect(res['sortedUUnicode'], isTrue);
      expect(res['sortedUUnicodeSets'], isFalse);
      expect(res['sortedVFlags'], 'dgimsv');
      expect(res['sortedVToString'], '/abc/dgimsv');
      expect(res['sortedVHasIndices'], isTrue);
      expect(res['sortedVUnicode'], isFalse);
      expect(res['sortedVUnicodeSets'], isTrue);
      expect(res['plainHasIndices'], isFalse);
      expect(res['plainUnicodeSets'], isFalse);
      expect(res['plainToString'], '/hello/gi');
      expect(res['uvErr'], 'SyntaxError');
      expect(res['vuErr'], 'SyntaxError');
      expect(res['guvErr'], 'SyntaxError');
      expect(res['dupFlagErr'], 'SyntaxError');
    });

    test('exec/test coerce omitted/undefined/null to "undefined" and clamp negative lastIndex to 0', () async {
      final engine = _createBareEngine('''
export function run() {
  const reUndef = /^undefined\$/;
  const reEmpty = /^\$/;
  const reNum = /^42\$/;
  const reBool = /^true\$/;
  const mOmitted = /undef/.exec();
  const mUndef = /undef/.exec(undefined);
  const mNull = /undef/.exec(null);

  const g = /a/g;
  g.lastIndex = -5;
  const gMatch = g.exec('abc');
  const gLastIndexAfter = g.lastIndex;

  const y = /a/y;
  y.lastIndex = -3;
  const yMatch = y.exec('abc');
  const yLastIndexAfter = y.lastIndex;

  return {
    testOmittedUndef: reUndef.test(),
    testUndef: reUndef.test(undefined),
    testNull: reUndef.test(null),
    testEmptyOnOmitted: reEmpty.test(),
    testEmptyOnUndef: reEmpty.test(undefined),
    testNum: reNum.test(42),
    testBool: reBool.test(true),
    execOmitted0: mOmitted ? mOmitted[0] : null,
    execOmittedInput: mOmitted ? mOmitted.input : null,
    execUndef0: mUndef ? mUndef[0] : null,
    execNull0: mNull ? mNull[0] : null,
    gMatch0: gMatch ? gMatch[0] : null,
    gMatchIndex: gMatch ? gMatch.index : -1,
    gLastIndexAfter,
    yMatch0: yMatch ? yMatch[0] : null,
    yMatchIndex: yMatch ? yMatch.index : -1,
    yLastIndexAfter,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['testOmittedUndef'], isTrue);
      expect(res['testUndef'], isTrue);
      expect(res['testNull'], isTrue);
      expect(res['testEmptyOnOmitted'], isFalse);
      expect(res['testEmptyOnUndef'], isFalse);
      expect(res['testNum'], isTrue);
      expect(res['testBool'], isTrue);
      expect(res['execOmitted0'], 'undef');
      expect(res['execOmittedInput'], 'undefined');
      expect(res['execUndef0'], 'undef');
      expect(res['execNull0'], 'undef');
      expect(res['gMatch0'], 'a');
      expect(res['gMatchIndex'], 0);
      expect(res['gLastIndexAfter'], 1);
      expect(res['yMatch0'], 'a');
      expect(res['yMatchIndex'], 0);
      expect(res['yLastIndexAfter'], 1);
    });

    test('ES2025 RegExp.escape encodes first alphanumeric, syntax chars, punctuators, whitespace and throws TypeError on non-string', () async {
      final engine = _createBareEngine(r'''
function catchName(fn) {
  try {
    fn();
    return null;
  } catch (e) {
    return e && e.name ? e.name : String(e);
  }
}

export function run() {
  const tricky = 'a.b+c*d?^$()[]{}|/\\- \t\n';
  const escapedTricky = RegExp.escape(tricky);
  return {
    empty: RegExp.escape(''),
    firstLower: RegExp.escape('abc'),
    firstUpper: RegExp.escape('Z9'),
    firstDigit: RegExp.escape('0foo'),
    underscore: RegExp.escape('_foo'),
    syntax: RegExp.escape('^$.*+?()[]{}|/'),
    backslash: RegExp.escape('\\'),
    controls: RegExp.escape('\t\n\v\f\r'),
    dashSpace: RegExp.escape('a-b c'),
    punctuators: RegExp.escape(',=<>#&!%:;@~'),
    unicodeSpace: RegExp.escape('\u2028\u3000'),
    emoji: RegExp.escape('🚀test'),
    roundTrip: new RegExp('^' + escapedTricky + '$').test(tricky),
    roundTripMismatch: new RegExp('^' + escapedTricky + '$').test('axb+c*d?^$()[]{}|/\\- \t\n'),
    errOmitted: catchName(() => RegExp.escape()),
    errNum: catchName(() => RegExp.escape(123)),
    errNull: catchName(() => RegExp.escape(null)),
    errObj: catchName(() => RegExp.escape({})),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['empty'], '');
      expect(res['firstLower'], r'\x61bc');
      expect(res['firstUpper'], r'\x5a9');
      expect(res['firstDigit'], r'\x30foo');
      expect(res['underscore'], '_foo');
      expect(res['syntax'], r'\^\$\.\*\+\?\(\)\[\]\{\}\|\/');
      expect(res['backslash'], r'\\');
      expect(res['controls'], r'\t\n\v\f\r');
      expect(res['dashSpace'], r'\x61\x2db\x20c');
      expect(res['punctuators'], r'\x2c\x3d\x3c\x3e\x23\x26\x21\x25\x3a\x3b\x40\x7e');
      expect(res['unicodeSpace'], r'\u2028\u3000');
      expect(res['emoji'], '🚀test');
      expect(res['roundTrip'], isTrue);
      expect(res['roundTripMismatch'], isFalse);
      expect(res['errOmitted'], 'TypeError');
      expect(res['errNum'], 'TypeError');
      expect(res['errNull'], 'TypeError');
      expect(res['errObj'], 'TypeError');
    });
  });

  group('R39-A2 (2): Map/Set constructors, forEach, ES2024 Map.groupBy & ES2025 Set methods', () {
    test('Map/Set constructors validate iterables & entry objects and forEach validates callback & binds thisArg', () async {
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
  const mEmpty = new Map();
  const mNull = new Map(null);
  const mUndef = new Map(undefined);
  const mObjEntries = new Map([{ 0: 'k1', 1: 10 }, ['k2', 20]]);

  const sEmpty = new Set();
  const sNull = new Set(null);
  const sStr = new Set('aba');

  const mapCtx = { prefix: 'M:' };
  const mapSeen = [];
  mObjEntries.forEach(function (v, k) {
    mapSeen.push(this.prefix + k + '=' + v);
  }, mapCtx);

  const setCtx = { prefix: 'S:' };
  const setSeen = [];
  sStr.forEach(function (v, v2) {
    setSeen.push(this.prefix + v + '/' + v2);
  }, setCtx);

  return {
    mEmptySize: mEmpty.size,
    mNullSize: mNull.size,
    mUndefSize: mUndef.size,
    mObjK1: mObjEntries.get('k1'),
    mObjK2: mObjEntries.get('k2'),
    sEmptySize: sEmpty.size,
    sNullSize: sNull.size,
    sStrValues: Array.from(sStr),
    mapSeen,
    setSeen,
    mapNonIterNum: catchName(() => new Map(123)),
    mapNonIterBool: catchName(() => new Map(true)),
    mapNonIterObj: catchName(() => new Map({})),
    mapBadEntryNum: catchName(() => new Map([1])),
    mapBadEntryStr: catchName(() => new Map(['ab'])),
    mapBadEntryNull: catchName(() => new Map([null])),
    mapStrIterableBadEntry: catchName(() => new Map('ab')),
    setNonIterNum: catchName(() => new Set(123)),
    setNonIterBool: catchName(() => new Set(false)),
    setNonIterObj: catchName(() => new Set({})),
    mapForEachBadCb: catchName(() => mEmpty.forEach(null)),
    mapForEachNumCb: catchName(() => mObjEntries.forEach(42)),
    setForEachBadCb: catchName(() => sEmpty.forEach(undefined)),
    setForEachStrCb: catchName(() => sStr.forEach('fn')),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['mEmptySize'], 0);
      expect(res['mNullSize'], 0);
      expect(res['mUndefSize'], 0);
      expect(res['mObjK1'], 10);
      expect(res['mObjK2'], 20);
      expect(res['sEmptySize'], 0);
      expect(res['sNullSize'], 0);
      expect(res['sStrValues'], <Object?>['a', 'b']);
      expect(res['mapSeen'], <Object?>['M:k1=10', 'M:k2=20']);
      expect(res['setSeen'], <Object?>['S:a/a', 'S:b/b']);
      expect(res['mapNonIterNum'], 'TypeError');
      expect(res['mapNonIterBool'], 'TypeError');
      expect(res['mapNonIterObj'], 'TypeError');
      expect(res['mapBadEntryNum'], 'TypeError');
      expect(res['mapBadEntryStr'], 'TypeError');
      expect(res['mapBadEntryNull'], 'TypeError');
      expect(res['mapStrIterableBadEntry'], 'TypeError');
      expect(res['setNonIterNum'], 'TypeError');
      expect(res['setNonIterBool'], 'TypeError');
      expect(res['setNonIterObj'], 'TypeError');
      expect(res['mapForEachBadCb'], 'TypeError');
      expect(res['mapForEachNumCb'], 'TypeError');
      expect(res['setForEachBadCb'], 'TypeError');
      expect(res['setForEachStrCb'], 'TypeError');
    });

    test('ES2024 Map.groupBy preserves object/NaN/numeric keys and validates arguments', () async {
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
  const oddKey = { label: 'odd' };
  const evenKey = { label: 'even' };
  const grouped = Map.groupBy([1, 2, 3, 4, 5], (x, idx) => (x % 2 === 0 ? evenKey : oddKey));
  const nanGrouped = Map.groupBy(['a', 'b'], () => NaN);
  const strGrouped = Map.groupBy('aba', (ch, i) => ch);

  return {
    isMap: grouped instanceof Map,
    size: grouped.size,
    odd: grouped.get(oddKey),
    even: grouped.get(evenKey),
    nanBucket: nanGrouped.get(NaN),
    strA: strGrouped.get('a'),
    strB: strGrouped.get('b'),
    errNonIter: catchName(() => Map.groupBy(123, (x) => x)),
    errNullIter: catchName(() => Map.groupBy(null, (x) => x)),
    errBadCb: catchName(() => Map.groupBy([1, 2], null)),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['isMap'], isTrue);
      expect(res['size'], 2);
      expect(res['odd'], <Object?>[1, 3, 5]);
      expect(res['even'], <Object?>[2, 4]);
      expect(res['nanBucket'], <Object?>['a', 'b']);
      expect(res['strA'], <Object?>['a', 'a']);
      expect(res['strB'], <Object?>['b']);
      expect(res['errNonIter'], 'TypeError');
      expect(res['errNullIter'], 'TypeError');
      expect(res['errBadCb'], 'TypeError');
    });

    test('ES2025 Set.prototype set operations work with Sets, Maps, custom set-like objects, and validate arguments', () async {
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
  const a = new Set([1, 2, 3]);
  const b = new Set([2, 3, 4]);
  const sub = new Set([1, 2]);
  const disj = new Set([4, 5]);

  const mapLike = new Map([[2, 'x'], [4, 'y']]);
  const customSetLike = {
    size: 2,
    has(v) { return v === 2 || v === 5; },
    keys() {
      const vals = [2, 2, 5];
      let i = 0;
      return {
        next() {
          if (i < vals.length) return { value: vals[i++], done: false };
          return { value: undefined, done: true };
        },
      };
    },
  };
  const infiniteEvens = {
    size: Infinity,
    has(v) { return typeof v === 'number' && v % 2 === 0; },
    keys() { throw new Error('keys should not be called'); },
  };

  return {
    union: Array.from(a.union(b)),
    intersection: Array.from(a.intersection(b)),
    difference: Array.from(a.difference(b)),
    symDiff: Array.from(a.symmetricDifference(b)),
    subIsSubset: sub.isSubsetOf(a),
    aIsSubsetOfSub: a.isSubsetOf(sub),
    aIsSupersetOfSub: a.isSupersetOf(sub),
    subIsSupersetOfA: sub.isSupersetOf(a),
    aDisjointB: a.isDisjointFrom(b),
    aDisjointDisj: a.isDisjointFrom(disj),
    mapIntersection: Array.from(a.intersection(mapLike)),
    customSymDiff: Array.from(a.symmetricDifference(customSetLike)),
    infiniteIntersection: Array.from(a.intersection(infiniteEvens)),
    infiniteSubset: new Set([2, 4]).isSubsetOf(infiniteEvens),
    infiniteDisjoint: new Set([1, 3]).isDisjointFrom(infiniteEvens),
    errNonObj: catchName(() => a.union(null)),
    errPrim: catchName(() => a.union(42)),
    errNaNSize: catchName(() => a.union({ size: NaN, has() { return false; }, keys() { return []; } })),
    errNegSize: catchName(() => a.union({ size: -1, has() { return false; }, keys() { return []; } })),
    errNoHas: catchName(() => a.union({ size: 1, keys() { return []; } })),
    errNoKeys: catchName(() => a.union({ size: 1, has() { return false; } })),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['union'], <Object?>[1, 2, 3, 4]);
      expect(res['intersection'], <Object?>[2, 3]);
      expect(res['difference'], <Object?>[1]);
      expect(res['symDiff'], <Object?>[1, 4]);
      expect(res['subIsSubset'], isTrue);
      expect(res['aIsSubsetOfSub'], isFalse);
      expect(res['aIsSupersetOfSub'], isTrue);
      expect(res['subIsSupersetOfA'], isFalse);
      expect(res['aDisjointB'], isFalse);
      expect(res['aDisjointDisj'], isTrue);
      expect(res['mapIntersection'], <Object?>[2]);
      expect(res['customSymDiff'], <Object?>[1, 3, 5]);
      expect(res['infiniteIntersection'], <Object?>[2]);
      expect(res['infiniteSubset'], isTrue);
      expect(res['infiniteDisjoint'], isTrue);
      expect(res['errNonObj'], 'TypeError');
      expect(res['errPrim'], 'TypeError');
      expect(res['errNaNSize'], 'TypeError');
      expect(res['errNegSize'], 'RangeError');
      expect(res['errNoHas'], 'TypeError');
      expect(res['errNoKeys'], 'TypeError');
    });
  });

  group('R39-A2 (3): JSON.stringify RegExp & toJSON(key) alignment', () {
    test('serializes RegExp as {} with and without replacer, and passes property key to toJSON', () async {
      final engine = _createBareEngine('''
export function run() {
  const re = /abc/gi;
  const topToJson = {
    label: 'root',
    toJSON(key) {
      return this.label + ':' + key;
    },
  };
  const nestedToJson = {
    alpha: {
      toJSON(key) {
        return 'prop=' + key;
      },
    },
    arr: [
      {
        toJSON(key) {
          return 'idx=' + key;
        },
      },
    ],
  };

  return {
    reTop: JSON.stringify(re),
    reInObj: JSON.stringify({ r: re }),
    reInArr: JSON.stringify([re]),
    reWithIdentityReplacer: JSON.stringify({ r: re }, (k, v) => v),
    reWithWhitelist: JSON.stringify({ r: re, skip: 1 }, ['r']),
    reWithCustomReplacer: JSON.stringify({ r: re }, (k, v) => (v instanceof RegExp ? v.toString() : v)),
    topToJson: JSON.stringify(topToJson),
    nestedToJson: JSON.stringify(nestedToJson),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['reTop'], '{}');
      expect(res['reInObj'], '{"r":{}}');
      expect(res['reInArr'], '[{}]');
      expect(res['reWithIdentityReplacer'], '{"r":{}}');
      expect(res['reWithWhitelist'], '{"r":{}}');
      expect(res['reWithCustomReplacer'], '{"r":"/abc/gi"}');
      expect(res['topToJson'], '"root:"');
      expect(res['nestedToJson'], '{"alpha":"prop=alpha","arr":["idx=0"]}');
    });
  });
}
