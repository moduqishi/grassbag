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
  group('R46-A5 (1): Array.from ECMA-262 semantics', () {
    test('throws TypeError when first argument is missing, null, or undefined', () async {
      final engine = _createBareEngine('''
export function run() {
  function catchErr(fn) {
    try {
      fn();
      return null;
    } catch (e) {
      return { name: e.name, message: e.message };
    }
  }

  return {
    noArg: catchErr(() => Array.from()),
    nullArg: catchErr(() => Array.from(null)),
    undefArg: catchErr(() => Array.from(undefined)),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect((res['noArg'] as Map)['name'], 'TypeError');
      expect((res['nullArg'] as Map)['name'], 'TypeError');
      expect((res['undefArg'] as Map)['name'], 'TypeError');
    });

    test('throws TypeError when mapFn is non-null and not callable', () async {
      final engine = _createBareEngine('''
export function run() {
  function catchName(fn) {
    try {
      fn();
      return null;
    } catch (e) {
      return e.name;
    }
  }

  return {
    numMapper: catchName(() => Array.from([1, 2], 123)),
    strMapper: catchName(() => Array.from([1, 2], "not-fn")),
    objMapper: catchName(() => Array.from([1, 2], {})),
    boolMapper: catchName(() => Array.from([1, 2], true)),
    undefMapper: Array.from([1, 2], undefined),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['numMapper'], 'TypeError');
      expect(res['strMapper'], 'TypeError');
      expect(res['objMapper'], 'TypeError');
      expect(res['boolMapper'], 'TypeError');
      expect(res['undefMapper'], [1, 2]);
    });

    test('splits strings by Unicode code points without breaking surrogate pairs', () async {
      final engine = _createBareEngine('''
export function run() {
  const s = "a😀b🚀𝄞";
  const chars = Array.from(s);
  const mapped = Array.from("😀🎉", (ch, i) => ch + ":" + i);
  const empty = Array.from("");
  return {
    chars,
    len: chars.length,
    mapped,
    empty,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['chars'], ['a', '😀', 'b', '🚀', '𝄞']);
      expect(res['len'], 5);
      expect(res['mapped'], ['😀:0', '🎉:1']);
      expect(res['empty'], isEmpty);
    });

    test('reads array-like elements via ToLength and _getProperty and binds thisArg to mapper', () async {
      final engine = _createBareEngine('''
export function run() {
  const dense = Array.from({ 0: "a", 1: "b", 2: "c", length: 3 });
  const sparse = Array.from({ 0: "x", 2: "z", length: 3 });
  const strLen = Array.from({ 0: 10, 1: 20, length: "2" });
  const fracLen = Array.from({ 0: 1, 1: 2, 2: 3, length: 2.9 });
  const objLen = Array.from({
    0: "p",
    1: "q",
    length: { valueOf() { return 2; } },
  });
  const negLen = Array.from({ 0: "a", length: -5 });
  const nanLen = Array.from({ 0: "a", length: NaN });
  const badStrLen = Array.from({ 0: "a", length: "nope" });
  const negInfLen = Array.from({ 0: "a", length: -Infinity });
  const primNum = Array.from(123);
  const primBool = Array.from(true);

  const getterObj = { length: 2 };
  Object.defineProperty(getterObj, "0", { get() { return "g0"; }, enumerable: true });
  Object.defineProperty(getterObj, "1", { get() { return "g1"; }, enumerable: true });
  const fromGetter = Array.from(getterObj);

  const proxyLike = new Proxy({ 0: "px0", 1: "px1", length: 2 }, {
    get(target, prop) {
      if (prop === "1") return "trapped1";
      return target[prop];
    },
  });
  const fromProxy = Array.from(proxyLike);

  const ctx = { prefix: "item-" };
  const mappedArrayLike = Array.from(
    { 0: "A", 1: "B", length: 2 },
    function (v, i) { return this.prefix + v + "#" + i; },
    ctx,
  );
  const mappedIterable = Array.from(
    [10, 20],
    function (v, i) { return this.prefix + (v + i); },
    ctx,
  );

  return {
    dense,
    sparse,
    strLen,
    fracLen,
    objLen,
    negLen,
    nanLen,
    badStrLen,
    negInfLen,
    primNum,
    primBool,
    fromGetter,
    fromProxy,
    mappedArrayLike,
    mappedIterable,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['dense'], ['a', 'b', 'c']);
      expect(res['sparse'], ['x', null, 'z']);
      expect(res['strLen'], [10, 20]);
      expect(res['fracLen'], [1, 2]);
      expect(res['objLen'], ['p', 'q']);
      expect(res['negLen'], isEmpty);
      expect(res['nanLen'], isEmpty);
      expect(res['badStrLen'], isEmpty);
      expect(res['negInfLen'], isEmpty);
      expect(res['primNum'], isEmpty);
      expect(res['primBool'], isEmpty);
      expect(res['fromGetter'], ['g0', 'g1']);
      expect(res['fromProxy'], ['px0', 'trapped1']);
      expect(res['mappedArrayLike'], ['item-A#0', 'item-B#1']);
      expect(res['mappedIterable'], ['item-10', 'item-21']);
    });
  });

  group('R46-A5 (2): String.raw ECMA-262 semantics', () {
    test('does not append trailing substitutions beyond raw.length - 1', () async {
      final engine = _createBareEngine(r'''
export function run() {
  return {
    extraSubs: String.raw({ raw: ["a", "b"] }, 1, 2, 3),
    singleRawExtraSub: String.raw({ raw: ["only"] }, "extra1", "extra2"),
    fewerSubs: String.raw({ raw: ["a", "b", "c"] }, 1),
    exactSubs: String.raw({ raw: ["a", "b", "c"] }, 1, 2),
    emptyRaw: String.raw({ raw: [] }, 1, 2),
    stringRaw: String.raw({ raw: "test" }, 0, 1, 2, 3, 4),
    arrayLikeRaw: String.raw({ raw: { 0: "x", 1: "y", length: 2 } }, "-", "extra"),
    taggedTemplate: String.raw`A-${1}-B`,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['extraSubs'], 'a1b');
      expect(res['singleRawExtraSub'], 'only');
      expect(res['fewerSubs'], 'a1bc');
      expect(res['exactSubs'], 'a1b2c');
      expect(res['emptyRaw'], '');
      expect(res['stringRaw'], 't0e1s2t');
      expect(res['arrayLikeRaw'], 'x-y');
      expect(res['taggedTemplate'], 'A-1-B');
    });

    test('throws TypeError when template is missing/null/non-object or lacks valid raw', () async {
      final engine = _createBareEngine('''
export function run() {
  function catchName(fn) {
    try {
      fn();
      return null;
    } catch (e) {
      return e.name;
    }
  }

  return {
    noArg: catchName(() => String.raw()),
    nullArg: catchName(() => String.raw(null)),
    undefArg: catchName(() => String.raw(undefined)),
    numArg: catchName(() => String.raw(123)),
    strArg: catchName(() => String.raw("abc")),
    boolArg: catchName(() => String.raw(true)),
    missingRaw: catchName(() => String.raw({})),
    nullRaw: catchName(() => String.raw({ raw: null })),
    undefRaw: catchName(() => String.raw({ raw: undefined })),
    numRaw: catchName(() => String.raw({ raw: 42 })),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['noArg'], 'TypeError');
      expect(res['nullArg'], 'TypeError');
      expect(res['undefArg'], 'TypeError');
      expect(res['numArg'], 'TypeError');
      expect(res['strArg'], 'TypeError');
      expect(res['boolArg'], 'TypeError');
      expect(res['missingRaw'], 'TypeError');
      expect(res['nullRaw'], 'TypeError');
      expect(res['undefRaw'], 'TypeError');
      expect(res['numRaw'], 'TypeError');
    });
  });

  group('R46-A5 (3): Object.assign null/undefined target ECMA-262 semantics', () {
    test('throws TypeError when target is missing, null, or undefined', () async {
      final engine = _createBareEngine('''
export function run() {
  function catchErr(fn) {
    try {
      fn();
      return null;
    } catch (e) {
      return { name: e.name, message: e.message };
    }
  }

  const target = { a: 1 };
  const merged = Object.assign(target, null, undefined, { b: 2 });

  return {
    noArg: catchErr(() => Object.assign()),
    nullTarget: catchErr(() => Object.assign(null)),
    undefTarget: catchErr(() => Object.assign(undefined)),
    nullTargetWithSrc: catchErr(() => Object.assign(null, { a: 1 })),
    undefTargetWithSrc: catchErr(() => Object.assign(undefined, { a: 1 })),
    sameTarget: merged === target,
    merged,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      for (final key in ['noArg', 'nullTarget', 'undefTarget', 'nullTargetWithSrc', 'undefTargetWithSrc']) {
        final err = res[key] as Map;
        expect(err['name'], 'TypeError', reason: 'Expected TypeError for $key');
        expect(err['message'], 'Cannot convert undefined or null to object', reason: 'Unexpected message for $key');
      }
      expect(res['sameTarget'], isTrue);
      expect(res['merged'], {'a': 1, 'b': 2});
    });
  });
}
