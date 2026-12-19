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
  group('R35-A2: ECMA-262 remainder (% and %=)', () {
    test('uses truncation-toward-zero semantics for negative and float operands', () async {
      final engine = _createEngine('''
export function run() {
  let a = -5;
  a %= 3;
  let b = -5.5;
  b %= 2;
  let c = 5;
  c %= -3;
  let d = -5;
  d %= -3;
  return {
    negInt: -5 % 3,
    negFloat: -5.5 % 2,
    posByNeg: 5 % -3,
    negByNeg: -5 % -3,
    posFloat: 5.5 % 2,
    assignNegInt: a,
    assignNegFloat: b,
    assignPosByNeg: c,
    assignNegByNeg: d,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['negInt'], -2);
      expect(res['negFloat'], -1.5);
      expect(res['posByNeg'], 2);
      expect(res['negByNeg'], -2);
      expect(res['posFloat'], 1.5);
      expect(res['assignNegInt'], -2);
      expect(res['assignNegFloat'], -1.5);
      expect(res['assignPosByNeg'], 2);
      expect(res['assignNegByNeg'], -2);
    });

    test('handles NaN, zero divisor, and Infinity per ECMA-262', () async {
      final engine = _createEngine('''
export function run() {
  let x = 7;
  x %= Infinity;
  let y = -7;
  y %= -Infinity;
  let z = 7;
  z %= 0;
  return {
    nanLeft: Number.isNaN(NaN % 2),
    nanRight: Number.isNaN(2 % NaN),
    infLeft: Number.isNaN(Infinity % 2),
    negInfLeft: Number.isNaN(-Infinity % 2),
    infBoth: Number.isNaN(Infinity % Infinity),
    zeroDiv: Number.isNaN(5 % 0),
    negZeroDiv: Number.isNaN(-5 % -0),
    infRightPos: 5 % Infinity,
    infRightNeg: -5 % Infinity,
    negInfRightPos: 5 % -Infinity,
    negInfRightNeg: -5 % -Infinity,
    zeroByInf: 0 % Infinity,
    assignInf: x,
    assignNegInf: y,
    assignZeroNan: Number.isNaN(z),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['nanLeft'], isTrue);
      expect(res['nanRight'], isTrue);
      expect(res['infLeft'], isTrue);
      expect(res['negInfLeft'], isTrue);
      expect(res['infBoth'], isTrue);
      expect(res['zeroDiv'], isTrue);
      expect(res['negZeroDiv'], isTrue);
      expect(res['infRightPos'], 5);
      expect(res['infRightNeg'], -5);
      expect(res['negInfRightPos'], 5);
      expect(res['negInfRightNeg'], -5);
      expect(res['zeroByInf'], 0);
      expect(res['assignInf'], 7);
      expect(res['assignNegInf'], -7);
      expect(res['assignZeroNan'], isTrue);
    });
  });

  group('R35-A2: Array.prototype.includes / indexOf / lastIndexOf', () {
    test('includes uses SameValueZero (NaN) and resolves fromIndex per ECMA-262', () async {
      final engine = _createEngine('''
export function run() {
  const arr = [10, NaN, 20, 10];
  return {
    nanFound: [NaN].includes(NaN),
    nanFrom1: arr.includes(NaN, 1),
    nanFrom2: arr.includes(NaN, 2),
    negZeroEq: [-0].includes(0),
    fromPosHit: arr.includes(10, 2),
    fromPosMiss: arr.includes(20, 3),
    fromNegHit: arr.includes(10, -1),
    fromNegMiss: arr.includes(20, -1),
    fromNegClamp: arr.includes(10, -100),
    fromFracPos: arr.includes(20, 2.9),
    fromFracNeg: arr.includes(NaN, -3.9),
    fromInf: arr.includes(10, Infinity),
    fromNegInf: arr.includes(10, -Infinity),
    fromNan: arr.includes(10, NaN),
    fromOob: arr.includes(10, 4),
    emptyArr: [].includes(10, 0),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['nanFound'], isTrue);
      expect(res['nanFrom1'], isTrue);
      expect(res['nanFrom2'], isFalse);
      expect(res['negZeroEq'], isTrue);
      expect(res['fromPosHit'], isTrue);
      expect(res['fromPosMiss'], isFalse);
      expect(res['fromNegHit'], isTrue);
      expect(res['fromNegMiss'], isFalse);
      expect(res['fromNegClamp'], isTrue);
      expect(res['fromFracPos'], isTrue);
      expect(res['fromFracNeg'], isTrue);
      expect(res['fromInf'], isFalse);
      expect(res['fromNegInf'], isTrue);
      expect(res['fromNan'], isTrue);
      expect(res['fromOob'], isFalse);
      expect(res['emptyArr'], isFalse);
    });

    test('indexOf uses strict equality and resolves fromIndex per ECMA-262', () async {
      final engine = _createEngine('''
export function run() {
  const arr = ['a', 'b', 'a', 'c', 'a'];
  return {
    nanNotFound: [NaN].indexOf(NaN),
    basic: arr.indexOf('a'),
    fromPos1: arr.indexOf('a', 1),
    fromPos3: arr.indexOf('a', 3),
    fromOob: arr.indexOf('a', 5),
    fromNeg1: arr.indexOf('a', -1),
    fromNeg3: arr.indexOf('a', -3),
    fromNegClamp: arr.indexOf('a', -99),
    fromFrac: arr.indexOf('a', 1.9),
    fromInf: arr.indexOf('a', Infinity),
    fromNegInf: arr.indexOf('a', -Infinity),
    fromNan: arr.indexOf('a', NaN),
    emptyArr: [].indexOf('a', 0),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['nanNotFound'], -1);
      expect(res['basic'], 0);
      expect(res['fromPos1'], 2);
      expect(res['fromPos3'], 4);
      expect(res['fromOob'], -1);
      expect(res['fromNeg1'], 4);
      expect(res['fromNeg3'], 2);
      expect(res['fromNegClamp'], 0);
      expect(res['fromFrac'], 2);
      expect(res['fromInf'], -1);
      expect(res['fromNegInf'], 0);
      expect(res['fromNan'], 0);
      expect(res['emptyArr'], -1);
    });

    test('lastIndexOf uses strict equality and resolves fromIndex per ECMA-262', () async {
      final engine = _createEngine('''
export function run() {
  const arr = ['a', 'b', 'a', 'c', 'a'];
  return {
    nanNotFound: [NaN].lastIndexOf(NaN),
    omitted: arr.lastIndexOf('a'),
    fromPos3: arr.lastIndexOf('a', 3),
    fromPos1: arr.lastIndexOf('a', 1),
    fromPos0Hit: arr.lastIndexOf('a', 0),
    fromPos0Miss: arr.lastIndexOf('b', 0),
    fromOobPos: arr.lastIndexOf('a', 99),
    fromNeg1: arr.lastIndexOf('a', -1),
    fromNeg2: arr.lastIndexOf('a', -2),
    fromNeg5: arr.lastIndexOf('a', -5),
    fromNegFracHit0: ['x', 'y', 'z'].lastIndexOf('x', -3.9),
    fromNegOob: arr.lastIndexOf('a', -6),
    fromNegInf: arr.lastIndexOf('a', -Infinity),
    fromPosInf: arr.lastIndexOf('a', Infinity),
    fromNanHit: arr.lastIndexOf('a', NaN),
    fromNanMiss: arr.lastIndexOf('b', NaN),
    fromUndefHit: arr.lastIndexOf('a', undefined),
    fromUndefMiss: arr.lastIndexOf('b', undefined),
    emptyArr: [].lastIndexOf('a'),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['nanNotFound'], -1);
      expect(res['omitted'], 4);
      expect(res['fromPos3'], 2);
      expect(res['fromPos1'], 0);
      expect(res['fromPos0Hit'], 0);
      expect(res['fromPos0Miss'], -1);
      expect(res['fromOobPos'], 4);
      expect(res['fromNeg1'], 4);
      expect(res['fromNeg2'], 2);
      expect(res['fromNeg5'], 0);
      expect(res['fromNegFracHit0'], 0);
      expect(res['fromNegOob'], -1);
      expect(res['fromNegInf'], -1);
      expect(res['fromPosInf'], 4);
      expect(res['fromNanHit'], 0);
      expect(res['fromNanMiss'], -1);
      expect(res['fromUndefHit'], 0);
      expect(res['fromUndefMiss'], -1);
      expect(res['emptyArr'], -1);
    });
  });

  group('R35-A2: String.prototype.includes / startsWith / endsWith', () {
    test('String.prototype.includes supports second parameter position', () async {
      final engine = _createEngine('''
export function run() {
  const s = 'hello world';
  return {
    basic: s.includes('hello'),
    pos0: s.includes('hello', 0),
    pos1Miss: s.includes('hello', 1),
    pos6Hit: s.includes('world', 6),
    pos7Miss: s.includes('world', 7),
    posNeg: s.includes('hello', -5),
    posInf: s.includes('d', Infinity),
    posNegInf: s.includes('h', -Infinity),
    posNan: s.includes('h', NaN),
    emptyAtOob: s.includes('', 100),
    posFrac: s.includes('world', 6.9),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['basic'], isTrue);
      expect(res['pos0'], isTrue);
      expect(res['pos1Miss'], isFalse);
      expect(res['pos6Hit'], isTrue);
      expect(res['pos7Miss'], isFalse);
      expect(res['posNeg'], isTrue);
      expect(res['posInf'], isFalse);
      expect(res['posNegInf'], isTrue);
      expect(res['posNan'], isTrue);
      expect(res['emptyAtOob'], isTrue);
      expect(res['posFrac'], isTrue);
    });

    test('throws TypeError when RegExp or _ScRegExp is passed to includes/startsWith/endsWith', () async {
      final engine = _createEngine(
        '''
function catchErrorName(fn) {
  try {
    fn();
    return 'NO_ERROR';
  } catch (e) {
    return e && e.name ? e.name : String(e);
  }
}

export function run() {
  const reLit = /hello/;
  const reCtor = new RegExp('world');
  return {
    incLit: catchErrorName(() => 'hello world'.includes(reLit)),
    incCtor: catchErrorName(() => 'hello world'.includes(reCtor)),
    incHost: catchErrorName(() => 'hello world'.includes(hostRegex)),
    startsLit: catchErrorName(() => 'hello world'.startsWith(reLit)),
    startsCtor: catchErrorName(() => 'hello world'.startsWith(reCtor)),
    startsHost: catchErrorName(() => 'hello world'.startsWith(hostRegex)),
    endsLit: catchErrorName(() => 'hello world'.endsWith(reLit)),
    endsCtor: catchErrorName(() => 'hello world'.endsWith(reCtor)),
    endsHost: catchErrorName(() => 'hello world'.endsWith(hostRegex)),
  };
}
''',
        hostBindings: <String, Object?>{'hostRegex': RegExp('hello')},
      );
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['incLit'], 'TypeError');
      expect(res['incCtor'], 'TypeError');
      expect(res['incHost'], 'TypeError');
      expect(res['startsLit'], 'TypeError');
      expect(res['startsCtor'], 'TypeError');
      expect(res['startsHost'], 'TypeError');
      expect(res['endsLit'], 'TypeError');
      expect(res['endsCtor'], 'TypeError');
      expect(res['endsHost'], 'TypeError');
    });
  });

  group('R35-A2: in operator for List and _ScProxy', () {
    test('supports List length and valid non-negative indices', () async {
      final engine = _createEngine('''
export function run() {
  const arr = ['x', 'y'];
  const empty = [];
  return {
    idx0: 0 in arr,
    strIdx0: '0' in arr,
    idx1: 1 in arr,
    idxOob: 2 in arr,
    idxNeg: -1 in arr,
    strIdxNeg: '-1' in arr,
    idxFloat: 0.5 in arr,
    lenProp: 'length' in arr,
    emptyLenProp: 'length' in empty,
    emptyIdx0: 0 in empty,
    missingProp: 'foo' in arr,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['idx0'], isTrue);
      expect(res['strIdx0'], isTrue);
      expect(res['idx1'], isTrue);
      expect(res['idxOob'], isFalse);
      expect(res['idxNeg'], isFalse);
      expect(res['strIdxNeg'], isFalse);
      expect(res['idxFloat'], isFalse);
      expect(res['lenProp'], isTrue);
      expect(res['emptyLenProp'], isTrue);
      expect(res['emptyIdx0'], isFalse);
      expect(res['missingProp'], isFalse);
    });

    test('supports _ScProxy delegating to target object/array, has trap, and revoked proxy', () async {
      final engine = _createEngine('''
export function run() {
  const objProxy = new Proxy({ a: 1, b: undefined }, {});
  const arrProxy = new Proxy([10, 20], {});
  const nestedProxy = new Proxy(objProxy, {});
  const trapProxy = new Proxy({ secret: 1, pub: 2 }, {
    has(target, key) {
      if (key === 'secret') return false;
      return key in target;
    },
  });
  const revocable = Proxy.revocable({ k: 1 }, {});
  const beforeRevoke = 'k' in revocable.proxy;
  revocable.revoke();
  let revokedError = 'NO_ERROR';
  try {
    'k' in revocable.proxy;
  } catch (e) {
    revokedError = e && e.name ? e.name : String(e);
  }
  return {
    objHit: 'a' in objProxy,
    objUndefHit: 'b' in objProxy,
    objMiss: 'c' in objProxy,
    arrIdx0: 0 in arrProxy,
    arrLen: 'length' in arrProxy,
    arrOob: 2 in arrProxy,
    nestedHit: 'a' in nestedProxy,
    nestedMiss: 'z' in nestedProxy,
    trapHidden: 'secret' in trapProxy,
    trapVisible: 'pub' in trapProxy,
    beforeRevoke,
    revokedError,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['objHit'], isTrue);
      expect(res['objUndefHit'], isTrue);
      expect(res['objMiss'], isFalse);
      expect(res['arrIdx0'], isTrue);
      expect(res['arrLen'], isTrue);
      expect(res['arrOob'], isFalse);
      expect(res['nestedHit'], isTrue);
      expect(res['nestedMiss'], isFalse);
      expect(res['trapHidden'], isFalse);
      expect(res['trapVisible'], isTrue);
      expect(res['beforeRevoke'], isTrue);
      expect(res['revokedError'], 'TypeError');
    });
  });
}
