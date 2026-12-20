import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/ui_adapter/scripting_runtime.dart';

ScriptingEngine _createEngine(
  String code, {
  Map<String, Object?> hostBindings = const <String, Object?>{},
}) {
  return ScriptingEngine(
    files: <String, String>{'index.ts': code},
    entryFile: 'index.ts',
    hostBindingsBuilder: (_) => hostBindings,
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
  group('R37-A2: Array.prototype.reduce / reduceRight', () {
    test('throws TypeError on empty array without initialValue and on non-callable callback', () async {
      final engine = _createEngine('''
export function run() {
  function catchErr(fn) {
    try {
      fn();
      return { name: 'no-error', message: '' };
    } catch (e) {
      return {
        name: e && e.name ? e.name : String(e),
        message: e && e.message ? e.message : '',
      };
    }
  }

  let calls = 0;
  const singleReduce = [42].reduce((a, b) => {
    calls++;
    return a + b;
  });
  const singleReduceRight = [99].reduceRight((a, b) => {
    calls++;
    return a + b;
  });
  const emptyWithInit = [].reduce((a, b) => a + b, 7);
  const emptyWithUndefInit = [].reduce((a, b) => a + b, undefined);
  const emptyRightWithInit = [].reduceRight((a, b) => a + b, 'init');
  const orderLeft = ['a', 'b', 'c'].reduce((a, b) => a + b);
  const orderRight = ['a', 'b', 'c'].reduceRight((a, b) => a + b);
  const orderRightInit = ['a', 'b', 'c'].reduceRight((a, b) => a + b, '>');

  return {
    emptyReduce: catchErr(() => [].reduce((a, b) => a + b)),
    emptyReduceRight: catchErr(() => [].reduceRight((a, b) => a + b)),
    badCbReduce: catchErr(() => [1, 2].reduce(123)),
    badCbReduceEmpty: catchErr(() => [].reduce(null)),
    missingCbReduce: catchErr(() => [1, 2].reduce()),
    badCbReduceRight: catchErr(() => [1, 2].reduceRight('fn')),
    badCbReduceRightEmpty: catchErr(() => [].reduceRight({})),
    missingCbReduceRight: catchErr(() => [1, 2].reduceRight()),
    calls,
    singleReduce,
    singleReduceRight,
    emptyWithInit,
    emptyWithUndefInit,
    emptyRightWithInit,
    orderLeft,
    orderRight,
    orderRightInit,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      final emptyReduce = res['emptyReduce'] as Map;
      final emptyReduceRight = res['emptyReduceRight'] as Map;
      expect(emptyReduce['name'], 'TypeError');
      expect(emptyReduce['message'], 'Reduce of empty array with no initial value');
      expect(emptyReduceRight['name'], 'TypeError');
      expect(emptyReduceRight['message'], 'Reduce of empty array with no initial value');

      expect((res['badCbReduce'] as Map)['name'], 'TypeError');
      expect((res['badCbReduceEmpty'] as Map)['name'], 'TypeError');
      expect((res['missingCbReduce'] as Map)['name'], 'TypeError');
      expect((res['badCbReduceRight'] as Map)['name'], 'TypeError');
      expect((res['badCbReduceRightEmpty'] as Map)['name'], 'TypeError');
      expect((res['missingCbReduceRight'] as Map)['name'], 'TypeError');

      expect(res['calls'], 0);
      expect(res['singleReduce'], 42);
      expect(res['singleReduceRight'], 99);
      expect(res['emptyWithInit'], 7);
      expect(res['emptyWithUndefInit'], isNull);
      expect(res['emptyRightWithInit'], 'init');
      expect(res['orderLeft'], 'abc');
      expect(res['orderRight'], 'cba');
      expect(res['orderRightInit'], '>cba');
    });
  });

  group('R37-A2: Array iteration methods IsCallable TypeError', () {
    test('throws TypeError for non-callable callbacks across all iteration methods', () async {
      final engine = _createEngine('''
export function run() {
  function catchName(fn) {
    try {
      fn();
      return 'no-error';
    } catch (e) {
      return e && e.name ? e.name : String(e);
    }
  }

  const methods = [
    'map',
    'filter',
    'forEach',
    'find',
    'findIndex',
    'some',
    'every',
    'flatMap',
    'findLast',
    'findLastIndex',
  ];

  const nonEmptyErrors = {};
  const emptyErrors = {};
  const missingErrors = {};

  for (const m of methods) {
    nonEmptyErrors[m] = catchName(() => [1, 2, 3][m](42));
    emptyErrors[m] = catchName(() => [][m]('not-a-fn'));
    missingErrors[m] = catchName(() => [1, 2][m]());
  }

  const visited = [];
  [10, 20].forEach((x, i) => visited.push(x + i));

  return {
    nonEmptyErrors,
    emptyErrors,
    missingErrors,
    mapOk: [1, 2, 3].map((x) => x * 2),
    filterOk: [1, 2, 3, 4].filter((x) => x % 2 === 0),
    forEachOk: visited,
    findOk: [1, 2, 3].find((x) => x > 1),
    findIndexOk: [1, 2, 3].findIndex((x) => x > 1),
    someOk: [1, 2, 3].some((x) => x === 2),
    everyOk: [2, 4, 6].every((x) => x % 2 === 0),
    flatMapOk: [1, 2].flatMap((x) => [x, x * 10]),
    findLastOk: [1, 2, 3, 2].findLast((x) => x > 1),
    findLastIndexOk: [1, 2, 3, 2].findLastIndex((x) => x === 2),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      final nonEmpty = res['nonEmptyErrors'] as Map;
      final empty = res['emptyErrors'] as Map;
      final missing = res['missingErrors'] as Map;
      for (final m in const [
        'map',
        'filter',
        'forEach',
        'find',
        'findIndex',
        'some',
        'every',
        'flatMap',
        'findLast',
        'findLastIndex',
      ]) {
        expect(nonEmpty[m], 'TypeError', reason: '$m on non-empty array');
        expect(empty[m], 'TypeError', reason: '$m on empty array');
        expect(missing[m], 'TypeError', reason: '$m with missing callback');
      }

      expect(res['mapOk'], <Object?>[2, 4, 6]);
      expect(res['filterOk'], <Object?>[2, 4]);
      expect(res['forEachOk'], <Object?>[10, 21]);
      expect(res['findOk'], 2);
      expect(res['findIndexOk'], 1);
      expect(res['someOk'], isTrue);
      expect(res['everyOk'], isTrue);
      expect(res['flatMapOk'], <Object?>[1, 10, 2, 20]);
      expect(res['findLastOk'], 2);
      expect(res['findLastIndexOk'], 3);
    });
  });

  group('R37-A2: Array.prototype.copyWithin', () {
    test('handles positive/negative indices, overlapping ranges, and boundary clamping', () async {
      final engine = _createEngine('''
export function run() {
  const ref = [1, 2, 3, 4, 5];
  const ret = ref.copyWithin(0, 3);

  return {
    sameRef: ret === ref,
    basic: ref,
    withEnd: [1, 2, 3, 4, 5].copyWithin(0, 3, 4),
    negAll: [1, 2, 3, 4, 5].copyWithin(-2, -3, -1),
    negTarget: [1, 2, 3, 4, 5].copyWithin(-2),
    overlapRight: [1, 2, 3, 4, 5].copyWithin(2, 0, 3),
    overlapRightFull: [1, 2, 3, 4, 5].copyWithin(1, 0),
    overlapLeft: [1, 2, 3, 4, 5].copyWithin(0, 2, 5),
    endBeforeStart: [1, 2, 3, 4, 5].copyWithin(0, 3, 2),
    targetOob: [1, 2, 3].copyWithin(10, 0),
    negClamp: [1, 2, 3, 4].copyWithin(-99, -2, 99),
    undefEnd: [1, 2, 3, 4].copyWithin(0, 2, undefined),
    nanArgs: [1, 2, 3].copyWithin(NaN, 1),
    emptyArr: [].copyWithin(0, 0),
    noArg: [1, 2, 3].copyWithin(),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['sameRef'], isTrue);
      expect(res['basic'], <Object?>[4, 5, 3, 4, 5]);
      expect(res['withEnd'], <Object?>[4, 2, 3, 4, 5]);
      expect(res['negAll'], <Object?>[1, 2, 3, 3, 4]);
      expect(res['negTarget'], <Object?>[1, 2, 3, 1, 2]);
      expect(res['overlapRight'], <Object?>[1, 2, 1, 2, 3]);
      expect(res['overlapRightFull'], <Object?>[1, 1, 2, 3, 4]);
      expect(res['overlapLeft'], <Object?>[3, 4, 5, 4, 5]);
      expect(res['endBeforeStart'], <Object?>[1, 2, 3, 4, 5]);
      expect(res['targetOob'], <Object?>[1, 2, 3]);
      expect(res['negClamp'], <Object?>[3, 4, 3, 4]);
      expect(res['undefEnd'], <Object?>[3, 4, 3, 4]);
      expect(res['nanArgs'], <Object?>[2, 3, 3]);
      expect(res['emptyArr'], <Object?>[]);
      expect(res['noArg'], <Object?>[1, 2, 3]);
    });
  });

  group('R37-A2: Array.prototype.join / toString', () {
    test('recursively joins nested arrays with commas, handles null/undefined, _toJsString sep, and cycles', () async {
      final engine = _createEngine('''
export function run() {
  const selfCycle = [1, 2];
  selfCycle.push(selfCycle);

  const mutualA = ['a'];
  const mutualB = ['b', mutualA];
  mutualA.push(mutualB);

  const shared = [2, 3];
  const dag = [shared, shared];

  return {
    nestedJoinDash: [1, [2, 3], [4, [5, 6]]].join('-'),
    nestedToString: [1, [2, 3], [4, [5, 6]]].toString(),
    nullAndUndefJoin: [1, undefined, null, [2, undefined, 3]].join('|'),
    nullAndUndefToString: [1, undefined, null, [2, undefined, 3]].toString(),
    sepOmitted: [1, 2, 3].join(),
    sepUndef: [1, 2, 3].join(undefined),
    sepEmpty: [1, 2, 3].join(''),
    sepFloatInt: [1, 2, 3].join(0.0),
    sepBool: [1, 2].join(false),
    selfCycleJoin: selfCycle.join('-'),
    selfCycleToString: selfCycle.toString(),
    mutualCycleJoin: mutualA.join('|'),
    dagJoin: dag.join('-'),
    emptyJoin: [].join('-'),
    emptyToString: [].toString(),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['nestedJoinDash'], '1-2,3-4,5,6');
      expect(res['nestedToString'], '1,2,3,4,5,6');
      expect(res['nullAndUndefJoin'], '1|||2,,3');
      expect(res['nullAndUndefToString'], '1,,,2,,3');
      expect(res['sepOmitted'], '1,2,3');
      expect(res['sepUndef'], '1,2,3');
      expect(res['sepEmpty'], '123');
      expect(res['sepFloatInt'], '10203');
      expect(res['sepBool'], '1false2');
      expect(res['selfCycleJoin'], '1-2-');
      expect(res['selfCycleToString'], '1,2,');
      expect(res['mutualCycleJoin'], 'a|b,');
      expect(res['dagJoin'], '2,3-2,3');
      expect(res['emptyJoin'], '');
      expect(res['emptyToString'], '');
    });
  });

  group('R37-A2: String.prototype.isWellFormed / toWellFormed', () {
    test('detects lone UTF-16 surrogates and replaces them with U+FFFD while preserving valid pairs', () async {
      final engine = _createEngine('''
export function run() {
  const loneHighStart = String.fromCharCode(0xD800) + 'a';
  const loneHighMid = 'a' + String.fromCharCode(0xDBFF) + 'b';
  const loneHighEnd = 'ab' + String.fromCharCode(0xD800);
  const loneLowStart = String.fromCharCode(0xDC00) + 'a';
  const loneLowEnd = 'a' + String.fromCharCode(0xDFFF);
  const reversedPair = String.fromCharCode(0xDC00, 0xD800);
  const validPair = String.fromCharCode(0xD83D, 0xDE00);
  const highBeforeValid = String.fromCharCode(0xD800, 0xD83D, 0xDE00);
  const validBeforeLow = String.fromCharCode(0xD83D, 0xDE00, 0xDC00);
  const bmpBoundary = String.fromCharCode(0xD7FF, 0xE000);

  return {
    emptyWell: ''.isWellFormed(),
    asciiWell: 'hello'.isWellFormed(),
    cjkWell: '你好世界'.isWellFormed(),
    validPairWell: validPair.isWellFormed(),
    validPairToWell: validPair.toWellFormed() === validPair,
    bmpBoundaryWell: bmpBoundary.isWellFormed(),
    bmpBoundaryToWell: bmpBoundary.toWellFormed() === bmpBoundary,
    loneHighStartWell: loneHighStart.isWellFormed(),
    loneHighStartToWell: loneHighStart.toWellFormed(),
    loneHighMidWell: loneHighMid.isWellFormed(),
    loneHighMidToWell: loneHighMid.toWellFormed(),
    loneHighEndWell: loneHighEnd.isWellFormed(),
    loneHighEndToWell: loneHighEnd.toWellFormed(),
    loneLowStartWell: loneLowStart.isWellFormed(),
    loneLowStartToWell: loneLowStart.toWellFormed(),
    loneLowEndWell: loneLowEnd.isWellFormed(),
    loneLowEndToWell: loneLowEnd.toWellFormed(),
    reversedPairWell: reversedPair.isWellFormed(),
    reversedPairToWell: reversedPair.toWellFormed(),
    highBeforeValidWell: highBeforeValid.isWellFormed(),
    highBeforeValidToWell: highBeforeValid.toWellFormed(),
    validBeforeLowWell: validBeforeLow.isWellFormed(),
    validBeforeLowToWell: validBeforeLow.toWellFormed(),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['emptyWell'], isTrue);
      expect(res['asciiWell'], isTrue);
      expect(res['cjkWell'], isTrue);
      expect(res['validPairWell'], isTrue);
      expect(res['validPairToWell'], isTrue);
      expect(res['bmpBoundaryWell'], isTrue);
      expect(res['bmpBoundaryToWell'], isTrue);

      expect(res['loneHighStartWell'], isFalse);
      expect(res['loneHighStartToWell'], '\uFFFDa');
      expect(res['loneHighMidWell'], isFalse);
      expect(res['loneHighMidToWell'], 'a\uFFFDb');
      expect(res['loneHighEndWell'], isFalse);
      expect(res['loneHighEndToWell'], 'ab\uFFFD');
      expect(res['loneLowStartWell'], isFalse);
      expect(res['loneLowStartToWell'], '\uFFFDa');
      expect(res['loneLowEndWell'], isFalse);
      expect(res['loneLowEndToWell'], 'a\uFFFD');
      expect(res['reversedPairWell'], isFalse);
      expect(res['reversedPairToWell'], '\uFFFD\uFFFD');
      expect(res['highBeforeValidWell'], isFalse);
      expect(res['highBeforeValidToWell'], '\uFFFD\u{1F600}');
      expect(res['validBeforeLowWell'], isFalse);
      expect(res['validBeforeLowToWell'], '\u{1F600}\uFFFD');
    });
  });

  group('R37-A2: String search methods argument coercion', () {
    test('treats omitted/undefined/null searchString as "undefined" and uses _toJsString for others', () async {
      final engine = _createEngine('''
export function run() {
  function catchName(fn) {
    try {
      fn();
      return 'no-error';
    } catch (e) {
      return e && e.name ? e.name : String(e);
    }
  }

  return {
    incOmittedMiss: 'abc'.includes(),
    incOmittedHit: 'xundefinedy'.includes(),
    incUndefHit: 'xundefinedy'.includes(undefined),
    incNullHit: 'xundefinedy'.includes(null),
    incFloatInt: 'a1b'.includes(1.0),
    incBool: 'xtruey'.includes(true),
    incRegexErr: catchName(() => 'abc'.includes(/a/)),

    swOmittedMiss: 'abc'.startsWith(),
    swOmittedHit: 'undefined_x'.startsWith(),
    swUndefPos: 'xundefined'.startsWith(undefined, 1),
    swFloatInt: '1abc'.startsWith(1.0),
    swRegexErr: catchName(() => 'abc'.startsWith(/a/)),

    ewOmittedMiss: 'abc'.endsWith(),
    ewOmittedHit: 'x_undefined'.endsWith(),
    ewUndefEndPos: 'undefined_x'.endsWith(undefined, 9),
    ewFloatInt: 'abc1'.endsWith(1.0),
    ewRegexErr: catchName(() => 'abc'.endsWith(/a/)),

    ioOmittedMiss: 'abc'.indexOf(),
    ioOmittedHit: 'xundefinedy'.indexOf(),
    ioUndefHit: 'xundefinedy'.indexOf(undefined),
    ioFloatInt: 'a1b'.indexOf(1.0),

    lioOmittedMiss: 'abc'.lastIndexOf(),
    lioOmittedHit: 'undefined_undefined'.lastIndexOf(),
    lioUndefPos: 'undefined_undefined'.lastIndexOf(undefined, 5),
    lioFloatInt: 'a1b1c'.lastIndexOf(1.0),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['incOmittedMiss'], isFalse);
      expect(res['incOmittedHit'], isTrue);
      expect(res['incUndefHit'], isTrue);
      expect(res['incNullHit'], isTrue);
      expect(res['incFloatInt'], isTrue);
      expect(res['incBool'], isTrue);
      expect(res['incRegexErr'], 'TypeError');

      expect(res['swOmittedMiss'], isFalse);
      expect(res['swOmittedHit'], isTrue);
      expect(res['swUndefPos'], isTrue);
      expect(res['swFloatInt'], isTrue);
      expect(res['swRegexErr'], 'TypeError');

      expect(res['ewOmittedMiss'], isFalse);
      expect(res['ewOmittedHit'], isTrue);
      expect(res['ewUndefEndPos'], isTrue);
      expect(res['ewFloatInt'], isTrue);
      expect(res['ewRegexErr'], 'TypeError');

      expect(res['ioOmittedMiss'], -1);
      expect(res['ioOmittedHit'], 1);
      expect(res['ioUndefHit'], 1);
      expect(res['ioFloatInt'], 1);

      expect(res['lioOmittedMiss'], -1);
      expect(res['lioOmittedHit'], 10);
      expect(res['lioUndefPos'], 0);
      expect(res['lioFloatInt'], 3);
    });
  });
}
