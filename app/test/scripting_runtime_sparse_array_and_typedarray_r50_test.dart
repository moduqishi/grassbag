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

void main() {
  group('R50-A1 (1): Sparse array index & length assignment DoS guard', () {
    test('rejects out-of-range sparse index and length assignments with RangeError while preserving valid paths', () async {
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

  // Normal sparse & dense writes
  const normal = [];
  normal[0] = 'a';
  normal[3] = 'd';
  normal['5'] = 'f';
  normal[-1] = 'ignored';
  normal[1.5] = 'ignored';
  normal[NaN] = 'ignored';

  // Exact upper boundary (99999 => length 100000) succeeds
  const maxOk = [];
  maxOk[99999] = 42;

  // Over-limit sparse index writes fail with RangeError without mutating array
  const guarded = [1, 2];
  const errAtCap = catchName(() => { guarded[100000] = 1; });
  const errHuge = catchName(() => { guarded[1000000000] = 1; });
  const errDoubleIdx = catchName(() => { guarded[3000000000] = 1; });
  const errStrIdx = catchName(() => { guarded['200000'] = 1; });
  const guardedLenAfter = guarded.length;

  // arr.length = N normal shrink & grow
  const lenArr = [10, 20, 30, 40];
  lenArr.length = 2;
  const afterShrink = [...lenArr];
  lenArr.length = 4;
  const afterGrowLen = lenArr.length;
  const afterGrowLast = lenArr[3];
  lenArr.length = 0;
  const afterZeroLen = lenArr.length;

  // arr.length = invalid or > _maxArrayLength throws RangeError
  const lenGuarded = [1];
  const errLenNeg = catchName(() => { lenGuarded.length = -1; });
  const errLenFrac = catchName(() => { lenGuarded.length = 1.5; });
  const errLenNaN = catchName(() => { lenGuarded.length = NaN; });
  const errLenInf = catchName(() => { lenGuarded.length = Infinity; });
  const errLenCap = catchName(() => { lenGuarded.length = 100001; });
  const errLenHuge = catchName(() => { lenGuarded.length = 1e9; });

  return {
    normalLen: normal.length,
    normalVals: [normal[0], normal[1], normal[3], normal[5]],
    maxOkLen: maxOk.length,
    maxOkLast: maxOk[99999],
    errAtCap,
    errHuge,
    errDoubleIdx,
    errStrIdx,
    guardedLenAfter,
    afterShrink,
    afterGrowLen,
    afterGrowLast,
    afterZeroLen,
    errLenNeg,
    errLenFrac,
    errLenNaN,
    errLenInf,
    errLenCap,
    errLenHuge,
    lenGuardedAfter: lenGuarded.length,
  };
}
''');
      addTearDown(engine.dispose);

      final sw = Stopwatch()..start();
      final res = await _runExport(engine, 'run') as Map;
      sw.stop();

      expect(res['normalLen'], 6);
      expect(res['normalVals'], <Object?>['a', null, 'd', 'f']);
      expect(res['maxOkLen'], 100000);
      expect(res['maxOkLast'], 42);
      expect(res['errAtCap'], 'RangeError');
      expect(res['errHuge'], 'RangeError');
      expect(res['errDoubleIdx'], 'RangeError');
      expect(res['errStrIdx'], 'RangeError');
      expect(res['guardedLenAfter'], 2);
      expect(res['afterShrink'], <Object?>[10, 20]);
      expect(res['afterGrowLen'], 4);
      expect(res['afterGrowLast'], isNull);
      expect(res['afterZeroLen'], 0);
      expect(res['errLenNeg'], 'RangeError');
      expect(res['errLenFrac'], 'RangeError');
      expect(res['errLenNaN'], 'RangeError');
      expect(res['errLenInf'], 'RangeError');
      expect(res['errLenCap'], 'RangeError');
      expect(res['errLenHuge'], 'RangeError');
      expect(res['lenGuardedAfter'], 1);
      expect(sw.elapsedMilliseconds, lessThan(5000));
    });

    test('repeated large sparse array writes and length expansions exhaust _maxSteps', () async {
      for (final body in <String>[
        '''
        for (let i = 0; i < 20; i++) {
          const a = [];
          a[50000] = 1;
        }
        ''',
        '''
        for (let i = 0; i < 20; i++) {
          const a = [];
          a.length = 50000;
        }
        ''',
      ]) {
        final engine = _createBareEngine(
          'export function run() { $body return "escaped"; }',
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
        );
        sw.stop();
        expect(sw.elapsedMilliseconds, lessThan(5000));
      }
    });
  });

  group('R50-A1 (2): Uint8Array.prototype.join / toString OOM & step guard', () {
    test('bounds join and toString output to _maxStringLength with RangeError', () async {
      final engine = _createBareEngine(
        '''
export function run() {
  function catchName(fn) {
    try {
      fn();
      return null;
    } catch (e) {
      return e.name;
    }
  }

  const small = new Uint8Array([1, 2, 255]);
  const empty = new Uint8Array(0);
  const clamped = new Uint8ClampedArray([0, 300, -5]);

  const okJoinDefault = small.join();
  const okJoinDash = small.join('-');
  const okJoinEmpty = small.join('');
  const okToString = small.toString();
  const okStringCoerce = String(small);
  const okEmptyJoin = empty.join('-');
  const okClampedJoin = clamped.join(':');

  // Direct fast-path overflow (> _maxStringLength even with 1-char digits)
  const big = new Uint8Array(600000);
  const errBigJoin = catchName(() => big.join());
  const errBigToString = catchName(() => big.toString());
  const errBigString = catchName(() => String(big));
  const errClampedBig = catchName(() => new Uint8ClampedArray(600000).join());
  const errClonedBig = catchName(() => structuredClone(big).join());

  // Separator amplification overflow
  const med = new Uint8Array(10000);
  const errSepAmp = catchName(() => med.join('x'.repeat(200)));

  // Incremental loop overflow (400000 * 3 chars = 1,200,000 > 1,048,576)
  const tripleDigits = new Uint8Array(400000).fill(255);
  const errLoopCap = catchName(() => tripleDigits.join(''));

  // Host-created Uint8Array also bounded
  const errHostBig = catchName(() => hostBigBytes.join());

  return {
    okJoinDefault,
    okJoinDash,
    okJoinEmpty,
    okToString,
    okStringCoerce,
    okEmptyJoin,
    okClampedJoin,
    errBigJoin,
    errBigToString,
    errBigString,
    errClampedBig,
    errClonedBig,
    errSepAmp,
    errLoopCap,
    errHostBig,
  };
}
''',
        hostBindingsBuilder: (_) => <String, Object?>{
          'hostBigBytes': ScriptingEngine.createJsUint8Array(600000),
        },
      );
      addTearDown(engine.dispose);

      final sw = Stopwatch()..start();
      final res = await _runExport(engine, 'run') as Map;
      sw.stop();

      expect(res['okJoinDefault'], '1,2,255');
      expect(res['okJoinDash'], '1-2-255');
      expect(res['okJoinEmpty'], '12255');
      expect(res['okToString'], '1,2,255');
      expect(res['okStringCoerce'], '1,2,255');
      expect(res['okEmptyJoin'], '');
      expect(res['okClampedJoin'], '0:255:0');
      expect(res['errBigJoin'], 'RangeError');
      expect(res['errBigToString'], 'RangeError');
      expect(res['errBigString'], 'RangeError');
      expect(res['errClampedBig'], 'RangeError');
      expect(res['errClonedBig'], 'RangeError');
      expect(res['errSepAmp'], 'RangeError');
      expect(res['errLoopCap'], 'RangeError');
      expect(res['errHostBig'], 'RangeError');
      expect(sw.elapsedMilliseconds, lessThan(5000));
    });

    test('repeated large Uint8Array.join / toString calls exhaust _maxSteps', () async {
      for (final body in <String>[
        '''
        const u = new Uint8Array(200000);
        let len = 0;
        for (let i = 0; i < 200; i++) {
          len = u.join().length;
        }
        return len;
        ''',
        '''
        const u = new Uint8Array(200000).slice(0);
        let len = 0;
        for (let i = 0; i < 200; i++) {
          len = u.toString().length;
        }
        return len;
        ''',
        '''
        let len = 0;
        for (let i = 0; i < 200; i++) {
          len = hostMedBytes.join().length;
        }
        return len;
        ''',
      ]) {
        final engine = _createBareEngine(
          'export function run() { $body }',
          hostBindingsBuilder: (_) => <String, Object?>{
            'hostMedBytes': ScriptingEngine.createJsUint8Array(200000),
          },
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
        );
        sw.stop();
        expect(sw.elapsedMilliseconds, lessThan(5000));
      }
    });
  });

  group('R50-A1 (3): String.prototype.split and Array push/unshift/splice/toSpliced limits', () {
    test('String.prototype.split enforces _maxArrayLength across empty/string/RegExp separators while honoring small limits', () async {
      final engine = _createBareEngine('''
function catchName(fn) {
  try {
    fn();
    return null;
  } catch (e) {
    return e.name;
  }
}

export function runNormalAndLimits() {
  const okComma = 'a,b,c'.split(',');
  const okTrailing = 'a,b,'.split(',');
  const okEmptyStrEmptySep = ''.split('');
  const okEmptyStrComma = ''.split(',');
  const okChars = 'abc'.split('');
  const okCapture = 'a1b2c'.split(/(\\d)/);
  const okZeroWidth = 'abc'.split(/(?:)/);
  const okNoSep = 'abc'.split();
  const okLimitZero = 'a'.repeat(200000).split('', 0);
  const okLargeLimitSmallStr = 'abc'.split('', 999999);

  // Small limit on huge string must NOT falsely trigger RangeError
  const bigChars = 'a'.repeat(200000);
  const bigCommas = 'a,'.repeat(200000);
  const limitedEmpty = bigChars.split('', 5);
  const limitedStr = bigCommas.split(',', 3);
  const limitedRegex = bigCommas.split(/,/, 3);
  const limitedZeroWidth = bigChars.split(/(?:)/, 4);

  return {
    okComma,
    okTrailing,
    okEmptyStrEmptySep,
    okEmptyStrComma,
    okChars,
    okCapture,
    okZeroWidth,
    okNoSep,
    okLimitZero,
    okLargeLimitSmallStr,
    limitedEmpty,
    limitedStr,
    limitedRegex,
    limitedZeroWidth,
  };
}

export function runAtCap() {
  const atCap = 'a'.repeat(100000).split('');
  const atCapLen = atCap.length;
  const errAtCapPush = catchName(() => atCap.push('x'));
  atCap.pop();
  const afterPopLen = atCap.length;
  return { atCapLen, errAtCapPush, afterPopLen };
}

export function runEmptyOver() {
  return catchName(() => 'a'.repeat(100001).split(''));
}

export function runStrOver() {
  return catchName(() => 'a,'.repeat(100000).split(','));
}

export function runRegexOver() {
  return catchName(() => 'a,'.repeat(100000).split(/,/));
}

export function runZeroWidthOver() {
  return catchName(() => 'a'.repeat(100001).split(/(?:)/));
}

export function runCaptureOver() {
  return catchName(() => 'a,'.repeat(60000).split(/(,)/));
}
''');
      addTearDown(engine.dispose);

      final sw = Stopwatch()..start();
      final res = await _runExport(engine, 'runNormalAndLimits') as Map;
      expect(res['okComma'], <Object?>['a', 'b', 'c']);
      expect(res['okTrailing'], <Object?>['a', 'b', '']);
      expect(res['okEmptyStrEmptySep'], isEmpty);
      expect(res['okEmptyStrComma'], <Object?>['']);
      expect(res['okChars'], <Object?>['a', 'b', 'c']);
      expect(res['okCapture'], <Object?>['a', '1', 'b', '2', 'c']);
      expect(res['okZeroWidth'], <Object?>['a', 'b', 'c']);
      expect(res['okNoSep'], <Object?>['abc']);
      expect(res['okLimitZero'], isEmpty);
      expect(res['okLargeLimitSmallStr'], <Object?>['a', 'b', 'c']);
      expect(res['limitedEmpty'], <Object?>['a', 'a', 'a', 'a', 'a']);
      expect(res['limitedStr'], <Object?>['a', 'a', 'a']);
      expect(res['limitedRegex'], <Object?>['a', 'a', 'a']);
      expect(res['limitedZeroWidth'], <Object?>['a', 'a', 'a', 'a']);

      final capRes = await _runExport(engine, 'runAtCap') as Map;
      expect(capRes['atCapLen'], 100000);
      expect(capRes['errAtCapPush'], 'RangeError');
      expect(capRes['afterPopLen'], 99999);

      expect(await _runExport(engine, 'runEmptyOver'), 'RangeError');
      expect(await _runExport(engine, 'runStrOver'), 'RangeError');
      expect(await _runExport(engine, 'runRegexOver'), 'RangeError');
      expect(await _runExport(engine, 'runZeroWidthOver'), 'RangeError');
      expect(await _runExport(engine, 'runCaptureOver'), 'RangeError');
      sw.stop();
      expect(sw.elapsedMilliseconds, lessThan(5000));
    });

    test('repeated large String.prototype.split calls exhaust _maxSteps', () async {
      for (final body in <String>[
        '''
        const s = 'a'.repeat(80000);
        for (let i = 0; i < 20; i++) {
          s.split('');
        }
        ''',
        '''
        const s = 'a,'.repeat(50000);
        for (let i = 0; i < 20; i++) {
          s.split(',');
        }
        ''',
        '''
        const s = 'a,'.repeat(50000);
        for (let i = 0; i < 20; i++) {
          s.split(/,/);
        }
        ''',
      ]) {
        final engine = _createBareEngine(
          'export function run() { $body return "escaped"; }',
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
        );
        sw.stop();
        expect(sw.elapsedMilliseconds, lessThan(5000));
      }
    });

    test('Array push, unshift, splice, and toSpliced enforce _maxArrayLength with RangeError and leave array intact on overflow', () async {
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

  // Normal behavior
  const a = [2, 3];
  const pushRet = a.push(4, 5);
  const unshiftRet = a.unshift(0, 1);
  const spliceRet = a.splice(1, 2, 10, 20);
  const toSplicedRet = a.toSpliced(0, 1, 99);

  // Build 60000-element base array quickly via split
  const chunk60k = 'x'.repeat(60000).split('');

  const pArr = 'y'.repeat(50000).split('');
  const pushErr = catchName(() => pArr.push(...chunk60k));
  const pushLenUnchanged = pArr.length;

  const uArr = 'y'.repeat(50000).split('');
  const unshiftErr = catchName(() => uArr.unshift(...chunk60k));
  const unshiftLenUnchanged = uArr.length;

  const sArr = 'y'.repeat(50000).split('');
  const spliceErr = catchName(() => sArr.splice(10, 5, ...chunk60k));
  const spliceLenUnchanged = sArr.length;

  const tsArr = 'y'.repeat(50000).split('');
  const toSplicedErr = catchName(() => tsArr.toSpliced(10, 5, ...chunk60k));
  const toSplicedLenUnchanged = tsArr.length;

  // In-place replacement at exact cap (100000 - 2 + 2 = 100000) succeeds
  const full = 'z'.repeat(100000).split('');
  const replaced = full.splice(0, 2, 'A', 'B');
  const tsFull = full.toSpliced(0, 2, 'C', 'D');

  return {
    pushRet,
    unshiftRet,
    spliceRet,
    afterSplice: [...a],
    toSplicedRet,
    pushErr,
    pushLenUnchanged,
    unshiftErr,
    unshiftLenUnchanged,
    spliceErr,
    spliceLenUnchanged,
    toSplicedErr,
    toSplicedLenUnchanged,
    replaced,
    fullLen: full.length,
    fullHead: [full[0], full[1]],
    tsFullLen: tsFull.length,
    tsFullHead: [tsFull[0], tsFull[1]],
  };
}
''');
      addTearDown(engine.dispose);

      final sw = Stopwatch()..start();
      final res = await _runExport(engine, 'run') as Map;
      sw.stop();

      expect(res['pushRet'], 4);
      expect(res['unshiftRet'], 6);
      expect(res['spliceRet'], <Object?>[1, 2]);
      expect(res['afterSplice'], <Object?>[0, 10, 20, 3, 4, 5]);
      expect(res['toSplicedRet'], <Object?>[99, 10, 20, 3, 4, 5]);
      expect(res['pushErr'], 'RangeError');
      expect(res['pushLenUnchanged'], 50000);
      expect(res['unshiftErr'], 'RangeError');
      expect(res['unshiftLenUnchanged'], 50000);
      expect(res['spliceErr'], 'RangeError');
      expect(res['spliceLenUnchanged'], 50000);
      expect(res['toSplicedErr'], 'RangeError');
      expect(res['toSplicedLenUnchanged'], 50000);
      expect(res['replaced'], <Object?>['z', 'z']);
      expect(res['fullLen'], 100000);
      expect(res['fullHead'], <Object?>['A', 'B']);
      expect(res['tsFullLen'], 100000);
      expect(res['tsFullHead'], <Object?>['C', 'D']);
      expect(sw.elapsedMilliseconds, lessThan(5000));
    });

    test('repeated O(N) unshift/splice/toSpliced loops exhaust _maxSteps', () async {
      for (final body in <String>[
        '''
        const a = 'x'.repeat(40000).split('');
        for (let i = 0; i < 400; i++) {
          a.unshift(i);
          a.pop();
        }
        ''',
        '''
        const a = 'x'.repeat(40000).split('');
        for (let i = 0; i < 400; i++) {
          a.splice(0, 0, i);
          a.pop();
        }
        ''',
        '''
        const a = 'x'.repeat(40000).split('');
        for (let i = 0; i < 200; i++) {
          a.toSpliced(0, 1, i);
        }
        ''',
      ]) {
        final engine = _createBareEngine(
          'export function run() { $body return "escaped"; }',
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
        );
        sw.stop();
        expect(sw.elapsedMilliseconds, lessThan(5000));
      }
    });
  });

  group('R50-A1 (4): String.prototype.padStart / padEnd RangeError cap & step guard', () {
    test('rejects targetLength > _maxStringLength (including Infinity) with RangeError and avoids over-allocation', () async {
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

  // Normal paths
  const okStartDefault = 'hi'.padStart(5);
  const okEndDefault = 'hi'.padEnd(5);
  const okStartTrunc = 'abc'.padStart(6, '12345');
  const okStartRepeat = 'abc'.padStart(8, '01');
  const okEndRepeat = 'abc'.padEnd(8, '01');
  const okNoopShort = 'abc'.padStart(2, 'x');
  const okNoopFrac = 'abc'.padStart(3.9, 'x');
  const okNoopNaN = 'abc'.padStart(NaN, 'x');
  const okNoopNegInf = 'abc'.padStart(-Infinity, 'x');
  const okEmptyPadInf = 'a'.padStart(Infinity, '');
  const okEmptyPadBig = 'a'.padEnd(2000000, '');

  // Large multi-char pad string (600KB) padded to 1,000,000 exact length without 1.2MB temp
  const largePad = 'xy'.repeat(300000);
  const exactLargeStart = 'Z'.padStart(1000000, largePad);
  const exactLargeEnd = 'Z'.padEnd(1000000, largePad);
  const exactAtMax = 'A'.padStart(1048576, 'b');

  // Over-limit throws RangeError
  const errStartInf = catchName(() => 'a'.padStart(Infinity));
  const errStartInfPad = catchName(() => 'a'.padStart(Infinity, 'x'));
  const errEndInf = catchName(() => 'a'.padEnd(Infinity, 'x'));
  const errStartOver = catchName(() => 'a'.padStart(1048577, 'x'));
  const errEndOver = catchName(() => 'a'.padEnd(1048577, 'x'));
  const errStartHuge = catchName(() => 'a'.padStart(1e20, 'x'));

  return {
    okStartDefault,
    okEndDefault,
    okStartTrunc,
    okStartRepeat,
    okEndRepeat,
    okNoopShort,
    okNoopFrac,
    okNoopNaN,
    okNoopNegInf,
    okEmptyPadInf,
    okEmptyPadBig,
    exactLargeStartLen: exactLargeStart.length,
    exactLargeStartEdge: exactLargeStart.slice(0, 4) + '|' + exactLargeStart.slice(-4),
    exactLargeEndLen: exactLargeEnd.length,
    exactLargeEndEdge: exactLargeEnd.slice(0, 4) + '|' + exactLargeEnd.slice(-4),
    exactAtMaxLen: exactAtMax.length,
    errStartInf,
    errStartInfPad,
    errEndInf,
    errStartOver,
    errEndOver,
    errStartHuge,
  };
}
''');
      addTearDown(engine.dispose);

      final sw = Stopwatch()..start();
      final res = await _runExport(engine, 'run') as Map;
      sw.stop();

      expect(res['okStartDefault'], '   hi');
      expect(res['okEndDefault'], 'hi   ');
      expect(res['okStartTrunc'], '123abc');
      expect(res['okStartRepeat'], '01010abc');
      expect(res['okEndRepeat'], 'abc01010');
      expect(res['okNoopShort'], 'abc');
      expect(res['okNoopFrac'], 'abc');
      expect(res['okNoopNaN'], 'abc');
      expect(res['okNoopNegInf'], 'abc');
      expect(res['okEmptyPadInf'], 'a');
      expect(res['okEmptyPadBig'], 'a');
      expect(res['exactLargeStartLen'], 1000000);
      expect(res['exactLargeStartEdge'], 'xyxy|xyxZ');
      expect(res['exactLargeEndLen'], 1000000);
      expect(res['exactLargeEndEdge'], 'Zxyx|yxyx');
      expect(res['exactAtMaxLen'], 1048576);
      expect(res['errStartInf'], 'RangeError');
      expect(res['errStartInfPad'], 'RangeError');
      expect(res['errEndInf'], 'RangeError');
      expect(res['errStartOver'], 'RangeError');
      expect(res['errEndOver'], 'RangeError');
      expect(res['errStartHuge'], 'RangeError');
      expect(sw.elapsedMilliseconds, lessThan(5000));
    });

    test('repeated large padStart/padEnd calls inside a loop exhaust _maxSteps', () async {
      for (final method in <String>['padStart', 'padEnd']) {
        final engine = _createBareEngine('''
export function run() {
  let len = 0;
  for (let i = 0; i < 200; i++) {
    len = 'a'.$method(500000, 'x').length;
  }
  return len;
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
      }
    });
  });

  group('R50-A1 (5): Uint8Array.prototype.includes / indexOf ECMA-262 compliance', () {
    test('strictly checks numeric integer range [0, 255] without ToByte coercion and handles fromIndex', () async {
      final engine = _createBareEngine('''
export function run() {
  function checkAll(u) {
    // Expect u = [0, 1, 10, 255, 0]
    return {
      // Valid hits including -0.0 and integral doubles
      inc0: u.includes(0),
      incNegZero: u.includes(-0),
      inc1: u.includes(1),
      inc255: u.includes(255),
      incDoubleInt: u.includes(10.0),
      idx0: u.indexOf(0),
      idxNegZero: u.indexOf(-0),
      idx255: u.indexOf(255),
      idxMissingByte: u.indexOf(42),
      incMissingByte: u.includes(42),

      // Must NOT coerce via _toByte (256 -> 0, -1 -> 255, '1' -> 1, true -> 1, etc.)
      inc256: u.includes(256),
      idx256: u.indexOf(256),
      incNeg1: u.includes(-1),
      idxNeg1: u.indexOf(-1),
      incStr1: u.includes('1'),
      idxStr1: u.indexOf('1'),
      incStr0: u.includes('0'),
      idxStr0: u.indexOf('0'),
      incTrue: u.includes(true),
      idxTrue: u.indexOf(true),
      incFalse: u.includes(false),
      idxFalse: u.indexOf(false),
      incNull: u.includes(null),
      idxNull: u.indexOf(null),
      incUndef: u.includes(undefined),
      idxUndef: u.indexOf(undefined),
      incObj: u.includes({}),
      idxObj: u.indexOf({}),
      incArr: u.includes([1]),
      idxArr: u.indexOf([1]),
      incNaN: u.includes(NaN),
      idxNaN: u.indexOf(NaN),
      incInf: u.includes(Infinity),
      idxInf: u.indexOf(Infinity),
      incNegInf: u.includes(-Infinity),
      idxNegInf: u.indexOf(-Infinity),
      incFrac: u.includes(1.5),
      idxFrac: u.indexOf(1.5),

      // Positive, negative, out-of-bounds, NaN, Infinity fromIndex
      idx0From1: u.indexOf(0, 1),
      idx0FromNeg1: u.indexOf(0, -1),
      idx0FromNeg5: u.indexOf(0, -5),
      idx0FromNeg100: u.indexOf(0, -100),
      idx1From2: u.indexOf(1, 2),
      idx1FromNeg2: u.indexOf(1, -2),
      idx0From5: u.indexOf(0, 5),
      idx0FromInf: u.indexOf(0, Infinity),
      idx0FromNegInf: u.indexOf(0, -Infinity),
      idx0FromNaN: u.indexOf(0, NaN),

      inc0From1: u.includes(0, 1),
      inc0From4: u.includes(0, 4),
      inc0From5: u.includes(0, 5),
      inc1From1: u.includes(1, 1),
      inc1From2: u.includes(1, 2),
      inc1FromNeg2: u.includes(1, -2),
      inc255FromNeg2: u.includes(255, -2),
      inc1FromNeg100: u.includes(1, -100),
      inc0FromInf: u.includes(0, Infinity),
      inc0FromNegInf: u.includes(0, -Infinity),
      inc0FromNaN: u.includes(0, NaN),
    };
  }

  const empty = new Uint8Array(0);
  return {
    u8: checkAll(new Uint8Array([0, 1, 10, 255, 0])),
    clamped: checkAll(new Uint8ClampedArray([0, 1, 10, 255, 0])),
    emptyInc: empty.includes(0),
    emptyIdx: empty.indexOf(0),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['emptyInc'], isFalse);
      expect(res['emptyIdx'], -1);

      for (final kind in <String>['u8', 'clamped']) {
        final r = res[kind] as Map;
        expect(r['inc0'], isTrue, reason: '$kind inc0');
        expect(r['incNegZero'], isTrue, reason: '$kind incNegZero');
        expect(r['inc1'], isTrue, reason: '$kind inc1');
        expect(r['inc255'], isTrue, reason: '$kind inc255');
        expect(r['incDoubleInt'], isTrue, reason: '$kind incDoubleInt');
        expect(r['idx0'], 0, reason: '$kind idx0');
        expect(r['idxNegZero'], 0, reason: '$kind idxNegZero');
        expect(r['idx255'], 3, reason: '$kind idx255');
        expect(r['idxMissingByte'], -1, reason: '$kind idxMissingByte');
        expect(r['incMissingByte'], isFalse, reason: '$kind incMissingByte');

        expect(r['inc256'], isFalse, reason: '$kind inc256');
        expect(r['idx256'], -1, reason: '$kind idx256');
        expect(r['incNeg1'], isFalse, reason: '$kind incNeg1');
        expect(r['idxNeg1'], -1, reason: '$kind idxNeg1');
        expect(r['incStr1'], isFalse, reason: '$kind incStr1');
        expect(r['idxStr1'], -1, reason: '$kind idxStr1');
        expect(r['incStr0'], isFalse, reason: '$kind incStr0');
        expect(r['idxStr0'], -1, reason: '$kind idxStr0');
        expect(r['incTrue'], isFalse, reason: '$kind incTrue');
        expect(r['idxTrue'], -1, reason: '$kind idxTrue');
        expect(r['incFalse'], isFalse, reason: '$kind incFalse');
        expect(r['idxFalse'], -1, reason: '$kind idxFalse');
        expect(r['incNull'], isFalse, reason: '$kind incNull');
        expect(r['idxNull'], -1, reason: '$kind idxNull');
        expect(r['incUndef'], isFalse, reason: '$kind incUndef');
        expect(r['idxUndef'], -1, reason: '$kind idxUndef');
        expect(r['incObj'], isFalse, reason: '$kind incObj');
        expect(r['idxObj'], -1, reason: '$kind idxObj');
        expect(r['incArr'], isFalse, reason: '$kind incArr');
        expect(r['idxArr'], -1, reason: '$kind idxArr');
        expect(r['incNaN'], isFalse, reason: '$kind incNaN');
        expect(r['idxNaN'], -1, reason: '$kind idxNaN');
        expect(r['incInf'], isFalse, reason: '$kind incInf');
        expect(r['idxInf'], -1, reason: '$kind idxInf');
        expect(r['incNegInf'], isFalse, reason: '$kind incNegInf');
        expect(r['idxNegInf'], -1, reason: '$kind idxNegInf');
        expect(r['incFrac'], isFalse, reason: '$kind incFrac');
        expect(r['idxFrac'], -1, reason: '$kind idxFrac');

        expect(r['idx0From1'], 4, reason: '$kind idx0From1');
        expect(r['idx0FromNeg1'], 4, reason: '$kind idx0FromNeg1');
        expect(r['idx0FromNeg5'], 0, reason: '$kind idx0FromNeg5');
        expect(r['idx0FromNeg100'], 0, reason: '$kind idx0FromNeg100');
        expect(r['idx1From2'], -1, reason: '$kind idx1From2');
        expect(r['idx1FromNeg2'], -1, reason: '$kind idx1FromNeg2');
        expect(r['idx0From5'], -1, reason: '$kind idx0From5');
        expect(r['idx0FromInf'], -1, reason: '$kind idx0FromInf');
        expect(r['idx0FromNegInf'], 0, reason: '$kind idx0FromNegInf');
        expect(r['idx0FromNaN'], 0, reason: '$kind idx0FromNaN');

        expect(r['inc0From1'], isTrue, reason: '$kind inc0From1');
        expect(r['inc0From4'], isTrue, reason: '$kind inc0From4');
        expect(r['inc0From5'], isFalse, reason: '$kind inc0From5');
        expect(r['inc1From1'], isTrue, reason: '$kind inc1From1');
        expect(r['inc1From2'], isFalse, reason: '$kind inc1From2');
        expect(r['inc1FromNeg2'], isFalse, reason: '$kind inc1FromNeg2');
        expect(r['inc255FromNeg2'], isTrue, reason: '$kind inc255FromNeg2');
        expect(r['inc1FromNeg100'], isTrue, reason: '$kind inc1FromNeg100');
        expect(r['inc0FromInf'], isFalse, reason: '$kind inc0FromInf');
        expect(r['inc0FromNegInf'], isTrue, reason: '$kind inc0FromNegInf');
        expect(r['inc0FromNaN'], isTrue, reason: '$kind inc0FromNaN');
      }
    });
  });
}
