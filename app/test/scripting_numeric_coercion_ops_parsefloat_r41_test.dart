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
  group('R41-A2 (1): Unary (+/-/ ~) and Binary (-/*///%/relational/bitwise) ECMA-262 ToNumber', () {
    test('unary +, -, ~ follow ECMA-262 ToNumber for strings, radices, Infinity, objects, arrays, and -0', () async {
      final engine = _createBareEngine('''
export function run() {
  const customVal = { valueOf() { return 7; } };
  const customStr = { toString() { return '3.5'; } };
  return {
    plusBadStr: Number.isNaN(+'abc'),
    plusTrailing: Number.isNaN(+'123abc'),
    plusObj: Number.isNaN(+{}),
    plusMultiArr: Number.isNaN(+[1, 2]),
    plusUndef: Number.isNaN(+undefined),
    plusEmptyStr: +'',
    plusSpaces: +'  \\t\\n ',
    plusEmptyArr: +[],
    plusSingleArr: +[42],
    plusNestedArr: +[[7]],
    plusBin: +'0b101',
    plusBinUpper: +'0B11',
    plusOct: +'0o77',
    plusOctUpper: +'0O10',
    plusHex: +'0x10',
    plusInf: +'Infinity',
    plusPosInf: +'+Infinity',
    plusNegInf: +'-Infinity',
    plusNegZero: Object.is(+'-0', -0),
    plusCustomVal: +customVal,
    plusCustomStr: +customStr,
    plusDate: +new Date(1000),
    negBadStr: Number.isNaN(-'abc'),
    negObj: Number.isNaN(-{}),
    negBin: -'0b101',
    negOct: -'0o10',
    negInf: -'Infinity',
    negZeroSign: Object.is(-0, -0),
    negNegZeroSign: Object.is(-(-0), 0),
    bitNotBin: ~'0b101',
    bitNotOct: ~'0o10',
    bitNotBadStr: ~'abc',
    bitNotObj: ~{},
    bitNotInf: ~'Infinity',
    bitNotArr: ~[5],
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['plusBadStr'], isTrue);
      expect(res['plusTrailing'], isTrue);
      expect(res['plusObj'], isTrue);
      expect(res['plusMultiArr'], isTrue);
      expect(res['plusUndef'], isTrue);
      expect(res['plusEmptyStr'], 0);
      expect(res['plusSpaces'], 0);
      expect(res['plusEmptyArr'], 0);
      expect(res['plusSingleArr'], 42);
      expect(res['plusNestedArr'], 7);
      expect(res['plusBin'], 5);
      expect(res['plusBinUpper'], 3);
      expect(res['plusOct'], 63);
      expect(res['plusOctUpper'], 8);
      expect(res['plusHex'], 16);
      expect(res['plusInf'], double.infinity);
      expect(res['plusPosInf'], double.infinity);
      expect(res['plusNegInf'], double.negativeInfinity);
      expect(res['plusNegZero'], isTrue);
      expect(res['plusCustomVal'], 7);
      expect(res['plusCustomStr'], 3.5);
      expect(res['plusDate'], 1000);
      expect(res['negBadStr'], isTrue);
      expect(res['negObj'], isTrue);
      expect(res['negBin'], -5);
      expect(res['negOct'], -8);
      expect(res['negInf'], double.negativeInfinity);
      expect(res['negZeroSign'], isTrue);
      expect(res['negNegZeroSign'], isTrue);
      expect(res['bitNotBin'], -6);
      expect(res['bitNotOct'], -9);
      expect(res['bitNotBadStr'], -1);
      expect(res['bitNotObj'], -1);
      expect(res['bitNotInf'], -1);
      expect(res['bitNotArr'], -6);
    });

    test('binary -, *, /, %, relational, and bitwise ops use ECMA-262 ToNumber', () async {
      final engine = _createBareEngine('''
export function run() {
  let cSub = '0b1010';
  cSub -= '0o10';
  let cMul = 'abc';
  cMul *= 2;
  return {
    subBadStr: Number.isNaN('10' - 'abc'),
    subObj: Number.isNaN(10 - {}),
    subRadix: '0b1010' - '0o10',
    subDate: new Date(2000) - new Date(500),
    mulBadStr: Number.isNaN('abc' * 2),
    mulObj: Number.isNaN({} * 2),
    mulRadix: '0b101' * '0o10',
    divBadStr: Number.isNaN('abc' / 2),
    divInf: 1 / 'Infinity',
    divRadix: '0x10' / '0b10',
    remBadStr: Number.isNaN('abc' % 2),
    remRadix: '10' % '0b11',
    remByInf: '10' % 'Infinity',
    remInfLeft: Number.isNaN('Infinity' % 2),
    ltBadStr: 1 < 'abc',
    lteBadStr: 1 <= 'abc',
    gtBadStr: 1 > 'abc',
    gteBadStr: 1 >= 'abc',
    ltObj: 1 < {},
    gtObj: 1 > {},
    ltInf: 1 < 'Infinity',
    gtNegInf: 1 > '-Infinity',
    gtBin: '0b101' > 4,
    gteOct: '0o10' >= 8,
    ltBin: '0b10' < 3,
    strLexGt: '2' > '10',
    bitOrRadix: '0b101' | '0b010',
    bitXorRadix: '0o10' ^ 1,
    bitAndRadix: '0x0f' & '0b1101',
    shlRadix: '0b1' << '0b10',
    shrRadix: '0x10' >> '0b1',
    ushrRadix: '-1' >>> '0b0',
    bitOrBadStr: 'abc' | 5,
    bitOrObj: {} | 5,
    bitOrInf: 'Infinity' | 5,
    compoundSub: cSub,
    compoundMulNaN: Number.isNaN(cMul),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['subBadStr'], isTrue);
      expect(res['subObj'], isTrue);
      expect(res['subRadix'], 2);
      expect(res['subDate'], 1500);
      expect(res['mulBadStr'], isTrue);
      expect(res['mulObj'], isTrue);
      expect(res['mulRadix'], 40);
      expect(res['divBadStr'], isTrue);
      expect(res['divInf'], 0.0);
      expect(res['divRadix'], 8);
      expect(res['remBadStr'], isTrue);
      expect(res['remRadix'], 1);
      expect(res['remByInf'], 10);
      expect(res['remInfLeft'], isTrue);
      expect(res['ltBadStr'], isFalse);
      expect(res['lteBadStr'], isFalse);
      expect(res['gtBadStr'], isFalse);
      expect(res['gteBadStr'], isFalse);
      expect(res['ltObj'], isFalse);
      expect(res['gtObj'], isFalse);
      expect(res['ltInf'], isTrue);
      expect(res['gtNegInf'], isTrue);
      expect(res['gtBin'], isTrue);
      expect(res['gteOct'], isTrue);
      expect(res['ltBin'], isTrue);
      expect(res['strLexGt'], isTrue);
      expect(res['bitOrRadix'], 7);
      expect(res['bitXorRadix'], 9);
      expect(res['bitAndRadix'], 13);
      expect(res['shlRadix'], 4);
      expect(res['shrRadix'], 8);
      expect(res['ushrRadix'], 4294967295);
      expect(res['bitOrBadStr'], 5);
      expect(res['bitOrObj'], 5);
      expect(res['bitOrInf'], 5);
      expect(res['compoundSub'], 2);
      expect(res['compoundMulNaN'], isTrue);
    });
  });

  group('R41-A2 (2): Binary + ToPrimitive string concatenation for Array and Object', () {
    test('arrays and plain objects concatenate via ToPrimitive while custom valueOf/toString are honored', () async {
      final engine = _createBareEngine('''
export function run() {
  const withValueOf = { valueOf() { return 10; } };
  const withToString = { toString() { return 'hi'; } };
  return {
    arrPlusArr: [1, 2] + [3, 4],
    emptyArrs: [] + [],
    arrPlusNum: [1, 2] + 3,
    numPlusArr: 1 + [2, 3],
    arrPlusBool: [1] + true,
    arrPlusObj: [] + {},
    objPlusObj: {} + {},
    objPlusNum: {} + 1,
    numPlusObj: 1 + {},
    nestedArr: [1, [2, 3]] + [4],
    customValueOf: withValueOf + 5,
    customToString: withToString + '!',
    numPlusBool: 1 + true,
    numPlusUndefNaN: Number.isNaN(1 + undefined),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['arrPlusArr'], '1,23,4');
      expect(res['emptyArrs'], '');
      expect(res['arrPlusNum'], '1,23');
      expect(res['numPlusArr'], '12,3');
      expect(res['arrPlusBool'], '1true');
      expect(res['arrPlusObj'], '[object Object]');
      expect(res['objPlusObj'], '[object Object][object Object]');
      expect(res['objPlusNum'], '[object Object]1');
      expect(res['numPlusObj'], '1[object Object]');
      expect(res['nestedArr'], '1,2,34');
      expect(res['customValueOf'], 15);
      expect(res['customToString'], 'hi!');
      expect(res['numPlusBool'], 2);
      expect(res['numPlusUndefNaN'], isTrue);
    });
  });

  group('R41-A2 (3): String.fromCodePoint, Array.prototype.flat, String slice/substring/padStart/padEnd', () {
    test('String.fromCodePoint uses ECMA-262 ToNumber and rejects invalid strings/objects/undefined', () async {
      final engine = _createBareEngine('''
function catchName(fn) {
  try {
    fn();
    return 'NO_THROW';
  } catch (e) {
    return e && e.name ? e.name : String(e);
  }
}

export function run() {
  return {
    binStr: String.fromCodePoint('0b1000001'),
    octStr: String.fromCodePoint('0o101'),
    hexStr: String.fromCodePoint('0x41'),
    decStr: String.fromCodePoint('65'),
    arrSingle: String.fromCodePoint([65]),
    emptyStr: String.fromCodePoint(''),
    boolTrue: String.fromCodePoint(true),
    badStrErr: catchName(() => String.fromCodePoint('abc')),
    objErr: catchName(() => String.fromCodePoint({})),
    multiArrErr: catchName(() => String.fromCodePoint([65, 66])),
    undefErr: catchName(() => String.fromCodePoint(undefined)),
    infStrErr: catchName(() => String.fromCodePoint('Infinity')),
    fracStrErr: catchName(() => String.fromCodePoint('65.5')),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['binStr'], 'A');
      expect(res['octStr'], 'A');
      expect(res['hexStr'], 'A');
      expect(res['decStr'], 'A');
      expect(res['arrSingle'], 'A');
      expect(res['emptyStr'], '\u0000');
      expect(res['boolTrue'], '\u0001');
      expect(res['badStrErr'], 'RangeError');
      expect(res['objErr'], 'RangeError');
      expect(res['multiArrErr'], 'RangeError');
      expect(res['undefErr'], 'RangeError');
      expect(res['infStrErr'], 'RangeError');
      expect(res['fracStrErr'], 'RangeError');
    });

    test('Array.prototype.flat and String slice/substring/padStart/padEnd use ECMA-262 ToNumber', () async {
      final engine = _createBareEngine('''
export function run() {
  const nested = [1, [2, [3, [4]]]];
  const s = 'abcdef';
  return {
    flatUndef: nested.flat(undefined),
    flatBadStr: nested.flat('abc'),
    flatObj: nested.flat({}),
    flatBin: nested.flat('0b10'),
    flatOct: nested.flat('0o2'),
    flatInfStr: nested.flat('Infinity'),
    flatNegInfStr: nested.flat('-Infinity'),
    sliceRadix: s.slice('0b10', '0o5'),
    sliceBadStr: s.slice('abc', '2'),
    sliceObj: s.slice({}, '3'),
    sliceInfStr: s.slice('Infinity'),
    sliceNegInfStr: s.slice('-Infinity', '2'),
    sliceUndef: s.slice(undefined, undefined),
    sliceHuge: s.slice(0, 1e20),
    subRadix: s.substring('0b10', '0o5'),
    subBadStr: s.substring('abc', '3'),
    subObj: s.substring({}, '2'),
    subInfStr: s.substring('3', 'Infinity'),
    subUndef: s.substring(undefined, undefined),
    padStartBin: 'a'.padStart('0b100', '0'),
    padStartOct: 'a'.padStart('0o5', '0'),
    padStartBadStr: 'a'.padStart('abc', '0'),
    padStartObj: 'a'.padStart({}, '0'),
    padStartUndef: 'a'.padStart(undefined, '0'),
    padEndBin: 'a'.padEnd('0b100', 'x'),
    padEndBadStr: 'a'.padEnd('abc', 'x'),
    padEndObj: 'a'.padEnd({}, 'x'),
    padEndUndef: 'a'.padEnd(undefined, 'x'),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['flatUndef'], <Object?>[1, 2, <Object?>[3, <Object?>[4]]]);
      expect(res['flatBadStr'], <Object?>[1, <Object?>[2, <Object?>[3, <Object?>[4]]]]);
      expect(res['flatObj'], <Object?>[1, <Object?>[2, <Object?>[3, <Object?>[4]]]]);
      expect(res['flatBin'], <Object?>[1, 2, 3, <Object?>[4]]);
      expect(res['flatOct'], <Object?>[1, 2, 3, <Object?>[4]]);
      expect(res['flatInfStr'], <Object?>[1, 2, 3, 4]);
      expect(res['flatNegInfStr'], <Object?>[1, <Object?>[2, <Object?>[3, <Object?>[4]]]]);
      expect(res['sliceRadix'], 'cde');
      expect(res['sliceBadStr'], 'ab');
      expect(res['sliceObj'], 'abc');
      expect(res['sliceInfStr'], '');
      expect(res['sliceNegInfStr'], 'ab');
      expect(res['sliceUndef'], 'abcdef');
      expect(res['sliceHuge'], 'abcdef');
      expect(res['subRadix'], 'cde');
      expect(res['subBadStr'], 'abc');
      expect(res['subObj'], 'ab');
      expect(res['subInfStr'], 'def');
      expect(res['subUndef'], 'abcdef');
      expect(res['padStartBin'], '000a');
      expect(res['padStartOct'], '0000a');
      expect(res['padStartBadStr'], 'a');
      expect(res['padStartObj'], 'a');
      expect(res['padStartUndef'], 'a');
      expect(res['padEndBin'], 'axxx');
      expect(res['padEndBadStr'], 'a');
      expect(res['padEndObj'], 'a');
      expect(res['padEndUndef'], 'a');
    });
  });

  group('R41-A2 (4): parseFloat / Number.parseFloat ToString coercion', () {
    test('parseFloat converts via ToString so parseFloat(-0) === +0 and parseFloat([3.14]) === 3.14', () async {
      final engine = _createBareEngine('''
export function run() {
  const custom = { toString() { return '  42.5px'; } };
  return {
    negZeroIsPosZero: Object.is(parseFloat(-0), 0),
    numParseFloatNegZero: Object.is(Number.parseFloat(-0), 0),
    negZeroStrPreserved: Object.is(parseFloat('-0'), -0),
    singleArr: parseFloat([3.14]),
    multiArr: parseFloat([3.14, 2.71]),
    emptyArrNaN: Number.isNaN(parseFloat([])),
    plainObjNaN: Number.isNaN(parseFloat({})),
    customToString: parseFloat(custom),
    posInf: parseFloat(Infinity),
    negInf: parseFloat(-Infinity),
    undefNaN: Number.isNaN(parseFloat(undefined)),
    noArgNaN: Number.isNaN(parseFloat()),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['negZeroIsPosZero'], isTrue);
      expect(res['numParseFloatNegZero'], isTrue);
      expect(res['negZeroStrPreserved'], isTrue);
      expect(res['singleArr'], 3.14);
      expect(res['multiArr'], 3.14);
      expect(res['emptyArrNaN'], isTrue);
      expect(res['plainObjNaN'], isTrue);
      expect(res['customToString'], 42.5);
      expect(res['posInf'], double.infinity);
      expect(res['negInf'], double.negativeInfinity);
      expect(res['undefNaN'], isTrue);
      expect(res['noArgNaN'], isTrue);
    });
  });
}
