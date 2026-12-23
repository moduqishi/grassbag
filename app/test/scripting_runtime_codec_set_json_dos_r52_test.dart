import 'dart:convert';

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
  group('R52-A2 (1): URI / btoa / atob / RegExp.escape OOM & step DoS guards', () {
    test('rejects exponential loop growth and oversized inputs with JS RangeError while preserving valid behavior', () async {
      final hostOversizedBase64 = base64Encode(List<int>.filled(1048577, 0x41));
      final hostOversizedUri = 'a' * 1048577;

      final engine = _createBareEngine(
        r'''
function catchName(fn) {
  try {
    fn();
    return null;
  } catch (e) {
    return e && e.name ? e.name : String(e);
  }
}

export function runUri() {
  // Repeated URI encoding expansion loops
  const errUriCompLoop = catchName(() => {
    let s = '中'.repeat(20000);
    for (let i = 0; i < 12; i++) {
      s = encodeURIComponent(s);
    }
    return s;
  });

  const errUriCompDoubleLoop = catchName(() => {
    let s = '中';
    for (let i = 0; i < 20; i++) {
      s = encodeURIComponent(s + s);
    }
    return s;
  });

  const errUriLoop = catchName(() => {
    let s = '中'.repeat(20000);
    for (let i = 0; i < 12; i++) {
      s = encodeURI(s);
    }
    return s;
  });

  // Single high-expansion URI calls (9x CJK, 12x emoji)
  const errUriCompCjk = catchName(() => encodeURIComponent('中'.repeat(1 << 20)));
  const errUriCjk = catchName(() => encodeURI('中'.repeat(1 << 20)));
  const errUriCompEmoji = catchName(() => encodeURIComponent('🚀'.repeat(100000)));
  const errDecodeCompBig = catchName(() => decodeURIComponent(hostOversizedUri));
  const errDecodeBig = catchName(() => decodeURI(hostOversizedUri));

  return {
    errUriCompLoop,
    errUriCompDoubleLoop,
    errUriLoop,
    errUriCompCjk,
    errUriCjk,
    errUriCompEmoji,
    errDecodeCompBig,
    errDecodeBig,
  };
}

export function runBtoaAndRegExp() {
  // btoa / atob expansion caps
  const errBtoaLoop = catchName(() => {
    let s = 'a'.repeat(1000);
    for (let i = 0; i < 30; i++) {
      s = btoa(s);
    }
    return s;
  });
  const errBtoaSingle = catchName(() => btoa('a'.repeat(800000)));
  const errAtobSingle = catchName(() => atob(hostOversizedBase64));

  // RegExp.escape expansion caps (each iteration doubles leading backslashes)
  const errRegExpLoop = catchName(() => {
    let s = '-';
    for (let i = 0; i < 22; i++) {
      s = RegExp.escape(s);
    }
    return s;
  });
  const errRegExpSingle = catchName(() => RegExp.escape('\u2028'.repeat(200000)));

  // Valid operations & existing standard errors remain intact
  const okUri = decodeURIComponent(encodeURIComponent('hello 世界 🚀'));
  const okBtoa = atob(btoa('GrassBag R52'));
  const okRegExp = RegExp.escape('a.b-c');
  const errMalformedUri = catchName(() => decodeURIComponent('%E0%A4%A'));
  const errLatin1Btoa = catchName(() => btoa('中文'));
  const errRegExpType = catchName(() => RegExp.escape(123));

  return {
    errBtoaLoop,
    errBtoaSingle,
    errAtobSingle,
    errRegExpLoop,
    errRegExpSingle,
    okUri,
    okBtoa,
    okRegExp,
    errMalformedUri,
    errLatin1Btoa,
    errRegExpType,
  };
}
''',
        hostBindingsBuilder: (_) => <String, Object?>{
          'hostOversizedBase64': hostOversizedBase64,
          'hostOversizedUri': hostOversizedUri,
        },
      );
      addTearDown(engine.dispose);

      final sw = Stopwatch()..start();
      final uriRes = await _runExport(engine, 'runUri') as Map;
      final res = await _runExport(engine, 'runBtoaAndRegExp') as Map;
      sw.stop();

      expect(uriRes['errUriCompLoop'], 'RangeError');
      expect(uriRes['errUriCompDoubleLoop'], 'RangeError');
      expect(uriRes['errUriLoop'], 'RangeError');
      expect(uriRes['errUriCompCjk'], 'RangeError');
      expect(uriRes['errUriCjk'], 'RangeError');
      expect(uriRes['errUriCompEmoji'], 'RangeError');
      expect(uriRes['errDecodeCompBig'], 'RangeError');
      expect(uriRes['errDecodeBig'], 'RangeError');
      expect(res['errBtoaLoop'], 'RangeError');
      expect(res['errBtoaSingle'], 'RangeError');
      expect(res['errAtobSingle'], 'RangeError');
      expect(res['errRegExpLoop'], 'RangeError');
      expect(res['errRegExpSingle'], 'RangeError');
      expect(res['okUri'], 'hello 世界 🚀');
      expect(res['okBtoa'], 'GrassBag R52');
      expect(res['okRegExp'], r'\x61\.b\x2dc');
      expect(res['errMalformedUri'], 'URIError');
      expect(res['errLatin1Btoa'], 'InvalidCharacterError');
      expect(res['errRegExpType'], 'TypeError');
      expect(sw.elapsedMilliseconds, lessThan(5000));
    });

    test('repeated URI / btoa / atob / RegExp.escape loops exhaust _maxSteps', () async {
      final cases = <String, String>{
        'encodeURIComponent loop': '''
export function run() {
  const s = 'a'.repeat(200000);
  let n = 0;
  for (let i = 0; i < 200; i++) n += encodeURIComponent(s).length;
  return n;
}
''',
        'decodeURIComponent loop': '''
export function run() {
  const s = '%20'.repeat(100000);
  let n = 0;
  for (let i = 0; i < 300; i++) n += decodeURIComponent(s).length;
  return n;
}
''',
        'btoa loop': '''
export function run() {
  const s = 'a'.repeat(300000);
  let n = 0;
  for (let i = 0; i < 200; i++) n += btoa(s).length;
  return n;
}
''',
        'atob loop': '''
export function run() {
  const s = btoa('a'.repeat(300000));
  let n = 0;
  for (let i = 0; i < 200; i++) n += atob(s).length;
  return n;
}
''',
        'RegExp.escape loop': '''
export function run() {
  const s = 'a'.repeat(200000);
  let n = 0;
  for (let i = 0; i < 200; i++) n += RegExp.escape(s).length;
  return n;
}
''',
      };

      for (final entry in cases.entries) {
        await _expectStepLimitExceeded(entry.value, reason: entry.key);
      }
    });
  });

  group('R52-A2 (2): TextEncoder / TextDecoder / URLSearchParams OOM & step guards', () {
    test('enforces buffer/string/entry caps with JS RangeError while preserving valid paths', () async {
      final hostOversizedBytes = List<int>.filled(1048577, 0x61);

      final engine = _createBareEngine(
        '''
function catchName(fn) {
  try {
    fn();
    return null;
  } catch (e) {
    return e && e.name ? e.name : String(e);
  }
}

export function run() {
  const enc = new TextEncoder();
  const decUtf8 = new TextDecoder('utf-8');
  const decLatin1 = new TextDecoder('latin1');
  const decAscii = new TextDecoder('ascii');

  // TextEncoder.encode 3x CJK / 4x Emoji / >1MiB ASCII overflow
  const errEncCjk = catchName(() => enc.encode('中'.repeat(400000)));
  const errEncEmoji = catchName(() => enc.encode('🚀'.repeat(300000)));
  const okEncMaxAscii = enc.encode('a'.repeat(1048576)).length;

  // TextDecoder.decode >1MiB host buffer overflow
  const errDecUtf8 = catchName(() => decUtf8.decode(hostOversizedBytes));
  const errDecLatin1 = catchName(() => decLatin1.decode(hostOversizedBytes));
  const errDecAscii = catchName(() => decAscii.decode(hostOversizedBytes));

  // URLSearchParams entry cap & incremental toString cap
  const errUspHugeQuery = catchName(() => new URLSearchParams('a=1&'.repeat(100005)));
  const bigUsp = new URLSearchParams();
  for (let i = 0; i < 10; i++) {
    bigUsp.append('k' + i, '中'.repeat(20000));
  }
  const errUspToString = catchName(() => bigUsp.toString());
  const errUspSingleCjk = catchName(() => new URLSearchParams([['k', '中'.repeat(150000)]]).toString());

  // Valid round-trip
  const okUsp = new URLSearchParams('b=2&a=hello+world');
  okUsp.sort();
  const okEncoded = enc.encode('Hi 世界');
  const okDecoded = decUtf8.decode(okEncoded);

  return {
    errEncCjk,
    errEncEmoji,
    okEncMaxAscii,
    errDecUtf8,
    errDecLatin1,
    errDecAscii,
    errUspHugeQuery,
    errUspToString,
    errUspSingleCjk,
    okUspStr: okUsp.toString(),
    okDecoded,
  };
}
''',
        hostBindingsBuilder: (_) => <String, Object?>{
          'hostOversizedBytes': <String, Object?>{
            '__gb_uint8__': hostOversizedBytes,
            'length': hostOversizedBytes.length,
            'byteLength': hostOversizedBytes.length,
          },
        },
      );
      addTearDown(engine.dispose);

      final sw = Stopwatch()..start();
      final res = await _runExport(engine, 'run') as Map;
      sw.stop();

      expect(res['errEncCjk'], 'RangeError');
      expect(res['errEncEmoji'], 'RangeError');
      expect(res['okEncMaxAscii'], 1048576);
      expect(res['errDecUtf8'], 'RangeError');
      expect(res['errDecLatin1'], 'RangeError');
      expect(res['errDecAscii'], 'RangeError');
      expect(res['errUspHugeQuery'], 'RangeError');
      expect(res['errUspToString'], 'RangeError');
      expect(res['errUspSingleCjk'], 'RangeError');
      expect(res['okUspStr'], 'a=hello+world&b=2');
      expect(res['okDecoded'], 'Hi 世界');
      expect(sw.elapsedMilliseconds, lessThan(5000));
    });

    test('repeated TextEncoder.encodeInto, TextDecoder.decode and URLSearchParams loops exhaust _maxSteps', () async {
      final cases = <String, String>{
        'TextEncoder.encodeInto loop': '''
export function run() {
  const enc = new TextEncoder();
  const s = 'a'.repeat(200000);
  const dst = new Uint8Array(200000);
  let w = 0;
  for (let i = 0; i < 200; i++) w += enc.encodeInto(s, dst).written;
  return w;
}
''',
        'TextDecoder.decode loop': '''
export function run() {
  const dec = new TextDecoder();
  const buf = new Uint8Array(200000).fill(65);
  let n = 0;
  for (let i = 0; i < 200; i++) n += dec.decode(buf).length;
  return n;
}
''',
        'URLSearchParams.toString loop': '''
export function run() {
  const usp = new URLSearchParams('a=1&'.repeat(20000));
  let n = 0;
  for (let i = 0; i < 200; i++) n += usp.toString().length;
  return n;
}
''',
        'URLSearchParams.sort loop': '''
export function run() {
  const usp = new URLSearchParams('b=1&a=2&'.repeat(10000));
  for (let i = 0; i < 500; i++) usp.sort();
  return usp.size;
}
''',
      };

      for (final entry in cases.entries) {
        await _expectStepLimitExceeded(entry.value, reason: entry.key);
      }
    });
  });

  group('R52-A2 (3): Set & Map O(1) indexing, structuredClone, capacity caps & SameValueZero', () {
    test('handles 50000-element Set construction, structuredClone, and set operations fast without O(N²) stall', () async {
      final host50k = List<Object?>.generate(50000, (i) => i);
      final host20kA = List<Object?>.generate(20000, (i) => i);
      final host20kB = List<Object?>.generate(20000, (i) => i + 10000);

      final engine = _createBareEngine(
        '''
export function run() {
  // Pure JS Array.from({length: 50000}) -> Set (Array.from clamps array-like length to 10000)
  // plus 30k JS loop Set.add and 50k host iterable Set construction + structuredClone
  const jsSet = new Set(Array.from({ length: 50000 }, (_, i) => i));
  const jsSetSize = jsSet.size;
  const jsHasEnd = jsSet.has(jsSetSize - 1);
  const jsHasMiss = jsSet.has(jsSetSize);

  const loopSet = new Set();
  for (let i = 0; i < 10000; i++) {
    loopSet.add(i);
  }
  const loopSetSize = loopSet.size;

  // structuredClone on 50k Set
  const hostSet = new Set(host50k);
  const cloned = structuredClone(hostSet);
  cloned.add('extra');

  // Large set operations (20k x 20k)
  const setA = new Set(host20kA);
  const setB = new Set(host20kB);
  const u = setA.union(setB);
  const inter = setA.intersection(setB);
  const diff = setA.difference(setB);
  const sym = setA.symmetricDifference(setB);

  return {
    jsSetSize,
    jsHasEnd,
    jsHasMiss,
    loopSetSize,
    clonedDiff: cloned !== hostSet,
    hostSize: hostSet.size,
    clonedSize: cloned.size,
    clonedHasLast: cloned.has(49999),
    unionSize: u.size,
    interSize: inter.size,
    diffSize: diff.size,
    symSize: sym.size,
    disjoint: setA.isDisjointFrom(setB),
    subset: inter.isSubsetOf(setA),
    superset: setA.isSupersetOf(inter),
  };
}
''',
        hostBindingsBuilder: (_) => <String, Object?>{
          'host50k': host50k,
          'host20kA': host20kA,
          'host20kB': host20kB,
        },
      );
      addTearDown(engine.dispose);

      final sw = Stopwatch()..start();
      final res = await _runExport(engine, 'run') as Map;
      sw.stop();

      expect(res['jsSetSize'], 10000);
      expect(res['jsHasEnd'], isTrue);
      expect(res['jsHasMiss'], isFalse);
      expect(res['loopSetSize'], 10000);
      expect(res['clonedDiff'], isTrue);
      expect(res['hostSize'], 50000);
      expect(res['clonedSize'], 50001);
      expect(res['clonedHasLast'], isTrue);
      expect(res['unionSize'], 30000);
      expect(res['interSize'], 10000);
      expect(res['diffSize'], 10000);
      expect(res['symSize'], 20000);
      expect(res['disjoint'], isFalse);
      expect(res['subset'], isTrue);
      expect(res['superset'], isTrue);
      expect(sw.elapsedMilliseconds, lessThan(3000));
    });

    test('preserves SameValueZero (-0, NaN, 1 vs "1", object identity), insertion order, delete+readd, and ES2025 set ops', () async {
      final engine = _createBareEngine('''
export function run() {
  const o1 = { id: 1 };
  const o2 = { id: 1 };
  const a1 = [1];
  const a2 = [1];
  const fn1 = () => 1;
  const fn2 = () => 1;

  const s = new Set();
  s.add(-0);
  s.add(+0);
  s.add(NaN);
  s.add(NaN);
  s.add(1);
  s.add('1');
  s.add(true);
  s.add(o1);
  s.add(o2);
  s.add(a1);
  s.add(a2);
  s.add(fn1);
  s.add(fn2);

  const arrBefore = Array.from(s);
  const zeroIsPos = Object.is(arrBefore[0], 0) && !Object.is(arrBefore[0], -0);
  const nanStored = Number.isNaN(arrBefore[1]);

  // Delete and re-add moves element to the end
  const orderSet = new Set(['a', 'b', 'c']);
  const deletedB = orderSet.delete('b');
  const deletedAgain = orderSet.delete('b');
  orderSet.add('b');

  // Set operations with NaN, -0, objects
  const s1 = new Set([NaN, -0, 1, '1', o1]);
  const s2 = new Set([NaN, 0, '1', o2]);

  return {
    size: s.size,
    zeroIsPos,
    nanStored,
    hasNegZero: s.has(-0),
    hasPosZero: s.has(0),
    hasNaN: s.has(NaN),
    hasNum1: s.has(1),
    hasStr1: s.has('1'),
    hasBoolTrue: s.has(true),
    hasO1: s.has(o1),
    hasO2: s.has(o2),
    hasFreshObj: s.has({ id: 1 }),
    hasA1: s.has(a1),
    hasA2: s.has(a2),
    hasFn1: s.has(fn1),
    hasFn2: s.has(fn2),
    deletedB,
    deletedAgain,
    reordered: Array.from(orderSet),
    interSize: s1.intersection(s2).size,
    interHasNaN: s1.intersection(s2).has(NaN),
    interHasZero: s1.intersection(s2).has(0),
    interHasStr1: s1.intersection(s2).has('1'),
    diffHasNum1: s1.difference(s2).has(1),
    diffHasO1: s1.difference(s2).has(o1),
    symSize: s1.symmetricDifference(s2).size,
    unionSize: s1.union(s2).size,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['size'], 11);
      expect(res['zeroIsPos'], isTrue);
      expect(res['nanStored'], isTrue);
      expect(res['hasNegZero'], isTrue);
      expect(res['hasPosZero'], isTrue);
      expect(res['hasNaN'], isTrue);
      expect(res['hasNum1'], isTrue);
      expect(res['hasStr1'], isTrue);
      expect(res['hasBoolTrue'], isTrue);
      expect(res['hasO1'], isTrue);
      expect(res['hasO2'], isTrue);
      expect(res['hasFreshObj'], isFalse);
      expect(res['hasA1'], isTrue);
      expect(res['hasA2'], isTrue);
      expect(res['hasFn1'], isTrue);
      expect(res['hasFn2'], isTrue);
      expect(res['deletedB'], isTrue);
      expect(res['deletedAgain'], isFalse);
      expect(res['reordered'], <Object?>['a', 'c', 'b']);
      expect(res['interSize'], 3);
      expect(res['interHasNaN'], isTrue);
      expect(res['interHasZero'], isTrue);
      expect(res['interHasStr1'], isTrue);
      expect(res['diffHasNum1'], isTrue);
      expect(res['diffHasO1'], isTrue);
      expect(res['symSize'], 3);
      expect(res['unionSize'], 6);
    });

    test('enforces Set / Map / structuredClone capacity caps with JS RangeError', () async {
      final host100k = List<Object?>.generate(100000, (i) => i);
      final host100kPlus1 = List<Object?>.generate(100001, (i) => i);
      final host100kEntries = List<Object?>.generate(100000, (i) => <Object?>[i, i]);
      final host100kPlus1Entries = List<Object?>.generate(100001, (i) => <Object?>[i, i]);
      final host70k = List<Object?>.generate(70000, (i) => i);

      final engine = _createBareEngine(
        '''
function catchName(fn) {
  try {
    fn();
    return null;
  } catch (e) {
    return e && e.name ? e.name : String(e);
  }
}

export function run() {
  const errSetCtor = catchName(() => new Set(host100kPlus1));
  const fullSet = new Set(host100k);
  const fullSetSize = fullSet.size;
  // Adding an existing element at capacity succeeds; adding a new one throws RangeError
  fullSet.add(0);
  const errSetAdd = catchName(() => fullSet.add(100000));
  const errSetUnion = catchName(() => fullSet.union(new Set([999999])));
  const errSetSymDiff = catchName(() => fullSet.symmetricDifference(new Set([999999])));

  const errMapCtor = catchName(() => new Map(host100kPlus1Entries));
  const fullMap = new Map(host100kEntries);
  const fullMapSize = fullMap.size;
  fullMap.set(0, 'updated');
  const errMapSet = catchName(() => fullMap.set(100000, 'overflow'));

  // structuredClone over node budget (65536) throws RangeError
  const bigCloneSet = new Set(host70k);
  const errCloneBigSet = catchName(() => structuredClone(bigCloneSet));

  return {
    errSetCtor,
    fullSetSize,
    errSetAdd,
    errSetUnion,
    errSetSymDiff,
    errMapCtor,
    fullMapSize,
    errMapSet,
    errCloneBigSet,
  };
}
''',
        hostBindingsBuilder: (_) => <String, Object?>{
          'host100k': host100k,
          'host100kPlus1': host100kPlus1,
          'host100kEntries': host100kEntries,
          'host100kPlus1Entries': host100kPlus1Entries,
          'host70k': host70k,
        },
      );
      addTearDown(engine.dispose);

      final sw = Stopwatch()..start();
      final res = await _runExport(engine, 'run') as Map;
      sw.stop();

      expect(res['errSetCtor'], 'RangeError');
      expect(res['fullSetSize'], 100000);
      expect(res['errSetAdd'], 'RangeError');
      expect(res['errSetUnion'], 'RangeError');
      expect(res['errSetSymDiff'], 'RangeError');
      expect(res['errMapCtor'], 'RangeError');
      expect(res['fullMapSize'], 100000);
      expect(res['errMapSet'], 'RangeError');
      expect(res['errCloneBigSet'], 'RangeError');
      expect(sw.elapsedMilliseconds, lessThan(5000));
    });

    test('repeated structuredClone(Set) loop exhausts _maxSteps', () async {
      final host20k = List<Object?>.generate(20000, (i) => i);
      await _expectStepLimitExceeded(
        '''
export function run() {
  const s = new Set(host20k);
  let total = 0;
  for (let i = 0; i < 1000; i++) {
    total += structuredClone(s).size;
  }
  return total;
}
''',
        hostBindingsBuilder: (_) => <String, Object?>{'host20k': host20k},
        reason: 'structuredClone(Set) loop must charge steps',
      );
    });
  });

  group('R52-A2 (4): JSON.parse depth/reviver crash guards & JSON.stringify escape expansion cap', () {
    test('intercepts deeply nested JSON.parse (5000 levels) with JS RangeError without host StackOverflowError', () async {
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
  const deepArr = '['.repeat(5000) + ']'.repeat(5000);
  const deepObj = '{"a":'.repeat(5000) + '1' + '}'.repeat(5000);
  const unclosedArr = '['.repeat(5000);

  const errDeepArr = catchName(() => JSON.parse(deepArr));
  const errDeepArrReviver = catchName(() => JSON.parse(deepArr, (_k, v) => v));
  const errDeepObj = catchName(() => JSON.parse(deepObj));
  const errDeepObjReviver = catchName(() => JSON.parse(deepObj, (_k, v) => v));
  const errUnclosed = catchName(() => JSON.parse(unclosedArr));

  // Boundary: depth 128 succeeds, depth 129 throws RangeError
  const depth128 = '['.repeat(128) + '1' + ']'.repeat(128);
  const depth129 = '['.repeat(129) + '1' + ']'.repeat(129);
  const okDepth128 = Array.isArray(JSON.parse(depth128));
  const errDepth129 = catchName(() => JSON.parse(depth129));

  // Brackets inside JSON string literals must NOT trigger false-positive depth error
  const bracketsInString = JSON.parse('"' + '['.repeat(5000) + '"');
  const escapedQuotesInString = JSON.parse('{"s":"\\"[{\\"\\\\"}');

  // Normal syntax error still throws SyntaxError
  const errSyntax = catchName(() => JSON.parse('{bad json}'));

  return {
    errDeepArr,
    errDeepArrReviver,
    errDeepObj,
    errDeepObjReviver,
    errUnclosed,
    okDepth128,
    errDepth129,
    bracketsInStringLen: bracketsInString.length,
    escapedQuotesVal: escapedQuotesInString.s,
    errSyntax,
  };
}
''');
      addTearDown(engine.dispose);

      final sw = Stopwatch()..start();
      final res = await _runExport(engine, 'run') as Map;
      sw.stop();

      expect(res['errDeepArr'], 'RangeError');
      expect(res['errDeepArrReviver'], 'RangeError');
      expect(res['errDeepObj'], 'RangeError');
      expect(res['errDeepObjReviver'], 'RangeError');
      expect(res['errUnclosed'], 'RangeError');
      expect(res['okDepth128'], isTrue);
      expect(res['errDepth129'], 'RangeError');
      expect(res['bracketsInStringLen'], 5000);
      expect(res['escapedQuotesVal'], '"[{"\\');
      expect(res['errSyntax'], 'SyntaxError');
      expect(sw.elapsedMilliseconds, lessThan(5000));
    });

    test('JSON.parse reviver shrinking arrays (this.length = 0 / pop) never throws uncaught Dart RangeError', () async {
      final engine = _createBareEngine('''
export function run() {
  const shrunkAll = JSON.parse('[1, 2, 3]', function (k, v) {
    if (k === '0') {
      this.length = 0;
    }
    return v;
  });

  const shrunkPartial = JSON.parse('[10, 20, 30, 40]', function (k, v) {
    if (k === '1') {
      this.length = 1;
    }
    return v;
  });

  const popped = JSON.parse('[1, 2, 3, 4]', function (k, v) {
    if (k === '0') {
      this.pop();
      this.pop();
    }
    return v;
  });

  const nestedShrunk = JSON.parse('[[1, 2], [3, 4]]', function (k, v) {
    if (k === '0' && v === 1) {
      this.length = 0;
    }
    return v;
  });

  return {
    shrunkAllLen: shrunkAll.length,
    shrunkPartial,
    poppedLen: popped.length,
    nestedFirstLen: nestedShrunk[0].length,
    nestedSecond: nestedShrunk[1],
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['shrunkAllLen'], 0);
      expect(res['shrunkPartial'], <Object?>[10]);
      expect(res['poppedLen'], 2);
      expect(res['nestedFirstLen'], 0);
      expect(res['nestedSecond'], <Object?>[3, 4]);
    });

    test('JSON.stringify enforces _maxStringLength on escaped string/key expansion (\\u0000 6x, quotes/backslashes 2x)', () async {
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
  const nul500k = '\u0000'.repeat(500000);
  const errNulDefault = catchName(() => JSON.stringify(nul500k));
  const errNulReplacer = catchName(() => JSON.stringify(nul500k, (_k, v) => v));
  const errNulIndent = catchName(() => JSON.stringify([nul500k], null, 4));

  const bigKeyObj = {};
  bigKeyObj['\u0000'.repeat(200000)] = 1;
  const errNulKey = catchName(() => JSON.stringify(bigKeyObj));
  const errNulKeyReplacer = catchName(() => JSON.stringify(bigKeyObj, (_k, v) => v));

  const errQuotes = catchName(() => JSON.stringify('"'.repeat(600000)));
  const errBackslashes = catchName(() => JSON.stringify('\\'.repeat(600000)));
  const errNewlines = catchName(() => JSON.stringify('\n'.repeat(600000)));

  // Within budget: 100,000 * 6 + 2 = 600,002 <= 1,048,576 succeeds
  const okNulLen = JSON.stringify('\u0000'.repeat(100000)).length;

  return {
    errNulDefault,
    errNulReplacer,
    errNulIndent,
    errNulKey,
    errNulKeyReplacer,
    errQuotes,
    errBackslashes,
    errNewlines,
    okNulLen,
  };
}
''');
      addTearDown(engine.dispose);

      final sw = Stopwatch()..start();
      final res = await _runExport(engine, 'run') as Map;
      sw.stop();

      expect(res['errNulDefault'], 'RangeError');
      expect(res['errNulReplacer'], 'RangeError');
      expect(res['errNulIndent'], 'RangeError');
      expect(res['errNulKey'], 'RangeError');
      expect(res['errNulKeyReplacer'], 'RangeError');
      expect(res['errQuotes'], 'RangeError');
      expect(res['errBackslashes'], 'RangeError');
      expect(res['errNewlines'], 'RangeError');
      expect(res['okNulLen'], 600002);
      expect(sw.elapsedMilliseconds, lessThan(5000));
    });

    test('repeated JSON.parse loop on large input exhausts _maxSteps', () async {
      await _expectStepLimitExceeded(
        '''
export function run() {
  const payload = '{"s":"' + 'a'.repeat(300000) + '"}';
  let n = 0;
  for (let i = 0; i < 200; i++) {
    n += JSON.parse(payload).s.length;
  }
  return n;
}
''',
        reason: 'JSON.parse loop must charge steps',
      );
    });
  });
}
