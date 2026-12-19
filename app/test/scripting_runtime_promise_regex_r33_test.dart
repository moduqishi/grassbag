import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/ui_adapter/scripting_runtime.dart';

ScriptingEngine _createEngine(
  String code, {
  Map<String, Object?> Function(ScriptingEngine engine)? hostBindingsBuilder,
}) {
  return ScriptingEngine(
    files: <String, String>{'index.ts': code},
    entryFile: 'index.ts',
    hostBindingsBuilder: hostBindingsBuilder ?? (_) => const <String, Object?>{},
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
  group('R33-A2: Promise.reject, Promise.allSettled & Promise.any error unwrapping', () {
    test('Promise.reject returns synchronously, preserves null/empty reason, and avoids unhandled zone errors', () async {
      final engine = _createEngine('''
export async function run() {
  // Eagerly rejected promises left unawaited briefly should not crash Dart Zone
  const dangling = Promise.reject('ignored-dangling');
  const nullReject = Promise.reject(null);
  const emptyReject = Promise.reject();
  const objReject = Promise.reject({ code: 404, msg: 'not-found' });

  await Promise.resolve();

  let caughtNull = 'sentinel';
  try {
    await nullReject;
  } catch (e) {
    caughtNull = e;
  }

  let caughtEmpty = 'sentinel';
  try {
    await emptyReject;
  } catch (e) {
    caughtEmpty = e;
  }

  let caughtObj = null;
  try {
    await objReject;
  } catch (e) {
    caughtObj = e;
  }

  return {
    isDanglingTruthy: Boolean(dangling),
    caughtNull,
    caughtEmpty,
    caughtObj,
  };
}
''');
      addTearDown(engine.dispose);

      final result = await _runExport(engine, 'run') as Map;
      expect(result['isDanglingTruthy'], isTrue);
      expect(result['caughtNull'], isNull);
      expect(result['caughtEmpty'], isNull);
      expect(result['caughtObj'], <String, Object?>{'code': 404, 'msg': 'not-found'});
    });

    test('Promise.allSettled unwraps _JsThrown and ScriptingJsException reasons accurately', () async {
      final engine = _createEngine(
        '''
export async function run() {
  async function asyncThrow() {
    throw { kind: 'async-err', code: 500 };
  }

  const settled = await Promise.allSettled([
    Promise.resolve('ok'),
    Promise.reject('plain-reason'),
    Promise.reject(null),
    asyncThrow(),
    hostRejectWithJsException(),
  ]);
  return settled;
}
''',
        hostBindingsBuilder: (_) => <String, Object?>{
          'hostRejectWithJsException': ScriptingHostFunction.async((_) async {
            throw const ScriptingJsException(<String, Object?>{
              'kind': 'host-js-exception',
              'detail': 'unwrapped',
            });
          }),
        },
      );
      addTearDown(engine.dispose);

      final settled = await _runExport(engine, 'run') as List;
      expect(settled, hasLength(5));
      expect(settled[0], <String, Object?>{'status': 'fulfilled', 'value': 'ok'});
      expect(settled[1], <String, Object?>{'status': 'rejected', 'reason': 'plain-reason'});
      expect(settled[2], <String, Object?>{'status': 'rejected', 'reason': null});
      expect(settled[3], <String, Object?>{
        'status': 'rejected',
        'reason': <String, Object?>{'kind': 'async-err', 'code': 500},
      });
      expect(settled[4], <String, Object?>{
        'status': 'rejected',
        'reason': <String, Object?>{'kind': 'host-js-exception', 'detail': 'unwrapped'},
      });
      for (final item in settled) {
        final reason = (item as Map)['reason'];
        expect(reason?.toString(), isNot(contains('_JsThrown')));
      }
    });

    test('Promise.any unwraps _JsThrown and ScriptingJsException into AggregateError.errors', () async {
      final engine = _createEngine(
        '''
export async function run() {
  async function failAsync() {
    throw 'async-boom';
  }

  try {
    await Promise.any([
      Promise.reject('first-err'),
      Promise.reject(null),
      failAsync(),
      hostRejectWithJsException(),
    ]);
    return { rejected: false };
  } catch (e) {
    return {
      rejected: true,
      name: e.name,
      errors: e.errors,
    };
  }
}
''',
        hostBindingsBuilder: (_) => <String, Object?>{
          'hostRejectWithJsException': ScriptingHostFunction.async((_) async {
            throw const ScriptingJsException(<String, Object?>{'code': 'E_HOST'});
          }),
        },
      );
      addTearDown(engine.dispose);

      final result = await _runExport(engine, 'run') as Map;
      expect(result['rejected'], isTrue);
      expect(result['name'], 'AggregateError');
      expect(result['errors'], <Object?>[
        'first-err',
        null,
        'async-boom',
        <String, Object?>{'code': 'E_HOST'},
      ]);
    });
  });

  group('R33-A2: Regex literal validation & String.prototype.search / match', () {
    test('ScRegexLiteralExpr converts FormatException to JS SyntaxError and validates regex flags', () async {
      final engine = _createEngine('''
export function testValidLiteral() {
  const re = /hello\\s+(\\w+)/gi;
  return {
    source: re.source,
    flags: re.flags,
    matched: 'HELLO world'.match(re),
  };
}

export function testInvalidPatternLiteral() {
  try {
    const bad = /(unclosed/;
    return { threw: false, bad };
  } catch (e) {
    return { threw: true, name: e.name, message: e.message };
  }
}

export function testInvalidRangeLiteral() {
  try {
    const bad = /[z-a]/;
    return { threw: false, bad };
  } catch (e) {
    return { threw: true, name: e.name, message: e.message };
  }
}

export function testInvalidFlagsViaConstructor() {
  try {
    const bad = new RegExp('abc', 'z');
    return { threw: false, bad };
  } catch (e) {
    return { threw: true, name: e.name, message: e.message };
  }
}
''');
      addTearDown(engine.dispose);

      final valid = await _runExport(engine, 'testValidLiteral') as Map;
      expect(valid['flags'], 'gi');
      expect(valid['matched'], <Object?>['HELLO world']);

      final badPattern = await _runExport(engine, 'testInvalidPatternLiteral') as Map;
      expect(badPattern['threw'], isTrue);
      expect(badPattern['name'], 'SyntaxError');

      final badRange = await _runExport(engine, 'testInvalidRangeLiteral') as Map;
      expect(badRange['threw'], isTrue);
      expect(badRange['name'], 'SyntaxError');

      final badFlag = await _runExport(engine, 'testInvalidFlagsViaConstructor') as Map;
      expect(badFlag['threw'], isTrue);
      expect(badFlag['name'], 'SyntaxError');
    });

    test('String.prototype.search coerces via _toJsString and throws SyntaxError on invalid pattern', () async {
      final engine = _createEngine('''
export function run() {
  const numSearch = 'abc1def'.search(1.0);
  const nullSearch = 'abc'.search(null);
  const regexSearch = 'hello WORLD'.search(/world/i);

  let invalidError = null;
  try {
    'abc'.search('[');
  } catch (e) {
    invalidError = { name: e.name, message: e.message };
  }

  return { numSearch, nullSearch, regexSearch, invalidError };
}
''');
      addTearDown(engine.dispose);

      final result = await _runExport(engine, 'run') as Map;
      expect(result['numSearch'], 3);
      expect(result['nullSearch'], 0);
      expect(result['regexSearch'], 6);
      expect((result['invalidError'] as Map)['name'], 'SyntaxError');
    });

    test('String.prototype.match resets lastIndex for global RegExp, coerces via _toJsString, and throws SyntaxError on invalid pattern', () async {
      final engine = _createEngine('''
export function run() {
  const re = /a/g;
  re.exec('abaca'); // advances lastIndex to 1
  const lastIndexBefore = re.lastIndex;
  const globalMatches = 'abaca'.match(re);
  const lastIndexAfter = re.lastIndex;

  const numMatch = 'x2y'.match(2.0);
  const nullMatch = 'abc'.match(null);

  let invalidError = null;
  try {
    'abc'.match('(unclosed');
  } catch (e) {
    invalidError = { name: e.name, message: e.message };
  }

  return {
    lastIndexBefore,
    globalMatches,
    lastIndexAfter,
    numMatchFirst: numMatch ? numMatch[0] : null,
    nullMatchFirst: nullMatch ? nullMatch[0] : null,
    invalidError,
  };
}
''');
      addTearDown(engine.dispose);

      final result = await _runExport(engine, 'run') as Map;
      expect(result['lastIndexBefore'], 1);
      expect(result['globalMatches'], <Object?>['a', 'a', 'a']);
      expect(result['lastIndexAfter'], 0);
      expect(result['numMatchFirst'], '2');
      expect(result['nullMatchFirst'], '');
      expect((result['invalidError'] as Map)['name'], 'SyntaxError');
    });
  });

  group('R33-A2: Buffer.from base64 / base64url tolerant decoding', () {
    test('Buffer.from decodes base64 and base64url with whitespace, missing padding, and -/_ chars', () async {
      final engine = _createEngine('''
import { Buffer } from 'buffer';

export function run() {
  const dec = new TextDecoder();

  const stdPadded = dec.decode(Buffer.from('SGVsbG8=', 'base64'));
  const stdUnpadded = dec.decode(Buffer.from('SGVsbG8', 'base64'));
  const withWhitespace = dec.decode(Buffer.from('  SGVs\\n\\tbG8=  ', 'base64'));
  const twoPadMissing = dec.decode(Buffer.from('YQ', 'base64'));
  const partialPad = dec.decode(Buffer.from('YQ=', 'base64'));
  const emptyBuf = Buffer.from('   ', 'base64');

  // [0xFF, 0xEF] in base64 is '/+8=', in base64url without padding is '_-8'
  const urlBytes = Array.from(Buffer.from('_-8', 'base64url'));
  const urlPaddedBytes = Array.from(Buffer.from('_-8=', 'base64url'));
  const urlWithWhitespace = Array.from(Buffer.from(' _-8\\n ', 'base64url'));
  // base64 also tolerates -/_ characters
  const b64WithUrlChars = Array.from(Buffer.from('_-8', 'base64'));

  return {
    stdPadded,
    stdUnpadded,
    withWhitespace,
    twoPadMissing,
    partialPad,
    emptyLength: emptyBuf.length,
    urlBytes,
    urlPaddedBytes,
    urlWithWhitespace,
    b64WithUrlChars,
  };
}
''');
      addTearDown(engine.dispose);

      final result = await _runExport(engine, 'run') as Map;
      expect(result['stdPadded'], 'Hello');
      expect(result['stdUnpadded'], 'Hello');
      expect(result['withWhitespace'], 'Hello');
      expect(result['twoPadMissing'], 'a');
      expect(result['partialPad'], 'a');
      expect(result['emptyLength'], 0);
      expect(result['urlBytes'], <Object?>[0xFF, 0xEF]);
      expect(result['urlPaddedBytes'], <Object?>[0xFF, 0xEF]);
      expect(result['urlWithWhitespace'], <Object?>[0xFF, 0xEF]);
      expect(result['b64WithUrlChars'], <Object?>[0xFF, 0xEF]);
    });

    test('Buffer.from throws catchable JS TypeError instead of Dart FormatException on invalid input', () async {
      final engine = _createEngine('''
import { Buffer } from 'buffer';

function captureError(fn) {
  try {
    fn();
    return { threw: false };
  } catch (e) {
    return { threw: true, name: e.name, message: e.message };
  }
}

export function run() {
  return {
    invalidChars: captureError(() => Buffer.from('!!!not-base64!!!', 'base64')),
    badLengthMod4Eq1: captureError(() => Buffer.from('abcde', 'base64')),
    onlyPadding: captureError(() => Buffer.from('==', 'base64')),
    tooMuchPadding: captureError(() => Buffer.from('a===', 'base64')),
    embeddedPadding: captureError(() => Buffer.from('ab=cd', 'base64url')),
    invalidUrlChars: captureError(() => Buffer.from('bad*url', 'base64url')),
  };
}
''');
      addTearDown(engine.dispose);

      final result = await _runExport(engine, 'run') as Map;
      for (final entry in result.entries) {
        final err = entry.value as Map;
        expect(err['threw'], isTrue, reason: 'Expected ${entry.key} to throw');
        expect(err['name'], 'TypeError', reason: 'Expected TypeError for ${entry.key}');
      }
    });
  });
}
