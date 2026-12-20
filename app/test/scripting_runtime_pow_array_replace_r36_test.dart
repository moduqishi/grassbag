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
  group('R36-A2: ECMA-262 exponentiation (** / **= / Math.pow)', () {
    test('handles NaN, missing args, and zero exponents per §6.1.6.1.3', () async {
      final engine = _createEngine('''
export function run() {
  let a = 1;
  a **= Infinity;
  let b = 2;
  b **= 3;
  return {
    powMissing2: Number.isNaN(Math.pow(2)),
    powMissingAll: Number.isNaN(Math.pow()),
    opUndefExp: Number.isNaN(2 ** undefined),
    oneToNan: Number.isNaN(1 ** NaN),
    powOneToNan: Number.isNaN(Math.pow(1, NaN)),
    zeroToNan: Number.isNaN(0 ** NaN),
    infToNan: Number.isNaN(Infinity ** NaN),
    nanToZero: NaN ** 0,
    nanToNegZero: NaN ** -0,
    powNanToZero: Math.pow(NaN, 0),
    infToZero: Infinity ** 0,
    zeroToZero: 0 ** 0,
    nanToTwo: Number.isNaN(NaN ** 2),
    powNanToNegOne: Number.isNaN(Math.pow(NaN, -1)),
    assignOneInfNan: Number.isNaN(a),
    assignTwoThree: b,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['powMissing2'], isTrue);
      expect(res['powMissingAll'], isTrue);
      expect(res['opUndefExp'], isTrue);
      expect(res['oneToNan'], isTrue);
      expect(res['powOneToNan'], isTrue);
      expect(res['zeroToNan'], isTrue);
      expect(res['infToNan'], isTrue);
      expect(res['nanToZero'], 1);
      expect(res['nanToNegZero'], 1);
      expect(res['powNanToZero'], 1);
      expect(res['infToZero'], 1);
      expect(res['zeroToZero'], 1);
      expect(res['nanToTwo'], isTrue);
      expect(res['powNanToNegOne'], isTrue);
      expect(res['assignOneInfNan'], isTrue);
      expect(res['assignTwoThree'], 8);
    });

    test('handles |base| == 1 with infinite exponent and ±Infinity bases', () async {
      final engine = _createEngine('''
export function run() {
  return {
    oneInf: Number.isNaN(1 ** Infinity),
    oneNegInf: Number.isNaN(1 ** -Infinity),
    negOneInf: Number.isNaN((-1) ** Infinity),
    negOneNegInf: Number.isNaN((-1) ** -Infinity),
    powOneInf: Number.isNaN(Math.pow(1, Infinity)),
    powNegOneNegInf: Number.isNaN(Math.pow(-1, -Infinity)),
    twoInf: 2 ** Infinity,
    negTwoInf: (-2) ** Infinity,
    twoNegInf: 2 ** -Infinity,
    halfInf: 0.5 ** Infinity,
    halfNegInf: 0.5 ** -Infinity,
    negHalfNegInf: (-0.5) ** -Infinity,
    infPos: Infinity ** 2,
    infNeg: Infinity ** -2,
    negInfOddPos: (-Infinity) ** 3,
    negInfEvenPos: (-Infinity) ** 2,
    negInfFracPos: (-Infinity) ** 0.5,
    negInfOddNegIsNegZero: Object.is((-Infinity) ** -3, -0),
    negInfEvenNegIsPosZero: Object.is((-Infinity) ** -2, 0),
    negInfFracNegIsPosZero: Object.is((-Infinity) ** -0.5, 0),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['oneInf'], isTrue);
      expect(res['oneNegInf'], isTrue);
      expect(res['negOneInf'], isTrue);
      expect(res['negOneNegInf'], isTrue);
      expect(res['powOneInf'], isTrue);
      expect(res['powNegOneNegInf'], isTrue);
      expect(res['twoInf'], double.infinity);
      expect(res['negTwoInf'], double.infinity);
      expect(res['twoNegInf'], 0);
      expect(res['halfInf'], 0);
      expect(res['halfNegInf'], double.infinity);
      expect(res['negHalfNegInf'], double.infinity);
      expect(res['infPos'], double.infinity);
      expect(res['infNeg'], 0);
      expect(res['negInfOddPos'], double.negativeInfinity);
      expect(res['negInfEvenPos'], double.infinity);
      expect(res['negInfFracPos'], double.infinity);
      expect(res['negInfOddNegIsNegZero'], isTrue);
      expect(res['negInfEvenNegIsPosZero'], isTrue);
      expect(res['negInfFracNegIsPosZero'], isTrue);
    });

    test('handles +0 / -0 bases with odd, even, fractional, and negative exponents', () async {
      final engine = _createEngine('''
export function run() {
  return {
    posZeroOddPos: Object.is(0 ** 3, 0),
    posZeroNeg: 0 ** -3,
    negZeroOddPos: Object.is((-0) ** 3, -0),
    negZeroEvenPos: Object.is((-0) ** 2, 0),
    negZeroFracPos: Object.is((-0) ** 0.5, 0),
    negZeroOddNeg: (-0) ** -3,
    negZeroEvenNeg: (-0) ** -2,
    negZeroFracNeg: (-0) ** -0.5,
    powNegZeroOddPos: Object.is(Math.pow(-0, 1), -0),
    powNegZeroOddNeg: Math.pow(-0, -1),
    negBaseFracExp: Number.isNaN((-2) ** 0.5),
    negBaseOdd: (-2) ** 3,
    negBaseEven: (-2) ** 2,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['posZeroOddPos'], isTrue);
      expect(res['posZeroNeg'], double.infinity);
      expect(res['negZeroOddPos'], isTrue);
      expect(res['negZeroEvenPos'], isTrue);
      expect(res['negZeroFracPos'], isTrue);
      expect(res['negZeroOddNeg'], double.negativeInfinity);
      expect(res['negZeroEvenNeg'], double.infinity);
      expect(res['negZeroFracNeg'], double.infinity);
      expect(res['powNegZeroOddPos'], isTrue);
      expect(res['powNegZeroOddNeg'], double.negativeInfinity);
      expect(res['negBaseFracExp'], isTrue);
      expect(res['negBaseOdd'], -8);
      expect(res['negBaseEven'], 4);
    });
  });

  group('R36-A2: Array.prototype.splice / toSpliced', () {
    test('no-arg splice() returns [] without mutating and toSpliced() returns shallow copy', () async {
      final engine = _createEngine('''
export function run() {
  const a = [1, 2, 3];
  const removedNoArg = a.splice();

  const b = [1, 2, 3];
  const copyNoArg = b.toSpliced();

  const c = [1, 2, 3];
  const removedOneArg = c.splice(1);

  const d = [1, 2, 3];
  const copyOneArg = d.toSpliced(1);

  const e = [1, 2, 3];
  const copyInserted = e.toSpliced(1, 1, 'x', 'y');

  return {
    removedNoArg,
    aAfterNoArg: a,
    copyNoArg,
    copyIsNewRef: copyNoArg !== b,
    bUntouched: b,
    removedOneArg,
    cAfterOneArg: c,
    copyOneArg,
    dUntouched: d,
    copyInserted,
    eUntouched: e,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['removedNoArg'], <Object?>[]);
      expect(res['aAfterNoArg'], <Object?>[1, 2, 3]);
      expect(res['copyNoArg'], <Object?>[1, 2, 3]);
      expect(res['copyIsNewRef'], isTrue);
      expect(res['bUntouched'], <Object?>[1, 2, 3]);
      expect(res['removedOneArg'], <Object?>[2, 3]);
      expect(res['cAfterOneArg'], <Object?>[1]);
      expect(res['copyOneArg'], <Object?>[1]);
      expect(res['dUntouched'], <Object?>[1, 2, 3]);
      expect(res['copyInserted'], <Object?>[1, 'x', 'y', 3]);
      expect(res['eUntouched'], <Object?>[1, 2, 3]);
    });
  });

  group('R36-A2: Array.prototype.sort / toSorted', () {
    test('sorts undefined/null to the end and skips comparefn for them', () async {
      final engine = _createEngine('''
export function run() {
  const seen = [];
  const a = [undefined, 10, undefined, 2, 30];
  const sorted = a.sort((x, y) => {
    seen.push([x, y]);
    return x - y;
  });

  const seen2 = [];
  const orig = [undefined, 5, 1, undefined, 3];
  const toSortedRes = orig.toSorted((x, y) => {
    seen2.push([x, y]);
    return x - y;
  });

  const lex = [undefined, 'b', 'a', undefined].sort();
  const lexToSorted = [undefined, 'b', 'a'].toSorted(undefined);

  return {
    sameRef: sorted === a,
    sorted,
    sawNullInSort: seen.some((pair) => pair[0] === undefined || pair[1] === undefined),
    toSortedRes,
    origUntouched: orig,
    sawNullInToSorted: seen2.some((pair) => pair[0] === undefined || pair[1] === undefined),
    lex,
    lexToSorted,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['sameRef'], isTrue);
      expect(res['sorted'], <Object?>[2, 10, 30, null, null]);
      expect(res['sawNullInSort'], isFalse);
      expect(res['toSortedRes'], <Object?>[1, 3, 5, null, null]);
      expect(res['origUntouched'], <Object?>[null, 5, 1, null, 3]);
      expect(res['sawNullInToSorted'], isFalse);
      expect(res['lex'], <Object?>['a', 'b', null, null]);
      expect(res['lexToSorted'], <Object?>['a', 'b', null]);
    });

    test('throws TypeError when comparefn is neither callable nor undefined', () async {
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
    sortNum: catchName(() => [3, 1, 2].sort(123)),
    sortStr: catchName(() => [3, 1, 2].sort('asc')),
    sortObj: catchName(() => [].sort({})),
    toSortedNum: catchName(() => [3, 1, 2].toSorted(42)),
    toSortedBool: catchName(() => [].toSorted(true)),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['sortNum'], 'TypeError');
      expect(res['sortStr'], 'TypeError');
      expect(res['sortObj'], 'TypeError');
      expect(res['toSortedNum'], 'TypeError');
      expect(res['toSortedBool'], 'TypeError');
    });
  });

  group('R36-A2: Array.prototype.with', () {
    test('replaces valid indices immutably and throws RangeError out of bounds', () async {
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
  const orig = [10, 20, 30];
  return {
    pos: orig.with(1, 99),
    neg: orig.with(-1, 88),
    negFirst: orig.with(-3, 77),
    frac: orig.with(1.9, 66),
    nanIdx: orig.with(NaN, 55),
    missingVal: orig.with(1),
    origUntouched: orig,
    oobPos: catchName(() => orig.with(3, 1)),
    oobNeg: catchName(() => orig.with(-4, 1)),
    oobInf: catchName(() => orig.with(Infinity, 1)),
    oobNegInf: catchName(() => orig.with(-Infinity, 1)),
    emptyArr: catchName(() => [].with(0, 1)),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['pos'], <Object?>[10, 99, 30]);
      expect(res['neg'], <Object?>[10, 20, 88]);
      expect(res['negFirst'], <Object?>[77, 20, 30]);
      expect(res['frac'], <Object?>[10, 66, 30]);
      expect(res['nanIdx'], <Object?>[55, 20, 30]);
      expect(res['missingVal'], <Object?>[10, null, 30]);
      expect(res['origUntouched'], <Object?>[10, 20, 30]);
      expect(res['oobPos'], 'RangeError');
      expect(res['oobNeg'], 'RangeError');
      expect(res['oobInf'], 'RangeError');
      expect(res['oobNegInf'], 'RangeError');
      expect(res['emptyArr'], 'RangeError');
    });
  });

  group('R36-A2: String.prototype.replace / replaceAll', () {
    test('handles 0-arg, 1-arg undefined replacement, and _toJsString(target)', () async {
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
    replaceNoArg: 'abc'.replace(),
    replaceAllNoArg: 'abc'.replaceAll(),
    replaceOneArg: 'abc'.replace('b'),
    replaceAllOneArg: 'aba'.replaceAll('a'),
    replaceExplicitUndef: 'abc'.replace('b', undefined),
    replaceAllExplicitUndef: 'aba'.replaceAll('a', undefined),
    replaceRegexOneArg: 'a1b2'.replace(/\\d/g),
    replaceAllRegexOneArg: 'a1b2'.replaceAll(/\\d/g),
    replaceFnUndef: 'abc'.replace('b', () => undefined),
    replaceAllFnUndef: 'aba'.replaceAll('a', () => undefined),
    replaceNumTarget: 'a1b1'.replace(1.0, 'X'),
    replaceAllNumTarget: 'a1b1'.replaceAll(1.0, 'X'),
    replaceBoolTarget: 'xtruey'.replace(true, 'T'),
    replacePattern: 'abc'.replace('b', '[\$&]'),
    replaceAllNonGlobalErr: catchName(() => 'a1b2'.replaceAll(/\\d/)),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['replaceNoArg'], 'abc');
      expect(res['replaceAllNoArg'], 'abc');
      expect(res['replaceOneArg'], 'aundefinedc');
      expect(res['replaceAllOneArg'], 'undefinedbundefined');
      expect(res['replaceExplicitUndef'], 'aundefinedc');
      expect(res['replaceAllExplicitUndef'], 'undefinedbundefined');
      expect(res['replaceRegexOneArg'], 'aundefinedbundefined');
      expect(res['replaceAllRegexOneArg'], 'aundefinedbundefined');
      expect(res['replaceFnUndef'], 'aundefinedc');
      expect(res['replaceAllFnUndef'], 'undefinedbundefined');
      expect(res['replaceNumTarget'], 'aXb1');
      expect(res['replaceAllNumTarget'], 'aXbX');
      expect(res['replaceBoolTarget'], 'xTy');
      expect(res['replacePattern'], 'a[b]c');
      expect(res['replaceAllNonGlobalErr'], 'TypeError');
    });
  });
}
