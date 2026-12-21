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
  group('R44-A5 (1): String.prototype.replaceAll sticky (/gy) & non-global (/y)', () {
    test('handles /gy consecutive sticky matching, zero-width/unicode matches, templates, callbacks, and lastIndex reset', () async {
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
  // 1. /gy resets pre-set lastIndex to 0, stops at first gap, resets lastIndex to 0
  const reGap = /a/gy;
  reGap.lastIndex = 3;
  const rGap = 'aabaa'.replaceAll(reGap, 'X');
  const idxGap = reGap.lastIndex;

  // 2. /gy miss at index 0 leaves string unchanged and resets lastIndex to 0
  const reMiss = /a/gy;
  reMiss.lastIndex = 1;
  const rMiss = 'baa'.replaceAll(reMiss, 'X');
  const idxMiss = reMiss.lastIndex;

  // 3. /gy zero-width matches advance properly without infinite loops
  const reEmpty = /a*/gy;
  reEmpty.lastIndex = 2;
  const rEmpty = 'aba'.replaceAll(reEmpty, 'X');
  const idxEmpty = reEmpty.lastIndex;

  const reEmptyStr = /a*/gy;
  const rEmptyStr = ''.replaceAll(reEmptyStr, 'X');
  const idxEmptyStr = reEmptyStr.lastIndex;

  // 4. /guy zero-width match advances across surrogate pairs
  const reUnicode = /(?:)/guy;
  reUnicode.lastIndex = 1;
  const rUnicode = '😀'.replaceAll(reUnicode, '|');
  const idxUnicode = reUnicode.lastIndex;

  // 5. /gy replacement template expansion ($1, $2, $&, $`, $')
  const reTpl = /([a-z])(\d)/gy;
  reTpl.lastIndex = 4;
  const rTpl = 'a1b2-c3'.replaceAll(reTpl, "[$2-$1|$&|$`|$']");
  const idxTpl = reTpl.lastIndex;

  // 6. /gy replacement callback receives groups, offset, input, and sees lastIndex reset to 0
  const reCb = /([a-z])(\d)/gy;
  reCb.lastIndex = 5;
  const cbObservedLastIndexes = [];
  const rCb = 'a1b2-c3'.replaceAll(reCb, (m, ch, num, offset, input) => {
    cbObservedLastIndexes.push(reCb.lastIndex);
    return ch.toUpperCase() + num + '@' + offset + '/' + input.length + ';';
  });
  const idxCb = reCb.lastIndex;

  // 7. Non-global /y still throws TypeError
  const nonGlobalStickyErr = catchName(() => 'aaa'.replaceAll(/a/y, 'X'));

  return {
    rGap,
    idxGap,
    rMiss,
    idxMiss,
    rEmpty,
    idxEmpty,
    rEmptyStr,
    idxEmptyStr,
    rUnicode,
    idxUnicode,
    rTpl,
    idxTpl,
    rCb,
    cbObservedLastIndexes,
    idxCb,
    nonGlobalStickyErr,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['rGap'], 'XXbaa');
      expect(res['idxGap'], 0);
      expect(res['rMiss'], 'baa');
      expect(res['idxMiss'], 0);
      expect(res['rEmpty'], 'XXbXX');
      expect(res['idxEmpty'], 0);
      expect(res['rEmptyStr'], 'X');
      expect(res['idxEmptyStr'], 0);
      expect(res['rUnicode'], '|😀|');
      expect(res['idxUnicode'], 0);
      expect(res['rTpl'], '[1-a|a1||b2-c3][2-b|b2|a1|-c3]-c3');
      expect(res['idxTpl'], 0);
      expect(res['rCb'], 'A1@0/7;B2@2/7;-c3');
      expect(res['cbObservedLastIndexes'], <Object?>[0, 0]);
      expect(res['idxCb'], 0);
      expect(res['nonGlobalStickyErr'], 'TypeError');
    });
  });

  group('R44-A5 (2): String.prototype.match sticky (/y) & global+sticky (/gy)', () {
    test('handles non-global /y via lastIndex advancement, capture groups, zero-width, and reset on miss', () async {
      final engine = _createBareEngine(r'''
export function run() {
  // 1. Miss at lastIndex=0 returns null and keeps lastIndex=0
  const re1 = /b/y;
  const mMiss0 = 'abc'.match(re1);
  const idxMiss0 = re1.lastIndex;

  // 2. Hit at lastIndex=1 returns match object with index and advances lastIndex
  re1.lastIndex = 1;
  const mHit1 = 'abc'.match(re1);
  const hit1Val = mHit1 ? mHit1[0] : null;
  const hit1Idx = mHit1 ? mHit1.index : -1;
  const idxHit1 = re1.lastIndex;

  // 3. Subsequent call at lastIndex=2 misses and resets lastIndex to 0
  const mMiss2 = 'abc'.match(re1);
  const idxMiss2 = re1.lastIndex;

  // 4. Out-of-bounds lastIndex misses and resets lastIndex to 0
  re1.lastIndex = 99;
  const mOob = 'abc'.match(re1);
  const idxOob = re1.lastIndex;

  // 5. Consecutive sticky matches with capture groups
  const reSeq = /([a-z])(\d)/y;
  const s1 = 'a1b2-c3'.match(reSeq);
  const s1Info = s1 ? [s1[0], s1[1], s1[2], s1.index, reSeq.lastIndex] : null;
  const s2 = 'a1b2-c3'.match(reSeq);
  const s2Info = s2 ? [s2[0], s2[1], s2[2], s2.index, reSeq.lastIndex] : null;
  const s3 = 'a1b2-c3'.match(reSeq);
  const s3Idx = reSeq.lastIndex;

  // 6. Zero-width sticky match at lastIndex=1 leaves lastIndex at 1
  const reEmpty = /a*/y;
  reEmpty.lastIndex = 1;
  const mEmpty = 'bbb'.match(reEmpty);
  const emptyInfo = mEmpty ? [mEmpty[0], mEmpty.index, reEmpty.lastIndex] : null;

  return {
    mMiss0,
    idxMiss0,
    hit1Val,
    hit1Idx,
    idxHit1,
    mMiss2,
    idxMiss2,
    mOob,
    idxOob,
    s1Info,
    s2Info,
    s3,
    s3Idx,
    emptyInfo,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['mMiss0'], isNull);
      expect(res['idxMiss0'], 0);
      expect(res['hit1Val'], 'b');
      expect(res['hit1Idx'], 1);
      expect(res['idxHit1'], 2);
      expect(res['mMiss2'], isNull);
      expect(res['idxMiss2'], 0);
      expect(res['mOob'], isNull);
      expect(res['idxOob'], 0);
      expect(res['s1Info'], <Object?>['a1', 'a', '1', 0, 2]);
      expect(res['s2Info'], <Object?>['b2', 'b', '2', 2, 4]);
      expect(res['s3'], isNull);
      expect(res['s3Idx'], 0);
      expect(res['emptyInfo'], <Object?>['', 1, 1]);
    });

    test('handles /gy consecutive sticky matching, zero-width/unicode matches, and lastIndex reset', () async {
      final engine = _createBareEngine(r'''
export function run() {
  // 1. /gy resets lastIndex to 0 and stops at first gap
  const reGap = /a/gy;
  reGap.lastIndex = 3;
  const mGap = 'aabaa'.match(reGap);
  const idxGap = reGap.lastIndex;

  // 2. /gy miss at index 0 returns null and resets lastIndex to 0
  const reMiss = /a/gy;
  reMiss.lastIndex = 1;
  const mMiss = 'baa'.match(reMiss);
  const idxMiss = reMiss.lastIndex;

  // 3. /gy zero-width matches advance properly
  const reEmpty = /a*/gy;
  reEmpty.lastIndex = 2;
  const mEmpty = 'aba'.match(reEmpty);
  const idxEmpty = reEmpty.lastIndex;

  const reEmptyStr = /a*/gy;
  const mEmptyStr = ''.match(reEmptyStr);
  const idxEmptyStr = reEmptyStr.lastIndex;

  // 4. /guy zero-width match advances across surrogate pairs
  const reUnicode = /(?:)/guy;
  reUnicode.lastIndex = 1;
  const mUnicode = '😀'.match(reUnicode);
  const idxUnicode = reUnicode.lastIndex;

  // 5. Non-sticky /g remains unaffected
  const reGlobal = /a/g;
  reGlobal.lastIndex = 3;
  const mGlobal = 'aabaa'.match(reGlobal);
  const idxGlobal = reGlobal.lastIndex;

  return {
    mGap,
    idxGap,
    mMiss,
    idxMiss,
    mEmpty,
    idxEmpty,
    mEmptyStr,
    idxEmptyStr,
    mUnicode,
    idxUnicode,
    mGlobal,
    idxGlobal,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['mGap'], <Object?>['a', 'a']);
      expect(res['idxGap'], 0);
      expect(res['mMiss'], isNull);
      expect(res['idxMiss'], 0);
      expect(res['mEmpty'], <Object?>['a', '', 'a', '']);
      expect(res['idxEmpty'], 0);
      expect(res['mEmptyStr'], <Object?>['']);
      expect(res['idxEmptyStr'], 0);
      expect(res['mUnicode'], <Object?>['', '']);
      expect(res['idxUnicode'], 0);
      expect(res['mGlobal'], <Object?>['a', 'a', 'a', 'a']);
      expect(res['idxGlobal'], 0);
    });
  });

  group('R44-A5 (3): String.prototype.search sticky (/y, /gy) & lastIndex restoration', () {
    test('anchors sticky search at index 0 and always restores previous lastIndex', () async {
      final engine = _createBareEngine(r'''
export function run() {
  // 1. /y miss at index 0 returns -1 even when match exists at lastIndex, and restores lastIndex
  const reMiss = /b/y;
  reMiss.lastIndex = 1;
  const sMiss = 'abc'.search(reMiss);
  const idxMiss = reMiss.lastIndex;

  // 2. /y hit at index 0 returns 0 even when lastIndex > 0, and restores lastIndex
  const reHit = /a/y;
  reHit.lastIndex = 2;
  const sHit = 'abc'.search(reHit);
  const idxHit = reHit.lastIndex;

  // 3. /y with out-of-bounds lastIndex still searches from 0 and restores lastIndex
  const reOob = /a/y;
  reOob.lastIndex = 99;
  const sOob = 'abc'.search(reOob);
  const idxOob = reOob.lastIndex;

  // 4. /gy miss and hit both anchor at 0 and restore lastIndex
  const reGyMiss = /b/gy;
  reGyMiss.lastIndex = 1;
  const sGyMiss = 'abc'.search(reGyMiss);
  const idxGyMiss = reGyMiss.lastIndex;

  const reGyHit = /a/gy;
  reGyHit.lastIndex = 3;
  const sGyHit = 'abc'.search(reGyHit);
  const idxGyHit = reGyHit.lastIndex;

  // 5. /y zero-width match at index 0 returns 0 and restores lastIndex
  const reEmpty = /a*/y;
  reEmpty.lastIndex = 5;
  const sEmpty = 'bbb'.search(reEmpty);
  const idxEmpty = reEmpty.lastIndex;

  // 6. Non-sticky /g searches anywhere from index 0 and restores lastIndex
  const reGlobal = /b/g;
  reGlobal.lastIndex = 2;
  const sGlobal = 'abc'.search(reGlobal);
  const idxGlobal = reGlobal.lastIndex;

  // 7. Plain regex and string argument still work
  const rePlain = /c/;
  rePlain.lastIndex = 4;
  const sPlain = 'abc'.search(rePlain);
  const idxPlain = rePlain.lastIndex;
  const sStr = 'abc'.search('b');

  return {
    sMiss,
    idxMiss,
    sHit,
    idxHit,
    sOob,
    idxOob,
    sGyMiss,
    idxGyMiss,
    sGyHit,
    idxGyHit,
    sEmpty,
    idxEmpty,
    sGlobal,
    idxGlobal,
    sPlain,
    idxPlain,
    sStr,
  };
}
''');
      addTearDown(engine.dispose);

      final res = await _runExport(engine, 'run') as Map;
      expect(res['sMiss'], -1);
      expect(res['idxMiss'], 1);
      expect(res['sHit'], 0);
      expect(res['idxHit'], 2);
      expect(res['sOob'], 0);
      expect(res['idxOob'], 99);
      expect(res['sGyMiss'], -1);
      expect(res['idxGyMiss'], 1);
      expect(res['sGyHit'], 0);
      expect(res['idxGyHit'], 3);
      expect(res['sEmpty'], 0);
      expect(res['idxEmpty'], 5);
      expect(res['sGlobal'], 1);
      expect(res['idxGlobal'], 2);
      expect(res['sPlain'], 2);
      expect(res['idxPlain'], 4);
      expect(res['sStr'], 1);
    });
  });
}
