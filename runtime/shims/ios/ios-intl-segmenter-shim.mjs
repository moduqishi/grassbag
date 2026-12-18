/**
 * GrassBag iOS Pure-JS `Intl.Segmenter` Replacement (`ios-intl-segmenter-shim.mjs`)
 *
 * iOS `NodeMobile.framework` is compiled with small-ICU (without full ICU BreakIterator
 * `.brk` tables). Calling V8's native `Intl.Segmenter.prototype.segment()` inside a
 * NodeMobile WorkerThread dereferences a null `icu::BreakIterator*` inside
 * `v8::internal::JSSegments::Create`, triggering an unrecoverable `EXC_BAD_ACCESS` /
 * `SIGSEGV` at `0x0` that immediately kills the entire iOS host process.
 *
 * This module unconditionally replaces `globalThis.Intl.Segmenter` with a pure-JS
 * ECMA-402 compliant implementation supporting `grapheme`, `word`, and `sentence`
 * granularities, `[Symbol.iterator]()`, `.containing(index)`, `.resolvedOptions()`,
 * and `Intl.Segmenter.supportedLocalesOf()`, completely bypassing V8's native
 * `Builtin_SegmenterPrototypeSegment`.
 */

export const IOS_SAFE_SEGMENTER_SYMBOL = Symbol.for('grassbag.ios.safeIntlSegmenter');

const VALID_GRANULARITIES = new Set(['grapheme', 'word', 'sentence']);
const VALID_LOCALE_MATCHERS = new Set(['lookup', 'best fit']);

// Basic BCP-47 tag sanity check (letters/digits/hyphens/underscores normalized to hyphen).
const BCP47_LOOSE_RE = /^[A-Za-z]{2,3}(?:-[A-Za-z0-9]{2,8})*$|^und$/i;

function canonicalizeLocaleTag(rawTag) {
  if (typeof rawTag !== 'string') {
    throw new TypeError('Language ID should be string or object');
  }
  const trimmed = rawTag.trim();
  if (!trimmed) {
    throw new RangeError(`Invalid language tag: ${rawTag}`);
  }
  const normalized = trimmed.replace(/_/g, '-');
  if (!BCP47_LOOSE_RE.test(normalized)) {
    throw new RangeError(`Incorrect locale information provided: ${rawTag}`);
  }
  const parts = normalized.split('-');
  const out = [parts[0].toLowerCase()];
  for (let i = 1; i < parts.length; i += 1) {
    const p = parts[i];
    if (i === 1 && p.length === 4) {
      // Script subtag (e.g. Hans, Hant, Latn)
      out.push(p[0].toUpperCase() + p.slice(1).toLowerCase());
    } else if (p.length === 2 && /^[A-Za-z]{2}$/.test(p)) {
      // Region subtag (e.g. CN, US)
      out.push(p.toUpperCase());
    } else {
      out.push(p.toLowerCase());
    }
  }
  return out.join('-');
}

function normalizeLocaleList(locales) {
  if (locales === undefined) return [];
  if (typeof locales === 'string') {
    return [canonicalizeLocaleTag(locales)];
  }
  if (typeof locales === 'object' && locales !== null) {
    const out = [];
    const seen = new Set();
    if (typeof locales[Symbol.iterator] === 'function') {
      for (const item of locales) {
        if (typeof item !== 'string' && (typeof item !== 'object' || item === null)) {
          throw new TypeError('Language ID should be string or object');
        }
        const tag = canonicalizeLocaleTag(String(item));
        if (!seen.has(tag)) {
          seen.add(tag);
          out.push(tag);
        }
      }
      return out;
    }
    const len = Number(locales.length);
    if (Number.isFinite(len) && len >= 0) {
      for (let i = 0; i < len; i += 1) {
        if (i in locales) {
          const item = locales[i];
          if (typeof item !== 'string' && (typeof item !== 'object' || item === null)) {
            throw new TypeError('Language ID should be string or object');
          }
          const tag = canonicalizeLocaleTag(String(item));
          if (!seen.has(tag)) {
            seen.add(tag);
            out.push(tag);
          }
        }
      }
      return out;
    }
    // Single Intl.Locale-like object
    const tag = canonicalizeLocaleTag(String(locales));
    return [tag];
  }
  throw new TypeError('Language ID should be string or object');
}

// ---------------------------------------------------------------------------
// Unicode Grapheme Cluster helpers (UAX #29 practical coverage without ICU)
// ---------------------------------------------------------------------------

function isRegionalIndicator(cp) {
  return cp >= 0x1f1e6 && cp <= 0x1f1ff;
}

function isEmojiModifier(cp) {
  return cp >= 0x1f3fb && cp <= 0x1f3ff;
}

function isTagChar(cp) {
  return cp >= 0xe0020 && cp <= 0xe007f;
}

function isVariationSelector(cp) {
  return (cp >= 0xfe00 && cp <= 0xfe0f) || (cp >= 0xe0100 && cp <= 0xe01ef);
}

// Combining marks, enclosing marks, spacing marks, variation selectors, keycap, emoji modifiers, tags.
const GRAPHEME_EXTEND_RE = /[\p{Mn}\p{Me}\p{Mc}\u200C\u20E3\uFE00-\uFE0F\u{E0100}-\u{E01EF}\u{1F3FB}-\u{1F3FF}\u{E0020}-\u{E007F}]/u;

function isGraphemeExtend(cp, ch) {
  if (cp === 0x200c || cp === 0x20e3 || isVariationSelector(cp) || isEmojiModifier(cp) || isTagChar(cp)) {
    return true;
  }
  // Fast ASCII skip
  if (cp < 0x0300) return false;
  return GRAPHEME_EXTEND_RE.test(ch);
}

// Hangul Jamo ranges for UAX #29 GB6 / GB7 / GB8
function isHangulL(cp) {
  return (cp >= 0x1100 && cp <= 0x115f) || (cp >= 0xa960 && cp <= 0xa97c);
}
function isHangulV(cp) {
  return (cp >= 0x1160 && cp <= 0x11a7) || (cp >= 0xd7b0 && cp <= 0xd7c6);
}
function isHangulT(cp) {
  return (cp >= 0x11a8 && cp <= 0x11ff) || (cp >= 0xd7cb && cp <= 0xd7fb);
}
function isHangulSyllable(cp) {
  return cp >= 0xac00 && cp <= 0xd7a3;
}
function isHangulLV(cp) {
  return isHangulSyllable(cp) && (cp - 0xac00) % 28 === 0;
}
function isHangulLVT(cp) {
  return isHangulSyllable(cp) && (cp - 0xac00) % 28 !== 0;
}

/**
 * Splits `input` into grapheme cluster segments `[{ segment, index, input }]`.
 */
function segmentGraphemes(input) {
  const len = input.length;
  if (len === 0) return [];
  const out = [];
  let i = 0;

  while (i < len) {
    const start = i;
    const cp0 = input.codePointAt(i);
    const step0 = cp0 > 0xffff ? 2 : 1;
    i += step0;

    // GB3: CR x LF
    if (cp0 === 0x0d && i < len && input.charCodeAt(i) === 0x0a) {
      i += 1;
      out.push({ segment: input.slice(start, i), index: start, input });
      continue;
    }

    // GB4: (Control | CR | LF) ÷
    if (cp0 === 0x0d || cp0 === 0x0a) {
      out.push({ segment: input.slice(start, i), index: start, input });
      continue;
    }

    // GB12 / GB13: Regional Indicator pairs (two RIs per flag)
    if (isRegionalIndicator(cp0)) {
      if (i < len) {
        const nextCp = input.codePointAt(i);
        if (isRegionalIndicator(nextCp)) {
          i += nextCp > 0xffff ? 2 : 1;
        }
      }
      // Attach any trailing extenders
      while (i < len) {
        const nextCp = input.codePointAt(i);
        const nextStep = nextCp > 0xffff ? 2 : 1;
        const nextCh = input.slice(i, i + nextStep);
        if (isGraphemeExtend(nextCp, nextCh)) {
          i += nextStep;
        } else {
          break;
        }
      }
      out.push({ segment: input.slice(start, i), index: start, input });
      continue;
    }

    let prevCp = cp0;
    while (i < len) {
      const nextCp = input.codePointAt(i);
      const nextStep = nextCp > 0xffff ? 2 : 1;

      // Never join across CR / LF
      if (nextCp === 0x0d || nextCp === 0x0a) break;

      // GB6/GB7/GB8: Hangul syllable sequences
      if (
        (isHangulL(prevCp) && (isHangulL(nextCp) || isHangulV(nextCp) || isHangulLV(nextCp) || isHangulLVT(nextCp))) ||
        ((isHangulLV(prevCp) || isHangulV(prevCp)) && (isHangulV(nextCp) || isHangulT(nextCp))) ||
        ((isHangulLVT(prevCp) || isHangulT(prevCp)) && isHangulT(nextCp))
      ) {
        i += nextStep;
        prevCp = nextCp;
        continue;
      }

      // GB9 / GB11: ZWJ joins with following emoji / non-whitespace character
      if (nextCp === 0x200d) {
        i += nextStep;
        if (i < len) {
          const afterZwj = input.codePointAt(i);
          if (afterZwj !== 0x0d && afterZwj !== 0x0a) {
            const afterStep = afterZwj > 0xffff ? 2 : 1;
            i += afterStep;
            prevCp = afterZwj;
            continue;
          }
        }
        prevCp = nextCp;
        continue;
      }

      const nextCh = input.slice(i, i + nextStep);
      if (isGraphemeExtend(nextCp, nextCh)) {
        i += nextStep;
        prevCp = nextCp;
        continue;
      }

      break;
    }

    out.push({ segment: input.slice(start, i), index: start, input });
  }

  return out;
}

// ---------------------------------------------------------------------------
// Word segmentation (`granularity: 'word'`)
// ---------------------------------------------------------------------------

// Order matters:
// 1. CJK / Hiragana / Katakana individual or script runs (CJK ideographs single-char like ICU root/zh, Kana runs)
// 2. Latin/Cyrillic/Greek/Arabic/etc. alphanumeric words (with internal apostrophe/hyphenated numbers/decimals)
// 3. Whitespace runs (preserving CRLF or single spaces)
// 4. Everything else (punctuation, symbols, emoji) grouped as grapheme clusters
const WORD_TOKEN_RE =
  /[\p{Script=Han}]|[\p{Script=Hiragana}\p{Script=Katakana}]+|[\p{L}\p{N}_]+(?:['’][\p{L}\p{N}_]+|[.,][\p{N}]+)*|\r\n|[^\S\r\n]+|\r|\n/gu;

const WORD_LIKE_RE = /[\p{L}\p{N}]/u;

function segmentWords(input) {
  const len = input.length;
  if (len === 0) return [];
  const out = [];
  WORD_TOKEN_RE.lastIndex = 0;
  let cursor = 0;
  let match;

  while ((match = WORD_TOKEN_RE.exec(input)) !== null) {
    const matchStart = match.index;
    if (matchStart > cursor) {
      // Segment any intervening punctuation/emoji into grapheme clusters (`isWordLike: false`)
      const gap = input.slice(cursor, matchStart);
      for (const g of segmentGraphemes(gap)) {
        out.push({
          segment: g.segment,
          index: cursor + g.index,
          input,
          isWordLike: false,
        });
      }
    }
    const text = match[0];
    out.push({
      segment: text,
      index: matchStart,
      input,
      isWordLike: WORD_LIKE_RE.test(text),
    });
    cursor = matchStart + text.length;
  }

  if (cursor < len) {
    const tail = input.slice(cursor);
    for (const g of segmentGraphemes(tail)) {
      out.push({
        segment: g.segment,
        index: cursor + g.index,
        input,
        isWordLike: false,
      });
    }
  }

  return out;
}

// ---------------------------------------------------------------------------
// Sentence segmentation (`granularity: 'sentence'`)
// ---------------------------------------------------------------------------

// Splits after sentence-ending punctuation (ASCII or CJK) + optional closing quotes/brackets + trailing horizontal whitespace,
// or after line breaks (`\r\n`, `\n`, `\r`).
const SENTENCE_RE = /[^.!?。！？…\r\n]*(?:(?:[.!?。！？…]+["'”’」』】）)\]]*[^\S\r\n]*)|(?:\r\n|\r|\n)|$)/gu;

function segmentSentences(input) {
  const len = input.length;
  if (len === 0) return [];
  const out = [];
  SENTENCE_RE.lastIndex = 0;
  let cursor = 0;
  let match;

  while (cursor < len && (match = SENTENCE_RE.exec(input)) !== null) {
    const text = match[0];
    if (text.length === 0) {
      SENTENCE_RE.lastIndex = cursor + 1;
      continue;
    }
    out.push({
      segment: text,
      index: match.index,
      input,
    });
    cursor = match.index + text.length;
  }

  if (cursor < len) {
    out.push({
      segment: input.slice(cursor),
      index: cursor,
      input,
    });
  }

  return out;
}

function buildSegmentsList(input, granularity) {
  if (granularity === 'word') return segmentWords(input);
  if (granularity === 'sentence') return segmentSentences(input);
  return segmentGraphemes(input);
}

// ---------------------------------------------------------------------------
// ECMA-402 `Segments` & `Intl.Segmenter` classes
// ---------------------------------------------------------------------------

class SafeSegments {
  #input;
  #granularity;
  #segmentsCache = null;

  constructor(input, granularity) {
    this.#input = input;
    this.#granularity = granularity;
  }

  #ensureSegments() {
    if (this.#segmentsCache === null) {
      this.#segmentsCache = buildSegmentsList(this.#input, this.#granularity);
    }
    return this.#segmentsCache;
  }

  containing(codeUnitIndex) {
    const input = this.#input;
    const len = input.length;
    if (len === 0) return undefined;
    const num = Number(codeUnitIndex);
    if (num === Infinity || num === -Infinity) return undefined;
    const n = Number.isNaN(num) || num === 0 ? 0 : Math.trunc(num);
    if (n < 0 || n >= len) return undefined;

    const segments = this.#ensureSegments();
    // Binary search by UTF-16 code unit index
    let lo = 0;
    let hi = segments.length - 1;
    while (lo <= hi) {
      const mid = (lo + hi) >>> 1;
      const seg = segments[mid];
      if (n < seg.index) {
        hi = mid - 1;
      } else if (n >= seg.index + seg.segment.length) {
        lo = mid + 1;
      } else {
        // Return a fresh copy so caller mutations don't corrupt internal cache
        return { ...seg };
      }
    }
    return undefined;
  }

  [Symbol.iterator]() {
    const segments = this.#ensureSegments();
    let idx = 0;
    return {
      next() {
        if (idx < segments.length) {
          return { value: { ...segments[idx++] }, done: false };
        }
        return { value: undefined, done: true };
      },
      [Symbol.iterator]() {
        return this;
      },
    };
  }
}

export class SafeIntlSegmenter {
  #locale;
  #granularity;

  constructor(locales, options) {
    if (!new.target) {
      throw new TypeError("Constructor Intl.Segmenter requires 'new'");
    }
    const requested = normalizeLocaleList(locales);
    if (options !== undefined && (typeof options !== 'object' || options === null)) {
      throw new TypeError('Options must be an object');
    }
    const opts = options ?? {};

    const localeMatcher = opts.localeMatcher === undefined ? 'best fit' : String(opts.localeMatcher);
    if (!VALID_LOCALE_MATCHERS.has(localeMatcher)) {
      throw new RangeError(`Value ${localeMatcher} out of range for Intl.Segmenter options property localeMatcher`);
    }

    const granularity = opts.granularity === undefined ? 'grapheme' : String(opts.granularity);
    if (!VALID_GRANULARITIES.has(granularity)) {
      throw new RangeError(`Value ${granularity} out of range for Intl.Segmenter options property granularity`);
    }

    this.#locale = requested[0] || 'en';
    this.#granularity = granularity;
  }

  resolvedOptions() {
    return {
      locale: this.#locale,
      granularity: this.#granularity,
    };
  }

  segment(input) {
    return new SafeSegments(String(input), this.#granularity);
  }

  static supportedLocalesOf(locales, options) {
    if (options !== undefined && (typeof options !== 'object' || options === null)) {
      throw new TypeError('Options must be an object');
    }
    if (options && options.localeMatcher !== undefined) {
      const matcher = String(options.localeMatcher);
      if (!VALID_LOCALE_MATCHERS.has(matcher)) {
        throw new RangeError(`Value ${matcher} out of range for Intl.Segmenter options property localeMatcher`);
      }
    }
    return normalizeLocaleList(locales);
  }
}

Object.defineProperty(SafeIntlSegmenter, IOS_SAFE_SEGMENTER_SYMBOL, {
  value: true,
  enumerable: false,
  writable: false,
  configurable: false,
});

Object.defineProperty(SafeIntlSegmenter.prototype, Symbol.toStringTag, {
  value: 'Intl.Segmenter',
  configurable: true,
});

/**
 * Unconditionally replaces `targetGlobal.Intl.Segmenter` with `SafeIntlSegmenter`.
 * Idempotent and safe to invoke at the top of every iOS NodeMobile entrypoint.
 */
export function installIosSafeIntlSegmenter(targetGlobal = globalThis) {
  if (!targetGlobal || typeof targetGlobal !== 'object') return false;
  if (!targetGlobal.Intl || typeof targetGlobal.Intl !== 'object') {
    Object.defineProperty(targetGlobal, 'Intl', {
      value: {},
      writable: true,
      enumerable: false,
      configurable: true,
    });
  }
  if (targetGlobal.Intl.Segmenter?.[IOS_SAFE_SEGMENTER_SYMBOL] === true) {
    return true;
  }
  Object.defineProperty(targetGlobal.Intl, 'Segmenter', {
    value: SafeIntlSegmenter,
    writable: true,
    enumerable: false,
    configurable: true,
  });
  return true;
}

// Auto-install immediately on module import so any `--import` or top-level import
// protects the isolate before any third-party module can touch native `Intl.Segmenter`.
installIosSafeIntlSegmenter(globalThis);
