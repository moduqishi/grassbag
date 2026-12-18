import test from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

import {
  IOS_SAFE_SEGMENTER_SYMBOL,
  SafeIntlSegmenter,
  installIosSafeIntlSegmenter,
} from './ios-intl-segmenter-shim.mjs';

const shimsDir = path.dirname(fileURLToPath(import.meta.url));

test('SafeIntlSegmenter installs onto globalThis.Intl.Segmenter idempotently and never invokes original native Segmenter', () => {
  let nativeConstructed = false;
  const fakeGlobal = {
    Intl: {
      Segmenter: class PoisonNativeSegmenter {
        constructor() {
          nativeConstructed = true;
          throw new Error('Native V8 Segmenter must never be invoked on iOS NodeMobile');
        }
      },
    },
  };

  assert.equal(installIosSafeIntlSegmenter(fakeGlobal), true);
  assert.equal(fakeGlobal.Intl.Segmenter, SafeIntlSegmenter);
  assert.equal(fakeGlobal.Intl.Segmenter[IOS_SAFE_SEGMENTER_SYMBOL], true);

  // Idempotent second call
  assert.equal(installIosSafeIntlSegmenter(fakeGlobal), true);

  const seg = new fakeGlobal.Intl.Segmenter('zh-CN', { granularity: 'grapheme' });
  const parts = [...seg.segment('你好🌍')].map((s) => s.segment);
  assert.deepEqual(parts, ['你', '好', '🌍']);
  assert.equal(nativeConstructed, false);
});

test('SafeIntlSegmenter constructor, resolvedOptions, and supportedLocalesOf follow ECMA-402', () => {
  const def = new SafeIntlSegmenter();
  assert.deepEqual(def.resolvedOptions(), { locale: 'en', granularity: 'grapheme' });

  const zh = new SafeIntlSegmenter('zh_hans_cn', { granularity: 'word', localeMatcher: 'lookup' });
  assert.deepEqual(zh.resolvedOptions(), { locale: 'zh-Hans-CN', granularity: 'word' });

  const sent = new SafeIntlSegmenter(['en-us', 'zh-CN'], { granularity: 'sentence' });
  assert.deepEqual(sent.resolvedOptions(), { locale: 'en-US', granularity: 'sentence' });

  assert.deepEqual(SafeIntlSegmenter.supportedLocalesOf('zh-cn'), ['zh-CN']);
  assert.deepEqual(SafeIntlSegmenter.supportedLocalesOf(['en-us', 'zh-cn', 'en-US']), ['en-US', 'zh-CN']);
  assert.deepEqual(SafeIntlSegmenter.supportedLocalesOf(undefined), []);

  assert.throws(() => new SafeIntlSegmenter('en', { granularity: 'line' }), RangeError);
  assert.throws(() => new SafeIntlSegmenter('en', { localeMatcher: 'invalid' }), RangeError);
  assert.throws(() => new SafeIntlSegmenter('not valid locale!!!'), RangeError);
  assert.throws(() => new SafeIntlSegmenter('en', null), TypeError);
  assert.throws(() => SafeIntlSegmenter('en'), TypeError);
});

test('grapheme segmentation handles ASCII, CJK, CRLF, combining marks, flags, skin tones, keycaps, and ZWJ emoji', () => {
  const seg = new SafeIntlSegmenter('zh-CN', { granularity: 'grapheme' });

  // Empty string
  assert.deepEqual([...seg.segment('')], []);

  // CRLF stays as one grapheme; standalone CR/LF split
  const crlf = [...seg.segment('a\r\nb\nc')];
  assert.deepEqual(
    crlf.map((x) => ({ s: x.segment, i: x.index })),
    [
      { s: 'a', i: 0 },
      { s: '\r\n', i: 1 },
      { s: 'b', i: 3 },
      { s: '\n', i: 4 },
      { s: 'c', i: 5 },
    ],
  );
  assert.equal('isWordLike' in crlf[0], false);

  // Emoji ZWJ family, technologist, rainbow flag, skin tone, keycap, combining accent, regional indicator flags
  const input = 'e\u0301👨‍👩‍👧‍👦👩‍💻🏳️‍🌈👍🏽1️⃣🇨🇳🇺🇸中文';
  const list = [...seg.segment(input)];
  assert.deepEqual(
    list.map((x) => x.segment),
    ['e\u0301', '👨‍👩‍👧‍👦', '👩‍💻', '🏳️‍🌈', '👍🏽', '1️⃣', '🇨🇳', '🇺🇸', '中', '文'],
  );

  // Lossless partition & exact UTF-16 offsets
  let cursor = 0;
  for (const item of list) {
    assert.equal(item.input, input);
    assert.equal(item.index, cursor);
    assert.equal(input.slice(item.index, item.index + item.segment.length), item.segment);
    cursor += item.segment.length;
  }
  assert.equal(cursor, input.length);
});

test('word segmentation handles CJK, English words, contractions, decimals, whitespace, punctuation, and emoji', () => {
  const seg = new SafeIntlSegmenter('zh-CN', { granularity: 'word' });
  const input = "Hello, 世界! It's 3.14 🚀\nOK";
  const list = [...seg.segment(input)];

  // Lossless concatenation
  assert.equal(list.map((x) => x.segment).join(''), input);

  // Verify word-like vs non-word-like classifications
  const bySegment = new Map(list.map((x) => [x.segment, x.isWordLike]));
  assert.equal(bySegment.get('Hello'), true);
  assert.equal(bySegment.get(','), false);
  assert.equal(bySegment.get(' '), false);
  assert.equal(bySegment.get('世'), true);
  assert.equal(bySegment.get('界'), true);
  assert.equal(bySegment.get('!'), false);
  assert.equal(bySegment.get("It's"), true);
  assert.equal(bySegment.get('3.14'), true);
  assert.equal(bySegment.get('🚀'), false);
  assert.equal(bySegment.get('\n'), false);
  assert.equal(bySegment.get('OK'), true);

  // Every segment carries boolean `isWordLike` and accurate UTF-16 `index`
  let cursor = 0;
  for (const item of list) {
    assert.equal(typeof item.isWordLike, 'boolean');
    assert.equal(item.index, cursor);
    assert.equal(item.input, input);
    cursor += item.segment.length;
  }
  assert.equal(cursor, input.length);
});

test('sentence segmentation handles Chinese and English terminators and line breaks losslessly', () => {
  const seg = new SafeIntlSegmenter('zh-CN', { granularity: 'sentence' });
  const input = '你好世界！这是第二句。Hello world! How are you?\nLast line';
  const list = [...seg.segment(input)];

  assert.equal(list.map((x) => x.segment).join(''), input);
  assert.deepEqual(
    list.map((x) => x.segment),
    ['你好世界！', '这是第二句。', 'Hello world! ', 'How are you?', '\n', 'Last line'],
  );

  let cursor = 0;
  for (const item of list) {
    assert.equal(item.index, cursor);
    assert.equal(item.input, input);
    assert.equal('isWordLike' in item, false);
    cursor += item.segment.length;
  }
  assert.equal(cursor, input.length);
});

test('Segments.containing(index) handles UTF-16 offsets, non-string inputs, repeated iteration, and bounds', () => {
  const seg = new SafeIntlSegmenter('en', { granularity: 'grapheme' });
  const input = 'A👨‍👩‍👧‍👦B'; // 'A' (0..1), family (1..12), 'B' (12..13)
  const segments = seg.segment(input);

  // Repeated iteration yields identical results
  const firstPass = [...segments].map((s) => s.segment);
  const secondPass = [...segments].map((s) => s.segment);
  assert.deepEqual(firstPass, ['A', '👨‍👩‍👧‍👦', 'B']);
  assert.deepEqual(secondPass, firstPass);

  // containing() at start, mid-surrogate/ZWJ, and end
  assert.deepEqual(segments.containing(0), { segment: 'A', index: 0, input });
  assert.deepEqual(segments.containing(1), { segment: '👨‍👩‍👧‍👦', index: 1, input });
  assert.deepEqual(segments.containing(5), { segment: '👨‍👩‍👧‍👦', index: 1, input });
  assert.deepEqual(segments.containing(11), { segment: '👨‍👩‍👧‍👦', index: 1, input });
  assert.deepEqual(segments.containing(12), { segment: 'B', index: 12, input });

  // Boundary & coercion edge cases
  assert.equal(segments.containing(-1), undefined);
  assert.equal(segments.containing(13), undefined);
  assert.equal(segments.containing(Infinity), undefined);
  assert.equal(segments.containing(-Infinity), undefined);
  assert.deepEqual(segments.containing(NaN), { segment: 'A', index: 0, input });
  assert.deepEqual(segments.containing(undefined), { segment: 'A', index: 0, input });
  assert.deepEqual(segments.containing(1.9), { segment: '👨‍👩‍👧‍👦', index: 1, input });

  // Empty string containing() always returns undefined
  assert.equal(seg.segment('').containing(0), undefined);

  // Non-string coercion
  assert.deepEqual([...seg.segment(123)].map((s) => s.segment), ['1', '2', '3']);
  assert.deepEqual([...seg.segment(null)].map((s) => s.segment), ['n', 'u', 'l', 'l']);
  assert.deepEqual([...seg.segment(undefined)].map((s) => s.segment), [
    'u',
    'n',
    'd',
    'e',
    'f',
    'i',
    'n',
    'e',
    'd',
  ]);
});

test('all iOS NodeMobile entrypoints (ios-shim, ios-node-supervisor, ios-engine-worker) install SafeIntlSegmenter under --jitless', () => {
  for (const file of ['ios-shim.mjs', 'ios-node-supervisor.mjs', 'ios-engine-worker.mjs']) {
    const entryUrl = pathToFileURL(path.join(shimsDir, file)).href;
    const out = execFileSync(
      process.execPath,
      [
        '--jitless',
        '--expose-gc',
        '--max-old-space-size=128',
        '--input-type=module',
        '-e',
        `
          await import(${JSON.stringify(entryUrl)});
          const sym = Symbol.for('grassbag.ios.safeIntlSegmenter');
          const installed = globalThis.Intl?.Segmenter?.[sym] === true;
          const seg = new Intl.Segmenter('zh-CN', { granularity: 'grapheme' });
          const parts = [...seg.segment('DeepSeek登录🚀')].map(s => s.segment);
          console.log(JSON.stringify({ installed, count: parts.length, last: parts.at(-1) }));
        `,
      ],
      { encoding: 'utf8', env: { ...process.env, GRASSBAG_IOS_ISH_AVAILABLE: '0' } },
    ).trim();
    const parsed = JSON.parse(out.split('\n').at(-1));
    assert.equal(parsed.installed, true, `${file} must install SafeIntlSegmenter`);
    assert.equal(parsed.count, 11);
    assert.equal(parsed.last, '🚀');
  }
});

test('IosRuntimeController.swift wires Boot Crash-Loop Guard sentinel before ensureSupervisorRunning and exposes bootCrashGuardTripped', () => {
  const repoRoot = path.resolve(shimsDir, '..', '..', '..');
  const swiftSrc = fs.readFileSync(
    path.join(repoRoot, 'app/ios/LocalPackages/GrassBagIosContainer/Sources/IosRuntimeController.swift'),
    'utf8',
  );

  assert.match(swiftSrc, /private let bootSentinelFile: URL/);
  assert.match(swiftSrc, /checkPreviousBootCrashSentinel\(\)/);
  assert.match(swiftSrc, /"bootCrashGuardTripped": crashGuardTripped/);
  assert.match(swiftSrc, /schedulePostReadyBootSentinelClear\(/);

  const writeIdx = swiftSrc.indexOf('writeBootSentinel(slot: curSlot, phase: "starting")');
  const startSupIdx = swiftSrc.indexOf('try ensureSupervisorRunning()');
  assert.ok(writeIdx > 0, 'startEngineSync must write boot sentinel');
  assert.ok(startSupIdx > 0, 'startEngineSync must call ensureSupervisorRunning');
  assert.ok(
    writeIdx < startSupIdx,
    'boot sentinel must be written strictly BEFORE ensureSupervisorRunning() / dlopen / node_start',
  );
});
