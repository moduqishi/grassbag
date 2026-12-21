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
  group('R45-A4 (1): Array.prototype.sort / toSorted stability (ES2019/ES2023)', () {
    test('sort and toSorted are stable for >32 elements with custom comparator and equal keys', () async {
      final engine = _createBareEngine('''
export function run() {
  const original = [];
  for (let i = 0; i < 80; i++) {
    original.push({ key: i % 5, id: i });
  }

  const copyForToSorted = original.slice();
  const toSortedResult = copyForToSorted.toSorted((a, b) => a.key - b.key);

  const originalUnchanged = copyForToSorted.every((item, idx) => item.id === idx && item.key === idx % 5);

  const inPlaceTarget = original.slice();
  const sortReturn = inPlaceTarget.sort((a, b) => a.key - b.key);
  const returnsSameArray = sortReturn === inPlaceTarget;

  function isStableByKey(arr) {
    for (let i = 1; i < arr.length; i++) {
      const prev = arr[i - 1];
      const curr = arr[i];
      if (prev.key > curr.key) return false;
      if (prev.key === curr.key && prev.id >= curr.id) return false;
    }
    return arr.length === 80;
  }

  return {
    originalUnchanged,
    returnsSameArray,
    sortStable: isStableByKey(inPlaceTarget),
    toSortedStable: isStableByKey(toSortedResult),
    firstBucketIds: inPlaceTarget.slice(0, 16).map(x => x.id),
    lastBucketIds: toSortedResult.slice(64, 80).map(x => x.id),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['originalUnchanged'], isTrue);
      expect(res['returnsSameArray'], isTrue);
      expect(res['sortStable'], isTrue);
      expect(res['toSortedStable'], isTrue);
      expect(res['firstBucketIds'], [for (var i = 0; i < 80; i += 5) i]);
      expect(res['lastBucketIds'], [for (var i = 4; i < 80; i += 5) i]);
    });

    test('sort and toSorted preserve original order for >32 elements when comparator returns 0 or NaN', () async {
      final engine = _createBareEngine('''
export function run() {
  const items = [];
  for (let i = 0; i < 60; i++) {
    items.push(i);
  }

  const sortZero = items.slice().sort(() => 0);
  const sortNaN = items.slice().sort(() => NaN);
  const toSortedZero = items.toSorted(() => 0);
  const toSortedNaN = items.toSorted(() => NaN);

  const eq = (a, b) => a.length === b.length && a.every((v, i) => v === b[i]);

  return {
    sortZeroOk: eq(sortZero, items),
    sortNaNOk: eq(sortNaN, items),
    toSortedZeroOk: eq(toSortedZero, items),
    toSortedNaNOk: eq(toSortedNaN, items),
    itemsUnchanged: eq(items, Array.from({ length: 60 }, (_, i) => i)),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['sortZeroOk'], isTrue);
      expect(res['sortNaNOk'], isTrue);
      expect(res['toSortedZeroOk'], isTrue);
      expect(res['toSortedNaNOk'], isTrue);
      expect(res['itemsUnchanged'], isTrue);
    });

    test('sort and toSorted place undefined at the end without calling comparator on undefined', () async {
      final engine = _createBareEngine('''
export function run() {
  const items = [];
  for (let i = 0; i < 50; i++) {
    if (i % 10 === 0) {
      items.push(undefined);
    } else {
      items.push({ key: i % 3, id: i });
    }
  }

  let sawUndefinedInSort = false;
  const sorted = items.slice().sort((a, b) => {
    if (a === undefined || b === undefined) sawUndefinedInSort = true;
    return a.key - b.key;
  });

  let sawUndefinedInToSorted = false;
  const toSorted = items.toSorted((a, b) => {
    if (a === undefined || b === undefined) sawUndefinedInToSorted = true;
    return a.key - b.key;
  });

  const checkResult = (arr) => {
    const definedPart = arr.slice(0, 45);
    const undefPart = arr.slice(45);
    if (!undefPart.every(v => v === undefined)) return false;
    for (let i = 1; i < definedPart.length; i++) {
      const p = definedPart[i - 1];
      const c = definedPart[i];
      if (p.key > c.key) return false;
      if (p.key === c.key && p.id >= c.id) return false;
    }
    return true;
  };

  return {
    sawUndefinedInSort,
    sawUndefinedInToSorted,
    sortOk: checkResult(sorted),
    toSortedOk: checkResult(toSorted),
    originalStillHasLeadingUndefined: items[0] === undefined,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['sawUndefinedInSort'], isFalse);
      expect(res['sawUndefinedInToSorted'], isFalse);
      expect(res['sortOk'], isTrue);
      expect(res['toSortedOk'], isTrue);
      expect(res['originalStillHasLeadingUndefined'], isTrue);
    });

    test('default lexicographical UTF-16 sort is stable for >32 elements and handles numbers/strings/undefined', () async {
      final engine = _createBareEngine('''
export function run() {
  const basic = [10, 2, 1, 20, undefined, 3].toSorted();

  // >32 elements with identical string forms ("1", "2", "10") alternating number and string
  const mixed = [];
  for (let i = 0; i < 42; i++) {
    const bucket = i % 3;
    const isStr = i % 2 === 1;
    if (bucket === 0) mixed.push(isStr ? "1" : 1);
    else if (bucket === 1) mixed.push(isStr ? "10" : 10);
    else mixed.push(isStr ? "2" : 2);
  }

  const expectedTypesFor = (bucket) => {
    const out = [];
    for (let i = 0; i < 42; i++) {
      if (i % 3 === bucket) out.push(i % 2 === 1 ? "string" : "number");
    }
    return out;
  };

  const toSortedMixed = mixed.toSorted();
  const sortMixed = mixed.slice().sort();

  const typesOf = (arr, start, end) => arr.slice(start, end).map(v => typeof v);

  return {
    basic,
    sortBucket1Types: typesOf(sortMixed, 0, 14),
    sortBucket10Types: typesOf(sortMixed, 14, 28),
    sortBucket2Types: typesOf(sortMixed, 28, 42),
    toSortedBucket1Types: typesOf(toSortedMixed, 0, 14),
    toSortedBucket10Types: typesOf(toSortedMixed, 14, 28),
    toSortedBucket2Types: typesOf(toSortedMixed, 28, 42),
    expectedBucket1Types: expectedTypesFor(0),
    expectedBucket10Types: expectedTypesFor(1),
    expectedBucket2Types: expectedTypesFor(2),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['basic'], [1, 10, 2, 20, 3, null]);
      expect(res['sortBucket1Types'], res['expectedBucket1Types']);
      expect(res['sortBucket10Types'], res['expectedBucket10Types']);
      expect(res['sortBucket2Types'], res['expectedBucket2Types']);
      expect(res['toSortedBucket1Types'], res['expectedBucket1Types']);
      expect(res['toSortedBucket10Types'], res['expectedBucket10Types']);
      expect(res['toSortedBucket2Types'], res['expectedBucket2Types']);
    });

    test('sort and toSorted propagate comparator errors and reject invalid comparators', () async {
      final engine = _createBareEngine('''
export function run() {
  const arr = [3, 1, 2, 4];
  let sortErr = null;
  try {
    arr.sort((a, b) => {
      if (a === 2 || b === 2) throw new Error("boom-sort");
      return a - b;
    });
  } catch (e) {
    sortErr = e.message;
  }

  let toSortedErr = null;
  try {
    arr.toSorted((a, b) => {
      if (a === 2 || b === 2) throw new Error("boom-toSorted");
      return a - b;
    });
  } catch (e) {
    toSortedErr = e.message;
  }

  let invalidSortErr = null;
  try {
    [1, 2].sort(123);
  } catch (e) {
    invalidSortErr = e.name;
  }

  let invalidToSortedErr = null;
  try {
    [1, 2].toSorted("not-fn");
  } catch (e) {
    invalidToSortedErr = e.name;
  }

  return {
    sortErr,
    toSortedErr,
    invalidSortErr,
    invalidToSortedErr,
    arrUnchangedAfterThrow: arr.join(",") === "3,1,2,4",
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['sortErr'], 'boom-sort');
      expect(res['toSortedErr'], 'boom-toSorted');
      expect(res['invalidSortErr'], 'TypeError');
      expect(res['invalidToSortedErr'], 'TypeError');
      expect(res['arrUnchangedAfterThrow'], isTrue);
    });
  });

  group(r'R45-A4 (2): String.prototype.replace / replaceAll $<name> ECMA-262 semantics', () {
    test(r'regex without named capture groups preserves $<foo> and $<> literally', () async {
      final engine = _createBareEngine(r'''
export function run() {
  return {
    singleNamed: "a".replace(/a/, "$<foo>"),
    singleEmpty: "a".replace(/a/, "$<>"),
    globalNamed: "a b a".replace(/a/g, "$<foo>"),
    replaceAllNamed: "a b a".replaceAll(/a/g, "$<foo>"),
    replaceAllEmpty: "a b a".replaceAll(/a/g, "$<>"),
    withPositionalGroup: "ab".replace(/(a)(b)/, "$2-$<foo>-$1"),
    withOtherSubstitutions: "xay".replace(/a/, "$$-$&-$<foo>-$`-$'"),
    stringReplace: "a".replace("a", "$<foo>"),
    stringReplaceAll: "a a".replaceAll("a", "$<foo>"),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['singleNamed'], r'$<foo>');
      expect(res['singleEmpty'], r'$<>');
      expect(res['globalNamed'], r'$<foo> b $<foo>');
      expect(res['replaceAllNamed'], r'$<foo> b $<foo>');
      expect(res['replaceAllEmpty'], r'$<> b $<>');
      expect(res['withPositionalGroup'], r'b-$<foo>-a');
      expect(res['withOtherSubstitutions'], r'x$-a-$<foo>-x-yy');
      expect(res['stringReplace'], r'$<foo>');
      expect(res['stringReplaceAll'], r'$<foo> $<foo>');
    });

    test(r'regex with named capture groups expands matched groups and replaces unmatched/missing groups with empty string', () async {
      final engine = _createBareEngine(r'''
export function run() {
  return {
    dateFormat: "2026-12-21".replace(/(?<y>\d{4})-(?<m>\d{2})-(?<d>\d{2})/, "$<d>/$<m>/$<y>"),
    globalReplace: "a1 b2".replace(/(?<k>[a-z])(?<v>\d)/g, "$<v>:$<k>"),
    replaceAllNamed: "a1 b2".replaceAll(/(?<k>[a-z])(?<v>\d)/g, "$<v>:$<k>"),
    unmatchedOptional: "a".replace(/(?<first>a)(?<opt>b)?/, "[$<first>|$<opt>]"),
    missingGroup: "a".replace(/(?<first>a)/, "[$<first>|$<missing>|$<>]"),
    replaceAllMissing: "a a".replaceAll(/(?<first>a)/g, "[$<first>|$<nope>]"),
    unclosedLiteral: "a".replace(/(?<first>a)/, "$<first>-$<unclosed"),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['dateFormat'], '21/12/2026');
      expect(res['globalReplace'], '1:a 2:b');
      expect(res['replaceAllNamed'], '1:a 2:b');
      expect(res['unmatchedOptional'], '[a|]');
      expect(res['missingGroup'], '[a||]');
      expect(res['replaceAllMissing'], '[a|] [a|]');
      expect(res['unclosedLiteral'], r'a-$<unclosed');
    });
  });
}
