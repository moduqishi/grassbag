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
  group('R43-A5 (1): JSON.stringify toJSON & non-serializable value handling', () {
    test('omits JS functions and classes returned by toJSON without JsonUnsupportedObjectError', () async {
      final engine = _createBareEngine('''
class DemoClass {}
class ProtoToJsonFn {
  toJSON() {
    return () => 42;
  }
}
class ProtoToJsonVal {
  constructor(v) {
    this.v = v;
  }
  toJSON(key) {
    return key + ':' + this.v;
  }
}

export async function run() {
  const fnObj = { toJSON() { return () => 1; } };
  const declFnObj = { toJSON() { return function named() { return 2; }; } };
  const hostFnObj = { toJSON() { return Math.abs; } };
  const clsObj = { toJSON() { return DemoClass; } };
  const builtinCallableObj = { toJSON() { return String; } };
  const protoFnObj = new ProtoToJsonFn();
  const protoValObj = new ProtoToJsonVal('ok');
  const selfObj = {
    a: 1,
    fn: () => 9,
    toJSON() { return this; },
  };
  const nestedFromToJson = {
    toJSON() {
      return {
        keep: 7,
        dropFn: () => 8,
        arr: [1, () => 2, NaN, Infinity, /abc/],
      };
    },
  };

  const respJson = await Response.json(fnObj).text();

  return {
    topArrow: JSON.stringify(fnObj),
    topDecl: JSON.stringify(declFnObj),
    topHost: JSON.stringify(hostFnObj),
    topCls: JSON.stringify(clsObj),
    topBuiltinCallable: JSON.stringify(builtinCallableObj),
    topProtoFn: JSON.stringify(protoFnObj),
    topProtoVal: JSON.stringify(protoValObj),
    topIndentedOmit: JSON.stringify(fnObj, null, 2),
    inObj: JSON.stringify({
      keep: 'yes',
      a: fnObj,
      b: declFnObj,
      c: hostFnObj,
      d: clsObj,
      e: builtinCallableObj,
      f: protoFnObj,
      g: protoValObj,
      h: () => 3,
      i: DemoClass,
    }),
    inArr: JSON.stringify([1, fnObj, declFnObj, hostFnObj, clsObj, protoFnObj, protoValObj, () => 4, 2]),
    selfToJson: JSON.stringify(selfObj),
    nestedFromToJson: JSON.stringify(nestedFromToJson),
    respJson,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['topArrow'], isNull);
      expect(res['topDecl'], isNull);
      expect(res['topHost'], isNull);
      expect(res['topCls'], isNull);
      expect(res['topBuiltinCallable'], isNull);
      expect(res['topProtoFn'], isNull);
      expect(res['topProtoVal'], '":ok"');
      expect(res['topIndentedOmit'], isNull);
      expect(res['inObj'], '{"keep":"yes","g":"g:ok"}');
      expect(res['inArr'], '[1,null,null,null,null,null,"6:ok",null,2]');
      expect(res['selfToJson'], '{"a":1}');
      expect(res['nestedFromToJson'], '{"keep":7,"arr":[1,null,null,null,{}]}');
      expect(res['respJson'], 'null');
    });

    test('handles toJSON returning functions and callable-object toJSON with replacer/whitelist', () async {
      final engine = _createBareEngine('''
class Helper {}

export function run() {
  const fnObj = { toJSON() { return () => 1; } };
  const callableToJson = {
    toJSON: {
      __call__(key) {
        return 'called:' + key;
      },
    },
  };
  const callableToJsonReturnsFn = {
    toJSON: {
      __call__() {
        return Helper;
      },
    },
  };

  return {
    replacerTop: JSON.stringify(fnObj, (k, v) => v),
    replacerObj: JSON.stringify({ keep: 1, drop: fnObj, ok: callableToJson, drop2: callableToJsonReturnsFn }, (k, v) => v),
    replacerArr: JSON.stringify([1, fnObj, callableToJson, callableToJsonReturnsFn], (k, v) => v),
    whitelistObj: JSON.stringify(
      { keep: 1, drop: fnObj, ok: callableToJson, drop2: callableToJsonReturnsFn },
      ['keep', 'drop', 'ok', 'drop2']
    ),
    plainCallableToJson: JSON.stringify({ ok: callableToJson, drop2: callableToJsonReturnsFn }),
    plainCallableArr: JSON.stringify([callableToJson, callableToJsonReturnsFn]),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['replacerTop'], isNull);
      expect(res['replacerObj'], '{"keep":1,"ok":"called:ok"}');
      expect(res['replacerArr'], '[1,null,"called:2",null]');
      expect(res['whitelistObj'], '{"keep":1,"ok":"called:ok"}');
      expect(res['plainCallableToJson'], '{"ok":"called:ok"}');
      expect(res['plainCallableArr'], '["called:0",null]');
    });
  });

  group('R43-A5 (2): String.prototype.replace sticky (/y) & global+sticky (/gy)', () {
    test('handles non-global sticky (/y) with strict matchAsPrefix anchoring and lastIndex updates', () async {
      final engine = _createBareEngine('''
export function run() {
  const re1 = /b/y;
  const rMiss0 = 'abc'.replace(re1, 'X');
  const idxMiss0 = re1.lastIndex;

  re1.lastIndex = 1;
  let observedLastIndexInCb = -1;
  const rHit1 = 'abc'.replace(re1, (m, offset, str) => {
    observedLastIndexInCb = re1.lastIndex;
    return m.toUpperCase() + '@' + offset;
  });
  const idxHit1 = re1.lastIndex;

  // Next call at lastIndex=2 misses and resets lastIndex to 0
  const rMiss2 = 'abc'.replace(re1, 'Y');
  const idxMiss2 = re1.lastIndex;

  // Out-of-bounds lastIndex misses and resets lastIndex to 0
  re1.lastIndex = 99;
  const rOob = 'abc'.replace(re1, 'Z');
  const idxOob = re1.lastIndex;

  // Consecutive sticky calls advance through adjacent matches
  const reSeq = /a/y;
  const seq1 = 'aab'.replace(reSeq, '1');
  const seqIdx1 = reSeq.lastIndex;
  const seq2 = 'aab'.replace(reSeq, '2');
  const seqIdx2 = reSeq.lastIndex;
  const seq3 = 'aab'.replace(reSeq, '3');
  const seqIdx3 = reSeq.lastIndex;

  // Zero-length sticky match
  const reEmpty = /a*/y;
  reEmpty.lastIndex = 1;
  const rEmpty = 'bbb'.replace(reEmpty, 'X');
  const idxEmpty = reEmpty.lastIndex;

  // Replacement pattern expansion (\$1, \$&, \$`, \$')
  const reCap = /(b)(c)/y;
  reCap.lastIndex = 1;
  const rCap = 'abcd'.replace(reCap, "[\$2-\$1|\$&|\$`|\$']");
  const idxCap = reCap.lastIndex;

  return {
    rMiss0,
    idxMiss0,
    rHit1,
    observedLastIndexInCb,
    idxHit1,
    rMiss2,
    idxMiss2,
    rOob,
    idxOob,
    seq1,
    seqIdx1,
    seq2,
    seqIdx2,
    seq3,
    seqIdx3,
    rEmpty,
    idxEmpty,
    rCap,
    idxCap,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['rMiss0'], 'abc');
      expect(res['idxMiss0'], 0);
      expect(res['rHit1'], 'aB@1c');
      expect(res['observedLastIndexInCb'], 2);
      expect(res['idxHit1'], 2);
      expect(res['rMiss2'], 'abc');
      expect(res['idxMiss2'], 0);
      expect(res['rOob'], 'abc');
      expect(res['idxOob'], 0);
      expect(res['seq1'], '1ab');
      expect(res['seqIdx1'], 1);
      expect(res['seq2'], 'a2b');
      expect(res['seqIdx2'], 2);
      expect(res['seq3'], 'aab');
      expect(res['seqIdx3'], 0);
      expect(res['rEmpty'], 'bXbb');
      expect(res['idxEmpty'], 1);
      expect(res['rCap'], 'a[c-b|bc|a|d]d');
      expect(res['idxCap'], 3);
    });

    test('handles global + sticky (/gy) resetting lastIndex, stopping at first gap, and advancing empty/unicode matches', () async {
      final engine = _createBareEngine('''
export function run() {
  const re1 = /a/gy;
  re1.lastIndex = 3; // must be reset to 0 because global is true
  const rGap = 'aabaa'.replace(re1, 'X');
  const idxGap = re1.lastIndex;

  const re2 = /a/gy;
  re2.lastIndex = 1;
  const rNoPrefix = 'baa'.replace(re2, 'X');
  const idxNoPrefix = re2.lastIndex;

  const reEmpty = /a*/gy;
  const rEmpty = 'aba'.replace(reEmpty, 'X');
  const idxEmpty = reEmpty.lastIndex;

  const reEmptyStr = /a*/gy;
  const rEmptyStr = ''.replace(reEmptyStr, 'X');
  const idxEmptyStr = reEmptyStr.lastIndex;

  const reUnicode = /(?:)/guy;
  const rUnicode = '😀'.replace(reUnicode, '|');
  const idxUnicode = reUnicode.lastIndex;

  const reCap = /([a-z])(\\d)/gy;
  const rCap = 'a1b2-c3'.replace(reCap, (m, ch, num, offset) => ch.toUpperCase() + num + '@' + offset + ';');
  const idxCap = reCap.lastIndex;

  return {
    rGap,
    idxGap,
    rNoPrefix,
    idxNoPrefix,
    rEmpty,
    idxEmpty,
    rEmptyStr,
    idxEmptyStr,
    rUnicode,
    idxUnicode,
    rCap,
    idxCap,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['rGap'], 'XXbaa');
      expect(res['idxGap'], 0);
      expect(res['rNoPrefix'], 'baa');
      expect(res['idxNoPrefix'], 0);
      expect(res['rEmpty'], 'XXbXX');
      expect(res['idxEmpty'], 0);
      expect(res['rEmptyStr'], 'X');
      expect(res['idxEmptyStr'], 0);
      expect(res['rUnicode'], '|😀|');
      expect(res['idxUnicode'], 0);
      expect(res['rCap'], 'A1@0;B2@2;-c3');
      expect(res['idxCap'], 0);
    });
  });

  group('R43-A5 (3): String.prototype.matchAll lastIndex & sticky (/gy) semantics', () {
    test('reads arg.lastIndex, handles out-of-bounds/sticky/empty matches, and never mutates caller lastIndex', () async {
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
  // 1. Global non-sticky respects lastIndex and preserves it
  const g1 = /a/g;
  g1.lastIndex = 2;
  const g1Matches = Array.from('ababa'.matchAll(g1), m => m[0] + '@' + m.index);
  const g1After = g1.lastIndex;

  // 2. Global lastIndex === s.length still matches end-of-string anchor
  const gEnd = /\$/g;
  gEnd.lastIndex = 5;
  const gEndMatches = Array.from('ababa'.matchAll(gEnd), m => m[0] + '@' + m.index);
  const gEndAfter = gEnd.lastIndex;

  // 3. Global lastIndex > s.length returns empty list and preserves lastIndex
  const gOob = /a/g;
  gOob.lastIndex = 50;
  const gOobMatches = Array.from('ababa'.matchAll(gOob));
  const gOobAfter = gOob.lastIndex;

  // 4. Global + sticky (/gy) starts at lastIndex and stops at first gap, preserving lastIndex
  const gy1 = /a/gy;
  gy1.lastIndex = 2;
  const gy1Matches = Array.from('bbaabaa'.matchAll(gy1), m => m[0] + '@' + m.index);
  const gy1After = gy1.lastIndex;

  // 5. Global + sticky (/gy) miss at lastIndex returns empty list and preserves lastIndex
  const gyMiss = /a/gy;
  gyMiss.lastIndex = 1;
  const gyMissMatches = Array.from('bbaabaa'.matchAll(gyMiss));
  const gyMissAfter = gyMiss.lastIndex;

  // 6. Global + sticky (/gy) lastIndex > s.length returns empty list and preserves lastIndex
  const gyOob = /a/gy;
  gyOob.lastIndex = 99;
  const gyOobMatches = Array.from('aaa'.matchAll(gyOob));
  const gyOobAfter = gyOob.lastIndex;

  // 7. Global + sticky (/gy) with zero-length matches and unicode surrogate pairs
  const gyEmpty = /a*/gy;
  gyEmpty.lastIndex = 1;
  const gyEmptyMatches = Array.from('aba'.matchAll(gyEmpty), m => m[0] + '@' + m.index);
  const gyEmptyAfter = gyEmpty.lastIndex;

  const gyUnicode = /(?:)/guy;
  gyUnicode.lastIndex = 0;
  const gyUnicodeMatches = Array.from('😀'.matchAll(gyUnicode), m => m.index);
  const gyUnicodeAfter = gyUnicode.lastIndex;

  // 8. Non-global sticky still throws TypeError
  const nonGlobalStickyErr = catchName(() => 'aaa'.matchAll(/a/y));
  const nonGlobalPlainErr = catchName(() => 'aaa'.matchAll(/a/));

  return {
    g1Matches,
    g1After,
    gEndMatches,
    gEndAfter,
    gOobMatches,
    gOobAfter,
    gy1Matches,
    gy1After,
    gyMissMatches,
    gyMissAfter,
    gyOobMatches,
    gyOobAfter,
    gyEmptyMatches,
    gyEmptyAfter,
    gyUnicodeMatches,
    gyUnicodeAfter,
    nonGlobalStickyErr,
    nonGlobalPlainErr,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['g1Matches'], <Object?>['a@2', 'a@4']);
      expect(res['g1After'], 2);
      expect(res['gEndMatches'], <Object?>['@5']);
      expect(res['gEndAfter'], 5);
      expect(res['gOobMatches'], isEmpty);
      expect(res['gOobAfter'], 50);
      expect(res['gy1Matches'], <Object?>['a@2', 'a@3']);
      expect(res['gy1After'], 2);
      expect(res['gyMissMatches'], isEmpty);
      expect(res['gyMissAfter'], 1);
      expect(res['gyOobMatches'], isEmpty);
      expect(res['gyOobAfter'], 99);
      expect(res['gyEmptyMatches'], <Object?>['@1', 'a@2', '@3']);
      expect(res['gyEmptyAfter'], 1);
      expect(res['gyUnicodeMatches'], <Object?>[0, 2]);
      expect(res['gyUnicodeAfter'], 0);
      expect(res['nonGlobalStickyErr'], 'TypeError');
      expect(res['nonGlobalPlainErr'], 'TypeError');
    });
  });
}
