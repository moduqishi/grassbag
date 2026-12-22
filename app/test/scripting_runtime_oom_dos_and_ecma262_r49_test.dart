import 'dart:math' as math;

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
  group('R49-A3 (1): String.prototype.repeat exact length and OOM DoS cap', () {
    test('does not silently truncate valid counts above 1000 and rejects exponential repeat with RangeError', () async {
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

  const len2000 = 'a'.repeat(2000).length;
  const nanRes = 'ab'.repeat(NaN);
  const negFracRes = 'ab'.repeat(-0.5);
  const emptyZero = ''.repeat(0);
  const emptyHuge = ''.repeat(10000000);

  const negErr = catchName(() => 'a'.repeat(-1));
  const posInfErr = catchName(() => 'a'.repeat(Infinity));
  const negInfErr = catchName(() => 'a'.repeat(-Infinity));
  const emptyNegErr = catchName(() => ''.repeat(-1));
  const emptyInfErr = catchName(() => ''.repeat(Infinity));

  const chainedErr = catchName(() => {
    let s = 'a';
    for (let i = 0; i < 3; i++) {
      s = s.repeat(1000);
    }
    return s;
  });

  const twoStepErr = catchName(() => 'aa'.repeat(1000).repeat(1000));

  return {
    len2000,
    nanRes,
    negFracRes,
    emptyZero,
    emptyHuge,
    negErr,
    posInfErr,
    negInfErr,
    emptyNegErr,
    emptyInfErr,
    chainedErr,
    twoStepErr,
  };
}
''');
      addTearDown(engine.dispose);

      final sw = Stopwatch()..start();
      final res = await _runExport(engine, 'run') as Map;
      sw.stop();

      expect(res['len2000'], 2000);
      expect(res['nanRes'], '');
      expect(res['negFracRes'], '');
      expect(res['emptyZero'], '');
      expect(res['emptyHuge'], '');
      expect(res['negErr'], 'RangeError');
      expect(res['posInfErr'], 'RangeError');
      expect(res['negInfErr'], 'RangeError');
      expect(res['emptyNegErr'], 'RangeError');
      expect(res['emptyInfErr'], 'RangeError');
      expect(res['chainedErr'], 'RangeError');
      expect(res['twoStepErr'], 'RangeError');
      expect(sw.elapsedMilliseconds, lessThan(5000));
    });

    test('repeated large repeat() calls inside a loop still exhaust _maxSteps', () async {
      final engine = _createBareEngine('''
export function run() {
  let lastLen = 0;
  for (let i = 0; i < 200; i++) {
    lastLen = 'a'.repeat(500000).length;
  }
  return lastLen;
}
''');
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
      );
      sw.stop();
      expect(sw.elapsedMilliseconds, lessThan(5000));
    });
  });

  group('R49-A3 (2): Shared-reference DAG traversal DoS guard', () {
    test('depth-30 DAG terminates fast across join, String, toString, template, JSON.stringify, and console.log', () async {
      final engine = _createBareEngine(r'''
function makeArrayDag() {
  let a = [1];
  for (let i = 0; i < 30; i++) {
    a = [a, a];
  }
  return a;
}

function makeObjectDag() {
  let o = { v: 1 };
  for (let i = 0; i < 30; i++) {
    o = { l: o, r: o };
  }
  return o;
}

function catchName(fn) {
  try {
    fn();
    return null;
  } catch (e) {
    return e.name;
  }
}

export function runSmall() {
  // Normal small shared reference must still succeed (not circular)
  const leaf = [1, 2];
  const smallDag = [leaf, leaf];
  return {
    smallJoin: smallDag.join('|'),
    smallJson: JSON.stringify(smallDag),
  };
}

export function runJoin() { return catchName(() => makeArrayDag().join()); }
export function runString() { return catchName(() => String(makeArrayDag())); }
export function runToString() { return catchName(() => makeArrayDag().toString()); }
export function runTemplate() {
  const a = makeArrayDag();
  return catchName(() => `${a}`);
}
export function runAdd() {
  const a = makeArrayDag();
  return catchName(() => a + '');
}
export function runJsonDefault() { return catchName(() => JSON.stringify(makeArrayDag())); }
export function runJsonIndent() { return catchName(() => JSON.stringify(makeArrayDag(), null, 10)); }
export function runJsonReplacer() { return catchName(() => JSON.stringify(makeArrayDag(), (_k, v) => v)); }
export function runJsonObj() { return catchName(() => JSON.stringify(makeObjectDag())); }
export function runJsonObjWhitelist() { return catchName(() => JSON.stringify(makeObjectDag(), ['l', 'r', 'v'])); }
export function runConsoleLog() {
  // console.log(a) must finish safely and quickly without hanging or throwing
  console.log(makeArrayDag());
  return 'ok';
}
''');
      addTearDown(engine.dispose);

      final sw = Stopwatch()..start();
      final small = await _runExport(engine, 'runSmall') as Map;
      expect(small['smallJoin'], '1,2|1,2');
      expect(small['smallJson'], '[[1,2],[1,2]]');

      expect(await _runExport(engine, 'runJoin'), 'RangeError');
      expect(await _runExport(engine, 'runString'), 'RangeError');
      expect(await _runExport(engine, 'runToString'), 'RangeError');
      expect(await _runExport(engine, 'runTemplate'), 'RangeError');
      expect(await _runExport(engine, 'runAdd'), 'RangeError');
      expect(await _runExport(engine, 'runJsonDefault'), 'RangeError');
      expect(await _runExport(engine, 'runJsonIndent'), 'RangeError');
      expect(await _runExport(engine, 'runJsonReplacer'), 'RangeError');
      expect(await _runExport(engine, 'runJsonObj'), 'RangeError');
      expect(await _runExport(engine, 'runJsonObjWhitelist'), 'RangeError');
      expect(await _runExport(engine, 'runConsoleLog'), 'ok');
      sw.stop();

      expect(engine.consoleEntries, isNotEmpty);
      expect(engine.consoleEntries.last.message, '[Array(2)]');
      expect(sw.elapsedMilliseconds, lessThan(5000));
    });

    test('repeated DAG join/stringify/console.log attempts inside try/catch still exhaust _maxSteps', () async {
      for (final body in <String>[
        '''
        let a = [1];
        for (let i = 0; i < 30; i++) a = [a, a];
        for (let i = 0; i < 20; i++) {
          try { a.join(); } catch (_) {}
        }
        ''',
        '''
        let a = [1];
        for (let i = 0; i < 30; i++) a = [a, a];
        for (let i = 0; i < 20; i++) {
          try { JSON.stringify(a); } catch (_) {}
        }
        ''',
        '''
        let a = [1];
        for (let i = 0; i < 30; i++) a = [a, a];
        for (let i = 0; i < 20; i++) {
          console.log(a);
        }
        ''',
      ]) {
        final engine = _createBareEngine('export function run() { $body return "escaped"; }');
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
        );
        sw.stop();
        expect(sw.elapsedMilliseconds, lessThan(5000));
      }
    });
  });

  group('R49-A3 (3): Array.concat, Buffer.concat, and String.replace/replaceAll/concat length caps', () {
    test('Array.prototype.concat self-doubling throws RangeError before OOM', () async {
      final engine = _createBareEngine('''
export function run() {
  const normal = [1, 2].concat([3], 4);
  let errName = null;
  let lastLen = 0;
  try {
    let a = [1];
    for (let i = 0; i < 30; i++) {
      a = a.concat(a);
      lastLen = a.length;
    }
  } catch (e) {
    errName = e.name;
  }
  return { normal, errName, lastLen };
}
''');
      addTearDown(engine.dispose);

      final sw = Stopwatch()..start();
      final res = await _runExport(engine, 'run') as Map;
      sw.stop();

      expect(res['normal'], <Object?>[1, 2, 3, 4]);
      expect(res['errName'], 'RangeError');
      expect(res['lastLen'], lessThanOrEqualTo(100000));
      expect(sw.elapsedMilliseconds, lessThan(5000));
    });

    test('Buffer.concat enforces maximum buffer length with RangeError', () async {
      final engine = _createBareEngine('''
import { Buffer } from 'buffer';

export function run() {
  function catchName(fn) {
    try {
      fn();
      return null;
    } catch (e) {
      return e.name;
    }
  }

  const ok = Buffer.concat([Buffer.from('Hi '), Buffer.from('R49')]).length;
  const bigChunk = Buffer.alloc(600000);
  const overflowErr = catchName(() => Buffer.concat([bigChunk, bigChunk]));
  const totalLenErr = catchName(() => Buffer.concat([Buffer.from('a')], 2000000));
  const negTotalErr = catchName(() => Buffer.concat([Buffer.from('a')], -1));

  return { ok, overflowErr, totalLenErr, negTotalErr };
}
''');
      addTearDown(engine.dispose);

      final sw = Stopwatch()..start();
      final res = await _runExport(engine, 'run') as Map;
      sw.stop();

      expect(res['ok'], 6);
      expect(res['overflowErr'], 'RangeError');
      expect(res['totalLenErr'], 'RangeError');
      expect(res['negTotalErr'], 'RangeError');
      expect(sw.elapsedMilliseconds, lessThan(5000));
    });

    test('String.prototype.replaceAll, replace, concat, and + enforce maximum string length with RangeError', () async {
      final engine = _createBareEngine(r'''
export function run() {
  function catchName(fn) {
    try {
      fn();
      return null;
    } catch (e) {
      return e.name;
    }
  }

  const okReplaceAll = 'a-b-a'.replaceAll('a', 'XX');
  const okReplace = 'a-b-a'.replace(/a/g, 'YY');
  const okConcat = 'hi'.concat(' ', 'r49');

  const base = 'a'.repeat(20000);
  const pad100 = 'b'.repeat(100);

  const replaceAllStrErr = catchName(() => base.replaceAll('a', pad100));
  const replaceAllRegexErr = catchName(() => base.replaceAll(/a/g, pad100));
  const replaceAllEmptyErr = catchName(() => base.replaceAll('', pad100));
  const replaceAllFnErr = catchName(() => base.replaceAll('a', () => pad100));
  const replaceGlobalErr = catchName(() => base.replace(/a/g, pad100));
  const replacePatternErr = catchName(() => 'a'.repeat(2000).replace(/a/g, "$'$'"));
  const replaceSinglePatternErr = catchName(() =>
    'a'.repeat(500000).replace('a', "$'$'$'")
  );
  const strConcatErr = catchName(() => {
    let s = 'x';
    for (let i = 0; i < 30; i++) {
      s = s.concat(s);
    }
    return s;
  });
  const plusConcatErr = catchName(() => {
    let s = 'x';
    for (let i = 0; i < 30; i++) {
      s = s + s;
    }
    return s;
  });

  return {
    okReplaceAll,
    okReplace,
    okConcat,
    replaceAllStrErr,
    replaceAllRegexErr,
    replaceAllEmptyErr,
    replaceAllFnErr,
    replaceGlobalErr,
    replacePatternErr,
    replaceSinglePatternErr,
    strConcatErr,
    plusConcatErr,
  };
}
''');
      addTearDown(engine.dispose);

      final sw = Stopwatch()..start();
      final res = await _runExport(engine, 'run') as Map;
      sw.stop();

      expect(res['okReplaceAll'], 'XX-b-XX');
      expect(res['okReplace'], 'YY-b-YY');
      expect(res['okConcat'], 'hi r49');
      expect(res['replaceAllStrErr'], 'RangeError');
      expect(res['replaceAllRegexErr'], 'RangeError');
      expect(res['replaceAllEmptyErr'], 'RangeError');
      expect(res['replaceAllFnErr'], 'RangeError');
      expect(res['replaceGlobalErr'], 'RangeError');
      expect(res['replacePatternErr'], 'RangeError');
      expect(res['replaceSinglePatternErr'], 'RangeError');
      expect(res['strConcatErr'], 'RangeError');
      expect(res['plusConcatErr'], 'RangeError');
      expect(sw.elapsedMilliseconds, lessThan(5000));
    });
  });

  group('R49-A3 (4): ECMA-262 Math.acosh, expm1, log1p, atanh precision, overflow, and -0.0 sign', () {
    test('Math.acosh avoids x*x overflow and handles domain/special values', () async {
      final engine = _createBareEngine('''
export function run() {
  const huge = Math.acosh(1e200);
  const one = Math.acosh(1);
  const nearOne = Math.acosh(1 + 1e-12);
  const two = Math.acosh(2);
  const inf = Math.acosh(Infinity);
  return {
    huge,
    hugeIsFinite: Number.isFinite(huge),
    oneIsPosZero: Object.is(one, 0),
    nearOne,
    two,
    infIsInf: inf === Infinity,
    halfIsNaN: Number.isNaN(Math.acosh(0.5)),
    zeroIsNaN: Number.isNaN(Math.acosh(0)),
    negOneIsNaN: Number.isNaN(Math.acosh(-1)),
    negInfIsNaN: Number.isNaN(Math.acosh(-Infinity)),
    nanIsNaN: Number.isNaN(Math.acosh(NaN)),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      final expectedHuge = math.log(1e200) + math.ln2;
      expect(res['hugeIsFinite'], isTrue);
      expect(res['huge'], closeTo(expectedHuge, 1e-12));
      expect(res['oneIsPosZero'], isTrue);
      const nearOneDelta = (1.0 + 1e-12) - 1.0;
      expect(res['nearOne'], closeTo(math.sqrt(2.0 * nearOneDelta), 1e-12));
      expect(res['two'], closeTo(math.log(2 + math.sqrt(3)), 1e-12));
      expect(res['infIsInf'], isTrue);
      expect(res['halfIsNaN'], isTrue);
      expect(res['zeroIsNaN'], isTrue);
      expect(res['negOneIsNaN'], isTrue);
      expect(res['negInfIsNaN'], isTrue);
      expect(res['nanIsNaN'], isTrue);
    });

    test('Math.expm1 preserves -0.0 and tiny-x precision without catastrophic cancellation', () async {
      final engine = _createBareEngine('''
export function run() {
  return {
    tinyPos: Math.expm1(1e-17),
    tinyNeg: Math.expm1(-1e-17),
    smallPos: Math.expm1(1e-6),
    smallNeg: Math.expm1(-1e-6),
    midPos: Math.expm1(0.1),
    one: Math.expm1(1),
    negZeroPreserved: Object.is(Math.expm1(-0), -0),
    posZeroPreserved: Object.is(Math.expm1(0), 0),
    negInf: Math.expm1(-Infinity),
    posInfIsInf: Math.expm1(Infinity) === Infinity,
    nanIsNaN: Number.isNaN(Math.expm1(NaN)),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['tinyPos'], closeTo(1e-17, 1e-32));
      expect(res['tinyPos'], isNot(0.0));
      expect(res['tinyNeg'], closeTo(-1e-17, 1e-32));
      expect(res['smallPos'], closeTo(1e-6 + 5e-13, 1e-18));
      expect(res['smallNeg'], closeTo(-1e-6 + 5e-13, 1e-18));
      expect(res['midPos'], closeTo(math.exp(0.1) - 1.0, 1e-15));
      expect(res['one'], closeTo(math.e - 1.0, 1e-15));
      expect(res['negZeroPreserved'], isTrue);
      expect(res['posZeroPreserved'], isTrue);
      expect(res['negInf'], -1.0);
      expect(res['posInfIsInf'], isTrue);
      expect(res['nanIsNaN'], isTrue);
    });

    test('Math.log1p preserves -0.0, domain boundaries, and tiny-x precision', () async {
      final engine = _createBareEngine('''
export function run() {
  return {
    tinyPos: Math.log1p(1e-17),
    tinyNeg: Math.log1p(-1e-17),
    smallPos: Math.log1p(1e-6),
    smallNeg: Math.log1p(-1e-6),
    midPos: Math.log1p(0.1),
    one: Math.log1p(1),
    negZeroPreserved: Object.is(Math.log1p(-0), -0),
    posZeroPreserved: Object.is(Math.log1p(0), 0),
    negOneIsNegInf: Math.log1p(-1) === -Infinity,
    posInfIsInf: Math.log1p(Infinity) === Infinity,
    belowNegOneIsNaN: Number.isNaN(Math.log1p(-1.0001)),
    negInfIsNaN: Number.isNaN(Math.log1p(-Infinity)),
    nanIsNaN: Number.isNaN(Math.log1p(NaN)),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['tinyPos'], closeTo(1e-17, 1e-32));
      expect(res['tinyPos'], isNot(0.0));
      expect(res['tinyNeg'], closeTo(-1e-17, 1e-32));
      expect(res['smallPos'], closeTo(1e-6 - 5e-13, 1e-18));
      expect(res['smallNeg'], closeTo(-1e-6 - 5e-13, 1e-18));
      expect(res['midPos'], closeTo(math.log(1.1), 1e-15));
      expect(res['one'], closeTo(math.ln2, 1e-15));
      expect(res['negZeroPreserved'], isTrue);
      expect(res['posZeroPreserved'], isTrue);
      expect(res['negOneIsNegInf'], isTrue);
      expect(res['posInfIsInf'], isTrue);
      expect(res['belowNegOneIsNaN'], isTrue);
      expect(res['negInfIsNaN'], isTrue);
      expect(res['nanIsNaN'], isTrue);
    });

    test('Math.atanh preserves -0.0, poles, domain NaN, and small-x accuracy', () async {
      final engine = _createBareEngine('''
export function run() {
  const half = Math.atanh(0.5);
  const negHalf = Math.atanh(-0.5);
  return {
    negZeroPreserved: Object.is(Math.atanh(-0), -0),
    posZeroPreserved: Object.is(Math.atanh(0), 0),
    oneIsInf: Math.atanh(1) === Infinity,
    negOneIsNegInf: Math.atanh(-1) === -Infinity,
    twoIsNaN: Number.isNaN(Math.atanh(2)),
    negTwoIsNaN: Number.isNaN(Math.atanh(-2)),
    infIsNaN: Number.isNaN(Math.atanh(Infinity)),
    negInfIsNaN: Number.isNaN(Math.atanh(-Infinity)),
    nanIsNaN: Number.isNaN(Math.atanh(NaN)),
    tinyPos: Math.atanh(1e-17),
    tinyNeg: Math.atanh(-1e-17),
    half,
    negHalf,
    halfSymmetric: negHalf === -half,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['negZeroPreserved'], isTrue);
      expect(res['posZeroPreserved'], isTrue);
      expect(res['oneIsInf'], isTrue);
      expect(res['negOneIsNegInf'], isTrue);
      expect(res['twoIsNaN'], isTrue);
      expect(res['negTwoIsNaN'], isTrue);
      expect(res['infIsNaN'], isTrue);
      expect(res['negInfIsNaN'], isTrue);
      expect(res['nanIsNaN'], isTrue);
      expect(res['tinyPos'], closeTo(1e-17, 1e-32));
      expect(res['tinyPos'], isNot(0.0));
      expect(res['tinyNeg'], closeTo(-1e-17, 1e-32));
      expect(res['half'], closeTo(0.5 * math.log(3.0), 1e-15));
      expect(res['negHalf'], closeTo(-0.5 * math.log(3.0), 1e-15));
      expect(res['halfSymmetric'], isTrue);
    });
  });
}
