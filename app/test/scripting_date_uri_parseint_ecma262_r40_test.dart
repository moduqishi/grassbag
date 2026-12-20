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
  group('R40-A2 (1): Date out-of-bounds crash protection', () {
    test('Date.UTC and new Date return NaN / Invalid Date on 1e20 and out-of-range years without throwing', () async {
      final engine = _createBareEngine('''
export function run() {
  const utcHugeYear = Date.UTC(1e20, 0);
  const utcNegHugeYear = Date.UTC(-1e20, 0);
  const utcHugeMonth = Date.UTC(2024, 1e20);
  const utcHugeMs = Date.UTC(2024, 0, 1, 0, 0, 0, 1e20);
  const utcOutYearPos = Date.UTC(300000, 0);
  const utcOutYearNeg = Date.UTC(-300000, 0);
  const utcJustOverMax = Date.UTC(1970, 0, 1, 0, 0, 0, 8640000000000001);
  const utcExactMax = Date.UTC(1970, 0, 1, 0, 0, 0, 8640000000000000);
  const utcExactMin = Date.UTC(1970, 0, 1, 0, 0, 0, -8640000000000000);
  const utcRollover = Date.UTC(2024, 13, 1);
  const utcTwoDigit = Date.UTC(99, 0, 1);

  const dHugeMs = new Date(1e20);
  const dNegHugeMs = new Date(-1e20);
  const dOverMaxMs = new Date(8640000000000001);
  const dUnderMinMs = new Date(-8640000000000001);
  const dHugeYear = new Date(1e20, 0);
  const dOutYearPos = new Date(300000, 0);
  const dOutYearNeg = new Date(-300000, 0);
  const dHugeMonth = new Date(2024, 1e20);
  const dHugeCompMs = new Date(2024, 0, 1, 0, 0, 0, 1e20);
  const dExactMax = new Date(8640000000000000);

  return {
    utcHugeYearNaN: Number.isNaN(utcHugeYear),
    utcNegHugeYearNaN: Number.isNaN(utcNegHugeYear),
    utcHugeMonthNaN: Number.isNaN(utcHugeMonth),
    utcHugeMsNaN: Number.isNaN(utcHugeMs),
    utcOutYearPosNaN: Number.isNaN(utcOutYearPos),
    utcOutYearNegNaN: Number.isNaN(utcOutYearNeg),
    utcJustOverMaxNaN: Number.isNaN(utcJustOverMax),
    utcExactMax,
    utcExactMin,
    utcRollover,
    utcTwoDigit,
    dHugeMsNaN: Number.isNaN(dHugeMs.getTime()),
    dHugeMsStr: dHugeMs.toString(),
    dNegHugeMsNaN: Number.isNaN(dNegHugeMs.getTime()),
    dOverMaxMsNaN: Number.isNaN(dOverMaxMs.getTime()),
    dUnderMinMsNaN: Number.isNaN(dUnderMinMs.getTime()),
    dHugeYearNaN: Number.isNaN(dHugeYear.getTime()),
    dOutYearPosNaN: Number.isNaN(dOutYearPos.getTime()),
    dOutYearNegNaN: Number.isNaN(dOutYearNeg.getTime()),
    dHugeMonthNaN: Number.isNaN(dHugeMonth.getTime()),
    dHugeCompMsNaN: Number.isNaN(dHugeCompMs.getTime()),
    dExactMaxMs: dExactMax.getTime(),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['utcHugeYearNaN'], isTrue);
      expect(res['utcNegHugeYearNaN'], isTrue);
      expect(res['utcHugeMonthNaN'], isTrue);
      expect(res['utcHugeMsNaN'], isTrue);
      expect(res['utcOutYearPosNaN'], isTrue);
      expect(res['utcOutYearNegNaN'], isTrue);
      expect(res['utcJustOverMaxNaN'], isTrue);
      expect(res['utcExactMax'], 8640000000000000);
      expect(res['utcExactMin'], -8640000000000000);
      expect(res['utcRollover'], DateTime.utc(2025, 2, 1).millisecondsSinceEpoch);
      expect(res['utcTwoDigit'], DateTime.utc(1999, 1, 1).millisecondsSinceEpoch);
      expect(res['dHugeMsNaN'], isTrue);
      expect(res['dHugeMsStr'], 'Invalid Date');
      expect(res['dNegHugeMsNaN'], isTrue);
      expect(res['dOverMaxMsNaN'], isTrue);
      expect(res['dUnderMinMsNaN'], isTrue);
      expect(res['dHugeYearNaN'], isTrue);
      expect(res['dOutYearPosNaN'], isTrue);
      expect(res['dOutYearNegNaN'], isTrue);
      expect(res['dHugeMonthNaN'], isTrue);
      expect(res['dHugeCompMsNaN'], isTrue);
      expect(res['dExactMaxMs'], 8640000000000000);
    });

    test('Date mutator setters return NaN and become Invalid Date on 1e20 or out-of-range components', () async {
      final engine = _createBareEngine('''
export function run() {
  const d1 = new Date(Date.UTC(2024, 0, 1));
  const rSetTime = d1.setTime(1e20);

  const d2 = new Date(Date.UTC(2024, 0, 1));
  const rSetFullYearHuge = d2.setFullYear(1e20);

  const d3 = new Date(Date.UTC(2024, 0, 1));
  const rSetFullYearOut = d3.setFullYear(300000);

  const d4 = new Date(Date.UTC(2024, 0, 1));
  const rSetUTCFullYearOut = d4.setUTCFullYear(-300000);

  const d5 = new Date(Date.UTC(2024, 0, 1));
  const rSetMonthHuge = d5.setMonth(1e20);

  const d6 = new Date(Date.UTC(2024, 0, 1));
  const rSetMsOverflow = d6.setUTCMilliseconds(8640000000000000);

  const d7 = new Date(Date.UTC(2024, 0, 1));
  const rSetHoursHuge = d7.setUTCHours(1e20);

  const dValid = new Date(Date.UTC(2024, 0, 15, 10, 20, 30, 400));
  dValid.setUTCMonth(13);

  return {
    rSetTimeNaN: Number.isNaN(rSetTime),
    d1Invalid: Number.isNaN(d1.getTime()),
    rSetFullYearHugeNaN: Number.isNaN(rSetFullYearHuge),
    d2Invalid: Number.isNaN(d2.getTime()),
    rSetFullYearOutNaN: Number.isNaN(rSetFullYearOut),
    d3Invalid: Number.isNaN(d3.getTime()),
    rSetUTCFullYearOutNaN: Number.isNaN(rSetUTCFullYearOut),
    d4Invalid: Number.isNaN(d4.getTime()),
    rSetMonthHugeNaN: Number.isNaN(rSetMonthHuge),
    d5Invalid: Number.isNaN(d5.getTime()),
    rSetMsOverflowNaN: Number.isNaN(rSetMsOverflow),
    d6Invalid: Number.isNaN(d6.getTime()),
    rSetHoursHugeNaN: Number.isNaN(rSetHoursHuge),
    d7Invalid: Number.isNaN(d7.getTime()),
    dValidIso: dValid.toISOString(),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['rSetTimeNaN'], isTrue);
      expect(res['d1Invalid'], isTrue);
      expect(res['rSetFullYearHugeNaN'], isTrue);
      expect(res['d2Invalid'], isTrue);
      expect(res['rSetFullYearOutNaN'], isTrue);
      expect(res['d3Invalid'], isTrue);
      expect(res['rSetUTCFullYearOutNaN'], isTrue);
      expect(res['d4Invalid'], isTrue);
      expect(res['rSetMonthHugeNaN'], isTrue);
      expect(res['d5Invalid'], isTrue);
      expect(res['rSetMsOverflowNaN'], isTrue);
      expect(res['d6Invalid'], isTrue);
      expect(res['rSetHoursHugeNaN'], isTrue);
      expect(res['d7Invalid'], isTrue);
      expect(res['dValidIso'], '2025-02-15T10:20:30.400Z');
    });
  });

  group('R40-A2 (2): URI encode/decode ECMA-262 §19.2.6 alignment', () {
    test('omitted/undefined returns "undefined", encodeURI encodes [], decodeURI preserves uriReserved+#', () async {
      final engine = _createBareEngine(r'''
export function run() {
  const reserved = ';,/?:@&=+$#';
  const unescapedMark = "A-Za-z0-9-_.!~*'()";
  const encodedReservedUpper = '%3B%2C%2F%3F%3A%40%26%3D%2B%24%23';
  const encodedReservedLower = '%3b%2c%2f%3f%3a%40%26%3d%2b%24%23';

  return {
    encUriOmitted: encodeURI(),
    encUriUndef: encodeURI(undefined),
    decUriOmitted: decodeURI(),
    decUriUndef: decodeURI(undefined),
    encCompOmitted: encodeURIComponent(),
    encCompUndef: encodeURIComponent(undefined),
    decCompOmitted: decodeURIComponent(),
    decCompUndef: decodeURIComponent(undefined),
    encCompNum: encodeURIComponent(42),
    encUriBrackets: encodeURI('https://example.com/[a]/b?x=1&y=2#frag'),
    encUriReserved: encodeURI(reserved),
    encUriMark: encodeURI(unescapedMark),
    encCompReserved: encodeURIComponent(reserved),
    encCompMark: encodeURIComponent(unescapedMark),
    encCompBrackets: encodeURIComponent('[]'),
    decUriPreservesUpper: decodeURI(encodedReservedUpper),
    decUriPreservesLower: decodeURI(encodedReservedLower),
    decUriDecodesNonReserved: decodeURI('%5Bhello%20world%5D%2F%3F%23%E4%B8%AD%E6%96%87'),
    decCompDecodesAll: decodeURIComponent(encodedReservedUpper + '%5B%5D'),
    emojiEncodeUri: encodeURI('🚀'),
    emojiEncodeComp: encodeURIComponent('🚀'),
    emojiDecodeUri: decodeURI('%F0%9F%9A%80'),
    emojiDecodeComp: decodeURIComponent('%F0%9F%9A%80'),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['encUriOmitted'], 'undefined');
      expect(res['encUriUndef'], 'undefined');
      expect(res['decUriOmitted'], 'undefined');
      expect(res['decUriUndef'], 'undefined');
      expect(res['encCompOmitted'], 'undefined');
      expect(res['encCompUndef'], 'undefined');
      expect(res['decCompOmitted'], 'undefined');
      expect(res['decCompUndef'], 'undefined');
      expect(res['encCompNum'], '42');
      expect(res['encUriBrackets'], 'https://example.com/%5Ba%5D/b?x=1&y=2#frag');
      expect(res['encUriReserved'], r';,/?:@&=+$#');
      expect(res['encUriMark'], "A-Za-z0-9-_.!~*'()");
      expect(res['encCompReserved'], '%3B%2C%2F%3F%3A%40%26%3D%2B%24%23');
      expect(res['encCompMark'], "A-Za-z0-9-_.!~*'()");
      expect(res['encCompBrackets'], '%5B%5D');
      expect(res['decUriPreservesUpper'], '%3B%2C%2F%3F%3A%40%26%3D%2B%24%23');
      expect(res['decUriPreservesLower'], '%3b%2c%2f%3f%3a%40%26%3d%2b%24%23');
      expect(res['decUriDecodesNonReserved'], '[hello world]%2F%3F%23中文');
      expect(res['decCompDecodesAll'], r';,/?:@&=+$#[]');
      expect(res['emojiEncodeUri'], '%F0%9F%9A%80');
      expect(res['emojiEncodeComp'], '%F0%9F%9A%80');
      expect(res['emojiDecodeUri'], '🚀');
      expect(res['emojiDecodeComp'], '🚀');
    });

    test('lone surrogates and malformed percent/UTF-8 sequences throw URIError', () async {
      final engine = _createBareEngine(r'''
function catchName(fn) {
  try {
    fn();
    return null;
  } catch (e) {
    return e && e.name ? e.name : String(e);
  }
}

export function run() {
  const loneHigh = String.fromCharCode(0xD800);
  const loneLow = String.fromCharCode(0xDC00);
  const highThenAscii = String.fromCharCode(0xD800, 0x61);
  const reversedPair = String.fromCharCode(0xDC00, 0xD800);
  const validPair = String.fromCharCode(0xD83D, 0xDE80);

  return {
    encUriLoneHigh: catchName(() => encodeURI(loneHigh)),
    encUriLoneLow: catchName(() => encodeURI(loneLow)),
    encUriHighAscii: catchName(() => encodeURI(highThenAscii)),
    encUriReversed: catchName(() => encodeURI(reversedPair)),
    encCompLoneHigh: catchName(() => encodeURIComponent(loneHigh)),
    encCompLoneLow: catchName(() => encodeURIComponent(loneLow)),
    encCompValidPair: encodeURIComponent(validPair),
    decUriTrailingPercent: catchName(() => decodeURI('%')),
    decUriBadHex: catchName(() => decodeURI('%ZZ')),
    decUriTruncatedUtf8: catchName(() => decodeURI('%E0%A4%A')),
    decUriOverlong: catchName(() => decodeURI('%C0%AF')),
    decUriUtf8Surrogate: catchName(() => decodeURI('%ED%A0%80')),
    decUriOutOfRange: catchName(() => decodeURI('%F4%90%80%80')),
    decCompUtf8Surrogate: catchName(() => decodeURIComponent('%ED%B0%80')),
    decCompOverlong: catchName(() => decodeURIComponent('%E0%80%AF')),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['encUriLoneHigh'], 'URIError');
      expect(res['encUriLoneLow'], 'URIError');
      expect(res['encUriHighAscii'], 'URIError');
      expect(res['encUriReversed'], 'URIError');
      expect(res['encCompLoneHigh'], 'URIError');
      expect(res['encCompLoneLow'], 'URIError');
      expect(res['encCompValidPair'], '%F0%9F%9A%80');
      expect(res['decUriTrailingPercent'], 'URIError');
      expect(res['decUriBadHex'], 'URIError');
      expect(res['decUriTruncatedUtf8'], 'URIError');
      expect(res['decUriOverlong'], 'URIError');
      expect(res['decUriUtf8Surrogate'], 'URIError');
      expect(res['decUriOutOfRange'], 'URIError');
      expect(res['decCompUtf8Surrogate'], 'URIError');
      expect(res['decCompOverlong'], 'URIError');
    });
  });

  group('R40-A2 (3): parseInt large integer double fallback and -0.0 semantics', () {
    test('parseInt / Number.parseInt fall back to IEEE-754 double beyond 64-bit int and preserve -0', () async {
      final engine = _createBareEngine('''
export function run() {
  const bigDec = parseInt('99999999999999999999');
  const bigDecNeg = parseInt('-99999999999999999999');
  const minInt64 = parseInt('-9223372036854775808');
  const bigHex = parseInt('0x10000000000000000');
  const bigHexExplicit = parseInt('ffffffffffffffffffff', 16);
  const bigBase36 = Number.parseInt('zzzzzzzzzzzzzzzzzzzz', 36);
  const posInf = parseInt('1' + '0'.repeat(400));
  const negInf = parseInt('-1' + '0'.repeat(400));
  const binInf = parseInt('1' + '0'.repeat(600) + '0'.repeat(600), 2);

  const negZero = parseInt('-0');
  const negZeroTrim = parseInt('   -0abc');
  const negZeroHex = parseInt('-0x0');
  const negZeroLong = parseInt('-000000000000000000000000000000');
  const numNegZero = Number.parseInt('-0');
  const posZero = parseInt('0');
  const plusZero = parseInt('+0');

  return {
    bigDec,
    bigDecIsNaN: Number.isNaN(bigDec),
    bigDecNeg,
    minInt64,
    bigHex,
    bigHexExplicit,
    bigBase36IsFinite: Number.isFinite(bigBase36),
    bigBase36Positive: bigBase36 > 1e30,
    posInf: posInf === Infinity,
    negInf: negInf === -Infinity,
    binInf: binInf === Infinity,
    negZeroIsNegZero: Object.is(negZero, -0),
    negZeroDivNegInf: (1 / negZero) === -Infinity,
    negZeroTrimIsNegZero: Object.is(negZeroTrim, -0),
    negZeroHexIsNegZero: Object.is(negZeroHex, -0),
    negZeroLongIsNegZero: Object.is(negZeroLong, -0),
    numNegZeroIsNegZero: Object.is(numNegZero, -0),
    posZeroIsPosZero: Object.is(posZero, 0),
    plusZeroIsPosZero: Object.is(plusZero, 0),
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['bigDecIsNaN'], isFalse);
      expect(res['bigDec'], 1e20);
      expect(res['bigDecNeg'], -1e20);
      expect(res['minInt64'], -9223372036854775808.0);
      expect(res['bigHex'], 18446744073709551616.0);
      expect(res['bigHexExplicit'], closeTo(1.2089258196146292e24, 1e10));
      expect(res['bigBase36IsFinite'], isTrue);
      expect(res['bigBase36Positive'], isTrue);
      expect(res['posInf'], isTrue);
      expect(res['negInf'], isTrue);
      expect(res['binInf'], isTrue);
      expect(res['negZeroIsNegZero'], isTrue);
      expect(res['negZeroDivNegInf'], isTrue);
      expect(res['negZeroTrimIsNegZero'], isTrue);
      expect(res['negZeroHexIsNegZero'], isTrue);
      expect(res['negZeroLongIsNegZero'], isTrue);
      expect(res['numNegZeroIsNegZero'], isTrue);
      expect(res['posZeroIsPosZero'], isTrue);
      expect(res['plusZeroIsPosZero'], isTrue);
    });
  });
}
