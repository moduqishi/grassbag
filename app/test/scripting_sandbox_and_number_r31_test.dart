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
  group('R31-A1 (1): P0 sandbox try/catch/finally step-limit DoS bypass protection', () {
    test('sync callback while(true) { try { while(true){} } catch {} finally {} } aborts and skips catch & finally', () async {
      final events = <String>[];
      final engine = ScriptingEngine(
        files: <String, String>{
          'index.ts': '''
export function run() {
  return [1].map(() => {
    while (true) {
      try {
        while (true) {}
      } catch (e) {
        record('catch');
      } finally {
        record('finally');
      }
    }
  });
}
''',
        },
        entryFile: 'index.ts',
        hostBindingsBuilder: (_) => <String, Object?>{
          'record': ScriptingHostFunction.sync((args) {
            events.add(args.firstOrNull?.toString() ?? '');
            return null;
          }),
        },
      );
      addTearDown(engine.dispose);

      await expectLater(
        () => engine.callExport('run'),
        throwsA(isA<ScriptingRuntimeError>().having((e) => e.message, 'message', contains('安全上限'))),
      );
      expect(events, isEmpty);
    });

    test('async while(true) { try { while(true){} } catch {} finally {} } aborts and skips catch & finally', () async {
      final events = <String>[];
      final engine = ScriptingEngine(
        files: <String, String>{
          'index.ts': '''
export async function run() {
  while (true) {
    try {
      while (true) {}
    } catch (e) {
      record('catch');
    } finally {
      record('finally');
    }
  }
}
''',
        },
        entryFile: 'index.ts',
        hostBindingsBuilder: (_) => <String, Object?>{
          'record': ScriptingHostFunction.sync((args) {
            events.add(args.firstOrNull?.toString() ?? '');
            return null;
          }),
        },
      );
      addTearDown(engine.dispose);

      await expectLater(
        () => engine.callExport('run'),
        throwsA(isA<ScriptingRuntimeError>().having((e) => e.message, 'message', contains('安全上限'))),
      );
      expect(events, isEmpty);
    });

    test('step limit triggered inside catch block cannot be escaped by finally return (sync & async)', () async {
      final engine = _createBareEngine('''
export function runSync() {
  return [1].map(() => {
    try {
      throw new Error('boom');
    } catch (e) {
      while (true) {}
    } finally {
      return 'escaped';
    }
  });
}
''');
      addTearDown(engine.dispose);

      await expectLater(
        () => engine.callExport('runSync'),
        throwsA(isA<ScriptingRuntimeError>().having((e) => e.message, 'message', contains('安全上限'))),
      );

      final engine2 = _createBareEngine('''
export async function runAsync() {
  try {
    throw new Error('boom');
  } catch (e) {
    while (true) {}
  } finally {
    return 'escaped';
  }
}
''');
      addTearDown(engine2.dispose);

      await expectLater(
        () => engine2.callExport('runAsync'),
        throwsA(isA<ScriptingRuntimeError>().having((e) => e.message, 'message', contains('安全上限'))),
      );
    });

    test('normal try/catch/finally continues to work for sync and async', () async {
      final engine = _createBareEngine('''
export function runSync() {
  const log = [];
  try {
    log.push('try');
    throw new Error('normal');
  } catch (e) {
    log.push('catch:' + e.message);
  } finally {
    log.push('finally');
  }
  return log.join('|');
}

export async function runAsync() {
  const log = [];
  try {
    log.push('try');
    throw new Error('async-normal');
  } catch (e) {
    log.push('catch:' + e.message);
  } finally {
    log.push('finally');
  }
  return log.join('|');
}
''');
      addTearDown(engine.dispose);

      expect(await _runExport(engine, 'runSync'), 'try|catch:normal|finally');
      expect(await _runExport(engine, 'runAsync'), 'try|catch:async-normal|finally');
    });
  });

  group('R31-A1 (2): ECMAScript ToNumber (Number/isNaN/isFinite) and parseFloat', () {
    test('Number() handles undefined, whitespace, hex/bin/oct, Infinity, invalid strings, booleans', () async {
      final engine = _createBareEngine('''
export function run() {
  return {
    emptyCall: Number(),
    undef: Number.isNaN(Number(undefined)),
    emptyStr: Number(''),
    spaces: Number('   \\t\\n  '),
    hexLower: Number('0xff'),
    hexUpper: Number('0X10'),
    binLower: Number('0b1010'),
    binUpper: Number('0B11'),
    octLower: Number('0o755'),
    octUpper: Number('0O10'),
    signedHexInvalid: Number.isNaN(Number('-0x10')),
    plusHexInvalid: Number.isNaN(Number('0x+1')),
    badBin: Number.isNaN(Number('0b2')),
    badOct: Number.isNaN(Number('0o8')),
    inf: Number('Infinity'),
    posInf: Number('+Infinity'),
    negInf: Number('-Infinity'),
    lowerInfInvalid: Number.isNaN(Number('infinity')),
    invalidStr: Number.isNaN(Number('abc')),
    trailingGarbage: Number.isNaN(Number('123abc')),
    boolTrue: Number(true),
    boolFalse: Number(false),
    floatVal: Number('  3.14  '),
    negZero: Object.is(Number('-0'), -0),
    objInvalid: Number.isNaN(Number({})),
    emptyArr: Number([]),
    singleArr: Number([42]),
    multiArr: Number.isNaN(Number([1, 2])),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['emptyCall'], 0);
      expect(res['undef'], isTrue);
      expect(res['emptyStr'], 0);
      expect(res['spaces'], 0);
      expect(res['hexLower'], 255);
      expect(res['hexUpper'], 16);
      expect(res['binLower'], 10);
      expect(res['binUpper'], 3);
      expect(res['octLower'], 493);
      expect(res['octUpper'], 8);
      expect(res['signedHexInvalid'], isTrue);
      expect(res['plusHexInvalid'], isTrue);
      expect(res['badBin'], isTrue);
      expect(res['badOct'], isTrue);
      expect(res['inf'], double.infinity);
      expect(res['posInf'], double.infinity);
      expect(res['negInf'], double.negativeInfinity);
      expect(res['lowerInfInvalid'], isTrue);
      expect(res['invalidStr'], isTrue);
      expect(res['trailingGarbage'], isTrue);
      expect(res['boolTrue'], 1);
      expect(res['boolFalse'], 0);
      expect(res['floatVal'], 3.14);
      expect(res['negZero'], isTrue);
      expect(res['objInvalid'], isTrue);
      expect(res['emptyArr'], 0);
      expect(res['singleArr'], 42);
      expect(res['multiArr'], isTrue);
    });

    test('global isNaN and isFinite use ECMAScript ToNumber semantics', () async {
      final engine = _createBareEngine('''
export function run() {
  return {
    isNaNUndef: isNaN(undefined),
    isNaNNoArg: isNaN(),
    isNaNStr: isNaN('abc'),
    isNaNEmpty: isNaN(''),
    isNaNSpaces: isNaN('   '),
    isNaNNumStr: isNaN('123'),
    isNaNHex: isNaN('0x10'),
    isNaNInf: isNaN(Infinity),
    isNaNBool: isNaN(true),
    isNaNObj: isNaN({}),
    isFiniteUndef: isFinite(undefined),
    isFiniteNoArg: isFinite(),
    isFiniteStr: isFinite('abc'),
    isFiniteEmpty: isFinite(''),
    isFiniteNumStr: isFinite('42.5'),
    isFiniteHex: isFinite('0x10'),
    isFiniteInfStr: isFinite('Infinity'),
    isFiniteNegInfStr: isFinite('-Infinity'),
    isFiniteInf: isFinite(Infinity),
    isFiniteNegInf: isFinite(-Infinity),
    isFiniteNaN: isFinite(NaN),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['isNaNUndef'], isTrue);
      expect(res['isNaNNoArg'], isTrue);
      expect(res['isNaNStr'], isTrue);
      expect(res['isNaNEmpty'], isFalse);
      expect(res['isNaNSpaces'], isFalse);
      expect(res['isNaNNumStr'], isFalse);
      expect(res['isNaNHex'], isFalse);
      expect(res['isNaNInf'], isFalse);
      expect(res['isNaNBool'], isFalse);
      expect(res['isNaNObj'], isTrue);
      expect(res['isFiniteUndef'], isFalse);
      expect(res['isFiniteNoArg'], isFalse);
      expect(res['isFiniteStr'], isFalse);
      expect(res['isFiniteEmpty'], isTrue);
      expect(res['isFiniteNumStr'], isTrue);
      expect(res['isFiniteHex'], isTrue);
      expect(res['isFiniteInfStr'], isFalse);
      expect(res['isFiniteNegInfStr'], isFalse);
      expect(res['isFiniteInf'], isFalse);
      expect(res['isFiniteNegInf'], isFalse);
      expect(res['isFiniteNaN'], isFalse);
    });

    test('parseFloat and Number.parseFloat recognize [+-]?Infinity', () async {
      final engine = _createBareEngine('''
export function run() {
  return {
    inf: parseFloat('Infinity'),
    posInf: parseFloat('+Infinity'),
    negInf: parseFloat('-Infinity'),
    spacedNegInf: parseFloat('  -Infinity123'),
    spacedPosInf: parseFloat('  +Infinityxyz'),
    numParseFloatNegInf: Number.parseFloat('-Infinity'),
    lowerInf: Number.isNaN(parseFloat('infinity')),
    normalFloat: parseFloat('3.14abc'),
    empty: Number.isNaN(parseFloat('')),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['inf'], double.infinity);
      expect(res['posInf'], double.infinity);
      expect(res['negInf'], double.negativeInfinity);
      expect(res['spacedNegInf'], double.negativeInfinity);
      expect(res['spacedPosInf'], double.infinity);
      expect(res['numParseFloatNegInf'], double.negativeInfinity);
      expect(res['lowerInf'], isTrue);
      expect(res['normalFloat'], 3.14);
      expect(res['empty'], isTrue);
    });
  });

  group('R31-A1 (3): Number.prototype methods crash safety and ECMAScript semantics', () {
    test('toFixed, toPrecision, toExponential, toString(radix), valueOf handle normal and edge cases', () async {
      final engine = _createBareEngine('''
function captureError(fn) {
  try {
    fn();
    return 'NO_ERROR';
  } catch (e) {
    return e && e.name ? e.name : String(e);
  }
}

export function run() {
  const dbl255 = 255.0;
  return {
    // toFixed
    fixedNormal: (1.235).toFixed(2),
    fixedNoArg: (1.6).toFixed(),
    fixedUndef: (1.6).toFixed(undefined),
    fixedNaNArg: (1.6).toFixed(NaN),
    fixedOnNaN: (NaN).toFixed(2),
    fixedOnInf: (Infinity).toFixed(2),
    fixedOnNegInf: (-Infinity).toFixed(2),
    fixedInfArgErr: captureError(() => (1.23).toFixed(Infinity)),
    fixedNegArgErr: captureError(() => (1.23).toFixed(-1)),
    fixedTooLargeErr: captureError(() => (1.23).toFixed(101)),
    fixed25Len: (1.5).toFixed(25).length,

    // toPrecision
    precUndef: (123.45).toPrecision(undefined),
    precNoArg: (123.45).toPrecision(),
    precNormal: (123.456).toPrecision(4),
    precOnNaN: (NaN).toPrecision(2),
    precOnInf: (Infinity).toPrecision(2),
    precZeroErr: captureError(() => (1.23).toPrecision(0)),
    precNaNArgErr: captureError(() => (1.23).toPrecision(NaN)),
    precInfArgErr: captureError(() => (1.23).toPrecision(Infinity)),
    precTooLargeErr: captureError(() => (1.23).toPrecision(101)),

    // toExponential
    expNoArg: (123.45).toExponential(),
    expUndef: (123.45).toExponential(undefined),
    expNormal: (123.45).toExponential(2),
    expNaNArg: (123.45).toExponential(NaN),
    expOnNaN: (NaN).toExponential(2),
    expOnInf: (Infinity).toExponential(2),
    expOnNegInf: (-Infinity).toExponential(2),
    expNegArgErr: captureError(() => (1.23).toExponential(-1)),
    expInfArgErr: captureError(() => (1.23).toExponential(Infinity)),
    expTooLargeErr: captureError(() => (1.23).toExponential(101)),

    // toString(radix)
    strUndef: (10).toString(undefined),
    strNoArg: (10).toString(),
    strHexInt: (255).toString(16),
    strHexDoubleInt: dbl255.toString(16),
    strBinDoubleInt: (10.0).toString(2),
    strFracHex: (10.5).toString(16),
    strOnNaN: (NaN).toString(16),
    strOnInf: (Infinity).toString(16),
    strNaNRadixErr: captureError(() => (10).toString(NaN)),
    strInfRadixErr: captureError(() => (10).toString(Infinity)),
    strLowRadixErr: captureError(() => (10).toString(1)),
    strHighRadixErr: captureError(() => (10).toString(37)),

    // valueOf
    valInt: (42).valueOf(),
    valFloat: (3.14).valueOf(),
    valNaN: Number.isNaN((NaN).valueOf()),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['fixedNormal'], '1.24');
      expect(res['fixedNoArg'], '2');
      expect(res['fixedUndef'], '2');
      expect(res['fixedNaNArg'], '2');
      expect(res['fixedOnNaN'], 'NaN');
      expect(res['fixedOnInf'], 'Infinity');
      expect(res['fixedOnNegInf'], '-Infinity');
      expect(res['fixedInfArgErr'], 'RangeError');
      expect(res['fixedNegArgErr'], 'RangeError');
      expect(res['fixedTooLargeErr'], 'RangeError');
      expect(res['fixed25Len'], 27); // '1.' + 25 digits

      expect(res['precUndef'], '123.45');
      expect(res['precNoArg'], '123.45');
      expect(res['precNormal'], '123.5');
      expect(res['precOnNaN'], 'NaN');
      expect(res['precOnInf'], 'Infinity');
      expect(res['precZeroErr'], 'RangeError');
      expect(res['precNaNArgErr'], 'RangeError');
      expect(res['precInfArgErr'], 'RangeError');
      expect(res['precTooLargeErr'], 'RangeError');

      expect(res['expNoArg'], '1.2345e+2');
      expect(res['expUndef'], '1.2345e+2');
      expect(res['expNormal'], '1.23e+2');
      expect(res['expNaNArg'], '1e+2');
      expect(res['expOnNaN'], 'NaN');
      expect(res['expOnInf'], 'Infinity');
      expect(res['expOnNegInf'], '-Infinity');
      expect(res['expNegArgErr'], 'RangeError');
      expect(res['expInfArgErr'], 'RangeError');
      expect(res['expTooLargeErr'], 'RangeError');

      expect(res['strUndef'], '10');
      expect(res['strNoArg'], '10');
      expect(res['strHexInt'], 'ff');
      expect(res['strHexDoubleInt'], 'ff');
      expect(res['strBinDoubleInt'], '1010');
      expect(res['strFracHex'], 'a.8');
      expect(res['strOnNaN'], 'NaN');
      expect(res['strOnInf'], 'Infinity');
      expect(res['strNaNRadixErr'], 'RangeError');
      expect(res['strInfRadixErr'], 'RangeError');
      expect(res['strLowRadixErr'], 'RangeError');
      expect(res['strHighRadixErr'], 'RangeError');

      expect(res['valInt'], 42);
      expect(res['valFloat'], 3.14);
      expect(res['valNaN'], isTrue);
    });
  });

  group('R31-A1 (4): String.prototype.matchAll spec validation', () {
    test('throws TypeError for non-global RegExp and SyntaxError for invalid regex string', () async {
      final engine = _createBareEngine('''
function captureErrorName(fn) {
  try {
    fn();
    return 'NO_ERROR';
  } catch (e) {
    return e && e.name ? e.name : 'RAW:' + String(e);
  }
}

export function run() {
  const globalMatches = Array.from('a1b2'.matchAll(/([a-z])(\\d)/g)).map(m => m[0] + '@' + m.index);
  const strMatches = Array.from('aba'.matchAll('a')).map(m => m[0] + '@' + m.index);
  return {
    nonGlobalLiteral: captureErrorName(() => 'abc'.matchAll(/a/)),
    nonGlobalCtor: captureErrorName(() => 'abc'.matchAll(new RegExp('a', 'i'))),
    invalidPattern: captureErrorName(() => 'abc'.matchAll('[unterminated')),
    globalMatches: globalMatches.join(','),
    strMatches: strMatches.join(','),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['nonGlobalLiteral'], 'TypeError');
      expect(res['nonGlobalCtor'], 'TypeError');
      expect(res['invalidPattern'], 'SyntaxError');
      expect(res['globalMatches'], 'a1@0,b2@2');
      expect(res['strMatches'], 'a@0,a@2');
    });
  });
}
