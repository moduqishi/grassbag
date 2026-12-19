import { execFile, spawn } from 'node:child_process';
import { existsSync, lstatSync, readlinkSync, realpathSync, statSync } from 'node:fs';
import { lstat, readdir, readFile, realpath, stat } from 'node:fs/promises';
import { basename, dirname, extname, isAbsolute, join, relative, resolve, sep } from 'node:path';
import { promisify } from 'node:util';
import { GbridgeError } from './http-util.js';

const execFileAsync = promisify(execFile);

export const DEFAULT_MAX_RESULTS = 100;
export const HARD_MAX_RESULTS = 300;
export const DEFAULT_TIMEOUT_MS = 4000;
export const MIN_TIMEOUT_MS = 100;
export const HARD_MAX_TIMEOUT_MS = 10_000;
export const DEFAULT_MAX_FILE_BYTES = 1024 * 1024; // 1 MiB
export const DEFAULT_MAX_FILES_VISITED = 5000;
export const DEFAULT_MAX_LINE_LENGTH = 400;
export const MAX_QUERY_LENGTH = 512;
export const MAX_REGEX_LENGTH = 256;
export const MAX_GLOB_LENGTH = 256;
export const MAX_GLOB_COUNT = 10;
export const DEFAULT_MAX_CONCURRENT_SEARCHES = 4;
export const DEFAULT_MAX_QUEUED_SEARCHES = 16;
const MAX_SUBMATCHES_PER_LINE = 20;
const MAX_RG_STDOUT_LINE_BYTES = 256 * 1024;
const MAX_RG_STDERR_BYTES = 16 * 1024;
const BINARY_PROBE_BYTES = 8192;
const MAX_TRAVERSAL_DEPTH = 64;
const RG_SIGKILL_GRACE_MS = 150;

export const DEFAULT_IGNORED_DIRS = new Set([
  '.git',
  'node_modules',
  'build',
  '.dart_tool',
  '.gradle',
  '.idea',
  '.vscode',
  '.next',
  '.nuxt',
  'Pods',
  'DerivedData',
  '__pycache__',
  '.venv',
  'venv',
  'target',
  'coverage',
  '.cache',
]);

const BINARY_EXTENSIONS = new Set([
  '.png', '.jpg', '.jpeg', '.gif', '.webp', '.bmp', '.ico', '.icns',
  '.pdf', '.zip', '.tar', '.gz', '.tgz', '.bz2', '.xz', '.7z', '.rar',
  '.wasm', '.so', '.dylib', '.dll', '.exe', '.bin', '.class', '.jar', '.war',
  '.pyc', '.pyo', '.o', '.a', '.obj', '.lib',
  '.ttf', '.otf', '.woff', '.woff2', '.eot',
  '.mp3', '.mp4', '.m4a', '.mov', '.avi', '.mkv', '.wav', '.flac', '.ogg', '.webm',
  '.sqlite', '.sqlite3', '.db',
  '.psd', '.ai', '.sketch', '.dmg', '.apk', '.ipa', '.aab',
]);

let cachedRgProbe = null; // { checked: boolean, bin: string | null }

export function resetRipgrepCacheForTests() {
  cachedRgProbe = null;
}

export function createSearchAbortedError() {
  return new GbridgeError(499, 'gbridge/search_aborted', 'workspace search aborted by client', { retryable: true });
}

export function createSearchLimiter({
  maxConcurrent = DEFAULT_MAX_CONCURRENT_SEARCHES,
  maxQueue = DEFAULT_MAX_QUEUED_SEARCHES,
} = {}) {
  const safeMaxConcurrent = Math.max(1, Math.round(Number(maxConcurrent) || DEFAULT_MAX_CONCURRENT_SEARCHES));
  const safeMaxQueue = Math.max(0, Math.round(Number(maxQueue ?? DEFAULT_MAX_QUEUED_SEARCHES)));
  let active = 0;
  const queue = [];

  const makeRelease = () => {
    let released = false;
    return () => {
      if (released) return;
      released = true;
      while (queue.length > 0) {
        const next = queue.shift();
        if (next.settled) continue;
        next.settled = true;
        next.signal?.removeEventListener?.('abort', next.onAbort);
        if (next.signal?.aborted) {
          next.reject(createSearchAbortedError());
          continue;
        }
        next.resolve(makeRelease());
        return;
      }
      active = Math.max(0, active - 1);
    };
  };

  return {
    get active() { return active; },
    get queued() { return queue.length; },
    get maxConcurrent() { return safeMaxConcurrent; },
    get maxQueue() { return safeMaxQueue; },
    acquire(signal) {
      if (signal?.aborted) {
        return Promise.reject(createSearchAbortedError());
      }
      if (active < safeMaxConcurrent) {
        active += 1;
        return Promise.resolve(makeRelease());
      }
      if (queue.length >= safeMaxQueue) {
        return Promise.reject(
          new GbridgeError(429, 'gbridge/search_overloaded', 'too many concurrent workspace searches', { retryable: true }),
        );
      }
      return new Promise((resolve, reject) => {
        const entry = {
          resolve,
          reject,
          signal,
          settled: false,
          onAbort: null,
        };
        entry.onAbort = () => {
          if (entry.settled) return;
          entry.settled = true;
          const idx = queue.indexOf(entry);
          if (idx >= 0) queue.splice(idx, 1);
          reject(createSearchAbortedError());
        };
        signal?.addEventListener?.('abort', entry.onAbort, { once: true });
        queue.push(entry);
      });
    },
  };
}

const defaultSearchLimiter = createSearchLimiter();

export function getDefaultSearchLimiter() {
  return defaultSearchLimiter;
}

function clampInt(raw, fallback, min, max) {
  if (raw === undefined || raw === null || raw === '') return fallback;
  const n = Number(raw);
  if (!Number.isFinite(n)) return fallback;
  return Math.max(min, Math.min(max, Math.round(n)));
}

export function parseBoolFlag(raw, fieldName, fallback = false) {
  if (raw === undefined || raw === null || raw === '') return fallback;
  if (typeof raw === 'boolean') return raw;
  const normalized = String(raw).trim().toLowerCase();
  if (normalized === '1' || normalized === 'true') return true;
  if (normalized === '0' || normalized === 'false') return false;
  throw new GbridgeError(400, 'gbridge/validation_error', `invalid boolean parameter ${fieldName}`);
}

function escapeRegExp(str) {
  return str.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

function validateQuery(rawQuery) {
  if (typeof rawQuery !== 'string' || rawQuery.length === 0) {
    throw new GbridgeError(400, 'gbridge/validation_error', 'query param q is required');
  }
  if (rawQuery.length > MAX_QUERY_LENGTH) {
    throw new GbridgeError(400, 'gbridge/validation_error', `query param q exceeds maximum length of ${MAX_QUERY_LENGTH}`);
  }
  if (rawQuery.includes('\0')) {
    throw new GbridgeError(400, 'gbridge/validation_error', 'query param q must not contain NUL bytes');
  }
  if (rawQuery.includes('\n') || rawQuery.includes('\r')) {
    throw new GbridgeError(400, 'gbridge/validation_error', 'query param q must be a single line');
  }
  return rawQuery;
}

const ASCII_ALL_MASK = (1n << 128n) - 1n;

function buildAsciiMask(predicate) {
  let mask = 0n;
  for (let code = 0; code < 128; code++) {
    if (predicate(code)) mask |= 1n << BigInt(code);
  }
  return mask;
}

const DIGIT_MASK = buildAsciiMask((c) => c >= 48 && c <= 57);
const WORD_MASK = buildAsciiMask(
  (c) => (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c === 95,
);
const SPACE_MASK = buildAsciiMask(
  (c) => c === 32 || c === 9 || c === 10 || c === 13 || c === 12 || c === 11,
);
const DOT_MASK = ASCII_ALL_MASK & ~(1n << 10n) & ~(1n << 13n);

function createEmptyCharSet() {
  return { asciiMask: 0n, nonAscii: new Set(), anyNonAscii: false };
}

function createAnyCharSet() {
  return { asciiMask: ASCII_ALL_MASK, nonAscii: new Set(), anyNonAscii: true };
}

function addCharCodeToSet(set, code, caseSensitive) {
  if (code < 128) {
    set.asciiMask |= 1n << BigInt(code);
    if (!caseSensitive) {
      if (code >= 65 && code <= 90) {
        set.asciiMask |= 1n << BigInt(code + 32);
      } else if (code >= 97 && code <= 122) {
        set.asciiMask |= 1n << BigInt(code - 32);
      }
    }
  } else {
    const ch = String.fromCodePoint(code);
    if (caseSensitive) {
      set.nonAscii.add(ch);
    } else {
      set.nonAscii.add(ch.toLowerCase());
      set.nonAscii.add(ch.toUpperCase());
    }
  }
}

function unionCharSets(target, source) {
  target.asciiMask |= source.asciiMask;
  if (source.anyNonAscii) {
    target.anyNonAscii = true;
  } else if (!target.anyNonAscii && source.nonAscii.size > 0) {
    for (const ch of source.nonAscii) target.nonAscii.add(ch);
  }
}

function charSetsOverlap(a, b) {
  if ((a.asciiMask & b.asciiMask) !== 0n) return true;
  if (a.anyNonAscii && b.anyNonAscii) return true;
  if (a.anyNonAscii && b.nonAscii.size > 0) return true;
  if (b.anyNonAscii && a.nonAscii.size > 0) return true;
  if (a.nonAscii.size > 0 && b.nonAscii.size > 0) {
    const [smaller, larger] = a.nonAscii.size <= b.nonAscii.size ? [a.nonAscii, b.nonAscii] : [b.nonAscii, a.nonAscii];
    for (const ch of smaller) {
      if (larger.has(ch)) return true;
    }
  }
  return false;
}

function shorthandCharSet(ch) {
  switch (ch) {
    case 'd':
      return { asciiMask: DIGIT_MASK, nonAscii: new Set(), anyNonAscii: false };
    case 'D':
      return { asciiMask: ASCII_ALL_MASK & ~DIGIT_MASK, nonAscii: new Set(), anyNonAscii: true };
    case 'w':
      return { asciiMask: WORD_MASK, nonAscii: new Set(), anyNonAscii: false };
    case 'W':
      return { asciiMask: ASCII_ALL_MASK & ~WORD_MASK, nonAscii: new Set(), anyNonAscii: true };
    case 's':
      return { asciiMask: SPACE_MASK, nonAscii: new Set(['\u00a0']), anyNonAscii: true };
    case 'S':
      return { asciiMask: ASCII_ALL_MASK & ~SPACE_MASK, nonAscii: new Set(), anyNonAscii: true };
    default:
      return null;
  }
}

/**
 * Static ReDoS guard for user-supplied search regular expressions.
 * Properly skips character classes `[...]` and escapes `\x`, then rejects:
 * - backreferences (`\1`..`\9`, `\k<...>`)
 * - lookaround assertions (`(?=...)`, `(?!...)`, `(?<=...)`, `(?<!...)`)
 * - nested repeating quantifiers (groups containing `+`/`*`/`{m,}` or variable `{m,n}` under an outer repeating quantifier)
 * - overlapping alternation under repetition (e.g. `(a|a)+`, `(a|aa)+`, `(\w|\d)+`, `(a|)+`)
 */
export function assertSafeSearchRegex(pattern, { caseSensitive = false } = {}) {
  if (typeof pattern !== 'string') {
    throw new GbridgeError(400, 'gbridge/invalid_regex', 'regular expression must be a string');
  }

  let pos = 0;
  const len = pattern.length;

  function parseEscapeInClass() {
    // Assumes pattern[pos] === '\\'
    pos += 1;
    if (pos >= len) return { kind: 'char', code: 92 };
    const ch = pattern[pos];
    pos += 1;
    const shorthand = shorthandCharSet(ch);
    if (shorthand) return { kind: 'set', set: shorthand };
    if (ch === 'p' || ch === 'P') {
      if (pattern[pos] === '{') {
        const close = pattern.indexOf('}', pos + 1);
        if (close !== -1) pos = close + 1;
      }
      return { kind: 'set', set: createAnyCharSet() };
    }
    if (ch === 'n') return { kind: 'char', code: 10 };
    if (ch === 'r') return { kind: 'char', code: 13 };
    if (ch === 't') return { kind: 'char', code: 9 };
    if (ch === 'f') return { kind: 'char', code: 12 };
    if (ch === 'v') return { kind: 'char', code: 11 };
    if (ch === '0') return { kind: 'char', code: 0 };
    if (ch === 'b') return { kind: 'char', code: 8 };
    if (ch === 'x' && pos + 2 <= len && /^[0-9a-fA-F]{2}$/.test(pattern.slice(pos, pos + 2))) {
      const code = parseInt(pattern.slice(pos, pos + 2), 16);
      pos += 2;
      return { kind: 'char', code };
    }
    if (ch === 'u') {
      if (pattern[pos] === '{') {
        const close = pattern.indexOf('}', pos + 1);
        if (close !== -1) {
          const hex = pattern.slice(pos + 1, close);
          if (/^[0-9a-fA-F]+$/.test(hex)) {
            const code = parseInt(hex, 16);
            pos = close + 1;
            if (code <= 0x10ffff) return { kind: 'char', code };
          }
        }
      } else if (pos + 4 <= len && /^[0-9a-fA-F]{4}$/.test(pattern.slice(pos, pos + 4))) {
        const code = parseInt(pattern.slice(pos, pos + 4), 16);
        pos += 4;
        return { kind: 'char', code };
      }
    }
    if (ch === 'c' && pos < len && /[a-zA-Z]/.test(pattern[pos])) {
      const code = pattern.charCodeAt(pos) % 32;
      pos += 1;
      return { kind: 'char', code };
    }
    return { kind: 'char', code: ch.codePointAt(0) };
  }

  function parseCharClass() {
    // Assumes pattern[pos] === '['
    pos += 1;
    const set = createEmptyCharSet();
    let negated = false;
    if (pos < len && pattern[pos] === '^') {
      negated = true;
      pos += 1;
    }
    while (pos < len && pattern[pos] !== ']') {
      let item;
      if (pattern[pos] === '\\') {
        item = parseEscapeInClass();
      } else {
        const code = pattern.codePointAt(pos);
        pos += code > 0xffff ? 2 : 1;
        item = { kind: 'char', code };
      }

      if (
        item.kind === 'char' &&
        pos + 1 < len &&
        pattern[pos] === '-' &&
        pattern[pos + 1] !== ']'
      ) {
        pos += 1; // skip '-'
        let endItem;
        if (pattern[pos] === '\\') {
          endItem = parseEscapeInClass();
        } else {
          const code = pattern.codePointAt(pos);
          pos += code > 0xffff ? 2 : 1;
          endItem = { kind: 'char', code };
        }
        if (endItem.kind === 'char' && endItem.code >= item.code) {
          const startCode = item.code;
          const endCode = endItem.code;
          if (endCode < 128) {
            for (let c = startCode; c <= endCode; c++) {
              addCharCodeToSet(set, c, caseSensitive);
            }
          } else {
            const asciiEnd = Math.min(endCode, 127);
            for (let c = startCode; c <= asciiEnd; c++) {
              addCharCodeToSet(set, c, caseSensitive);
            }
            set.anyNonAscii = true;
          }
        } else if (endItem.kind === 'set') {
          addCharCodeToSet(set, item.code, caseSensitive);
          addCharCodeToSet(set, 45, caseSensitive);
          unionCharSets(set, endItem.set);
        }
      } else if (item.kind === 'char') {
        addCharCodeToSet(set, item.code, caseSensitive);
      } else {
        unionCharSets(set, item.set);
      }
    }
    if (pos < len && pattern[pos] === ']') {
      pos += 1;
    }
    if (negated) {
      return {
        kind: 'atom',
        firstSet: {
          asciiMask: ASCII_ALL_MASK & ~set.asciiMask,
          nonAscii: new Set(),
          anyNonAscii: true,
        },
        nullable: false,
        isZeroWidth: false,
        hasUnboundedQuantifier: false,
        hasVariableRepeatQuantifier: false,
        hasOverlappingAlt: false,
      };
    }
    return {
      kind: 'atom',
      firstSet: set,
      nullable: false,
      isZeroWidth: false,
      hasUnboundedQuantifier: false,
      hasVariableRepeatQuantifier: false,
      hasOverlappingAlt: false,
    };
  }

  function parseEscapeAtom() {
    // Assumes pattern[pos] === '\\'
    pos += 1;
    if (pos >= len) {
      const set = createEmptyCharSet();
      addCharCodeToSet(set, 92, caseSensitive);
      return {
        kind: 'atom',
        firstSet: set,
        nullable: false,
        isZeroWidth: false,
        hasUnboundedQuantifier: false,
        hasVariableRepeatQuantifier: false,
        hasOverlappingAlt: false,
      };
    }
    const ch = pattern[pos];
    if (ch >= '1' && ch <= '9') {
      throw new GbridgeError(
        400,
        'gbridge/invalid_regex',
        'unsafe regular expression: backreferences are not allowed',
      );
    }
    if (ch === 'k' && pattern[pos + 1] === '<') {
      throw new GbridgeError(
        400,
        'gbridge/invalid_regex',
        'unsafe regular expression: named backreferences are not allowed',
      );
    }
    if (ch === 'b' || ch === 'B') {
      pos += 1;
      return {
        kind: 'atom',
        firstSet: createEmptyCharSet(),
        nullable: true,
        isZeroWidth: true,
        hasUnboundedQuantifier: false,
        hasVariableRepeatQuantifier: false,
        hasOverlappingAlt: false,
      };
    }
    // Rewind one char and reuse escape decoding.
    pos -= 1;
    const item = parseEscapeInClass();
    let firstSet;
    if (item.kind === 'set') {
      firstSet = item.set;
    } else {
      firstSet = createEmptyCharSet();
      addCharCodeToSet(firstSet, item.code, caseSensitive);
    }
    return {
      kind: 'atom',
      firstSet,
      nullable: false,
      isZeroWidth: false,
      hasUnboundedQuantifier: false,
      hasVariableRepeatQuantifier: false,
      hasOverlappingAlt: false,
    };
  }

  function parseQuantifier() {
    if (pos >= len) return null;
    const ch = pattern[pos];
    if (ch === '*') {
      pos += 1;
      if (pos < len && pattern[pos] === '?') pos += 1;
      return { min: 0, max: Infinity };
    }
    if (ch === '+') {
      pos += 1;
      if (pos < len && pattern[pos] === '?') pos += 1;
      return { min: 1, max: Infinity };
    }
    if (ch === '?') {
      pos += 1;
      if (pos < len && pattern[pos] === '?') pos += 1;
      return { min: 0, max: 1 };
    }
    if (ch === '{') {
      const m = /^\{(\d+)(?:,(\d*))?\}/.exec(pattern.slice(pos));
      if (m) {
        const min = Number(m[1]);
        const max = m[2] === undefined ? min : (m[2] === '' ? Infinity : Number(m[2]));
        pos += m[0].length;
        if (pos < len && pattern[pos] === '?') pos += 1;
        return { min, max };
      }
    }
    return null;
  }

  function parseGroup() {
    // Assumes pattern[pos] === '('
    pos += 1;
    if (pos < len && pattern[pos] === '?') {
      const next = pattern[pos + 1];
      if (next === '=' || next === '!') {
        throw new GbridgeError(
          400,
          'gbridge/invalid_regex',
          'unsafe regular expression: lookaround assertions are not allowed',
        );
      }
      if (next === '<') {
        const afterLt = pattern[pos + 2];
        if (afterLt === '=' || afterLt === '!') {
          throw new GbridgeError(
            400,
            'gbridge/invalid_regex',
            'unsafe regular expression: lookaround assertions are not allowed',
          );
        }
        const closeGt = pattern.indexOf('>', pos + 2);
        if (closeGt !== -1) {
          pos = closeGt + 1;
        } else {
          pos += 2;
        }
      } else if (next === ':') {
        pos += 2;
      } else {
        // Other group header (e.g. inline modifiers); advance past '?'
        pos += 1;
      }
    }
    const inner = parseAlternation(true);
    if (pos < len && pattern[pos] === ')') {
      pos += 1;
    }
    return inner;
  }

  function parseBranch(stopAtParen) {
    let branchNullable = true;
    const branchFirst = createEmptyCharSet();
    const prefixSets = [];
    let prefixOpen = true;
    let hasUnboundedQuantifier = false;
    let hasVariableRepeatQuantifier = false;
    let hasOverlappingAlt = false;

    while (pos < len) {
      const ch = pattern[pos];
      if (ch === '|' || (stopAtParen && ch === ')')) break;

      let node;
      if (ch === '\\') {
        node = parseEscapeAtom();
      } else if (ch === '[') {
        node = parseCharClass();
      } else if (ch === '(') {
        node = parseGroup();
      } else if (ch === '.') {
        pos += 1;
        node = {
          kind: 'atom',
          firstSet: { asciiMask: DOT_MASK, nonAscii: new Set(), anyNonAscii: true },
          nullable: false,
          isZeroWidth: false,
          hasUnboundedQuantifier: false,
          hasVariableRepeatQuantifier: false,
          hasOverlappingAlt: false,
        };
      } else if (ch === '^' || ch === '$') {
        pos += 1;
        node = {
          kind: 'atom',
          firstSet: createEmptyCharSet(),
          nullable: true,
          isZeroWidth: true,
          hasUnboundedQuantifier: false,
          hasVariableRepeatQuantifier: false,
          hasOverlappingAlt: false,
        };
      } else {
        const code = pattern.codePointAt(pos);
        pos += code > 0xffff ? 2 : 1;
        const set = createEmptyCharSet();
        addCharCodeToSet(set, code, caseSensitive);
        node = {
          kind: 'atom',
          firstSet: set,
          nullable: false,
          isZeroWidth: false,
          hasUnboundedQuantifier: false,
          hasVariableRepeatQuantifier: false,
          hasOverlappingAlt: false,
        };
      }

      const quant = parseQuantifier();
      if (quant) {
        const isUnbounded = quant.max === Infinity;
        const isRepeating = quant.max > 1;
        const isVariableRepeat = !isUnbounded && quant.max > 1 && quant.max > quant.min;

        if (node.kind === 'group' && isRepeating) {
          if (node.hasUnboundedQuantifier) {
            throw new GbridgeError(
              400,
              'gbridge/invalid_regex',
              'unsafe regular expression: nested repeating quantifiers are not allowed',
            );
          }
          if (node.hasVariableRepeatQuantifier && (isUnbounded || quant.max > 4)) {
            throw new GbridgeError(
              400,
              'gbridge/invalid_regex',
              'unsafe regular expression: nested repeating quantifiers are not allowed',
            );
          }
          if (node.hasOverlappingAlt) {
            throw new GbridgeError(
              400,
              'gbridge/invalid_regex',
              'unsafe regular expression: overlapping alternation with repetition is not allowed',
            );
          }
        }

        if (isUnbounded) hasUnboundedQuantifier = true;
        if (isVariableRepeat) hasVariableRepeatQuantifier = true;
      }

      if (node.hasUnboundedQuantifier) hasUnboundedQuantifier = true;
      if (node.hasVariableRepeatQuantifier) hasVariableRepeatQuantifier = true;
      if (node.hasOverlappingAlt) hasOverlappingAlt = true;

      if (prefixOpen && !node.isZeroWidth) {
        const isSingleFixedAtom =
          node.kind === 'atom' && (!quant || (quant.min === 1 && quant.max === 1));
        if (isSingleFixedAtom) {
          prefixSets.push(node.firstSet);
        } else {
          prefixOpen = false;
        }
      }

      if (branchNullable) {
        if (!node.isZeroWidth) {
          unionCharSets(branchFirst, node.firstSet);
        }
        const termNullable = node.nullable || (quant !== null && quant.min === 0);
        if (!termNullable) {
          branchNullable = false;
        }
      }
    }

    return {
      firstSet: branchFirst,
      prefixSets: prefixSets.length > 0 ? prefixSets : [branchFirst],
      nullable: branchNullable,
      hasUnboundedQuantifier,
      hasVariableRepeatQuantifier,
      hasOverlappingAlt,
    };
  }

  function branchesOverlap(a, b) {
    if (a.nullable || b.nullable) return true;
    const minLen = Math.min(a.prefixSets.length, b.prefixSets.length);
    if (minLen === 0) return true;
    for (let k = 0; k < minLen; k++) {
      if (!charSetsOverlap(a.prefixSets[k], b.prefixSets[k])) {
        return false;
      }
    }
    return true;
  }

  function parseAlternation(stopAtParen) {
    const branches = [parseBranch(stopAtParen)];
    while (pos < len && pattern[pos] === '|') {
      pos += 1;
      branches.push(parseBranch(stopAtParen));
    }

    const firstSet = createEmptyCharSet();
    let nullable = false;
    let hasUnboundedQuantifier = false;
    let hasVariableRepeatQuantifier = false;
    let hasOverlappingAlt = false;

    for (const b of branches) {
      unionCharSets(firstSet, b.firstSet);
      if (b.nullable) nullable = true;
      if (b.hasUnboundedQuantifier) hasUnboundedQuantifier = true;
      if (b.hasVariableRepeatQuantifier) hasVariableRepeatQuantifier = true;
      if (b.hasOverlappingAlt) hasOverlappingAlt = true;
    }

    if (branches.length > 1 && !hasOverlappingAlt) {
      if (nullable) {
        hasOverlappingAlt = true;
      } else {
        for (let i = 0; i < branches.length && !hasOverlappingAlt; i++) {
          for (let j = i + 1; j < branches.length; j++) {
            if (branchesOverlap(branches[i], branches[j])) {
              hasOverlappingAlt = true;
              break;
            }
          }
        }
      }
    }

    return {
      kind: 'group',
      branches,
      firstSet,
      nullable,
      isZeroWidth: false,
      hasUnboundedQuantifier,
      hasVariableRepeatQuantifier,
      hasOverlappingAlt,
    };
  }

  parseAlternation(false);
}

function compileSearchRegExp(query, { regex, caseSensitive }) {
  const flags = caseSensitive ? 'g' : 'gi';
  if (!regex) {
    return new RegExp(escapeRegExp(query), flags);
  }
  if (query.length > MAX_REGEX_LENGTH) {
    throw new GbridgeError(
      400,
      'gbridge/invalid_regex',
      `regular expression exceeds maximum length of ${MAX_REGEX_LENGTH}`,
    );
  }
  assertSafeSearchRegex(query, { caseSensitive });
  try {
    return new RegExp(query, flags);
  } catch (err) {
    throw new GbridgeError(400, 'gbridge/invalid_regex', `invalid regular expression: ${err?.message || 'syntax error'}`);
  }
}

export function validateGlobs(rawGlob) {
  if (rawGlob === undefined || rawGlob === null || rawGlob === '') return [];
  const items = Array.isArray(rawGlob) ? rawGlob : [rawGlob];
  const normalized = [];
  for (const item of items) {
    if (typeof item !== 'string') {
      throw new GbridgeError(400, 'gbridge/invalid_glob', 'glob parameter must be a string');
    }
    const trimmed = item.trim();
    if (!trimmed) continue;
    if (trimmed.length > MAX_GLOB_LENGTH) {
      throw new GbridgeError(400, 'gbridge/invalid_glob', `glob pattern exceeds maximum length of ${MAX_GLOB_LENGTH}`);
    }
    if (/[\x00-\x1f\x7f]/.test(trimmed)) {
      throw new GbridgeError(400, 'gbridge/invalid_glob', 'glob pattern contains invalid control characters');
    }
    const negated = trimmed.startsWith('!');
    const body = negated ? trimmed.slice(1) : trimmed;
    if (!body) {
      throw new GbridgeError(400, 'gbridge/invalid_glob', 'glob pattern cannot be empty');
    }
    const posixBody = body.replace(/\\/g, '/');
    if (
      posixBody.startsWith('/') ||
      posixBody.startsWith('~') ||
      /^[a-zA-Z]:/.test(posixBody) ||
      /(^|\/)\.\.(\/|$)/.test(posixBody)
    ) {
      throw new GbridgeError(400, 'gbridge/invalid_glob', 'glob pattern escapes workspace root');
    }
    normalized.push(negated ? `!${posixBody}` : posixBody);
  }
  if (normalized.length > MAX_GLOB_COUNT) {
    throw new GbridgeError(400, 'gbridge/invalid_glob', `too many glob patterns (max ${MAX_GLOB_COUNT})`);
  }
  return normalized;
}

const GLOB_OP_MATCH = 0;
const GLOB_OP_EPS = 1;
const GLOB_OP_CHAR = 2;
const GLOB_OP_ANY_NO_SLASH = 3;
const GLOB_OP_ANY = 4;
const GLOB_OP_CLASS = 5;
const MAX_GLOB_BRACE_DEPTH = 8;

function compileGlobCharClass(cls) {
  let idx = 0;
  let negated = false;
  if (cls[0] === '!' || cls[0] === '^') {
    negated = true;
    idx = 1;
  }
  if (idx >= cls.length) {
    throw new GbridgeError(400, 'gbridge/invalid_glob', 'empty character class in glob pattern');
  }
  const singles = new Set();
  const ranges = [];
  while (idx < cls.length) {
    const startCode = cls.charCodeAt(idx);
    if (idx + 2 < cls.length && cls[idx + 1] === '-') {
      const endCode = cls.charCodeAt(idx + 2);
      if (startCode > endCode) {
        throw new GbridgeError(400, 'gbridge/invalid_glob', 'invalid character range in glob pattern');
      }
      ranges.push([startCode, endCode]);
      idx += 3;
    } else {
      singles.add(startCode);
      idx += 1;
    }
  }
  return (ch) => {
    // Strictly forbid [...] character classes from matching path separator '/'.
    if (ch === '/') return false;
    const code = ch.charCodeAt(0);
    let hit = singles.has(code);
    if (!hit) {
      for (let r = 0; r < ranges.length; r++) {
        if (code >= ranges[r][0] && code <= ranges[r][1]) {
          hit = true;
          break;
        }
      }
    }
    return negated ? !hit : hit;
  };
}

function findMatchingBraceClose(str, openIdx) {
  let depth = 0;
  let inClass = false;
  for (let i = openIdx; i < str.length; i++) {
    const ch = str[i];
    if (inClass) {
      if (ch === ']') inClass = false;
      continue;
    }
    if (ch === '[') {
      inClass = true;
      continue;
    }
    if (ch === '{') {
      depth += 1;
      if (depth > MAX_GLOB_BRACE_DEPTH) return -1;
    } else if (ch === '}') {
      depth -= 1;
      if (depth === 0) return i;
    }
  }
  return -1;
}

function splitTopLevelBraceAlts(inner) {
  const alts = [];
  let depth = 0;
  let inClass = false;
  let start = 0;
  for (let i = 0; i < inner.length; i++) {
    const ch = inner[i];
    if (inClass) {
      if (ch === ']') inClass = false;
      continue;
    }
    if (ch === '[') {
      inClass = true;
      continue;
    }
    if (ch === '{') {
      depth += 1;
    } else if (ch === '}') {
      depth -= 1;
    } else if (ch === ',' && depth === 0) {
      alts.push(inner.slice(start, i));
      start = i + 1;
    }
  }
  alts.push(inner.slice(start));
  return alts;
}

/**
 * Compiles a single glob pattern body into a Thompson NFA state machine.
 * Runs in strictly O(N * M) time (linear in path length N, linear in pattern
 * length M) with zero backtracking.
 */
function compileGlobBodyNfa(pattern) {
  const collapsed = pattern.replace(/\*{3,}/g, '**');
  const hasSlash = collapsed.includes('/');
  const clean = collapsed.replace(/^\.\//, '');

  const states = [];
  const addStateNode = (type, out1 = -1, out2 = -1, ch = '', test = null) => {
    const id = states.length;
    states.push({ type, out1, out2, ch, test });
    return id;
  };

  function buildSegment(seg, braceDepth) {
    const start = addStateNode(GLOB_OP_EPS);
    let tail = start;

    const appendFrag = (fragStart, fragEnd) => {
      states[tail].out1 = fragStart;
      tail = fragEnd;
    };

    let i = 0;
    while (i < seg.length) {
      const ch = seg[i];
      if (ch === '*') {
        if (seg[i + 1] === '*') {
          if (seg[i + 2] === '/') {
            // '**/' matches either empty string or any prefix ending with '/'
            const split = addStateNode(GLOB_OP_EPS);
            const loop = addStateNode(GLOB_OP_EPS);
            const any = addStateNode(GLOB_OP_ANY, loop);
            const slash = addStateNode(GLOB_OP_CHAR, -1, -1, '/');
            const end = addStateNode(GLOB_OP_EPS);
            states[loop].out1 = any;
            states[loop].out2 = slash;
            states[slash].out1 = end;
            states[split].out1 = loop;
            states[split].out2 = end;
            appendFrag(split, end);
            i += 3;
          } else {
            // '**' matches zero or more of any char including '/'
            const loop = addStateNode(GLOB_OP_EPS);
            const any = addStateNode(GLOB_OP_ANY, loop);
            const end = addStateNode(GLOB_OP_EPS);
            states[loop].out1 = any;
            states[loop].out2 = end;
            appendFrag(loop, end);
            i += 2;
          }
        } else {
          // '*' matches zero or more non-slash chars
          const loop = addStateNode(GLOB_OP_EPS);
          const anyNonSlash = addStateNode(GLOB_OP_ANY_NO_SLASH, loop);
          const end = addStateNode(GLOB_OP_EPS);
          states[loop].out1 = anyNonSlash;
          states[loop].out2 = end;
          appendFrag(loop, end);
          i += 1;
        }
        continue;
      }

      if (ch === '?') {
        const node = addStateNode(GLOB_OP_ANY_NO_SLASH);
        const end = addStateNode(GLOB_OP_EPS);
        states[node].out1 = end;
        appendFrag(node, end);
        i += 1;
        continue;
      }

      if (ch === '{' && braceDepth < MAX_GLOB_BRACE_DEPTH) {
        const close = findMatchingBraceClose(seg, i);
        if (close > i + 1) {
          const alts = splitTopLevelBraceAlts(seg.slice(i + 1, close));
          const end = addStateNode(GLOB_OP_EPS);
          let branchHead = -1;
          for (let a = alts.length - 1; a >= 0; a--) {
            const frag = buildSegment(alts[a], braceDepth + 1);
            states[frag.end].out1 = end;
            if (branchHead === -1) {
              branchHead = frag.start;
            } else {
              branchHead = addStateNode(GLOB_OP_EPS, frag.start, branchHead);
            }
          }
          appendFrag(branchHead, end);
          i = close + 1;
          continue;
        }
      }

      if (ch === '[') {
        const close = seg.indexOf(']', i + 1);
        if (close > i + 1) {
          const cls = seg.slice(i + 1, close);
          const test = compileGlobCharClass(cls);
          const node = addStateNode(GLOB_OP_CLASS, -1, -1, '', test);
          const end = addStateNode(GLOB_OP_EPS);
          states[node].out1 = end;
          appendFrag(node, end);
          i = close + 1;
          continue;
        }
      }

      const node = addStateNode(GLOB_OP_CHAR, -1, -1, ch);
      const end = addStateNode(GLOB_OP_EPS);
      states[node].out1 = end;
      appendFrag(node, end);
      i += 1;
    }

    return { start, end: tail };
  }

  const root = buildSegment(clean, 0);
  const acceptState = addStateNode(GLOB_OP_MATCH);
  states[root.end].out1 = acceptState;

  const numStates = states.length;
  const seen = new Int32Array(numStates);
  let gen = 0;
  let current = [];
  let next = [];
  const stack = [];

  const nextGen = () => {
    gen += 1;
    if (gen >= 0x7fffffff) {
      seen.fill(0);
      gen = 1;
    }
  };

  const addEpsilonClosure = (list, stateId) => {
    stack.push(stateId);
    while (stack.length > 0) {
      const id = stack.pop();
      if (id === -1 || seen[id] === gen) continue;
      seen[id] = gen;
      const st = states[id];
      if (st.type === GLOB_OP_EPS) {
        if (st.out2 !== -1) stack.push(st.out2);
        if (st.out1 !== -1) stack.push(st.out1);
      } else {
        list.push(id);
      }
    }
  };

  const test = (input) => {
    nextGen();
    current.length = 0;
    addEpsilonClosure(current, root.start);

    for (let i = 0; i < input.length; i++) {
      if (current.length === 0) return false;
      const ch = input[i];
      nextGen();
      next.length = 0;
      for (let j = 0; j < current.length; j++) {
        const st = states[current[j]];
        if (
          (st.type === GLOB_OP_CHAR && st.ch === ch) ||
          st.type === GLOB_OP_ANY ||
          (st.type === GLOB_OP_ANY_NO_SLASH && ch !== '/') ||
          (st.type === GLOB_OP_CLASS && ch !== '/' && st.test(ch))
        ) {
          addEpsilonClosure(next, st.out1);
        }
      }
      const tmp = current;
      current = next;
      next = tmp;
    }

    for (let j = 0; j < current.length; j++) {
      if (states[current[j]].type === GLOB_OP_MATCH) return true;
    }
    return false;
  };

  return {
    matchBasename: !hasSlash,
    test,
  };
}

export function compileGlobMatcher(globs) {
  if (!globs || globs.length === 0) return () => true;
  const rules = globs.map((g) => {
    const negated = g.startsWith('!');
    const body = negated ? g.slice(1) : g;
    const { matchBasename, test } = compileGlobBodyNfa(body);
    return { negated, matchBasename, test };
  });
  const hasPositive = rules.some((r) => !r.negated);
  return (relPosixPath, fileBaseName, relFromTargetPosix = null) => {
    let included = !hasPositive;
    for (const rule of rules) {
      if (rule.matchBasename) {
        if (rule.test(fileBaseName)) {
          included = !rule.negated;
        }
      } else if (
        rule.test(relPosixPath) ||
        (relFromTargetPosix && relFromTargetPosix !== relPosixPath && rule.test(relFromTargetPosix))
      ) {
        included = !rule.negated;
      }
    }
    return included;
  };
}

function resolveRealpathOrAncestor(absPath) {
  try {
    return realpathSync(absPath);
  } catch {
    const trailing = [];
    let cur = absPath;
    while (true) {
      const parent = dirname(cur);
      if (parent === cur) return absPath;
      trailing.unshift(basename(cur));
      cur = parent;
      try {
        const realAncestor = realpathSync(cur);
        return join(realAncestor, ...trailing);
      } catch {
        // Keep walking up.
      }
    }
  }
}

export function resolveContainedSearchRoot(workspaceRoot, subPath) {
  if (typeof workspaceRoot !== 'string' || !workspaceRoot.trim()) {
    throw new GbridgeError(400, 'gbridge/validation_error', 'workspace base directory is required');
  }
  if (typeof subPath === 'string' && subPath.includes('\0')) {
    throw new GbridgeError(400, 'gbridge/validation_error', 'path must not contain NUL bytes');
  }
  let realBase;
  try {
    realBase = realpathSync(resolve(workspaceRoot));
  } catch {
    throw new GbridgeError(400, 'gbridge/validation_error', 'workspace base directory could not be resolved');
  }
  const cleanRel = typeof subPath === 'string' && subPath.trim() ? subPath.trim() : '.';
  const candidate = isAbsolute(cleanRel) ? resolve(cleanRel) : resolve(realBase, cleanRel);

  const relLex = relative(realBase, candidate);
  if (relLex === '..' || relLex.startsWith(`..${sep}`) || isAbsolute(relLex)) {
    throw new GbridgeError(403, 'gbridge/path_outside_workspace', 'requested path escapes workspace root');
  }

  const resolvedCheck = resolveRealpathOrAncestor(candidate);
  if (resolvedCheck !== realBase && !resolvedCheck.startsWith(`${realBase}${sep}`)) {
    throw new GbridgeError(403, 'gbridge/path_outside_workspace', 'resolved symlink escapes workspace root');
  }

  let lstatInfo;
  try {
    lstatInfo = lstatSync(candidate);
  } catch (err) {
    if (err?.code === 'ENOENT') {
      throw new GbridgeError(404, 'gbridge/file_not_found', 'requested search path does not exist');
    }
    if (err?.code === 'ELOOP') {
      throw new GbridgeError(400, 'gbridge/symlink_loop', 'symbolic link loop detected in search path');
    }
    if (err?.code === 'ENAMETOOLONG') {
      throw new GbridgeError(400, 'gbridge/validation_error', 'requested search path is too long');
    }
    if (err?.code === 'EACCES' || err?.code === 'EPERM') {
      throw new GbridgeError(403, 'gbridge/file_access_denied', 'permission denied accessing search path');
    }
    throw err;
  }

  let realTarget;
  try {
    realTarget = realpathSync(candidate);
  } catch (err) {
    if (err?.code === 'ELOOP') {
      throw new GbridgeError(400, 'gbridge/symlink_loop', 'symbolic link loop detected in search path');
    }
    if (err?.code === 'ENAMETOOLONG') {
      throw new GbridgeError(400, 'gbridge/validation_error', 'requested search path is too long');
    }
    if (err?.code === 'EACCES' || err?.code === 'EPERM') {
      throw new GbridgeError(403, 'gbridge/file_access_denied', 'permission denied accessing search path');
    }
    if (err?.code === 'ENOENT') {
      if (lstatInfo.isSymbolicLink()) {
        try {
          const linkTarget = readlinkSync(candidate);
          const resolvedLink = isAbsolute(linkTarget)
            ? resolve(linkTarget)
            : resolve(dirname(candidate), linkTarget);
          const checkLink = resolveRealpathOrAncestor(resolvedLink);
          if (checkLink !== realBase && !checkLink.startsWith(`${realBase}${sep}`)) {
            throw new GbridgeError(403, 'gbridge/path_outside_workspace', 'resolved symlink escapes workspace root');
          }
        } catch (linkErr) {
          if (linkErr instanceof GbridgeError) throw linkErr;
        }
      }
      throw new GbridgeError(404, 'gbridge/file_not_found', 'requested search path does not exist');
    }
    throw err;
  }

  if (realTarget !== realBase && !realTarget.startsWith(`${realBase}${sep}`)) {
    throw new GbridgeError(403, 'gbridge/path_outside_workspace', 'resolved symlink escapes workspace root');
  }

  const st = lstatInfo.isSymbolicLink() ? statSync(realTarget) : lstatInfo;
  if (!st.isDirectory() && !st.isFile()) {
    throw new GbridgeError(400, 'gbridge/validation_error', 'requested search path must be a directory or regular file');
  }

  const relTargetRaw = relative(realBase, realTarget).replace(/\\/g, '/');
  return {
    realBase,
    realTarget,
    relTarget: relTargetRaw || '.',
    isFile: st.isFile(),
  };
}

function stripTrailingEol(line) {
  if (line.endsWith('\r\n')) return line.slice(0, -2);
  if (line.endsWith('\n') || line.endsWith('\r')) return line.slice(0, -1);
  return line;
}

function utf8ByteOffsetToCharIndex(str, byteOffset) {
  if (!Number.isFinite(byteOffset) || byteOffset <= 0) return 0;
  const buf = Buffer.from(str, 'utf8');
  if (buf.length === str.length) {
    return Math.min(byteOffset, str.length);
  }
  const clamped = Math.min(byteOffset, buf.length);
  return buf.subarray(0, clamped).toString('utf8').length;
}

function formatLineMatch(rawLine, rawSubmatches, maxLineLength = DEFAULT_MAX_LINE_LENGTH) {
  const cleanLine = stripTrailingEol(rawLine);
  const firstStart = rawSubmatches.length > 0 ? rawSubmatches[0].start : 0;
  const column = firstStart + 1;

  if (cleanLine.length <= maxLineLength) {
    return {
      column,
      text: cleanLine,
      submatches: rawSubmatches.slice(0, MAX_SUBMATCHES_PER_LINE),
    };
  }

  const winStart = firstStart >= Math.max(0, maxLineLength - 40)
    ? Math.max(0, firstStart - 40)
    : 0;
  const winEnd = Math.min(cleanLine.length, winStart + maxLineLength);
  const prefix = winStart > 0 ? '…' : '';
  const suffix = winEnd < cleanLine.length ? '…' : '';
  const text = `${prefix}${cleanLine.slice(winStart, winEnd)}${suffix}`;

  const adjusted = [];
  for (const sm of rawSubmatches) {
    if (adjusted.length >= MAX_SUBMATCHES_PER_LINE) break;
    if (sm.end <= winStart || sm.start >= winEnd) continue;
    const clippedStart = Math.max(sm.start, winStart);
    const clippedEnd = Math.min(sm.end, winEnd);
    const start = prefix.length + (clippedStart - winStart);
    const end = prefix.length + (clippedEnd - winStart);
    adjusted.push({
      start,
      end,
      match: text.slice(start, end),
    });
  }

  return {
    column,
    text,
    submatches: adjusted,
  };
}

function normalizeMatchPath(rawPath) {
  if (typeof rawPath !== 'string' || !rawPath) return null;
  let clean = rawPath.replace(/\\/g, '/').replace(/^\.\//, '');
  while (clean.startsWith('./')) clean = clean.slice(2);
  if (!clean || clean.startsWith('/') || /^[a-zA-Z]:\//.test(clean)) return null;
  if (/(^|\/)\.\.(\/|$)/.test(clean)) return null;
  return clean;
}

export async function detectRipgrepBinary() {
  if (cachedRgProbe?.checked) {
    return cachedRgProbe.bin;
  }
  const candidates = ['rg'];
  if (process.platform === 'darwin') {
    candidates.push('/opt/homebrew/bin/rg', '/usr/local/bin/rg');
  } else if (process.platform === 'linux') {
    candidates.push('/usr/bin/rg', '/usr/local/bin/rg');
  }
  for (const bin of candidates) {
    if (bin.includes('/') && !existsSync(bin)) continue;
    try {
      await execFileAsync(bin, ['--version'], {
        timeout: 1500,
        maxBuffer: 16 * 1024,
        windowsHide: true,
      });
      cachedRgProbe = { checked: true, bin };
      return bin;
    } catch {
      // Try next candidate.
    }
  }
  cachedRgProbe = { checked: true, bin: null };
  return null;
}

async function searchWithRipgrep({
  rgBin,
  realBase,
  relTarget,
  isFile,
  query,
  regex,
  caseSensitive,
  globs,
  maxResults,
  timeoutMs,
  maxFileBytes,
  maxLineLength,
  ignoredDirs,
  startTime,
  signal,
}) {
  if (signal?.aborted) {
    throw createSearchAbortedError();
  }
  const args = [
    '--json',
    '--no-config',
    '--no-follow',
    '--color=never',
    '--max-filesize',
    String(maxFileBytes),
    '--max-count',
    String(maxResults + 1),
    caseSensitive ? '--case-sensitive' : '--ignore-case',
  ];
  if (!regex) {
    args.push('--fixed-strings');
  }
  if (!isFile) {
    const firstSegment = relTarget === '.' ? '' : relTarget.split('/')[0];
    for (const dir of ignoredDirs) {
      if (firstSegment === dir) continue;
      args.push(`--glob=!${dir}/**`);
    }
  }
  for (const g of globs) {
    args.push(`--glob=${g}`);
  }
  // Always terminate option parsing before untrusted query pattern and path.
  args.push('--', query, relTarget);

  return new Promise((resolvePromise, rejectPromise) => {
    if (signal?.aborted) {
      rejectPromise(createSearchAbortedError());
      return;
    }
    let child;
    try {
      child = spawn(rgBin, args, {
        cwd: realBase,
        shell: false,
        stdio: ['ignore', 'pipe', 'pipe'],
        windowsHide: true,
      });
    } catch (err) {
      if (err?.code === 'ENOENT' || err?.code === 'EACCES') {
        resolvePromise({ fallbackToNode: true });
        return;
      }
      rejectPromise(err);
      return;
    }

    const matches = [];
    let truncated = false;
    let stoppedEarly = false;
    let timedOut = false;
    let aborted = false;
    let exited = false;
    let sigtermSent = false;
    let spawnFailed = false;
    let settled = false;
    let stderrBuf = '';
    let lineBuf = '';
    let lineOversized = false;
    let killEscalationTimer = null;
    let abortSettleTimer = null;

    const terminateChild = (destroyStreams = false) => {
      if (!child || exited) return;
      if (destroyStreams) {
        try { child.stdout?.destroy(); } catch { /* ignore */ }
        try { child.stderr?.destroy(); } catch { /* ignore */ }
      }
      if (!sigtermSent) {
        sigtermSent = true;
        try {
          child.kill('SIGTERM');
        } catch {
          // Ignore already-exited process errors.
        }
      }
      if (!killEscalationTimer) {
        killEscalationTimer = setTimeout(() => {
          killEscalationTimer = null;
          if (exited || (child.exitCode !== null || child.signalCode !== null)) return;
          try {
            child.kill('SIGKILL');
          } catch {
            // Ignore.
          }
        }, RG_SIGKILL_GRACE_MS);
        killEscalationTimer.unref?.();
      }
    };

    const cleanupTimers = () => {
      clearTimeout(timer);
      if (killEscalationTimer) {
        clearTimeout(killEscalationTimer);
        killEscalationTimer = null;
      }
      if (abortSettleTimer) {
        clearTimeout(abortSettleTimer);
        abortSettleTimer = null;
      }
      signal?.removeEventListener?.('abort', onAbort);
    };

    const onAbort = () => {
      if (aborted || settled) return;
      aborted = true;
      stoppedEarly = true;
      terminateChild(true);
      if (!abortSettleTimer) {
        abortSettleTimer = setTimeout(() => {
          abortSettleTimer = null;
          if (settled) return;
          settled = true;
          cleanupTimers();
          rejectPromise(createSearchAbortedError());
        }, RG_SIGKILL_GRACE_MS + 250);
        abortSettleTimer.unref?.();
      }
    };

    signal?.addEventListener?.('abort', onAbort, { once: true });

    const timer = setTimeout(() => {
      timedOut = true;
      truncated = true;
      stoppedEarly = true;
      terminateChild(true);
    }, timeoutMs);
    timer.unref?.();

    const processJsonLine = (rawJsonLine) => {
      if (stoppedEarly || aborted || !rawJsonLine) return;
      let event;
      try {
        event = JSON.parse(rawJsonLine);
      } catch {
        return;
      }
      if (event?.type !== 'match' || !event.data) return;
      const rawPath = event.data.path?.text;
      const rawLine = event.data.lines?.text;
      const lineNo = Number(event.data.line_number);
      if (typeof rawPath !== 'string' || typeof rawLine !== 'string' || !Number.isFinite(lineNo)) {
        return;
      }
      const normPath = normalizeMatchPath(rawPath);
      if (!normPath) return;

      if (matches.length >= maxResults) {
        truncated = true;
        stoppedEarly = true;
        terminateChild(false);
        return;
      }

      const cleanLine = stripTrailingEol(rawLine);
      const rawSubmatches = [];
      if (Array.isArray(event.data.submatches)) {
        for (const sm of event.data.submatches) {
          if (rawSubmatches.length >= MAX_SUBMATCHES_PER_LINE) break;
          const start = utf8ByteOffsetToCharIndex(cleanLine, Number(sm?.start ?? 0));
          const end = utf8ByteOffsetToCharIndex(cleanLine, Number(sm?.end ?? start));
          const matchText = typeof sm?.match?.text === 'string'
            ? sm.match.text
            : cleanLine.slice(start, end);
          rawSubmatches.push({ start, end, match: matchText });
        }
      }

      const formatted = formatLineMatch(cleanLine, rawSubmatches, maxLineLength);
      matches.push({
        path: normPath,
        line: lineNo,
        column: formatted.column,
        text: formatted.text,
        submatches: formatted.submatches,
      });
    };

    child.stdout.setEncoding('utf8');
    child.stdout.on('data', (chunk) => {
      if (stoppedEarly || aborted) return;
      let offset = 0;
      while (offset < chunk.length) {
        const nl = chunk.indexOf('\n', offset);
        if (nl === -1) {
          if (!lineOversized) {
            if (lineBuf.length + (chunk.length - offset) > MAX_RG_STDOUT_LINE_BYTES) {
              lineOversized = true;
              lineBuf = '';
            } else {
              lineBuf += chunk.slice(offset);
            }
          }
          break;
        }
        if (!lineOversized) {
          const piece = chunk.slice(offset, nl);
          if (lineBuf.length + piece.length <= MAX_RG_STDOUT_LINE_BYTES) {
            processJsonLine(lineBuf + piece);
          }
        }
        lineBuf = '';
        lineOversized = false;
        offset = nl + 1;
        if (stoppedEarly || aborted) break;
      }
    });

    child.stderr.setEncoding('utf8');
    child.stderr.on('data', (chunk) => {
      if (stderrBuf.length < MAX_RG_STDERR_BYTES) {
        stderrBuf += chunk.slice(0, MAX_RG_STDERR_BYTES - stderrBuf.length);
      }
    });

    child.once('exit', () => {
      exited = true;
      if (killEscalationTimer) {
        clearTimeout(killEscalationTimer);
        killEscalationTimer = null;
      }
      if (aborted && !settled) {
        settled = true;
        cleanupTimers();
        rejectPromise(createSearchAbortedError());
      }
    });

    child.on('error', (err) => {
      exited = true;
      cleanupTimers();
      if (settled) return;
      settled = true;
      if (aborted) {
        rejectPromise(createSearchAbortedError());
        return;
      }
      if (err?.code === 'ENOENT' || err?.code === 'EACCES') {
        spawnFailed = true;
        resolvePromise({ fallbackToNode: true });
        return;
      }
      rejectPromise(err);
    });

    child.on('close', (code) => {
      exited = true;
      cleanupTimers();
      if (settled || spawnFailed) return;
      settled = true;
      if (aborted) {
        rejectPromise(createSearchAbortedError());
        return;
      }

      if (!stoppedEarly && !lineOversized && lineBuf.trim()) {
        processJsonLine(lineBuf);
      }

      if (code === 2 && !stoppedEarly && !timedOut) {
        const lowerErr = stderrBuf.toLowerCase();
        if (
          regex &&
          (lowerErr.includes('look-around') || lowerErr.includes('backreferences are not supported'))
        ) {
          resolvePromise({ fallbackToNode: true });
          return;
        }
        if (
          (lowerErr.includes('regex parse error') ||
            (regex && (lowerErr.includes('compiled regex exceeds size limit') || lowerErr.includes('regex error')))) &&
          matches.length === 0
        ) {
          rejectPromise(new GbridgeError(400, 'gbridge/invalid_regex', stderrBuf.trim() || 'invalid regular expression'));
          return;
        }
        if (lowerErr.includes('error parsing glob') && matches.length === 0) {
          rejectPromise(new GbridgeError(400, 'gbridge/invalid_glob', stderrBuf.trim() || 'invalid glob pattern'));
          return;
        }
      }

      resolvePromise({
        fallbackToNode: false,
        result: {
          ok: true,
          query,
          engine: 'rg',
          truncated,
          durationMs: Math.max(0, Date.now() - startTime),
          totalMatches: matches.length,
          matches,
        },
      });
    });
  });
}

function isLikelyBinaryBuffer(buf) {
  const probeLen = Math.min(buf.length, BINARY_PROBE_BYTES);
  for (let i = 0; i < probeLen; i++) {
    if (buf[i] === 0) return true;
  }
  return false;
}

async function scanSingleFileNode({
  fullFilePath,
  relPath,
  regex,
  searchRegex,
  maxFileBytes,
  maxLineLength,
  maxResults,
  deadline,
  matches,
  signal,
}) {
  if (signal?.aborted) {
    throw createSearchAbortedError();
  }
  let st;
  try {
    st = await stat(fullFilePath);
  } catch {
    return { truncated: false, hitLimit: false };
  }
  if (!st.isFile() || st.size === 0 || st.size > maxFileBytes) {
    return { truncated: false, hitLimit: false };
  }
  if (signal?.aborted) {
    throw createSearchAbortedError();
  }

  let buf;
  try {
    buf = await readFile(fullFilePath, signal ? { signal } : undefined);
  } catch (err) {
    if (signal?.aborted || err?.name === 'AbortError' || err?.code === 'ABORT_ERR') {
      throw createSearchAbortedError();
    }
    return { truncated: false, hitLimit: false };
  }
  if (signal?.aborted) {
    throw createSearchAbortedError();
  }
  if (buf.length === 0 || buf.length > maxFileBytes || isLikelyBinaryBuffer(buf)) {
    return { truncated: false, hitLimit: false };
  }

  const content = buf.toString('utf8');
  const lines = content.split('\n');
  for (let idx = 0; idx < lines.length; idx++) {
    if ((idx & 0xff) === 0) {
      if (signal?.aborted) throw createSearchAbortedError();
      if (Date.now() >= deadline) {
        return { truncated: true, hitLimit: true };
      }
    }
    const cleanLine = stripTrailingEol(lines[idx]);
    if (!cleanLine && !regex) continue;

    searchRegex.lastIndex = 0;
    const rawSubmatches = [];
    let m;
    while ((m = searchRegex.exec(cleanLine)) !== null) {
      if (rawSubmatches.length < MAX_SUBMATCHES_PER_LINE) {
        rawSubmatches.push({
          start: m.index,
          end: m.index + m[0].length,
          match: m[0],
        });
      }
      if (m[0].length === 0) {
        searchRegex.lastIndex += 1;
        if (searchRegex.lastIndex > cleanLine.length) break;
      }
      if (rawSubmatches.length >= MAX_SUBMATCHES_PER_LINE) break;
    }

    if (rawSubmatches.length > 0) {
      if (matches.length >= maxResults) {
        return { truncated: true, hitLimit: true };
      }
      const formatted = formatLineMatch(cleanLine, rawSubmatches, maxLineLength);
      matches.push({
        path: relPath,
        line: idx + 1,
        column: formatted.column,
        text: formatted.text,
        submatches: formatted.submatches,
      });
    }
  }

  return { truncated: false, hitLimit: false };
}

function directoryInodeKey(st) {
  if (!st || typeof st.ino !== 'number' || !Number.isFinite(st.ino) || st.ino <= 0) return null;
  const dev = typeof st.dev === 'number' && Number.isFinite(st.dev) ? st.dev : 0;
  return `${dev}:${st.ino}`;
}

async function searchWithNode({
  realBase,
  realTarget,
  relTarget,
  isFile,
  query,
  regex,
  searchRegex,
  globs,
  maxResults,
  timeoutMs,
  maxFileBytes,
  maxFilesVisited,
  maxLineLength,
  ignoredDirs,
  startTime,
  execStartTime = startTime,
  signal,
}) {
  if (signal?.aborted) {
    throw createSearchAbortedError();
  }
  const globMatches = compileGlobMatcher(globs);
  const matches = [];
  let truncated = false;
  let filesVisited = 0;
  const deadline = execStartTime + timeoutMs;

  if (isFile) {
    const fileName = basename(realTarget);
    const ext = extname(fileName).toLowerCase();
    if (!BINARY_EXTENSIONS.has(ext) && globMatches(relTarget, fileName, fileName)) {
      const scan = await scanSingleFileNode({
        fullFilePath: realTarget,
        relPath: relTarget,
        regex,
        searchRegex,
        maxFileBytes,
        maxLineLength,
        maxResults,
        deadline,
        matches,
        signal,
      });
      if (scan.truncated) truncated = true;
    }
    return {
      ok: true,
      query,
      engine: 'node',
      truncated,
      durationMs: Math.max(0, Date.now() - startTime),
      totalMatches: matches.length,
      matches,
    };
  }

  const visitedRealDirs = new Set([realTarget]);
  const visitedDirInodes = new Set();
  try {
    const rootSt = await stat(realTarget);
    const rootKey = directoryInodeKey(rootSt);
    if (rootKey) visitedDirInodes.add(rootKey);
  } catch {
    // Best-effort root inode seed.
  }

  const stack = [{ dir: realTarget, depth: 0 }];
  while (stack.length > 0) {
    if (signal?.aborted) {
      throw createSearchAbortedError();
    }
    if (Date.now() >= deadline) {
      truncated = true;
      break;
    }
    const { dir, depth } = stack.pop();
    let dirents;
    try {
      dirents = await readdir(dir, { withFileTypes: true });
    } catch {
      continue;
    }
    if (signal?.aborted) {
      throw createSearchAbortedError();
    }
    dirents.sort((a, b) => a.name.localeCompare(b.name));

    const childDirs = [];
    let stopAll = false;

    for (const d of dirents) {
      if (signal?.aborted) {
        throw createSearchAbortedError();
      }
      if (Date.now() >= deadline) {
        truncated = true;
        stopAll = true;
        break;
      }
      // Never follow symlinks during traversal (prevents workspace escape and loops).
      if (d.isSymbolicLink()) continue;

      const fullPath = join(dir, d.name);
      if (d.isDirectory()) {
        if (ignoredDirs.has(d.name)) continue;
        if (depth + 1 > MAX_TRAVERSAL_DEPTH) {
          truncated = true;
          continue;
        }
        let dirLst;
        let dirReal;
        try {
          dirLst = await lstat(fullPath);
          if (dirLst.isSymbolicLink() || !dirLst.isDirectory()) continue;
          dirReal = await realpath(fullPath);
        } catch {
          continue;
        }
        if (dirReal !== realBase && !dirReal.startsWith(`${realBase}${sep}`)) {
          continue;
        }
        const inodeKey = directoryInodeKey(dirLst);
        if (visitedRealDirs.has(dirReal) || (inodeKey && visitedDirInodes.has(inodeKey))) {
          continue;
        }
        visitedRealDirs.add(dirReal);
        if (inodeKey) visitedDirInodes.add(inodeKey);
        childDirs.push({ dir: dirReal, depth: depth + 1 });
        continue;
      }
      if (!d.isFile()) continue;

      if (filesVisited >= maxFilesVisited) {
        truncated = true;
        stopAll = true;
        break;
      }
      filesVisited += 1;

      const ext = extname(d.name).toLowerCase();
      if (BINARY_EXTENSIONS.has(ext)) continue;

      const relPath = relative(realBase, fullPath).replace(/\\/g, '/');
      const relFromTarget = realTarget === realBase ? relPath : relative(realTarget, fullPath).replace(/\\/g, '/');
      if (!globMatches(relPath, d.name, relFromTarget)) continue;

      const scan = await scanSingleFileNode({
        fullFilePath: fullPath,
        relPath,
        regex,
        searchRegex,
        maxFileBytes,
        maxLineLength,
        maxResults,
        deadline,
        matches,
        signal,
      });
      if (scan.truncated) truncated = true;
      if (scan.hitLimit) {
        stopAll = true;
        break;
      }
    }

    if (stopAll) break;
    // Push in reverse alphabetical order so LIFO stack visits directories alphabetically.
    for (let i = childDirs.length - 1; i >= 0; i--) {
      stack.push(childDirs[i]);
    }
  }

  return {
    ok: true,
    query,
    engine: 'node',
    truncated,
    durationMs: Math.max(0, Date.now() - startTime),
    totalMatches: matches.length,
    matches,
  };
}

/**
 * Bounded full-text content search inside a workspace root.
 * Prefers system `rg --json` (spawned safely without a shell) and falls back
 * cleanly to a bounded pure Node.js directory traversal engine.
 */
export async function searchWorkspaceContent(workspaceRoot, options = {}) {
  const signal = options.signal;
  if (signal?.aborted) {
    throw createSearchAbortedError();
  }
  const startTime = Date.now();
  const query = validateQuery(options.q ?? options.query);
  const regex = parseBoolFlag(options.regex, 'regex', false);
  const caseSensitive = parseBoolFlag(options.caseSensitive, 'caseSensitive', false);
  const globs = validateGlobs(options.glob ?? options.globs);
  const maxResults = clampInt(options.maxResults, DEFAULT_MAX_RESULTS, 1, HARD_MAX_RESULTS);
  const timeoutMs = clampInt(options.timeoutMs, DEFAULT_TIMEOUT_MS, MIN_TIMEOUT_MS, HARD_MAX_TIMEOUT_MS);
  const maxFileBytes = clampInt(options.maxFileBytes, DEFAULT_MAX_FILE_BYTES, 1024, 16 * 1024 * 1024);
  const maxFilesVisited = clampInt(options.maxFilesVisited, DEFAULT_MAX_FILES_VISITED, 1, 50_000);
  const maxLineLength = clampInt(options.maxLineLength, DEFAULT_MAX_LINE_LENGTH, 40, 2000);
  const ignoredDirs = options.ignoredDirs instanceof Set ? options.ignoredDirs : DEFAULT_IGNORED_DIRS;

  // Always compile regex upfront so invalid regex syntax returns HTTP 400 consistently
  // regardless of whether `rg` or `node` executes the search.
  const searchRegex = compileSearchRegExp(query, { regex, caseSensitive });
  const { realBase, realTarget, relTarget, isFile } = resolveContainedSearchRoot(workspaceRoot, options.path);

  const limiter = options.limiter ?? defaultSearchLimiter;
  const release = await limiter.acquire(signal);
  try {
    if (signal?.aborted) {
      throw createSearchAbortedError();
    }
    const execStartTime = Date.now();

    // `rgPath`: undefined => auto-detect, null/false => force Node fallback, string => use explicit binary path.
    let rgBin;
    if (options.rgPath === null || options.rgPath === false || options.engine === 'node') {
      rgBin = null;
    } else if (typeof options.rgPath === 'string' && options.rgPath.trim()) {
      rgBin = options.rgPath.trim();
    } else {
      rgBin = await detectRipgrepBinary();
    }
    if (signal?.aborted) {
      throw createSearchAbortedError();
    }

    if (rgBin) {
      const rgOut = await searchWithRipgrep({
        rgBin,
        realBase,
        relTarget,
        isFile,
        query,
        regex,
        caseSensitive,
        globs,
        maxResults,
        timeoutMs,
        maxFileBytes,
        maxLineLength,
        ignoredDirs,
        startTime,
        signal,
      });
      if (!rgOut.fallbackToNode) {
        return rgOut.result;
      }
      if (signal?.aborted) {
        throw createSearchAbortedError();
      }
    }

    return await searchWithNode({
      realBase,
      realTarget,
      relTarget,
      isFile,
      query,
      regex,
      searchRegex,
      globs,
      maxResults,
      timeoutMs,
      maxFileBytes,
      maxFilesVisited,
      maxLineLength,
      ignoredDirs,
      startTime,
      execStartTime,
      signal,
    });
  } finally {
    release();
  }
}
