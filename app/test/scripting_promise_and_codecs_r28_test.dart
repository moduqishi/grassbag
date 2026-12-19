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
  group('R28-A1: Promise concurrency semantics, withResolvers & AggregateError', () {
    test('Promise.all listens concurrently, fails fast on first rejection, and preserves order', () async {
      final engine = _createBareEngine('''
export async function runFailFast() {
  const never = new Promise(() => {});
  const fastReject = Promise.reject('boom-fast');
  const events = [];
  try {
    await Promise.all([never, fastReject]);
    return { rejected: false };
  } catch (e) {
    events.push('caught:' + e);
    return { rejected: true, reason: e, events };
  }
}

export async function runOrdered() {
  const d1 = Promise.withResolvers();
  const d2 = Promise.withResolvers();
  const order = [];
  const allP = Promise.all([d1.promise, 'sync-mid', d2.promise]);
  d2.promise.then(() => order.push('d2'));
  d1.promise.then(() => order.push('d1'));
  d2.resolve('second');
  d1.resolve('first');
  const values = await allP;
  const empty = await Promise.all([]);
  return { values, order, empty };
}
''');
      addTearDown(engine.dispose);

      final failFast = await _runExport(engine, 'runFailFast') as Map;
      expect(failFast['rejected'], isTrue);
      expect(failFast['reason'], 'boom-fast');

      final ordered = await _runExport(engine, 'runOrdered') as Map;
      expect(ordered['values'], ['first', 'sync-mid', 'second']);
      expect(ordered['order'], ['d2', 'd1']);
      expect(ordered['empty'], isEmpty);
    });

    test('Promise.allSettled listens concurrently without serial blocking and preserves order', () async {
      final engine = _createBareEngine('''
export async function run() {
  const d1 = Promise.withResolvers();
  const d2 = Promise.withResolvers();
  const settledLog = [];

  const p = Promise.allSettled([
    d1.promise.then((v) => { settledLog.push('p1'); return v; }),
    d2.promise.catch((e) => { settledLog.push('p2'); throw e; }),
    'plain',
  ]);

  // Settle second promise before first to prove concurrent listening
  d2.reject('err-2');
  await Promise.resolve();
  d1.resolve('ok-1');

  const results = await p;
  const empty = await Promise.allSettled([]);
  return { results, settledLog, empty };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      final results = res['results'] as List;
      expect(results.length, 3);
      expect(results[0], {'status': 'fulfilled', 'value': 'ok-1'});
      expect(results[1], {'status': 'rejected', 'reason': 'err-2'});
      expect(results[2], {'status': 'fulfilled', 'value': 'plain'});
      expect(res['settledLog'], ['p2', 'p1']);
      expect(res['empty'], isEmpty);
    });

    test('Promise.any races concurrently and rejects with standard AggregateError when all fail', () async {
      final engine = _createBareEngine('''
export async function runFastFulfill() {
  const never = new Promise(() => {});
  const fastReject = Promise.reject('early-err');
  const dOk = Promise.withResolvers();
  const raceP = Promise.any([never, fastReject, dOk.promise]);
  dOk.resolve('winner');
  return await raceP;
}

export async function runAllReject() {
  const d1 = Promise.withResolvers();
  const d2 = Promise.withResolvers();
  const anyP = Promise.any([d1.promise, d2.promise]);
  // Reject in reverse order to verify AggregateError.errors preserves input order
  d2.reject('e2');
  d1.reject('e1');
  try {
    await anyP;
    return { rejected: false };
  } catch (err) {
    return {
      rejected: true,
      name: err.name,
      isAgg: err instanceof AggregateError,
      isErr: err instanceof Error,
      errors: err.errors,
    };
  }
}

export async function runEmpty() {
  try {
    await Promise.any([]);
    return { rejected: false };
  } catch (err) {
    return {
      rejected: true,
      name: err.name,
      isAgg: err instanceof AggregateError,
      errors: err.errors,
    };
  }
}
''');
      addTearDown(engine.dispose);

      expect(await _runExport(engine, 'runFastFulfill'), 'winner');

      final allRej = await _runExport(engine, 'runAllReject') as Map;
      expect(allRej['rejected'], isTrue);
      expect(allRej['name'], 'AggregateError');
      expect(allRej['isAgg'], isTrue);
      expect(allRej['isErr'], isTrue);
      expect(allRej['errors'], ['e1', 'e2']);

      final empty = await _runExport(engine, 'runEmpty') as Map;
      expect(empty['rejected'], isTrue);
      expect(empty['name'], 'AggregateError');
      expect(empty['isAgg'], isTrue);
      expect(empty['errors'], isEmpty);
    });

    test('Promise.race([]) returns a permanently pending Promise and non-empty races cleanly', () async {
      final engine = _createBareEngine('''
export async function run() {
  let emptySettled = false;
  const emptyRace = Promise.race([]);
  emptyRace.then(
    () => { emptySettled = true; },
    () => { emptySettled = true; },
  );

  // Race emptyRace against an immediately resolved promise
  const fallback = await Promise.race([emptyRace, Promise.resolve('fallback-won')]);
  await Promise.resolve();

  // Losing rejection after winner should not crash
  const dSlow = Promise.withResolvers();
  const win = await Promise.race([Promise.resolve('fast-win'), dSlow.promise]);
  dSlow.reject('late-loss');
  await Promise.resolve();

  return { emptySettled, fallback, win };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['emptySettled'], isFalse);
      expect(res['fallback'], 'fallback-won');
      expect(res['win'], 'fast-win');
    });

    test('Promise.withResolvers() and global AggregateError constructor work per ES2024', () async {
      final engine = _createBareEngine('''
export async function run() {
  const { promise: p1, resolve: r1, reject: j1 } = Promise.withResolvers();
  r1('val-1');
  r1('ignored-2');
  j1('ignored-err');
  const v1 = await p1;

  const { promise: p2, reject: j2 } = Promise.withResolvers();
  j2('err-2');
  let caught2 = null;
  try {
    await p2;
  } catch (e) {
    caught2 = e;
  }

  const agg1 = new AggregateError(['a', 'b'], 'two failures');
  const agg2 = AggregateError(['c'], 'called without new');

  return {
    v1,
    caught2,
    agg1Name: agg1.name,
    agg1Msg: agg1.message,
    agg1Errors: agg1.errors,
    agg1IsAgg: agg1 instanceof AggregateError,
    agg1IsErr: agg1 instanceof Error,
    agg2Name: agg2.name,
    agg2Errors: agg2.errors,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['v1'], 'val-1');
      expect(res['caught2'], 'err-2');
      expect(res['agg1Name'], 'AggregateError');
      expect(res['agg1Msg'], 'two failures');
      expect(res['agg1Errors'], ['a', 'b']);
      expect(res['agg1IsAgg'], isTrue);
      expect(res['agg1IsErr'], isTrue);
      expect(res['agg2Name'], 'AggregateError');
      expect(res['agg2Errors'], ['c']);
    });
  });

  group('R28-A1: TextDecoder (ArrayBuffer/DataView/encodings/fatal) & TextEncoder.encodeInto', () {
    test('TextDecoder decodes Uint8Array, ArrayBuffer, and DataView slices', () async {
      final engine = _createBareEngine('''
export function run() {
  const dec = new TextDecoder();
  const u8 = new TextEncoder().encode('Hello World');
  const fromU8 = dec.decode(u8);

  // ArrayBuffer written via DataView
  const ab = new ArrayBuffer(6);
  const fullView = new DataView(ab);
  const word = [0x47, 0x72, 0x61, 0x73, 0x73, 0x21]; // "Grass!"
  for (let i = 0; i < word.length; i++) {
    fullView.setUint8(i, word[i]);
  }
  const fromAb = dec.decode(ab);
  const sliceView = new DataView(ab, 1, 4); // "rass"
  const fromSliceView = dec.decode(sliceView);

  // Raw internal-marker objects (__gb_array_buffer__ and __gb_data_view__)
  const fromRawAb = dec.decode({ __gb_array_buffer__: [65, 66, 67] });
  const fromRawDv = dec.decode({
    __gb_data_view__: [88, 72, 105, 89],
    byteOffset: 1,
    byteLength: 2,
  });

  return {
    fromU8,
    fromAb,
    fromSliceView,
    fromRawAb,
    fromRawDv,
    abIsView: ArrayBuffer.isView(ab),
    u8IsView: ArrayBuffer.isView(u8),
    dvIsView: ArrayBuffer.isView(sliceView),
    isAb: ab instanceof ArrayBuffer,
    isDv: sliceView instanceof DataView,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['fromU8'], 'Hello World');
      expect(res['fromAb'], 'Grass!');
      expect(res['fromSliceView'], 'rass');
      expect(res['fromRawAb'], 'ABC');
      expect(res['fromRawDv'], 'Hi');
      expect(res['abIsView'], isFalse);
      expect(res['u8IsView'], isTrue);
      expect(res['dvIsView'], isTrue);
      expect(res['isAb'], isTrue);
      expect(res['isDv'], isTrue);
    });

    test('TextDecoder supports utf-8, latin1/iso-8859-1, ascii, and fatal: true TypeError', () async {
      final engine = _createBareEngine('''
export function run() {
  const latinBytes = new Uint8Array([0x43, 0x61, 0x66, 0xE9]); // "Café" in ISO-8859-1
  const latin1Text = new TextDecoder('latin1').decode(latinBytes);
  const isoText = new TextDecoder('iso-8859-1').decode(latinBytes);

  const asciiOk = new TextDecoder('ascii').decode(new Uint8Array([0x4F, 0x4B]));
  let asciiFatalName = null;
  try {
    new TextDecoder('ascii', { fatal: true }).decode(new Uint8Array([0x41, 0x80]));
  } catch (e) {
    asciiFatalName = e.name;
  }

  const invalidUtf8 = new Uint8Array([0xFF, 0xFE]);
  const nonFatalUtf8 = new TextDecoder('utf-8').decode(invalidUtf8);
  let utf8FatalName = null;
  let utf8FatalIsErr = false;
  try {
    new TextDecoder('utf-8', { fatal: true }).decode(invalidUtf8);
  } catch (e) {
    utf8FatalName = e.name;
    utf8FatalIsErr = e instanceof Error;
  }

  let badEncodingName = null;
  try {
    new TextDecoder('not-a-real-encoding');
  } catch (e) {
    badEncodingName = e.name;
  }

  // BOM handling
  const withBom = new Uint8Array([0xEF, 0xBB, 0xBF, 0x41]);
  const stripBom = new TextDecoder('utf-8').decode(withBom);
  const keepBom = new TextDecoder('utf-8', { ignoreBOM: true }).decode(withBom);

  return {
    latin1Text,
    isoText,
    asciiOk,
    asciiFatalName,
    nonFatalUtf8,
    utf8FatalName,
    utf8FatalIsErr,
    badEncodingName,
    stripBom,
    keepBomLen: keepBom.length,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['latin1Text'], 'Café');
      expect(res['isoText'], 'Café');
      expect(res['asciiOk'], 'OK');
      expect(res['asciiFatalName'], 'TypeError');
      expect(res['nonFatalUtf8'], '\uFFFD\uFFFD');
      expect(res['utf8FatalName'], 'TypeError');
      expect(res['utf8FatalIsErr'], isTrue);
      expect(res['badEncodingName'], 'RangeError');
      expect(res['stripBom'], 'A');
      expect(res['keepBomLen'], 2);
    });

    test('TextEncoder.encodeInto handles ASCII, multibyte UTF-8, surrogate pairs, and truncation safely', () async {
      final engine = _createBareEngine('''
export function run() {
  const enc = new TextEncoder();
  const dec = new TextDecoder();

  // "A€😀" = 1 + 3 + 4 = 8 UTF-8 bytes, 1 + 1 + 2 = 4 UTF-16 code units
  const fullDest = new Uint8Array(10);
  const fullRes = enc.encodeInto('A€😀', fullDest);
  const fullDecoded = dec.decode(fullDest.subarray(0, fullRes.written));

  // Truncated at 5 bytes: 'A' (1) + '€' (3) = 4 bytes fit; '😀' (4) does not fit
  const smallDest = new Uint8Array([9, 9, 9, 9, 9]);
  const smallRes = enc.encodeInto('A€😀', smallDest);
  const smallDecoded = dec.decode(smallDest.subarray(0, smallRes.written));
  const untouchedTail = smallDest[4];

  let invalidDestErr = null;
  try {
    enc.encodeInto('hi', 'not-a-uint8array');
  } catch (e) {
    invalidDestErr = e.name;
  }

  return {
    fullRes,
    fullDecoded,
    smallRes,
    smallDecoded,
    untouchedTail,
    invalidDestErr,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['fullRes'], {'read': 4, 'written': 8});
      expect(res['fullDecoded'], 'A€😀');
      expect(res['smallRes'], {'read': 2, 'written': 4});
      expect(res['smallDecoded'], 'A€');
      expect(res['untouchedTail'], 9);
      expect(res['invalidDestErr'], 'TypeError');
    });
  });

  group('R28-A1: btoa, atob, decodeURIComponent/decodeURI, and URL.canParse/URL.parse', () {
    test('btoa enforces Latin-1 and atob handles whitespace, unpadded Base64, and invalid input', () async {
      final engine = _createBareEngine('''
export function run() {
  const encoded = btoa('Hello');
  const latin1Str = String.fromCharCode(0, 127, 128, 255);
  const latin1B64 = btoa(latin1Str);
  const latin1RoundTrip = atob(latin1B64);

  let btoaErrName = null;
  try {
    btoa('你好');
  } catch (e) {
    btoaErrName = e.name;
  }

  const unpadded = atob('SGVsbG8');
  const withWhitespace = atob('  SGVs\\n\\tbG8 \\r' + String.fromCharCode(12) + ' ');
  const shortUnpadded = atob('YQ');

  let atobBadCharsErr = null;
  try {
    atob('@@@!');
  } catch (e) {
    atobBadCharsErr = e.name;
  }

  let atobBadLenErr = null;
  try {
    atob('A');
  } catch (e) {
    atobBadLenErr = e.name;
  }

  return {
    encoded,
    latin1Codes: [
      latin1RoundTrip.charCodeAt(0),
      latin1RoundTrip.charCodeAt(1),
      latin1RoundTrip.charCodeAt(2),
      latin1RoundTrip.charCodeAt(3),
    ],
    btoaErrName,
    unpadded,
    withWhitespace,
    shortUnpadded,
    atobBadCharsErr,
    atobBadLenErr,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['encoded'], 'SGVsbG8=');
      expect(res['latin1Codes'], [0, 127, 128, 255]);
      expect(res['btoaErrName'], 'InvalidCharacterError');
      expect(res['unpadded'], 'Hello');
      expect(res['withWhitespace'], 'Hello');
      expect(res['shortUnpadded'], 'a');
      expect(res['atobBadCharsErr'], 'InvalidCharacterError');
      expect(res['atobBadLenErr'], 'InvalidCharacterError');
    });

    test('decodeURIComponent and decodeURI convert malformed sequences to URIError', () async {
      final engine = _createBareEngine('''
export function run() {
  const okComp = decodeURIComponent('hello%20%E4%B8%96%E7%95%8C');
  const okUri = decodeURI('https://example.com/a%20b?x=1');

  let compErrName = null;
  let compIsErr = false;
  try {
    decodeURIComponent('%E0%A4%A');
  } catch (e) {
    compErrName = e.name;
    compIsErr = e instanceof Error;
  }

  let uriErrName = null;
  try {
    decodeURI('%ZZ');
  } catch (e) {
    uriErrName = e.name;
  }

  return { okComp, okUri, compErrName, compIsErr, uriErrName };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['okComp'], 'hello 世界');
      expect(res['okUri'], 'https://example.com/a b?x=1');
      expect(res['compErrName'], 'URIError');
      expect(res['compIsErr'], isTrue);
      expect(res['uriErrName'], 'URIError');
    });

    test('URL.canParse and URL.parse implement WHATWG static URL parsing', () async {
      final engine = _createBareEngine('''
export function run() {
  const canAbs = URL.canParse('https://grassbag.app/path?q=1');
  const canRelNoBase = URL.canParse('/relative/path');
  const canRelWithBase = URL.canParse('/relative/path?x=2', 'https://grassbag.app/base/');
  const canRelWithUrlBase = URL.canParse('sub', new URL('https://grassbag.app/a/'));
  const canBadBase = URL.canParse('/path', 'not-a-base');
  const canBadSyntax = URL.canParse('http://[::1');
  const canEmptyHost = URL.canParse('https://');
  const canEmpty = URL.canParse('');

  const parsedAbs = URL.parse('https://grassbag.app:8443/v1/items?k=v#top');
  const parsedRel = URL.parse('/v2/data', 'https://grassbag.app');
  const parsedInvalid = URL.parse('/no-base');
  const parsedMalformed = URL.parse('http://[::1');

  let ctorErrName = null;
  try {
    new URL('/missing-base');
  } catch (e) {
    ctorErrName = e.name;
  }

  return {
    canAbs,
    canRelNoBase,
    canRelWithBase,
    canRelWithUrlBase,
    canBadBase,
    canBadSyntax,
    canEmptyHost,
    canEmpty,
    parsedAbsIsUrl: parsedAbs instanceof URL,
    parsedAbsHref: parsedAbs ? parsedAbs.href : null,
    parsedAbsPort: parsedAbs ? parsedAbs.port : null,
    parsedRelHref: parsedRel ? parsedRel.href : null,
    parsedInvalid,
    parsedMalformed,
    ctorErrName,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['canAbs'], isTrue);
      expect(res['canRelNoBase'], isFalse);
      expect(res['canRelWithBase'], isTrue);
      expect(res['canRelWithUrlBase'], isTrue);
      expect(res['canBadBase'], isFalse);
      expect(res['canBadSyntax'], isFalse);
      expect(res['canEmptyHost'], isFalse);
      expect(res['canEmpty'], isFalse);
      expect(res['parsedAbsIsUrl'], isTrue);
      expect(res['parsedAbsHref'], 'https://grassbag.app:8443/v1/items?k=v#top');
      expect(res['parsedAbsPort'], '8443');
      expect(res['parsedRelHref'], 'https://grassbag.app/v2/data');
      expect(res['parsedInvalid'], isNull);
      expect(res['parsedMalformed'], isNull);
      expect(res['ctorErrName'], 'TypeError');
    });
  });
}
