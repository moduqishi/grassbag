import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/ui_adapter/scripting_runtime.dart';

ScriptingEngine _createEngine(String code) {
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
  group('R34-A2: structuredClone circular topology, limits & built-in containers', () {
    test('preserves circular object/array references and shared DAG identity', () async {
      final engine = _createEngine('''
export function run() {
  const shared = { tag: 'shared', n: 1 };
  const a = { name: 'a', left: shared, right: shared };
  a.self = a;

  const b = { name: 'b', peer: a };
  a.peer = b;

  const arr = [1, 2];
  arr.push(arr);
  a.arr = arr;

  const cloned = structuredClone(a);
  cloned.left.n = 99;
  cloned.arr[0] = 42;

  return {
    diffRoot: cloned !== a,
    selfPreserved: cloned.self === cloned,
    mutualPreserved: cloned.peer !== b && cloned.peer.peer === cloned,
    arrSelfPreserved: cloned.arr !== arr && cloned.arr[2] === cloned.arr,
    sharedDagPreserved: cloned.left === cloned.right && cloned.left !== shared,
    origSharedUntouched: shared.n,
    clonedSharedUpdated: cloned.right.n,
    origArrUntouched: arr[0],
    clonedArrUpdated: cloned.arr[0],
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['diffRoot'], isTrue);
      expect(res['selfPreserved'], isTrue);
      expect(res['mutualPreserved'], isTrue);
      expect(res['arrSelfPreserved'], isTrue);
      expect(res['sharedDagPreserved'], isTrue);
      expect(res['origSharedUntouched'], 1);
      expect(res['clonedSharedUpdated'], 99);
      expect(res['origArrUntouched'], 1);
      expect(res['clonedArrUpdated'], 42);
    });

    test('deep clones Map, Set, Uint8Array, Date and RegExp without polluting originals', () async {
      final engine = _createEngine('''
export function run() {
  // Map with nested value, NaN key, and circular self-entry
  const m = new Map();
  m.set('nested', { v: 10 });
  m.set(NaN, 'nan-val');
  m.set('self', m);
  const mClone = structuredClone(m);
  mClone.set('extra', 123);
  mClone.get('nested').v = 999;

  // Set with nested item and circular self-entry
  const s = new Set();
  const sItem = { id: 1 };
  s.add(sItem);
  s.add('alpha');
  s.add(s);
  const sClone = structuredClone(s);
  sClone.add('beta');
  for (const item of sClone.values()) {
    if (item && typeof item === 'object' && item.id === 1) {
      item.id = 777;
    }
  }

  // Uint8Array
  const u8 = new Uint8Array([1, 2, 3, 4]);
  const u8Clone = structuredClone(u8);
  u8Clone[0] = 99;
  u8Clone.fill(88, 2, 4);

  // Date
  const d = new Date(1700000000000);
  const dClone = structuredClone(d);
  dClone.setTime(0);

  // RegExp
  const re = /abc/gi;
  re.lastIndex = 2;
  const reClone = structuredClone(re);
  reClone.lastIndex = 5;

  return {
    mapDiff: mClone !== m,
    mapSelfCycle: mClone.get('self') === mClone,
    mapNanPreserved: mClone.get(NaN),
    mapOrigHasExtra: m.has('extra'),
    mapOrigNested: m.get('nested').v,
    mapCloneNested: mClone.get('nested').v,
    setDiff: sClone !== s,
    setSelfCycle: sClone.has(sClone),
    setOrigHasBeta: s.has('beta'),
    setOrigItemId: sItem.id,
    u8Diff: u8Clone !== u8,
    u8Orig0: u8[0],
    u8Orig2: u8[2],
    u8Clone0: u8Clone[0],
    u8Clone2: u8Clone[2],
    dateDiff: dClone !== d,
    dateOrigTime: d.getTime(),
    dateCloneTime: dClone.getTime(),
    reDiff: reClone !== re,
    reSource: reClone.source,
    reFlags: reClone.flags,
    reOrigLastIndex: re.lastIndex,
    reCloneLastIndex: reClone.lastIndex,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['mapDiff'], isTrue);
      expect(res['mapSelfCycle'], isTrue);
      expect(res['mapNanPreserved'], 'nan-val');
      expect(res['mapOrigHasExtra'], isFalse);
      expect(res['mapOrigNested'], 10);
      expect(res['mapCloneNested'], 999);
      expect(res['setDiff'], isTrue);
      expect(res['setSelfCycle'], isTrue);
      expect(res['setOrigHasBeta'], isFalse);
      expect(res['setOrigItemId'], 1);
      expect(res['u8Diff'], isTrue);
      expect(res['u8Orig0'], 1);
      expect(res['u8Orig2'], 3);
      expect(res['u8Clone0'], 99);
      expect(res['u8Clone2'], 88);
      expect(res['dateDiff'], isTrue);
      expect(res['dateOrigTime'], 1700000000000);
      expect(res['dateCloneTime'], 0);
      expect(res['reDiff'], isTrue);
      expect(res['reSource'], 'abc');
      expect(res['reFlags'], 'gi');
      expect(res['reOrigLastIndex'], 2);
      expect(res['reCloneLastIndex'], 5);
    });

    test('enforces depth limit with JS RangeError instead of stack overflow', () async {
      final engine = _createEngine('''
export function run() {
  let head = { leaf: true };
  for (let i = 0; i < 200; i++) {
    head = { next: head };
  }
  try {
    structuredClone(head);
    return { threw: false };
  } catch (e) {
    return { threw: true, name: e.name, message: e.message };
  }
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['threw'], isTrue);
      expect(res['name'], 'RangeError');
    });
  });

  group('R34-A2: JSON.stringify circular detection & non-circular DAG support', () {
    test('throws JS TypeError immediately on circular objects, arrays, branching DAGs and replacer path', () async {
      final engine = _createEngine('''
export function run() {
  const selfObj = { a: 1 };
  selfObj.self = selfObj;

  const selfArr = [1];
  selfArr.push(selfArr);

  // Branching circular DAG that would explode exponentially without ancestor tracking
  const dagA = {};
  const dagB = {};
  dagA.l = dagB;
  dagA.r = dagB;
  dagB.l = dagA;
  dagB.r = dagA;

  function tryStringify(fn) {
    try {
      const out = fn();
      return { threw: false, out };
    } catch (e) {
      return { threw: true, name: e.name, message: e.message };
    }
  }

  return {
    objDirect: tryStringify(() => JSON.stringify(selfObj)),
    arrDirect: tryStringify(() => JSON.stringify(selfArr)),
    branchingDag: tryStringify(() => JSON.stringify(dagA)),
    withReplacerFn: tryStringify(() => JSON.stringify(selfObj, (k, v) => v)),
    withWhitelist: tryStringify(() => JSON.stringify(selfObj, ['a', 'self'])),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      for (final key in ['objDirect', 'arrDirect', 'branchingDag', 'withReplacerFn', 'withWhitelist']) {
        final item = res[key] as Map;
        expect(item['threw'], isTrue, reason: '$key should throw TypeError');
        expect(item['name'], 'TypeError', reason: '$key error name');
        expect(item['message'], contains('circular'), reason: '$key error message');
      }
    });

    test('allows non-circular shared DAG references in both direct and replacer paths', () async {
      final engine = _createEngine('''
export function run() {
  const shared = { x: 1, y: 2 };
  const root = { a: shared, b: shared, list: [shared, shared] };
  return {
    direct: JSON.stringify(root),
    withReplacer: JSON.stringify(root, (k, v) => v),
    withWhitelist: JSON.stringify(root, ['a', 'b', 'x']),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['direct'], '{"a":{"x":1,"y":2},"b":{"x":1,"y":2},"list":[{"x":1,"y":2},{"x":1,"y":2}]}');
      expect(res['withReplacer'], '{"a":{"x":1,"y":2},"b":{"x":1,"y":2},"list":[{"x":1,"y":2},{"x":1,"y":2}]}');
      expect(res['withWhitelist'], '{"a":{"x":1},"b":{"x":1}}');
    });
  });

  group('R34-A2: Strict equality NaN semantics', () {
    test('NaN === NaN is false and NaN !== NaN is true while SameValueZero/Object.is stay intact', () async {
      final engine = _createEngine('''
export function run() {
  const n = NaN;
  const zero = 0;
  const negZero = -0;
  const obj = { k: 1 };
  const s = new Set([NaN]);
  const m = new Map([[NaN, 'hit']]);

  let switchMatchedNaN = false;
  switch (n) {
    case NaN:
      switchMatchedNaN = true;
      break;
  }

  return {
    nanEqLiteral: NaN === NaN,
    nanNeqLiteral: NaN !== NaN,
    nanEqSameRef: n === n,
    nanNeqSameRef: n !== n,
    indexOfNaN: [NaN].indexOf(NaN),
    switchMatchedNaN,
    zeroEqNegZero: zero === negZero,
    intEqFloat: 1 === 1.0,
    objSelfEq: obj === obj,
    objectIsNaN: Object.is(NaN, NaN),
    setHasNaN: s.has(NaN),
    mapGetNaN: m.get(NaN),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['nanEqLiteral'], isFalse);
      expect(res['nanNeqLiteral'], isTrue);
      expect(res['nanEqSameRef'], isFalse);
      expect(res['nanNeqSameRef'], isTrue);
      expect(res['indexOfNaN'], -1);
      expect(res['switchMatchedNaN'], isFalse);
      expect(res['zeroEqNegZero'], isTrue);
      expect(res['intEqFloat'], isTrue);
      expect(res['objSelfEq'], isTrue);
      expect(res['objectIsNaN'], isTrue);
      expect(res['setHasNaN'], isTrue);
      expect(res['mapGetNaN'], 'hit');
    });
  });

  group('R34-A2: _toJsString safe integer boundary and large number formatting', () {
    test('does not saturate large doubles to Int64 max and formats safe integers cleanly', () async {
      final engine = _createEngine(r'''
export function run() {
  return {
    pos1e30: String(1e30),
    neg1e30: String(-1e30),
    tpl1e30: `${1e30}`,
    concat1e30: '' + 1e30,
    pos1e21: String(1e21),
    maxSafe: String(9007199254740991),
    minSafe: String(-9007199254740991),
    aboveMaxSafe: String(9007199254740992),
    wholeDouble: String(42.0),
    negZero: String(-0),
    frac: String(3.14),
    inf: String(Infinity),
    negInf: String(-Infinity),
    nan: String(NaN),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['pos1e30'], '1e+30');
      expect(res['neg1e30'], '-1e+30');
      expect(res['tpl1e30'], '1e+30');
      expect(res['concat1e30'], '1e+30');
      expect(res['pos1e21'], '1e+21');
      expect(res['maxSafe'], '9007199254740991');
      expect(res['minSafe'], '-9007199254740991');
      expect(res['aboveMaxSafe'], '9007199254740992');
      expect(res['wholeDouble'], '42');
      expect(res['negZero'], '0');
      expect(res['frac'], '3.14');
      expect(res['inf'], 'Infinity');
      expect(res['negInf'], '-Infinity');
      expect(res['nan'], 'NaN');
    });
  });

  group('R34-A2: Lenient percent-decoding in URLSearchParams and querystring', () {
    test('URLSearchParams preserves malformed % sequences without throwing ArgumentError', () async {
      final engine = _createEngine('''
export function run() {
  const usp = new URLSearchParams('?a=%ZZ&b=hello+world&c=%20%21&d=%E4%B8%AD%ZZ&e=trail%2&f=end%&%ZZ=badKey&g=%FF%20%ZZ');
  return {
    a: usp.get('a'),
    b: usp.get('b'),
    c: usp.get('c'),
    d: usp.get('d'),
    e: usp.get('e'),
    f: usp.get('f'),
    badKey: usp.get('%ZZ'),
    gEndsWithZZ: usp.get('g').endsWith(' %ZZ'),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['a'], '%ZZ');
      expect(res['b'], 'hello world');
      expect(res['c'], ' !');
      expect(res['d'], '中%ZZ');
      expect(res['e'], 'trail%2');
      expect(res['f'], 'end%');
      expect(res['badKey'], 'badKey');
      expect(res['gEndsWithZZ'], isTrue);
    });

    test('querystring.parse and querystring.unescape tolerate malformed % sequences', () async {
      final engine = _createEngine('''
import querystring from 'querystring';

export function run() {
  const parsed = querystring.parse('a=%ZZ&b=foo+bar&c=%E4%B8%AD%ZZ&d=end%&flag');
  const unescaped = querystring.unescape('a+%ZZ+%21+%E4%B8%AD+%2');
  const malformedUtf8 = querystring.unescape('%FF%20%ZZ');
  return {
    parsed,
    unescaped,
    malformedUtf8EndsWithZZ: malformedUtf8.endsWith(' %ZZ'),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      final parsed = res['parsed'] as Map;
      expect(parsed['a'], '%ZZ');
      expect(parsed['b'], 'foo bar');
      expect(parsed['c'], '中%ZZ');
      expect(parsed['d'], 'end%');
      expect(parsed['flag'], '');
      expect(res['unescaped'], 'a %ZZ ! 中 %2');
      expect(res['malformedUtf8EndsWithZZ'], isTrue);
    });
  });
}
