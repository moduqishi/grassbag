/**
 * GrassBag iOS Native ARM64 NodeMobile DSH Slot Installer (`ios-dsh-slot-installer.mjs`)
 *
 * Pure-JS npm registry resolver, integrity-verified streaming downloader, and
 * path-traversal-hardened TAR/GZIP extractor for `@deepseek-ai/dsh@<version>`.
 *
 * Runs directly on native ARM64 NodeMobile 24 with ZERO iSH-ARM64 dependency:
 *   1. Strict SemVer validation & registry fallback chain (npmmirror -> npmjs).
 *   2. Concurrent dependency resolution with standard npm semver range matching,
 *      hoisting + nested conflict isolation, skipping `devDependencies` and all
 *      non-iOS native `optionalDependencies` / desktop binary packages.
 *   3. Streaming `.tgz` download with timeout, byte-cap, AbortSignal support,
 *      and mandatory `dist.integrity` (SHA-512/384/256/1 SRI) or `dist.shasum` verification.
 *   4. Pure-JS USTAR/PAX/GNU-LongName TAR + `node:zlib` gunzip extractor that
 *      strictly rejects `..`, absolute paths, backslashes, NUL bytes, device nodes,
 *      and symlink/hardlink escapes, plus strips unused maps/types/docs/tests/binaries.
 *   5. Post-install verification of `<stageDir>/node_modules/@deepseek-ai/dsh/package.json`
 *      and `lib/bin.js`, with automatic cleanup of `stageDir` on any failure.
 */
import crypto from 'node:crypto';
import dns from 'node:dns';
import fs from 'node:fs';
import http from 'node:http';
import https from 'node:https';
import path from 'node:path';
import zlib from 'node:zlib';

export const DSH_PACKAGE_NAME = '@deepseek-ai/dsh';
export const DEFAULT_REGISTRIES = Object.freeze([
  'https://registry.npmmirror.com',
  'https://registry.npmjs.org',
]);

export const DEFAULT_METADATA_TIMEOUT_MS = 25_000;
export const DEFAULT_TARBALL_TIMEOUT_MS = 60_000;
export const DEFAULT_MAX_PACKUMENT_BYTES = 16 * 1024 * 1024; // 16 MiB max packument JSON per package
export const DEFAULT_MAX_TARBALL_BYTES = 64 * 1024 * 1024; // 64 MiB compressed per package
export const DEFAULT_MAX_UNPACKED_TARBALL_BYTES = 160 * 1024 * 1024; // 160 MiB uncompressed per package
export const DEFAULT_MAX_TOTAL_UNPACKED_BYTES = 512 * 1024 * 1024; // 512 MiB total slot cap
export const DEFAULT_MAX_TAR_ENTRIES = 20_000;
export const DEFAULT_MAX_REDIRECTS = 5;
export const DEFAULT_MAX_PACKAGES = 1500;
export const DEFAULT_MAX_DEPENDENCY_DEPTH = 16;
export const DEFAULT_CONCURRENCY = 6;

const NPM_PACKAGE_SEGMENT_RE = /^[A-Za-z0-9][A-Za-z0-9._-]*$/;
const REDIRECT_STATUS_CODES = new Set([301, 302, 303, 307, 308]);
const CROSS_ORIGIN_STRIPPED_HEADERS = new Set([
  'authorization',
  'proxy-authorization',
  'cookie',
  'x-api-key',
  'x-auth-token',
]);

const SEMVER_STRICT_RE =
  /^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-((?:0|[1-9]\d*|\d*[A-Za-z-][0-9A-Za-z-]*)(?:\.(?:0|[1-9]\d*|\d*[A-Za-z-][0-9A-Za-z-]*))*))?$/;

const SEMVER_PARSE_RE =
  /^v?(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-([0-9A-Za-z.-]+))?(?:\+([0-9A-Za-z.-]+))?$/;

// Known desktop / native binary packages that must never be downloaded or unpacked on iOS NodeMobile.
// Matches `runtime/scripts/build-ios-runtime-bundle.sh` exclusion policy plus cross-platform suffixes.
const HARD_SKIPPED_PACKAGE_NAMES = new Set([
  '@deepseek-ai/libreoffice-kit-wasm',
  '@deepseek-ai/dsh-experimental-cua-macos',
  '@deepseek-ai/dsh-cua-macos',
  '@deepseek-ai/dsh-cua-windows',
  'node-pty',
  'koffi',
]);

const SKIPPED_PACKAGE_PATTERNS = [
  /^@deepseek-ai\/libreoffice-kit-/,
  /^@deepseek-ai\/node-addon-system-/,
  /^@img\/sharp-/,
  /^@img\/sharp-libvips-/,
  /^@vscode\/ripgrep-/,
  /^@koromix\/koffi-/,
  /^sherpa-onnx-/,
  /^node-addon-require-builtin-/,
  /^libreoffice-kit-/,
  /^node-addon-system-/,
  /-(?:win32|linux|darwin|freebsd|openbsd|sunos|android|linuxmusl)(?:-|$)/,
];

const OPTIONAL_ONLY_SKIPPED_PATTERNS = [
  /^@img\//,
];

const STRIPPED_FILE_EXTENSIONS = [
  '.node',
  '.so',
  '.dylib',
  '.dll',
  '.exe',
  '.map',
  '.d.ts',
  '.d.mts',
  '.d.cts',
];

const STRIPPED_TOP_LEVEL_DIRS = new Set([
  'docs',
  'doc',
  '__tests__',
  'test',
  'tests',
  'example',
  'examples',
]);

export function isValidSemver(version) {
  if (typeof version !== 'string') return false;
  if (version.length === 0 || version.length > 128) return false;
  if (version.includes('..') || version.includes('/') || version.includes('\\')) return false;
  return SEMVER_STRICT_RE.test(version);
}

export function parseSemver(raw) {
  if (typeof raw !== 'string') return null;
  const trimmed = raw.trim();
  const m = SEMVER_PARSE_RE.exec(trimmed);
  if (!m) return null;
  const major = Number(m[1]);
  const minor = Number(m[2]);
  const patch = Number(m[3]);
  const prerelease = m[4]
    ? m[4].split('.').map((part) => (/^\d+$/.test(part) ? Number(part) : part))
    : [];
  return {
    raw: trimmed,
    major,
    minor,
    patch,
    prerelease,
  };
}

export function compareSemver(aRaw, bRaw) {
  const a = typeof aRaw === 'string' ? parseSemver(aRaw) : aRaw;
  const b = typeof bRaw === 'string' ? parseSemver(bRaw) : bRaw;
  if (!a || !b) {
    throw new Error(`Invalid semver comparison: ${String(aRaw)} vs ${String(bRaw)}`);
  }
  if (a.major !== b.major) return a.major - b.major;
  if (a.minor !== b.minor) return a.minor - b.minor;
  if (a.patch !== b.patch) return a.patch - b.patch;

  const aPre = a.prerelease;
  const bPre = b.prerelease;
  if (aPre.length === 0 && bPre.length === 0) return 0;
  if (aPre.length === 0) return 1;
  if (bPre.length === 0) return -1;

  const len = Math.max(aPre.length, bPre.length);
  for (let i = 0; i < len; i += 1) {
    if (i >= aPre.length) return -1;
    if (i >= bPre.length) return 1;
    const ai = aPre[i];
    const bi = bPre[i];
    if (ai === bi) continue;
    const aNum = typeof ai === 'number';
    const bNum = typeof bi === 'number';
    if (aNum && bNum) return ai - bi;
    if (aNum) return -1;
    if (bNum) return 1;
    return ai < bi ? -1 : 1;
  }
  return 0;
}

function isWildcardPart(part) {
  return part === undefined || part === '' || part === '*' || part === 'x' || part === 'X';
}

function parsePartialVersion(raw) {
  const cleaned = String(raw || '').trim().replace(/^[v=]+/, '');
  if (!cleaned || cleaned === '*' || cleaned === 'x' || cleaned === 'X') {
    return { major: null, minor: null, patch: null, prerelease: [] };
  }
  const dashIdx = cleaned.indexOf('-');
  const plusIdx = cleaned.indexOf('+');
  let core = cleaned;
  let preStr = '';
  if (dashIdx >= 0 && (plusIdx < 0 || dashIdx < plusIdx)) {
    core = cleaned.slice(0, dashIdx);
    preStr = plusIdx >= 0 ? cleaned.slice(dashIdx + 1, plusIdx) : cleaned.slice(dashIdx + 1);
  } else if (plusIdx >= 0) {
    core = cleaned.slice(0, plusIdx);
  }

  const parts = core.split('.');
  if (parts.length > 3) return null;
  const major = isWildcardPart(parts[0]) ? null : Number(parts[0]);
  const minor = isWildcardPart(parts[1]) ? null : Number(parts[1]);
  const patch = isWildcardPart(parts[2]) ? null : Number(parts[2]);

  if (major !== null && (!Number.isInteger(major) || major < 0)) return null;
  if (minor !== null && (!Number.isInteger(minor) || minor < 0)) return null;
  if (patch !== null && (!Number.isInteger(patch) || patch < 0)) return null;

  const prerelease = preStr
    ? preStr.split('.').map((p) => (/^\d+$/.test(p) ? Number(p) : p))
    : [];
  return { major, minor, patch, prerelease };
}

function makeVersionObj(major, minor, patch, prerelease = []) {
  return { major, minor, patch, prerelease };
}

function expandSingleComparator(token) {
  const t = token.trim();
  if (!t || t === '*' || t === 'x' || t === 'X' || t === 'latest') {
    return [{ op: '>=', ver: makeVersionObj(0, 0, 0) }];
  }

  const m = /^(>=|<=|>|<|=|\^|~)?\s*(.+)$/.exec(t);
  if (!m) return null;
  const op = m[1] || '=';
  const partial = parsePartialVersion(m[2]);
  if (!partial) return null;

  const { major, minor, patch, prerelease } = partial;

  if (op === '^') {
    if (major === null) return [{ op: '>=', ver: makeVersionObj(0, 0, 0) }];
    const lower = makeVersionObj(major, minor ?? 0, patch ?? 0, prerelease);
    let upper;
    if (major > 0) {
      upper = makeVersionObj(major + 1, 0, 0, [0]);
    } else if (minor !== null && minor > 0) {
      upper = makeVersionObj(0, minor + 1, 0, [0]);
    } else if (minor === null) {
      upper = makeVersionObj(1, 0, 0, [0]);
    } else if (patch !== null) {
      upper = makeVersionObj(0, 0, patch + 1, [0]);
    } else {
      upper = makeVersionObj(0, 1, 0, [0]);
    }
    return [
      { op: '>=', ver: lower },
      { op: '<', ver: upper },
    ];
  }

  if (op === '~') {
    if (major === null) return [{ op: '>=', ver: makeVersionObj(0, 0, 0) }];
    const lower = makeVersionObj(major, minor ?? 0, patch ?? 0, prerelease);
    const upper =
      minor === null
        ? makeVersionObj(major + 1, 0, 0, [0])
        : makeVersionObj(major, minor + 1, 0, [0]);
    return [
      { op: '>=', ver: lower },
      { op: '<', ver: upper },
    ];
  }

  // Handle x-ranges on =, >=, <=, >, <
  if (major === null) {
    if (op === '<' || op === '>') return [{ op: '<', ver: makeVersionObj(0, 0, 0) }];
    return [{ op: '>=', ver: makeVersionObj(0, 0, 0) }];
  }

  if (op === '=') {
    if (minor === null) {
      return [
        { op: '>=', ver: makeVersionObj(major, 0, 0) },
        { op: '<', ver: makeVersionObj(major + 1, 0, 0, [0]) },
      ];
    }
    if (patch === null) {
      return [
        { op: '>=', ver: makeVersionObj(major, minor, 0) },
        { op: '<', ver: makeVersionObj(major, minor + 1, 0, [0]) },
      ];
    }
    return [{ op: '=', ver: makeVersionObj(major, minor, patch, prerelease) }];
  }

  if (op === '>') {
    if (minor === null) return [{ op: '>=', ver: makeVersionObj(major + 1, 0, 0) }];
    if (patch === null) return [{ op: '>=', ver: makeVersionObj(major, minor + 1, 0) }];
    return [{ op: '>', ver: makeVersionObj(major, minor, patch, prerelease) }];
  }

  if (op === '<=') {
    if (minor === null) return [{ op: '<', ver: makeVersionObj(major + 1, 0, 0, [0]) }];
    if (patch === null) return [{ op: '<', ver: makeVersionObj(major, minor + 1, 0, [0]) }];
    return [{ op: '<=', ver: makeVersionObj(major, minor, patch, prerelease) }];
  }

  if (op === '<') {
    return [{ op: '<', ver: makeVersionObj(major, minor ?? 0, patch ?? 0, prerelease.length ? prerelease : [0]) }];
  }

  // op === '>='
  return [{ op: '>=', ver: makeVersionObj(major, minor ?? 0, patch ?? 0, prerelease) }];
}

function parseComparatorSet(clause) {
  let text = String(clause || '').trim();
  if (!text || text === '*') {
    return [{ op: '>=', ver: makeVersionObj(0, 0, 0) }];
  }

  // Hyphen range: `1.2.3 - 2.3.4`
  const hyphenMatch = /^([^\s]+)\s+-\s+([^\s]+)$/.exec(text);
  if (hyphenMatch) {
    const lo = parsePartialVersion(hyphenMatch[1]);
    const hi = parsePartialVersion(hyphenMatch[2]);
    if (!lo || !hi) return null;
    const lowerCmp = { op: '>=', ver: makeVersionObj(lo.major ?? 0, lo.minor ?? 0, lo.patch ?? 0, lo.prerelease) };
    let upperCmp;
    if (hi.major === null) {
      return [lowerCmp];
    } else if (hi.minor === null) {
      upperCmp = { op: '<', ver: makeVersionObj(hi.major + 1, 0, 0, [0]) };
    } else if (hi.patch === null) {
      upperCmp = { op: '<', ver: makeVersionObj(hi.major, hi.minor + 1, 0, [0]) };
    } else {
      upperCmp = { op: '<=', ver: makeVersionObj(hi.major, hi.minor, hi.patch, hi.prerelease) };
    }
    return [lowerCmp, upperCmp];
  }

  // Collapse whitespace between operators and versions (e.g. `>= 1.43.0 < 2` -> `>=1.43.0 <2`)
  text = text.replace(/(>=|<=|>|<|=|\^|~)\s+/g, '$1');
  const tokens = text.split(/\s+/).filter(Boolean);
  const comparators = [];
  for (const tok of tokens) {
    const expanded = expandSingleComparator(tok);
    if (!expanded) return null;
    comparators.push(...expanded);
  }
  return comparators;
}

function satisfiesComparatorSet(ver, comparators) {
  for (const c of comparators) {
    const cmp = compareSemver(ver, c.ver);
    if (c.op === '=' && cmp !== 0) return false;
    if (c.op === '>' && cmp <= 0) return false;
    if (c.op === '>=' && cmp < 0) return false;
    if (c.op === '<' && cmp >= 0) return false;
    if (c.op === '<=' && cmp > 0) return false;
  }

  // Standard npm semver prerelease rule: a prerelease version only satisfies a comparator set
  // if at least one comparator in that set explicitly mentions a prerelease on the same tuple.
  if (ver.prerelease.length > 0) {
    const allowedByTuple = comparators.some(
      (c) =>
        c.ver.prerelease.length > 0 &&
        !(c.ver.prerelease.length === 1 && c.ver.prerelease[0] === 0 && c.op === '<') &&
        c.ver.major === ver.major &&
        c.ver.minor === ver.minor &&
        c.ver.patch === ver.patch,
    );
    if (!allowedByTuple) return false;
  }
  return true;
}

export function satisfiesRange(versionStr, rangeStr) {
  const ver = typeof versionStr === 'string' ? parseSemver(versionStr) : versionStr;
  if (!ver) return false;
  const rawRange = String(rangeStr ?? '').trim();
  if (!rawRange || rawRange === '*' || rawRange === 'x' || rawRange === 'X') {
    return ver.prerelease.length === 0;
  }
  const clauses = rawRange.split(/\s*\|\|\s*/);
  for (const clause of clauses) {
    const comparators = parseComparatorSet(clause);
    if (comparators && satisfiesComparatorSet(ver, comparators)) {
      return true;
    }
  }
  return false;
}

export function resolveBestVersion(packument, rangeSpec) {
  const versionsObj = packument?.versions;
  if (!versionsObj || typeof versionsObj !== 'object') return null;

  const trimmed = String(rangeSpec || '').trim();
  const distTags = packument['dist-tags'] || {};

  // Exact version match first (also handles prerelease exact pins like `0.3.0-rc.2`)
  if (Object.prototype.hasOwnProperty.call(versionsObj, trimmed)) {
    return trimmed;
  }

  // Dist-tag lookup (e.g. `latest`, `next`)
  if (trimmed && Object.prototype.hasOwnProperty.call(distTags, trimmed)) {
    const tagged = distTags[trimmed];
    if (typeof tagged === 'string' && Object.prototype.hasOwnProperty.call(versionsObj, tagged)) {
      return tagged;
    }
  }

  const candidates = [];
  for (const verKey of Object.keys(versionsObj)) {
    const parsed = parseSemver(verKey);
    if (!parsed) continue;
    if (satisfiesRange(parsed, trimmed)) {
      candidates.push({ key: verKey, parsed });
    }
  }
  if (candidates.length === 0) return null;
  candidates.sort((a, b) => compareSemver(b.parsed, a.parsed));
  return candidates[0].key;
}

export function isValidNpmPackageName(name) {
  if (typeof name !== 'string') return false;
  if (name.length === 0 || name.length > 214) return false;
  if (
    name.includes('\0') ||
    name.includes('\\') ||
    name.includes('..') ||
    name.startsWith('/') ||
    /^[A-Za-z]:/.test(name)
  ) {
    return false;
  }
  if (name.startsWith('@')) {
    const parts = name.split('/');
    if (parts.length !== 2) return false;
    const scope = parts[0].slice(1);
    const pkg = parts[1];
    return NPM_PACKAGE_SEGMENT_RE.test(scope) && NPM_PACKAGE_SEGMENT_RE.test(pkg);
  }
  if (name.includes('/')) return false;
  return NPM_PACKAGE_SEGMENT_RE.test(name);
}

function assertValidNpmPackageName(name, label = '依赖包名') {
  if (!isValidNpmPackageName(name)) {
    throw new Error(`拒绝非法的${label}: ${String(name)}`);
  }
}

export function parseNpmDependencySpec(depName, rawRange) {
  assertValidNpmPackageName(depName, '依赖别名');
  const spec = String(rawRange || '').trim();
  if (spec.startsWith('npm:')) {
    const rest = spec.slice(4);
    const atIdx = rest.startsWith('@') ? rest.indexOf('@', 1) : rest.indexOf('@');
    if (atIdx > 0) {
      const packageName = rest.slice(0, atIdx);
      assertValidNpmPackageName(packageName, '依赖包名');
      return {
        aliasName: depName,
        packageName,
        range: rest.slice(atIdx + 1) || '*',
      };
    }
    assertValidNpmPackageName(rest, '依赖包名');
    return {
      aliasName: depName,
      packageName: rest,
      range: '*',
    };
  }
  return {
    aliasName: depName,
    packageName: depName,
    range: spec || '*',
  };
}

export function shouldSkipIosPackage(packageName, meta = null, { isOptional = false } = {}) {
  if (typeof packageName !== 'string' || !packageName) return true;
  if (HARD_SKIPPED_PACKAGE_NAMES.has(packageName)) return true;
  for (const pattern of SKIPPED_PACKAGE_PATTERNS) {
    if (pattern.test(packageName)) return true;
  }
  if (isOptional) {
    for (const pattern of OPTIONAL_ONLY_SKIPPED_PATTERNS) {
      if (pattern.test(packageName)) return true;
    }
    // Any optionalDependency constrained by OS/CPU targets desktop/Linux native addons
    // which cannot load inside the iOS NodeMobile sandbox.
    if (meta && typeof meta === 'object') {
      if (Array.isArray(meta.os) && meta.os.length > 0) {
        const allowsIos = meta.os.some((entry) => entry === 'ios');
        if (!allowsIos) return true;
      }
      if (Array.isArray(meta.cpu) && meta.cpu.length > 0) {
        // Platform-scoped native binary optional package
        return true;
      }
    }
  }
  return false;
}

function isLoopbackHostname(hostname) {
  const h = String(hostname || '').trim().toLowerCase().replace(/\.+$/, '');
  return h === '127.0.0.1' || h === 'localhost' || h === '[::1]' || h === '::1';
}

function isPrivateOrLoopbackIpv4(octets) {
  const [a, b, c] = octets;
  if (a === 0 || a === 10 || a === 127) return true; // Unspecified, RFC 1918, Loopback
  if (a === 100 && b >= 64 && b <= 127) return true; // RFC 6598 CGNAT
  if (a === 169 && b === 254) return true; // Link-local / cloud metadata
  if (a === 172 && b >= 16 && b <= 31) return true; // RFC 1918
  if (a === 192 && b === 0 && c === 0) return true; // RFC 6890 IETF Protocol Assignments (192.0.0.0/24)
  if (a === 192 && b === 0 && c === 2) return true; // RFC 5737 TEST-NET-1 (192.0.2.0/24)
  if (a === 192 && b === 88 && c === 99) return true; // RFC 7526 6to4 Relay Anycast (192.88.99.0/24)
  if (a === 192 && b === 168) return true; // RFC 1918
  if (a === 198 && (b === 18 || b === 19)) return true; // RFC 2544 Benchmarking (198.18.0.0/15)
  if (a === 198 && b === 51 && c === 100) return true; // RFC 5737 TEST-NET-2 (198.51.100.0/24)
  if (a === 203 && b === 0 && c === 113) return true; // RFC 5737 TEST-NET-3 (203.0.113.0/24)
  if (a >= 224) return true; // Multicast & reserved (224.0.0.0/4, 240.0.0.0/4)
  return false;
}

function parseIpv4Octets(host) {
  const parts = host.split('.');
  if (parts.length !== 4) return null;
  const octets = [];
  for (const part of parts) {
    if (!/^\d{1,3}$/.test(part)) return null;
    const n = Number(part);
    if (!Number.isInteger(n) || n < 0 || n > 255) return null;
    octets.push(n);
  }
  return octets;
}

export function parseIpv6Hextets(rawHost) {
  if (typeof rawHost !== 'string') return null;
  let addr = rawHost.trim().toLowerCase();
  if (addr.startsWith('[') && addr.endsWith(']')) {
    addr = addr.slice(1, -1);
  }
  const zoneIdx = addr.indexOf('%');
  if (zoneIdx >= 0) {
    addr = addr.slice(0, zoneIdx);
  }
  if (!addr || !addr.includes(':')) return null;

  // Expand embedded IPv4 tail (e.g. ::ffff:127.0.0.1, ::127.0.0.1, 64:ff9b::10.0.0.1)
  const lastColon = addr.lastIndexOf(':');
  const tail = addr.slice(lastColon + 1);
  if (tail.includes('.')) {
    const v4 = parseIpv4Octets(tail);
    if (!v4) return null;
    const hi = ((v4[0] << 8) | v4[1]).toString(16);
    const lo = ((v4[2] << 8) | v4[3]).toString(16);
    addr = `${addr.slice(0, lastColon + 1)}${hi}:${lo}`;
  }

  const halves = addr.split('::');
  if (halves.length > 2) return null;

  let groups;
  if (halves.length === 2) {
    const left = halves[0] ? halves[0].split(':') : [];
    const right = halves[1] ? halves[1].split(':') : [];
    const missing = 8 - (left.length + right.length);
    if (missing < 1) return null;
    groups = [...left, ...Array(missing).fill('0'), ...right];
  } else {
    groups = addr.split(':');
    if (groups.length !== 8) return null;
  }

  const hextets = [];
  for (const g of groups) {
    if (!/^[0-9a-f]{1,4}$/.test(g)) return null;
    hextets.push(parseInt(g, 16));
  }
  return hextets;
}

function isPrivateOrLoopbackIpv6(hextets) {
  const [h0, h1, h2, h3, h4, h5, h6, h7] = hextets;
  // Unspecified (::/128), Loopback (::1/128), and deprecated IPv4-compatible (::/96, e.g. ::127.0.0.1)
  if (h0 === 0 && h1 === 0 && h2 === 0 && h3 === 0 && h4 === 0 && h5 === 0) {
    return true;
  }
  // IPv4-mapped IPv6 (::ffff:0:0/96)
  if (h0 === 0 && h1 === 0 && h2 === 0 && h3 === 0 && h4 === 0 && h5 === 0xffff) {
    return isPrivateOrLoopbackIpv4([(h6 >> 8) & 0xff, h6 & 0xff, (h7 >> 8) & 0xff, h7 & 0xff]);
  }
  // IPv4-translated IPv6 (::ffff:0:0:0/96, RFC 2765)
  if (h0 === 0 && h1 === 0 && h2 === 0 && h3 === 0 && h4 === 0xffff && h5 === 0) {
    return true;
  }
  // Discard-Only Address Block (100::/64, RFC 6666)
  if (h0 === 0x0100 && h1 === 0 && h2 === 0 && h3 === 0) {
    return true;
  }
  // NAT64 Well-Known Prefix (64:ff9b::/96, RFC 6052)
  if (h0 === 0x0064 && h1 === 0xff9b && h2 === 0 && h3 === 0 && h4 === 0 && h5 === 0) {
    return true;
  }
  // NAT64 Local-Use Prefix (64:ff9b:1::/48, RFC 8215)
  if (h0 === 0x0064 && h1 === 0xff9b && h2 === 0x0001) {
    return true;
  }
  // Teredo (2001:0000::/32, RFC 4380)
  if (h0 === 0x2001 && h1 === 0x0000) {
    return true;
  }
  // Benchmarking (2001:2::/48, RFC 5180)
  if (h0 === 0x2001 && h1 === 0x0002 && h2 === 0x0000) {
    return true;
  }
  // ORCHID / ORCHIDv2 (2001:10::/28, 2001:20::/28)
  if (h0 === 0x2001 && ((h1 & 0xfff0) === 0x0010 || (h1 & 0xfff0) === 0x0020)) {
    return true;
  }
  // Documentation (2001:db8::/32, RFC 3849)
  if (h0 === 0x2001 && h1 === 0x0db8) {
    return true;
  }
  // 6to4 (2002::/16, RFC 3056)
  if (h0 === 0x2002) {
    return true;
  }
  // Unique Local (fc00::/7), Link-Local (fe80::/10), Site-Local deprecated (fec0::/10), Multicast (ff00::/8)
  if (
    (h0 & 0xfe00) === 0xfc00 ||
    (h0 & 0xffc0) === 0xfe80 ||
    (h0 & 0xffc0) === 0xfec0 ||
    (h0 & 0xff00) === 0xff00
  ) {
    return true;
  }
  return false;
}

export function isPrivateOrLoopbackHostname(hostname) {
  const raw = String(hostname || '').trim().toLowerCase().replace(/\.+$/, '');
  if (!raw) return true;
  if (
    raw === 'localhost' ||
    raw.endsWith('.localhost') ||
    raw === 'local' ||
    raw.endsWith('.local') ||
    raw === 'internal' ||
    raw.endsWith('.internal') ||
    raw === 'metadata.google.internal' ||
    raw === 'home.arpa' ||
    raw.endsWith('.home.arpa') ||
    raw === 'ip6-localhost' ||
    raw === 'ip6-loopback'
  ) {
    return true;
  }

  const ipv4 = parseIpv4Octets(raw);
  if (ipv4) {
    return isPrivateOrLoopbackIpv4(ipv4);
  }

  if ((raw.startsWith('[') && raw.endsWith(']')) || raw.includes(':')) {
    const hextets = parseIpv6Hextets(raw);
    if (!hextets) return true; // Fail-closed on malformed bracketed/colon IPv6
    return isPrivateOrLoopbackIpv6(hextets);
  }
  return false;
}

export function isAllowedTarballUrl(rawUrl, allowedLoopbackOrigins = new Set()) {
  let parsed;
  try {
    parsed = new URL(rawUrl);
  } catch {
    return null;
  }
  if (parsed.username || parsed.password) {
    return null;
  }
  if (parsed.protocol === 'https:') {
    if (isPrivateOrLoopbackHostname(parsed.hostname)) {
      if (isLoopbackHostname(parsed.hostname) && allowedLoopbackOrigins.has(parsed.origin)) {
        return parsed;
      }
      return null;
    }
    return parsed;
  }
  if (
    parsed.protocol === 'http:' &&
    isLoopbackHostname(parsed.hostname) &&
    allowedLoopbackOrigins.has(parsed.origin)
  ) {
    return parsed;
  }
  return null;
}

export function normalizeRegistries(registries) {
  const list = Array.isArray(registries) && registries.length > 0 ? registries : DEFAULT_REGISTRIES;
  const out = [];
  for (const raw of list) {
    if (typeof raw !== 'string') continue;
    const trimmed = raw.trim().replace(/\/+$/, '');
    if (!trimmed) continue;
    let parsed;
    try {
      parsed = new URL(trimmed);
    } catch {
      continue;
    }
    if (parsed.username || parsed.password) continue;
    const isExplicitLoopback = isLoopbackHostname(parsed.hostname);
    const isPublicHttps = parsed.protocol === 'https:' && !isPrivateOrLoopbackHostname(parsed.hostname);
    const isLoopbackRegistry = (parsed.protocol === 'http:' || parsed.protocol === 'https:') && isExplicitLoopback;
    if (!isPublicHttps && !isLoopbackRegistry) continue;
    if (!out.includes(trimmed)) out.push(trimmed);
  }
  if (out.length === 0) {
    throw new Error('未配置有效的 HTTPS npm 镜像源');
  }
  return out;
}

function encodePackageName(name) {
  return name.startsWith('@') ? `@${encodeURIComponent(name.slice(1))}` : encodeURIComponent(name);
}

function makeAbortError(reason) {
  const err = new Error(typeof reason === 'string' && reason ? reason : '安装已取消');
  err.name = 'AbortError';
  err.code = 'ABORT_ERR';
  return err;
}

function throwIfAborted(signal) {
  if (signal?.aborted) {
    throw makeAbortError(signal.reason?.message || (typeof signal.reason === 'string' ? signal.reason : '安装已取消'));
  }
}

function stripSensitiveHeadersForCrossOrigin(headers) {
  const cleaned = {};
  for (const [key, val] of Object.entries(headers || {})) {
    if (!CROSS_ORIGIN_STRIPPED_HEADERS.has(key.toLowerCase())) {
      cleaned[key] = val;
    }
  }
  return cleaned;
}

function getResponseHeaderCaseInsensitive(res, name) {
  if (!res?.headers) return null;
  if (typeof res.headers.get === 'function') {
    const direct = res.headers.get(name);
    if (direct !== null && direct !== undefined) return direct;
    const lower = res.headers.get(name.toLowerCase());
    if (lower !== null && lower !== undefined) return lower;
  }
  if (typeof res.headers.entries === 'function') {
    const target = name.toLowerCase();
    for (const [k, v] of res.headers.entries()) {
      if (String(k).toLowerCase() === target) return v;
    }
  }
  return null;
}

function isLoopbackIpAddress(addr) {
  const raw = String(addr || '').trim().toLowerCase();
  const ipv4 = parseIpv4Octets(raw);
  if (ipv4) {
    return ipv4[0] === 127;
  }
  const hextets = parseIpv6Hextets(raw);
  if (hextets) {
    return (
      hextets[0] === 0 &&
      hextets[1] === 0 &&
      hextets[2] === 0 &&
      hextets[3] === 0 &&
      hextets[4] === 0 &&
      hextets[5] === 0 &&
      hextets[6] === 0 &&
      hextets[7] === 1
    );
  }
  return false;
}

function raceWithAbort(promise, signal) {
  if (!signal) return promise;
  if (signal.aborted) {
    return Promise.reject(signal.reason || makeAbortError('安装已取消'));
  }
  return new Promise((resolve, reject) => {
    const onAbort = () => {
      reject(signal.reason || makeAbortError('安装已取消'));
    };
    signal.addEventListener('abort', onAbort, { once: true });
    promise.then(
      (val) => {
        signal.removeEventListener('abort', onAbort);
        resolve(val);
      },
      (err) => {
        signal.removeEventListener('abort', onAbort);
        reject(err);
      },
    );
  });
}

export async function resolveAndValidateHost(
  parsedUrl,
  { allowedLoopbackOrigins = new Set(), dnsLookup = dns.promises.lookup } = {},
) {
  const rawHostname = parsedUrl.hostname;
  const host =
    rawHostname.startsWith('[') && rawHostname.endsWith(']')
      ? rawHostname.slice(1, -1)
      : rawHostname;
  const isAllowlistedLoopback =
    isLoopbackHostname(rawHostname) && allowedLoopbackOrigins.has(parsedUrl.origin);

  const ipv4 = parseIpv4Octets(host);
  const ipv6 = !ipv4 && host.includes(':') ? parseIpv6Hextets(host) : null;
  if (ipv4 || ipv6) {
    if (!isAllowlistedLoopback && isPrivateOrLoopbackHostname(host)) {
      throw new Error(`拒绝不安全的目标 IP 地址: ${host}`);
    }
    return {
      address: host,
      family: ipv4 ? 4 : 6,
      servername: undefined,
      isIpLiteral: true,
    };
  }

  const records = await dnsLookup(host, { all: true, verbatim: true });
  if (!Array.isArray(records) || records.length === 0) {
    throw new Error(`DNS 解析失败，未返回有效地址: ${host}`);
  }

  for (const rec of records) {
    const addr = typeof rec === 'string' ? rec : rec?.address;
    if (!addr || typeof addr !== 'string') {
      throw new Error(`DNS 解析返回无效地址记录: ${host}`);
    }
    if (isAllowlistedLoopback) {
      if (!isLoopbackIpAddress(addr)) {
        throw new Error(`拒绝回环白名单主机解析到非回环地址 (${host} -> ${addr})`);
      }
    } else if (isPrivateOrLoopbackHostname(addr)) {
      throw new Error(`拒绝 DNS 解析到内网或保留地址 (${host} -> ${addr})`);
    }
  }

  const first = records[0];
  const firstAddr = typeof first === 'string' ? first : first.address;
  const firstFamily =
    typeof first === 'object' && (first.family === 4 || first.family === 6)
      ? first.family
      : firstAddr.includes(':')
        ? 6
        : 4;

  return {
    address: firstAddr,
    family: firstFamily,
    servername: host,
    isIpLiteral: false,
  };
}

function buildNodeHeadersMap(rawHeaders) {
  const map = new Map();
  for (const [k, v] of Object.entries(rawHeaders || {})) {
    if (v === undefined) continue;
    map.set(k.toLowerCase(), Array.isArray(v) ? v.join(', ') : String(v));
  }
  return {
    get(name) {
      const key = String(name || '').toLowerCase();
      return map.has(key) ? map.get(key) : null;
    },
    entries() {
      return map.entries();
    },
    [Symbol.iterator]() {
      return map.entries();
    },
  };
}

function performPinnedRequest(
  parsedUrl,
  {
    headers = {},
    signal,
    outerSignal,
    resolved,
    httpRequest = http.request,
    httpsRequest = https.request,
  },
) {
  const isHttps = parsedUrl.protocol === 'https:';
  const transport = isHttps ? httpsRequest : httpRequest;

  const reqHeaders = {};
  let hasHostHeader = false;
  for (const [k, v] of Object.entries(headers || {})) {
    if (v === undefined) continue;
    if (k.toLowerCase() === 'host') hasHostHeader = true;
    reqHeaders[k] = v;
  }
  if (!hasHostHeader) {
    reqHeaders.Host = parsedUrl.host;
  }

  const reqOptions = {
    protocol: parsedUrl.protocol,
    hostname: resolved.address,
    host: resolved.address,
    port: parsedUrl.port ? Number(parsedUrl.port) : (isHttps ? 443 : 80),
    family: resolved.family,
    path: `${parsedUrl.pathname}${parsedUrl.search}`,
    method: 'GET',
    headers: reqHeaders,
    lookup: (_hostname, opts, cb) => {
      if (typeof opts === 'function') {
        opts(null, resolved.address, resolved.family);
        return;
      }
      if (opts && opts.all) {
        cb(null, [{ address: resolved.address, family: resolved.family }]);
        return;
      }
      cb(null, resolved.address, resolved.family);
    },
  };
  if (isHttps && resolved.servername) {
    reqOptions.servername = resolved.servername;
  }

  return new Promise((resolve, reject) => {
    if (signal?.aborted) {
      reject(signal.reason || makeAbortError('安装已取消'));
      return;
    }

    let settled = false;
    let req;
    const onAbort = () => {
      const err = signal.reason || makeAbortError('安装已取消');
      if (req && !req.destroyed) {
        req.destroy(err);
      }
      if (!settled) {
        settled = true;
        reject(err);
      }
    };

    if (signal) {
      signal.addEventListener('abort', onAbort, { once: true });
    }

    const cleanup = () => {
      if (signal) {
        signal.removeEventListener('abort', onAbort);
      }
    };

    try {
      req = transport(reqOptions, (incoming) => {
        cleanup();
        if (settled) {
          incoming.destroy();
          return;
        }
        settled = true;

        if (outerSignal) {
          const onOuterBodyAbort = () => {
            incoming.destroy(outerSignal.reason || makeAbortError('安装已取消'));
          };
          if (outerSignal.aborted) {
            onOuterBodyAbort();
          } else {
            outerSignal.addEventListener('abort', onOuterBodyAbort, { once: true });
            const clearOuter = () => {
              outerSignal.removeEventListener('abort', onOuterBodyAbort);
            };
            incoming.once('end', clearOuter);
            incoming.once('close', clearOuter);
          }
        }

        const status = Number(incoming.statusCode || 0);
        const responseHeaders = buildNodeHeadersMap(incoming.headers);
        resolve({
          ok: status >= 200 && status < 300,
          status,
          headers: responseHeaders,
          body: {
            async cancel() {
              incoming.destroy();
            },
            [Symbol.asyncIterator]() {
              return incoming[Symbol.asyncIterator]();
            },
          },
          async arrayBuffer() {
            const chunks = [];
            let total = 0;
            for await (const chunk of incoming) {
              const b = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
              chunks.push(b);
              total += b.length;
            }
            const full = Buffer.concat(chunks, total);
            return full.buffer.slice(full.byteOffset, full.byteOffset + full.byteLength);
          },
        });
      });
    } catch (err) {
      cleanup();
      if (!settled) {
        settled = true;
        reject(err);
      }
      return;
    }

    req.on('error', (err) => {
      cleanup();
      if (!settled) {
        settled = true;
        reject(err);
      }
    });
    req.end();
  });
}

export async function fetchWithTimeout(
  fetcher,
  url,
  {
    headers = {},
    signal,
    timeoutMs,
    allowedLoopbackOrigins = new Set(),
    maxRedirects = DEFAULT_MAX_REDIRECTS,
    dnsLookup = dns.promises.lookup,
    httpRequest = http.request,
    httpsRequest = https.request,
  },
) {
  throwIfAborted(signal);
  let currentParsed = isAllowedTarballUrl(url, allowedLoopbackOrigins);
  if (!currentParsed) {
    throw new Error(`拒绝不安全的请求地址: ${url}`);
  }
  let currentUrl = currentParsed.href;
  let currentHeaders = { ...headers };
  const useCustomFetcher = typeof fetcher === 'function';

  for (let hop = 0; hop <= maxRedirects; hop += 1) {
    throwIfAborted(signal);
    const controller = new AbortController();
    let timedOut = false;
    const onOuterAbort = () => {
      controller.abort(signal.reason || makeAbortError('安装已取消'));
    };
    if (signal) {
      signal.addEventListener('abort', onOuterAbort, { once: true });
    }
    const timer = setTimeout(() => {
      timedOut = true;
      controller.abort(new Error(`请求超时 (${timeoutMs}ms): ${currentUrl}`));
    }, timeoutMs);
    timer.unref?.();

    let res;
    try {
      if (useCustomFetcher) {
        res = await fetcher(currentUrl, {
          method: 'GET',
          headers: currentHeaders,
          signal: controller.signal,
          redirect: 'manual',
        });
      } else {
        const resolved = await raceWithAbort(
          resolveAndValidateHost(currentParsed, { allowedLoopbackOrigins, dnsLookup }),
          controller.signal,
        );
        res = await performPinnedRequest(currentParsed, {
          headers: currentHeaders,
          signal: controller.signal,
          outerSignal: signal,
          resolved,
          httpRequest,
          httpsRequest,
        });
      }
    } catch (err) {
      if (signal?.aborted) {
        throw makeAbortError(signal.reason?.message || '安装已取消');
      }
      if (timedOut) {
        throw new Error(`下载超时 (${timeoutMs}ms): ${currentUrl}`);
      }
      throw err;
    } finally {
      clearTimeout(timer);
      if (signal) {
        signal.removeEventListener('abort', onOuterAbort);
      }
    }

    if (!REDIRECT_STATUS_CODES.has(res?.status)) {
      return res;
    }

    await cancelResponseBodyQuietly(res);

    if (hop >= maxRedirects) {
      throw new Error(`重定向次数超出安全上限 (${maxRedirects}): ${currentUrl}`);
    }

    const location = getResponseHeaderCaseInsensitive(res, 'location');
    if (typeof location !== 'string' || !location.trim()) {
      throw new Error(`重定向响应缺少 Location 头 (HTTP ${res.status}): ${currentUrl}`);
    }

    let nextUrl;
    try {
      nextUrl = new URL(location.trim(), currentUrl).href;
    } catch {
      throw new Error(`拒绝非法的重定向目标地址: ${location}`);
    }

    const nextParsed = isAllowedTarballUrl(nextUrl, allowedLoopbackOrigins);
    if (!nextParsed) {
      throw new Error(`拒绝不安全的重定向目标地址: ${nextUrl}`);
    }
    if (currentParsed.protocol === 'https:' && nextParsed.protocol !== 'https:') {
      throw new Error(`拒绝不安全的重定向协议降级 (${currentParsed.protocol} -> ${nextParsed.protocol}): ${nextUrl}`);
    }
    if (nextParsed.origin !== currentParsed.origin) {
      currentHeaders = stripSensitiveHeadersForCrossOrigin(currentHeaders);
    }
    currentUrl = nextParsed.href;
    currentParsed = nextParsed;
  }

  throw new Error(`重定向次数超出安全上限 (${maxRedirects}): ${url}`);
}

export async function cancelResponseBodyQuietly(res) {
  if (!res) return;
  const body = res.body;
  if (body) {
    if (typeof body.cancel === 'function') {
      try {
        await body.cancel();
      } catch {}
    }
    if (typeof body.destroy === 'function' && !body.destroyed) {
      try {
        body.destroy();
      } catch {}
    }
  }
  if (typeof res.destroy === 'function' && !res.destroyed) {
    try {
      res.destroy();
    } catch {}
  }
}

export async function readResponseBufferBounded(res, maxBytes, signal) {
  let cancelPromise = null;
  const cancelOnce = () => {
    if (!cancelPromise) {
      cancelPromise = cancelResponseBodyQuietly(res);
    }
    return cancelPromise;
  };
  let onAbort = null;

  try {
    throwIfAborted(signal);
    const contentLengthHeader = getResponseHeaderCaseInsensitive(res, 'content-length');
    if (contentLengthHeader) {
      const declared = Number(contentLengthHeader);
      if (Number.isFinite(declared) && declared > maxBytes) {
        throw new Error(`响应体积 (${declared} 字节) 超出安全上限 (${maxBytes} 字节)`);
      }
    }

    if (res.body && typeof res.body[Symbol.asyncIterator] === 'function') {
      if (signal) {
        onAbort = () => {
          if (!res?.body?.locked) {
            void cancelOnce();
          }
        };
        signal.addEventListener('abort', onAbort, { once: true });
      }
      const chunks = [];
      let total = 0;
      for await (const chunk of res.body) {
        throwIfAborted(signal);
        const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
        total += buf.length;
        if (total > maxBytes) {
          throw new Error(`下载体积超出安全上限 (${maxBytes} 字节)`);
        }
        chunks.push(buf);
      }
      throwIfAborted(signal);
      return Buffer.concat(chunks, total);
    }

    const ab = await res.arrayBuffer();
    throwIfAborted(signal);
    const buf = Buffer.from(ab);
    if (buf.length > maxBytes) {
      throw new Error(`下载体积超出安全上限 (${maxBytes} 字节)`);
    }
    return buf;
  } catch (err) {
    await cancelOnce();
    throw err;
  } finally {
    if (signal && onAbort) {
      signal.removeEventListener('abort', onAbort);
    }
  }
}

export function verifyIntegrity(buffer, dist, pkgLabel = 'package') {
  const integrity = typeof dist?.integrity === 'string' ? dist.integrity.trim() : '';
  const shasum = typeof dist?.shasum === 'string' ? dist.shasum.trim().toLowerCase() : '';

  if (integrity) {
    const tokens = integrity.split(/\s+/).filter(Boolean);
    const supported = [];
    for (const token of tokens) {
      const idx = token.indexOf('-');
      if (idx <= 0) continue;
      const algo = token.slice(0, idx).toLowerCase();
      const rawDigest = token.slice(idx + 1);
      const qIdx = rawDigest.indexOf('?');
      const expectedB64 = qIdx >= 0 ? rawDigest.slice(0, qIdx) : rawDigest;
      if (!['sha512', 'sha384', 'sha256', 'sha1'].includes(algo) || !expectedB64) {
        continue;
      }
      supported.push({ algo, expectedB64 });
    }
    if (supported.length === 0) {
      throw new Error(`包 ${pkgLabel} 的 dist.integrity 算法不受支持: ${integrity}`);
    }
    // W3C SRI: retain only the strongest supported algorithm group; never downgrade on mismatch.
    const order = { sha512: 0, sha384: 1, sha256: 2, sha1: 3 };
    let bestRank = Infinity;
    for (const item of supported) {
      if (order[item.algo] < bestRank) {
        bestRank = order[item.algo];
      }
    }
    const strongestGroup = supported.filter((item) => order[item.algo] === bestRank);
    const strongestAlgo = strongestGroup[0].algo;
    const actualB64 = crypto.createHash(strongestAlgo).update(buffer).digest('base64');
    const aBuf = Buffer.from(actualB64, 'utf8');
    for (const { expectedB64 } of strongestGroup) {
      const eBuf = Buffer.from(expectedB64, 'utf8');
      if (aBuf.length === eBuf.length && crypto.timingSafeEqual(aBuf, eBuf)) {
        return { algorithm: strongestAlgo, verified: true };
      }
    }
    throw new Error(`包 ${pkgLabel} 完整性校验失败（dist.integrity 最强算法 ${strongestAlgo} 不匹配）`);
  }

  if (shasum) {
    if (!/^[0-9a-f]{40}$/.test(shasum)) {
      throw new Error(`包 ${pkgLabel} 的 dist.shasum 格式非法`);
    }
    const actualHex = crypto.createHash('sha1').update(buffer).digest('hex');
    const aBuf = Buffer.from(actualHex, 'utf8');
    const eBuf = Buffer.from(shasum, 'utf8');
    if (aBuf.length === eBuf.length && crypto.timingSafeEqual(aBuf, eBuf)) {
      return { algorithm: 'sha1', verified: true };
    }
    throw new Error(`包 ${pkgLabel} 完整性校验失败（SHA-1 shasum 不匹配）`);
  }

  throw new Error(`包 ${pkgLabel} 缺少 dist.integrity 与 dist.shasum 校验元数据，已拒绝安装`);
}

function readTarString(buf, offset, length) {
  let end = offset + length;
  for (let i = offset; i < offset + length; i += 1) {
    if (buf[i] === 0) {
      end = i;
      break;
    }
  }
  return buf.subarray(offset, end).toString('utf8');
}

export function readTarNumber(buf, offset, length) {
  if (length <= 0) return 0;
  // GNU base-256 encoding when high bit is set
  if ((buf[offset] & 0x80) !== 0) {
    // Bit 6 (0x40) is the sign bit in GNU base-256 two's complement encoding (e.g. 0xFF for negative values)
    if ((buf[offset] & 0x40) !== 0) {
      throw new Error('拒绝 TAR 负数 base-256 数值字段');
    }
    let val = buf[offset] & 0x7f;
    for (let i = offset + 1; i < offset + length; i += 1) {
      if (val > Math.floor((Number.MAX_SAFE_INTEGER - buf[i]) / 256)) {
        throw new Error('拒绝 TAR 溢出 base-256 数值字段');
      }
      val = val * 256 + buf[i];
    }
    return val;
  }
  const raw = readTarString(buf, offset, length).replace(/^ +| +$/g, '');
  if (!raw) return 0;
  if (!/^[0-7]+$/.test(raw)) {
    throw new Error(`拒绝非法 TAR 八进制数值字段: ${raw}`);
  }
  let val = 0;
  for (let i = 0; i < raw.length; i += 1) {
    const digit = raw.charCodeAt(i) - 0x30;
    if (val > Math.floor((Number.MAX_SAFE_INTEGER - digit) / 8)) {
      throw new Error(`拒绝 TAR 溢出八进制数值字段: ${raw}`);
    }
    val = val * 8 + digit;
  }
  return val;
}

export function parsePaxRecords(dataBuf) {
  const out = {};
  let byteOffset = 0;
  while (byteOffset < dataBuf.length) {
    const spaceIdx = dataBuf.indexOf(0x20, byteOffset);
    if (spaceIdx <= byteOffset) {
      throw new Error('PAX 扩展头记录格式非法：缺少长度分隔空格');
    }
    const lenStr = dataBuf.subarray(byteOffset, spaceIdx).toString('ascii');
    if (!/^\d+$/.test(lenStr)) {
      throw new Error(`PAX 扩展头记录长度非法: ${lenStr}`);
    }
    const len = Number(lenStr);
    const minLen = (spaceIdx - byteOffset) + 1 + 3; // <len> + ' ' + <key(>=1)> + '=' + '\n'
    if (!Number.isSafeInteger(len) || len < minLen || byteOffset + len > dataBuf.length) {
      throw new Error(`PAX 扩展头记录长度越界: ${lenStr}`);
    }
    const recordEnd = byteOffset + len;
    if (dataBuf[recordEnd - 1] !== 0x0a) {
      throw new Error('PAX 扩展头记录缺少尾部换行符');
    }
    const recordStr = dataBuf.subarray(spaceIdx + 1, recordEnd - 1).toString('utf8');
    const eq = recordStr.indexOf('=');
    if (eq <= 0) {
      throw new Error('PAX 扩展头记录格式非法：缺少有效键值分隔符');
    }
    const key = recordStr.slice(0, eq);
    const value = recordStr.slice(eq + 1);
    if (key !== '__proto__' && key !== 'constructor' && key !== 'prototype') {
      out[key] = value;
    }
    byteOffset = recordEnd;
  }
  return out;
}

function sanitizeTarEntryPath(rawPath, { stripComponents = 1 } = {}) {
  if (typeof rawPath !== 'string' || rawPath.length === 0) {
    throw new Error('TAR 条目路径为空');
  }
  if (rawPath.includes('\0') || rawPath.includes('\\')) {
    throw new Error(`TAR 条目包含非法字符: ${rawPath}`);
  }
  if (rawPath.startsWith('/') || /^[A-Za-z]:/.test(rawPath)) {
    throw new Error(`拒绝 TAR 绝对路径条目: ${rawPath}`);
  }

  const rawSegments = rawPath.split('/');
  const cleaned = [];
  for (const seg of rawSegments) {
    if (seg === '' || seg === '.') continue;
    if (seg === '..') {
      throw new Error(`拒绝 TAR 路径穿越条目: ${rawPath}`);
    }
    cleaned.push(seg);
  }

  if (cleaned.length <= stripComponents) {
    return null; // top-level directory entry (e.g. `package/`)
  }
  return cleaned.slice(stripComponents).join('/');
}

function assertPathWithinRoot(rootResolved, targetResolved, rawLabel, context = 'TAR') {
  const prefix = rootResolved.endsWith(path.sep) ? rootResolved : rootResolved + path.sep;
  if (targetResolved !== rootResolved && !targetResolved.startsWith(prefix)) {
    throw new Error(`拒绝越界 ${context} 路径: ${rawLabel}`);
  }
}

function verifyTarHeaderChecksum(header) {
  const raw = readTarString(header, 148, 8).trim();
  if (!raw || !/^[0-7]+$/.test(raw)) {
    throw new Error('TAR 头部校验和格式非法');
  }
  const expected = parseInt(raw, 8);
  let unsignedSum = 0;
  let signedSum = 0;
  for (let i = 0; i < 512; i += 1) {
    const b = i >= 148 && i < 156 ? 0x20 : header[i];
    unsignedSum += b;
    signedSum += b >= 128 ? b - 256 : b;
  }
  if (expected !== unsignedSum && expected !== signedSum) {
    throw new Error(`TAR 头部校验和不匹配 (expected=${expected}, actual=${unsignedSum})`);
  }
}

function resolveSymlinkTargetAllowingMissing(baseDir, linkTarget) {
  let cur = fs.realpathSync(baseDir);
  const parts = String(linkTarget || '').split('/');
  for (const part of parts) {
    if (!part || part === '.') continue;
    if (part === '..') {
      cur = path.dirname(cur);
      continue;
    }
    const next = path.join(cur, part);
    const st = lstatOrNull(next);
    if (st) {
      try {
        cur = fs.realpathSync(next);
      } catch (err) {
        if (err && err.code === 'ENOENT') {
          cur = next;
        } else {
          throw err;
        }
      }
    } else {
      cur = next;
    }
  }
  return cur;
}

function verifyCreatedLinkWithinRoot(rootReal, targetPath, linkLabel) {
  try {
    const realTarget = fs.realpathSync(targetPath);
    assertPathWithinRoot(rootReal, realTarget, linkLabel);
  } catch (err) {
    if (err && err.code === 'ENOENT') {
      const parentReal = fs.realpathSync(path.dirname(targetPath));
      assertPathWithinRoot(rootReal, parentReal, linkLabel);
      const canonicalDest = resolveSymlinkTargetAllowingMissing(parentReal, fs.readlinkSync(targetPath));
      assertPathWithinRoot(rootReal, canonicalDest, linkLabel);
      return;
    }
    if (err && err.code === 'ELOOP') {
      throw new Error(`拒绝循环符号链接: ${linkLabel}`);
    }
    throw err;
  }
}

function lstatOrNull(targetPath) {
  try {
    return fs.lstatSync(targetPath);
  } catch (err) {
    if (err && (err.code === 'ENOENT' || err.code === 'ENOTDIR')) {
      return null;
    }
    throw err;
  }
}

function assertNoSymlinkAncestor(rootResolved, targetResolved) {
  const rel = path.relative(rootResolved, targetResolved);
  if (!rel || rel === '.') return;
  const segments = rel.split(path.sep);
  let cur = rootResolved;
  for (const seg of segments) {
    cur = path.join(cur, seg);
    const st = lstatOrNull(cur);
    if (!st) break;
    if (st.isSymbolicLink()) {
      throw new Error(`拒绝通过符号链接写入目标路径: ${rel}`);
    }
  }
}

function shouldStripPackageFile(relPosixPath, packageName) {
  if (!relPosixPath) return true;
  const lower = relPosixPath.toLowerCase();
  const baseName = path.posix.basename(lower);
  // Always keep SKILL.md and package.json
  if (baseName === 'package.json' || baseName === 'skill.md') {
    return false;
  }
  for (const ext of STRIPPED_FILE_EXTENSIONS) {
    if (lower.endsWith(ext)) return true;
  }
  const firstSeg = relPosixPath.split('/')[0];
  if (STRIPPED_TOP_LEVEL_DIRS.has(firstSeg)) {
    return true;
  }
  if (packageName) {
    if (packageName.startsWith('@deepseek-ai/') && (firstSeg === 'src' || firstSeg === 'docs')) {
      return true;
    }
    if (packageName === 'zod' && firstSeg === 'src') {
      return true;
    }
    if (packageName === '@vscode/ripgrep' && firstSeg === 'bin') {
      return true;
    }
    if (
      packageName === '@deepseek-ai/libreoffice-kit' &&
      (relPosixPath === 'frame-forwarding/prebuilds' || relPosixPath.startsWith('frame-forwarding/prebuilds/'))
    ) {
      return true;
    }
  }
  return false;
}

function gunzipBounded(gzipBuf, maxUnpackedBytes) {
  return new Promise((resolve, reject) => {
    const gunzip = zlib.createGunzip();
    const chunks = [];
    let total = 0;
    let settled = false;
    const fail = (err) => {
      if (settled) return;
      settled = true;
      gunzip.destroy();
      reject(err);
    };
    gunzip.on('data', (chunk) => {
      total += chunk.length;
      if (total > maxUnpackedBytes) {
        fail(new Error(`解压后 TAR 体积超出安全上限 (${maxUnpackedBytes} 字节)`));
        return;
      }
      chunks.push(chunk);
    });
    gunzip.on('end', () => {
      if (settled) return;
      settled = true;
      resolve(Buffer.concat(chunks, total));
    });
    gunzip.on('error', fail);
    gunzip.end(gzipBuf);
  });
}

export function writeRegularFileNoFollow(targetPath, data, fileMode) {
  const buf = Buffer.isBuffer(data) ? data : Buffer.from(data);
  const openFlags =
    fs.constants.O_WRONLY |
    fs.constants.O_CREAT |
    fs.constants.O_TRUNC |
    (fs.constants.O_NOFOLLOW ?? 0);
  const fd = fs.openSync(targetPath, openFlags, fileMode);
  try {
    let written = 0;
    while (written < buf.length) {
      const n = fs.writeSync(fd, buf, written, buf.length - written);
      if (n <= 0) {
        throw new Error(`写入文件失败（写入字节数为 0）: ${targetPath}`);
      }
      written += n;
    }
  } finally {
    fs.closeSync(fd);
  }
}

export async function extractTarGzSafe(
  tgzBuffer,
  destDir,
  {
    packageName = '',
    stripComponents = 1,
    maxUnpackedBytes = DEFAULT_MAX_UNPACKED_TARBALL_BYTES,
    maxEntries = DEFAULT_MAX_TAR_ENTRIES,
    filterUnused = true,
    signal,
  } = {},
) {
  throwIfAborted(signal);
  const tarBuf = await gunzipBounded(tgzBuffer, maxUnpackedBytes);
  throwIfAborted(signal);

  fs.mkdirSync(destDir, { recursive: true });
  const rootResolved = path.resolve(destDir);
  const rootReal = fs.realpathSync(rootResolved);

  let offset = 0;
  let endedByZeroBlock = false;
  let entryCount = 0;
  let totalWrittenBytes = 0;
  let globalPax = {};
  let nextPax = null;
  let nextLongName = null;
  let nextLongLink = null;
  const deferredLinks = [];

  while (offset + 512 <= tarBuf.length) {
    throwIfAborted(signal);
    const header = tarBuf.subarray(offset, offset + 512);
    // Two zero blocks signal end-of-archive
    let allZero = true;
    for (let i = 0; i < 512; i += 1) {
      if (header[i] !== 0) {
        allZero = false;
        break;
      }
    }
    if (allZero) {
      endedByZeroBlock = true;
      break;
    }

    verifyTarHeaderChecksum(header);

    const rawName = readTarString(header, 0, 100);
    const mode = readTarNumber(header, 100, 8);
    let size = readTarNumber(header, 124, 12);
    const typeFlagByte = header[156];
    const typeFlag = typeFlagByte === 0 ? '0' : String.fromCharCode(typeFlagByte);
    const rawLinkName = readTarString(header, 157, 100);
    const magic = readTarString(header, 257, 6);
    const prefix = magic.startsWith('ustar') ? readTarString(header, 345, 155) : '';

    const isMetaHeader = typeFlag === 'x' || typeFlag === 'g' || typeFlag === 'L' || typeFlag === 'K';
    const pax = !isMetaHeader && nextPax ? { ...globalPax, ...nextPax } : (!isMetaHeader ? globalPax : null);
    if (pax && pax.size !== undefined) {
      if (typeof pax.size !== 'string' || !/^\d+$/.test(pax.size)) {
        throw new Error(`拒绝非法 PAX size 字段: ${String(pax.size)}`);
      }
      const paxSize = Number(pax.size);
      if (!Number.isSafeInteger(paxSize) || paxSize < 0) {
        throw new Error(`拒绝溢出或非法的 PAX size 字段: ${pax.size}`);
      }
      size = paxSize;
    }

    if (!Number.isSafeInteger(size) || size < 0) {
      throw new Error('TAR 条目长度非法');
    }

    offset += 512;
    const dataEnd = offset + size;
    const paddedSize = Math.ceil(size / 512) * 512;
    if (
      !Number.isSafeInteger(paddedSize) ||
      dataEnd > tarBuf.length ||
      offset + paddedSize > tarBuf.length
    ) {
      throw new Error('TAR 归档截断或条目填充长度越界');
    }
    const entryData = tarBuf.subarray(offset, dataEnd);
    offset += paddedSize;

    // PAX & GNU LongName / LongLink metadata headers
    if (typeFlag === 'x') {
      nextPax = parsePaxRecords(entryData);
      continue;
    }
    if (typeFlag === 'g') {
      globalPax = { ...globalPax, ...parsePaxRecords(entryData) };
      continue;
    }
    if (typeFlag === 'L') {
      nextLongName = entryData.toString('utf8').replace(/\0+$/, '');
      continue;
    }
    if (typeFlag === 'K') {
      nextLongLink = entryData.toString('utf8').replace(/\0+$/, '');
      continue;
    }

    let fullName = nextLongName ?? pax?.path ?? (prefix ? `${prefix}/${rawName}` : rawName);
    let linkName = nextLongLink ?? pax?.linkpath ?? rawLinkName;
    nextPax = null;
    nextLongName = null;
    nextLongLink = null;

    entryCount += 1;
    if (entryCount > maxEntries) {
      throw new Error(`TAR 条目数超出上限 (${maxEntries})`);
    }

    // Reject special device/FIFO nodes
    if (typeFlag === '3' || typeFlag === '4' || typeFlag === '6') {
      throw new Error(`拒绝 TAR 特殊设备条目 (${typeFlag}): ${fullName}`);
    }

    const relPosix = sanitizeTarEntryPath(fullName, { stripComponents });
    if (relPosix === null) {
      continue;
    }

    // Validate security BEFORE applying optional filter so malicious archives are always rejected!
    const targetPath = path.resolve(rootResolved, ...relPosix.split('/'));
    assertPathWithinRoot(rootResolved, targetPath, fullName);

    if (typeFlag === '2') {
      // Symlink: strictly reject absolute targets, backslashes, NULs, or any target escaping rootResolved
      if (!linkName || linkName.includes('\0') || linkName.includes('\\') || linkName.startsWith('/') || /^[A-Za-z]:/.test(linkName)) {
        throw new Error(`拒绝越界或绝对符号链接: ${fullName} -> ${linkName}`);
      }
      const resolvedLinkTarget = path.resolve(path.dirname(targetPath), linkName);
      assertPathWithinRoot(rootResolved, resolvedLinkTarget, `${fullName} -> ${linkName}`);
      if (!filterUnused || !shouldStripPackageFile(relPosix, packageName)) {
        deferredLinks.push({ kind: 'symlink', targetPath, linkName });
      }
      continue;
    }

    if (typeFlag === '1') {
      // Hardlink: linkName is relative to tar archive root; strip same prefix and ensure inside rootResolved
      if (!linkName || linkName.includes('\0') || linkName.includes('\\') || linkName.startsWith('/') || /^[A-Za-z]:/.test(linkName)) {
        throw new Error(`拒绝越界或绝对硬链接: ${fullName} -> ${linkName}`);
      }
      const relLink = sanitizeTarEntryPath(linkName, { stripComponents });
      if (!relLink) {
        throw new Error(`拒绝非法硬链接目标: ${fullName} -> ${linkName}`);
      }
      const resolvedHardTarget = path.resolve(rootResolved, ...relLink.split('/'));
      assertPathWithinRoot(rootResolved, resolvedHardTarget, `${fullName} -> ${linkName}`);
      if (!filterUnused || !shouldStripPackageFile(relPosix, packageName)) {
        deferredLinks.push({ kind: 'hardlink', targetPath, resolvedHardTarget });
      }
      continue;
    }

    if (filterUnused && shouldStripPackageFile(relPosix, packageName)) {
      continue;
    }

    if (typeFlag === '5') {
      assertNoSymlinkAncestor(rootResolved, targetPath);
      fs.mkdirSync(targetPath, { recursive: true });
      continue;
    }

    if (typeFlag === '0' || typeFlag === '') {
      totalWrittenBytes += entryData.length;
      if (totalWrittenBytes > maxUnpackedBytes) {
        throw new Error(`包解压写入体积超出上限 (${maxUnpackedBytes} 字节)`);
      }
      const parentDir = path.dirname(targetPath);
      assertNoSymlinkAncestor(rootResolved, parentDir);
      fs.mkdirSync(parentDir, { recursive: true });
      assertNoSymlinkAncestor(rootResolved, targetPath);
      const fileMode = (mode & 0o111) !== 0 ? 0o755 : 0o644;
      writeRegularFileNoFollow(targetPath, entryData, fileMode);
    }
  }

  if (!endedByZeroBlock && offset < tarBuf.length) {
    for (let i = offset; i < tarBuf.length; i += 1) {
      if (tarBuf[i] !== 0) {
        throw new Error('TAR 归档末尾存在截断的非空头部');
      }
    }
  }

  for (const link of deferredLinks) {
    const targetParent = path.dirname(link.targetPath);
    assertNoSymlinkAncestor(rootResolved, targetParent);
    fs.mkdirSync(targetParent, { recursive: true });
    const parentReal = fs.realpathSync(targetParent);
    assertPathWithinRoot(rootReal, parentReal, link.targetPath);

    const existingStat = lstatOrNull(link.targetPath);
    if (existingStat) {
      if (existingStat.isDirectory() && !existingStat.isSymbolicLink()) {
        throw new Error(`拒绝用链接替换已有非符号链接目录: ${link.targetPath}`);
      }
      fs.unlinkSync(link.targetPath);
    }

    if (link.kind === 'symlink') {
      fs.symlinkSync(link.linkName, link.targetPath);
      try {
        verifyCreatedLinkWithinRoot(rootReal, link.targetPath, `${link.targetPath} -> ${link.linkName}`);
      } catch (err) {
        try {
          fs.unlinkSync(link.targetPath);
        } catch {}
        throw err;
      }
    } else if (link.kind === 'hardlink') {
      const srcStat = lstatOrNull(link.resolvedHardTarget);
      if (!srcStat) {
        continue;
      }
      if (!srcStat.isFile()) {
        throw new Error(`拒绝硬链接指向非常规文件目标: ${link.resolvedHardTarget}`);
      }
      assertNoSymlinkAncestor(rootResolved, path.dirname(link.resolvedHardTarget));
      const srcReal = fs.realpathSync(link.resolvedHardTarget);
      assertPathWithinRoot(rootReal, srcReal, link.resolvedHardTarget);
      fs.linkSync(link.resolvedHardTarget, link.targetPath);
      try {
        const createdReal = fs.realpathSync(link.targetPath);
        assertPathWithinRoot(rootReal, createdReal, link.targetPath);
      } catch (err) {
        try {
          fs.unlinkSync(link.targetPath);
        } catch {}
        throw err;
      }
    }
  }

  // Re-verify all created deferred links after the full set is materialized to block multi-hop symlink chain escapes.
  for (const link of deferredLinks) {
    if (!lstatOrNull(link.targetPath)) continue;
    try {
      verifyCreatedLinkWithinRoot(
        rootReal,
        link.targetPath,
        link.kind === 'symlink' ? `${link.targetPath} -> ${link.linkName}` : link.targetPath,
      );
    } catch (err) {
      try {
        fs.unlinkSync(link.targetPath);
      } catch {}
      throw err;
    }
  }

  return { entryCount, bytesWritten: totalWrittenBytes };
}

function deduplicateNestedZod(stageDir) {
  const rootModules = path.join(stageDir, 'node_modules');
  const rootZodPkgPath = path.join(rootModules, 'zod', 'package.json');
  if (!fs.existsSync(rootZodPkgPath)) return;
  let rootZod;
  try {
    rootZod = JSON.parse(fs.readFileSync(rootZodPkgPath, 'utf8'));
  } catch {
    return;
  }
  const rootExports = JSON.stringify(rootZod.exports || {});
  const scopeDir = path.join(rootModules, '@deepseek-ai');
  if (!fs.existsSync(scopeDir)) return;
  for (const name of fs.readdirSync(scopeDir)) {
    const nestedZodDir = path.join(scopeDir, name, 'node_modules', 'zod');
    const pkgPath = path.join(nestedZodDir, 'package.json');
    if (!fs.existsSync(pkgPath)) continue;
    try {
      const nested = JSON.parse(fs.readFileSync(pkgPath, 'utf8'));
      if (nested.version === rootZod.version && JSON.stringify(nested.exports || {}) === rootExports) {
        fs.rmSync(nestedZodDir, { recursive: true, force: true });
      }
    } catch {}
  }
}

async function runPool(items, concurrency, workerFn, signal) {
  let cursor = 0;
  const workerCount = Math.max(1, Math.min(concurrency, items.length));
  const workers = Array.from({ length: workerCount }, async () => {
    while (cursor < items.length) {
      throwIfAborted(signal);
      const idx = cursor;
      cursor += 1;
      await workerFn(items[idx], idx);
    }
  });
  await Promise.all(workers);
}

/**
 * Installs `@deepseek-ai/dsh@<version>` and its pure-JS dependency tree into `stageDir`.
 *
 * @param {object} options
 * @param {string} options.version Exact SemVer version of `@deepseek-ai/dsh` (e.g. `0.3.1`).
 * @param {string} options.stageDir Isolated staging directory path.
 * @param {string[]} [options.registries] Ordered npm registry fallback list.
 * @param {AbortSignal} [options.signal] Optional abort signal for cancellation.
 * @param {(event: object) => void} [options.onProgress] Optional progress callback.
 * @param {typeof fetch} [options.fetcher] Injectable fetch implementation for offline tests.
 * @param {number} [options.concurrency] Max concurrent network fetches (default 6).
 * @param {number} [options.metadataTimeoutMs] Per-packument request timeout.
 * @param {number} [options.tarballTimeoutMs] Per-tarball download timeout.
 * @param {number} [options.maxPackumentBytes] Per-packument JSON size cap.
 * @param {number} [options.maxTarballBytes] Per-tarball compressed size cap.
 * @param {number} [options.maxTotalUnpackedBytes] Total extracted slot size cap.
 */
export async function installDshIntoSlot({
  version,
  stageDir,
  registries = DEFAULT_REGISTRIES,
  signal,
  onProgress,
  fetcher,
  dnsLookup = dns.promises.lookup,
  httpRequest = http.request,
  httpsRequest = https.request,
  concurrency = DEFAULT_CONCURRENCY,
  metadataTimeoutMs = DEFAULT_METADATA_TIMEOUT_MS,
  tarballTimeoutMs = DEFAULT_TARBALL_TIMEOUT_MS,
  maxPackumentBytes = DEFAULT_MAX_PACKUMENT_BYTES,
  maxTarballBytes = DEFAULT_MAX_TARBALL_BYTES,
  maxTotalUnpackedBytes = DEFAULT_MAX_TOTAL_UNPACKED_BYTES,
  maxRedirects = DEFAULT_MAX_REDIRECTS,
  maxPackages = DEFAULT_MAX_PACKAGES,
  maxDependencyDepth = DEFAULT_MAX_DEPENDENCY_DEPTH,
} = {}) {
  const startedAt = Date.now();
  const targetVersion = typeof version === 'string' ? version.trim() : '';
  if (!isValidSemver(targetVersion)) {
    const err = new Error(`非法的 DSH SemVer 版本号: ${String(version ?? '')}`);
    err.statusCode = 400;
    throw err;
  }
  if (typeof stageDir !== 'string' || !stageDir.trim() || stageDir.includes('\0')) {
    const err = new Error('非法的安装临时目录 stageDir');
    err.statusCode = 400;
    throw err;
  }
  if (fetcher !== undefined && fetcher !== null && typeof fetcher !== 'function') {
    throw new Error('非法的 fetcher 实现');
  }

  const normalizedRegistries = normalizeRegistries(registries);
  const allowedLoopbackOrigins = new Set();
  for (const reg of normalizedRegistries) {
    try {
      const parsed = new URL(reg);
      if ((parsed.protocol === 'http:' || parsed.protocol === 'https:') && isLoopbackHostname(parsed.hostname)) {
        allowedLoopbackOrigins.add(parsed.origin);
      }
    } catch {}
  }
  const resolvedStageDir = path.resolve(stageDir);

  const report = (phase, percent, message, extra = {}) => {
    if (typeof onProgress === 'function') {
      try {
        onProgress({ phase, percent, message, ...extra });
      } catch {}
    }
  };

  throwIfAborted(signal);
  fs.rmSync(resolvedStageDir, { recursive: true, force: true });
  fs.mkdirSync(path.join(resolvedStageDir, 'node_modules'), { recursive: true });

  // Active registry index starts at 0 and advances automatically on fallback.
  let preferredRegistryIdx = 0;
  const packumentCache = new Map(); // packageName -> Promise<{ packument, registry }>

  const fetchPackument = (pkgName) => {
    assertValidNpmPackageName(pkgName, '依赖包名');
    if (packumentCache.has(pkgName)) {
      return packumentCache.get(pkgName);
    }
    const promise = (async () => {
      throwIfAborted(signal);
      const encoded = encodePackageName(pkgName);
      const errors = [];
      const totalRegs = normalizedRegistries.length;
      for (let attempt = 0; attempt < totalRegs; attempt += 1) {
        const regIdx = (preferredRegistryIdx + attempt) % totalRegs;
        const reg = normalizedRegistries[regIdx];
        const url = `${reg}/${encoded}`;
        try {
          const res = await fetchWithTimeout(fetcher, url, {
            headers: {
              accept: 'application/vnd.npm.install-v1+json; q=1.0, application/json; q=0.8',
              'user-agent': 'GrassBag-iOS-NodeMobile/1.0',
            },
            signal,
            timeoutMs: metadataTimeoutMs,
            allowedLoopbackOrigins,
            maxRedirects,
            dnsLookup,
            httpRequest,
            httpsRequest,
          });
          if (!res.ok) {
            await cancelResponseBodyQuietly(res);
            throw new Error(`HTTP ${res.status}`);
          }
          const rawBuf = await readResponseBufferBounded(res, maxPackumentBytes, signal);
          let json;
          try {
            json = JSON.parse(rawBuf.toString('utf8'));
          } catch {
            throw new Error('返回的包元数据 JSON 解析失败');
          }
          if (!json || typeof json !== 'object' || !json.versions || typeof json.versions !== 'object') {
            throw new Error('返回的包元数据格式无效');
          }
          preferredRegistryIdx = regIdx;
          return { packument: json, registry: reg };
        } catch (err) {
          if (signal?.aborted || err?.name === 'AbortError') {
            throw makeAbortError(err?.message);
          }
          errors.push(`${reg}: ${err?.message || String(err)}`);
        }
      }
      throw new Error(`无法获取包 ${pkgName} 元数据（已尝试所有镜像源）：${errors.join(' | ')}`);
    })();
    packumentCache.set(pkgName, promise);
    return promise;
  };

  try {
    report('resolve', 5, `正在解析 ${DSH_PACKAGE_NAME}@${targetVersion} 依赖树…`);

    // Step 1: Resolve root `@deepseek-ai/dsh@<targetVersion>`
    const rootFetched = await fetchPackument(DSH_PACKAGE_NAME);
    const rootMeta = rootFetched.packument.versions[targetVersion];
    if (!rootMeta) {
      throw new Error(`注册表中未找到 ${DSH_PACKAGE_NAME}@${targetVersion}`);
    }

    // Dependency placement tree:
    // Each placed node has: { relDir, aliasName, packageName, version, meta, registry, ancestors }
    // `relDir` is relative to `resolvedStageDir`, e.g. `node_modules/@deepseek-ai/dsh`
    const placedByRelDir = new Map();
    const rootModulesInstalled = new Map(); // aliasName -> { packageName, version }

    const rootNode = {
      relDir: path.join('node_modules', ...DSH_PACKAGE_NAME.split('/')),
      aliasName: DSH_PACKAGE_NAME,
      packageName: DSH_PACKAGE_NAME,
      version: targetVersion,
      meta: rootMeta,
      registry: rootFetched.registry,
      nestingDepth: 0,
      ancestors: new Map([[DSH_PACKAGE_NAME, { packageName: DSH_PACKAGE_NAME, version: targetVersion }]]),
    };
    assertPathWithinRoot(resolvedStageDir, path.resolve(resolvedStageDir, rootNode.relDir), rootNode.relDir, '安装');
    placedByRelDir.set(rootNode.relDir, rootNode);
    rootModulesInstalled.set(DSH_PACKAGE_NAME, { packageName: DSH_PACKAGE_NAME, version: targetVersion });

    // BFS dependency resolution with concurrent packument prefetch per wave
    let wave = [rootNode];
    let resolvedCount = 1;

    while (wave.length > 0) {
      throwIfAborted(signal);
      // Prefetch all unique dependency packuments needed in this wave concurrently
      const toPrefetch = new Set();
      for (const node of wave) {
        const deps = node.meta?.dependencies || {};
        const optDeps = node.meta?.optionalDependencies || {};
        for (const [depKey, rawRange] of Object.entries(deps)) {
          const parsed = parseNpmDependencySpec(depKey, rawRange);
          if (!shouldSkipIosPackage(parsed.packageName, null, { isOptional: false })) {
            toPrefetch.add(parsed.packageName);
          }
        }
        for (const [depKey, rawRange] of Object.entries(optDeps)) {
          const parsed = parseNpmDependencySpec(depKey, rawRange);
          if (!shouldSkipIosPackage(parsed.packageName, null, { isOptional: true })) {
            toPrefetch.add(parsed.packageName);
          }
        }
      }

      const prefetchList = [...toPrefetch].filter((n) => !packumentCache.has(n));
      if (prefetchList.length > 0) {
        await runPool(
          prefetchList,
          concurrency,
          async (pkgName) => {
            try {
              await fetchPackument(pkgName);
            } catch {
              // Individual error will be handled below (fatal for required dep, ignored for optional dep)
            }
          },
          signal,
        );
      }

      const nextWave = [];
      for (const node of wave) {
        throwIfAborted(signal);
        const depEntries = [
          ...Object.entries(node.meta?.dependencies || {}).map(([k, r]) => ({ k, r, isOptional: false })),
          ...Object.entries(node.meta?.optionalDependencies || {}).map(([k, r]) => ({ k, r, isOptional: true })),
        ];

        for (const { k: depKey, r: rawRange, isOptional } of depEntries) {
          const parsed = parseNpmDependencySpec(depKey, rawRange);
          if (shouldSkipIosPackage(parsed.packageName, null, { isOptional })) {
            continue;
          }

          let fetched;
          try {
            fetched = await fetchPackument(parsed.packageName);
          } catch (err) {
            if (isOptional) continue;
            throw err;
          }

          const bestVer = resolveBestVersion(fetched.packument, parsed.range);
          if (!bestVer) {
            if (isOptional) continue;
            throw new Error(
              `无法为 ${node.packageName}@${node.version} 解析依赖 ${parsed.packageName}@${parsed.range}`,
            );
          }
          const depMeta = fetched.packument.versions[bestVer];
          if (shouldSkipIosPackage(parsed.packageName, depMeta, { isOptional })) {
            continue;
          }

          // Check if an ancestor (cycle/parent) already provides a compatible version for `depKey`
          const ancestorProvided = node.ancestors.get(parsed.aliasName);
          if (
            ancestorProvided &&
            ancestorProvided.packageName === parsed.packageName &&
            (ancestorProvided.version === bestVer || satisfiesRange(ancestorProvided.version, parsed.range))
          ) {
            continue;
          }

          // Try hoisting to root `node_modules/<aliasName>`
          const rootProvided = rootModulesInstalled.get(parsed.aliasName);
          let targetRelDir = null;
          let childNestingDepth = 1;
          if (!rootProvided) {
            targetRelDir = path.join('node_modules', ...parsed.aliasName.split('/'));
            rootModulesInstalled.set(parsed.aliasName, { packageName: parsed.packageName, version: bestVer });
            childNestingDepth = 1;
          } else if (
            rootProvided.packageName === parsed.packageName &&
            (rootProvided.version === bestVer || satisfiesRange(rootProvided.version, parsed.range))
          ) {
            // Root hoisted package already satisfies this dependency!
            continue;
          } else {
            // Conflict with root version -> place nested under parent's `node_modules/<aliasName>`
            targetRelDir = path.join(node.relDir, 'node_modules', ...parsed.aliasName.split('/'));
            childNestingDepth = node.nestingDepth + 1;
          }

          if (childNestingDepth > maxDependencyDepth) {
            throw new Error(`依赖嵌套深度超出安全上限 (${maxDependencyDepth}): ${targetRelDir}`);
          }

          assertPathWithinRoot(
            resolvedStageDir,
            path.resolve(resolvedStageDir, targetRelDir),
            targetRelDir,
            '安装',
          );

          if (placedByRelDir.has(targetRelDir)) {
            continue;
          }

          if (placedByRelDir.size >= maxPackages) {
            throw new Error(`依赖包总数超出安全上限 (${maxPackages})`);
          }

          const childAncestors = new Map(node.ancestors);
          childAncestors.set(parsed.aliasName, { packageName: parsed.packageName, version: bestVer });
          const childNode = {
            relDir: targetRelDir,
            aliasName: parsed.aliasName,
            packageName: parsed.packageName,
            version: bestVer,
            meta: depMeta,
            registry: fetched.registry,
            nestingDepth: childNestingDepth,
            ancestors: childAncestors,
          };
          placedByRelDir.set(targetRelDir, childNode);
          nextWave.push(childNode);
          resolvedCount += 1;
        }
      }

      report(
        'resolve',
        Math.min(28, 6 + Math.floor(Math.log2(resolvedCount + 1) * 3)),
        `已解析 ${resolvedCount} 个纯 JS 依赖包…`,
        { resolvedPackages: resolvedCount },
      );
      wave = nextWave;
    }

    // Group placements by unique `packageName@version` so each tarball is downloaded & verified ONCE.
    const uniquePackages = new Map(); // `${pkgName}@${ver}` -> { packageName, version, meta, registry, targets: [relDir] }
    for (const node of placedByRelDir.values()) {
      const key = `${node.packageName}@${node.version}`;
      let entry = uniquePackages.get(key);
      if (!entry) {
        entry = {
          key,
          packageName: node.packageName,
          version: node.version,
          meta: node.meta,
          registry: node.registry,
          targets: [],
        };
        uniquePackages.set(key, entry);
      }
      entry.targets.push(node.relDir);
    }

    const downloadList = [...uniquePackages.values()];
    let completedCount = 0;
    let totalExtractedBytes = 0;

    report('download', 30, `正在下载并校验 ${downloadList.length} 个依赖包…`, {
      completedPackages: 0,
      totalPackages: downloadList.length,
    });

    const downloadTarballWithFallback = async (item) => {
      const primaryUrl = typeof item.meta?.dist?.tarball === 'string' ? item.meta.dist.tarball.trim() : '';
      if (!primaryUrl) {
        throw new Error(`包 ${item.key} 缺少 dist.tarball 下载地址`);
      }

      const parsedPrimary = isAllowedTarballUrl(primaryUrl, allowedLoopbackOrigins);
      if (!parsedPrimary) {
        throw new Error(`拒绝不安全的 dist.tarball 下载地址 (${item.key}): ${primaryUrl}`);
      }

      const candidateUrls = [primaryUrl];
      // Build fallback tarball URLs on alternate registries if primary tarball host fails
      for (const reg of normalizedRegistries) {
        const alt = `${reg}${parsedPrimary.pathname}${parsedPrimary.search}`;
        if (!candidateUrls.includes(alt)) {
          candidateUrls.push(alt);
        }
      }

      const errors = [];
      for (const tarballUrl of candidateUrls) {
        throwIfAborted(signal);
        try {
          const res = await fetchWithTimeout(fetcher, tarballUrl, {
            headers: { 'user-agent': 'GrassBag-iOS-NodeMobile/1.0' },
            signal,
            timeoutMs: tarballTimeoutMs,
            allowedLoopbackOrigins,
            maxRedirects,
            dnsLookup,
            httpRequest,
            httpsRequest,
          });
          if (!res.ok) {
            await cancelResponseBodyQuietly(res);
            throw new Error(`HTTP ${res.status}`);
          }
          const buf = await readResponseBufferBounded(res, maxTarballBytes, signal);
          verifyIntegrity(buf, item.meta.dist, item.key);
          return buf;
        } catch (err) {
          if (signal?.aborted || err?.name === 'AbortError') {
            throw makeAbortError(err?.message);
          }
          // Integrity mismatch or SSRF/DNS/redirect rejection must fail immediately!
          if (
            /完整性校验失败|缺少 dist\.integrity|dist\.integrity 算法不受支持|dist\.shasum 格式非法|拒绝不安全的重定向|拒绝非法的重定向|重定向次数超出安全上限|拒绝 DNS 解析到内网或保留地址|拒绝回环白名单主机解析到非回环地址|拒绝不安全的目标 IP 地址|拒绝不安全的请求地址/.test(
              err?.message || '',
            )
          ) {
            throw err;
          }
          errors.push(`${tarballUrl}: ${err?.message || String(err)}`);
        }
      }
      throw new Error(`下载包 ${item.key} 失败：${errors.join(' | ')}`);
    };

    await runPool(
      downloadList,
      concurrency,
      async (item) => {
        const tgzBuffer = await downloadTarballWithFallback(item);
        for (const relDir of item.targets) {
          const destDir = path.join(resolvedStageDir, relDir);
          assertPathWithinRoot(resolvedStageDir, path.resolve(destDir), relDir, '安装');
          const { bytesWritten } = await extractTarGzSafe(tgzBuffer, destDir, {
            packageName: item.packageName,
            stripComponents: 1,
            maxUnpackedBytes: DEFAULT_MAX_UNPACKED_TARBALL_BYTES,
            filterUnused: true,
            signal,
          });
          totalExtractedBytes += bytesWritten;
          if (totalExtractedBytes > maxTotalUnpackedBytes) {
            throw new Error(`槽位总解压体积超出安全上限 (${maxTotalUnpackedBytes} 字节)`);
          }
        }
        completedCount += 1;
        const pct = 30 + Math.floor((completedCount / Math.max(1, downloadList.length)) * 62);
        report('download', Math.min(92, pct), `已安装 ${completedCount}/${downloadList.length} 个依赖包…`, {
          completedPackages: completedCount,
          totalPackages: downloadList.length,
        });
      },
      signal,
    );

    // Step 3: Post-extraction cleanup & slot root package.json
    deduplicateNestedZod(resolvedStageDir);
    fs.writeFileSync(
      path.join(resolvedStageDir, 'package.json'),
      `${JSON.stringify(
        {
          name: 'dsh-ios-arm64',
          version: '1.0.0',
          private: true,
          type: 'commonjs',
          dependencies: {
            [DSH_PACKAGE_NAME]: targetVersion,
          },
        },
        null,
        2,
      )}\n`,
      'utf8',
    );

    // Step 4: Strict post-install verification
    report('verify', 95, `正在校验 ${DSH_PACKAGE_NAME}@${targetVersion} 槽位完整性…`);
    const dshDir = path.join(resolvedStageDir, 'node_modules', '@deepseek-ai', 'dsh');
    const dshPkgPath = path.join(dshDir, 'package.json');
    const dshBinPath = path.join(dshDir, 'lib', 'bin.js');

    if (!fs.existsSync(dshPkgPath)) {
      throw new Error('安装校验失败：缺少 @deepseek-ai/dsh/package.json');
    }
    let installedPkg;
    try {
      installedPkg = JSON.parse(fs.readFileSync(dshPkgPath, 'utf8'));
    } catch {
      throw new Error('安装校验失败：@deepseek-ai/dsh/package.json 无法解析');
    }
    if (installedPkg?.name !== DSH_PACKAGE_NAME) {
      throw new Error(`安装校验失败：包名不匹配 (${String(installedPkg?.name)})`);
    }
    if (installedPkg?.version !== targetVersion) {
      throw new Error(`安装校验失败：安装版本 ${String(installedPkg?.version)} 与目标 ${targetVersion} 不一致`);
    }
    if (!fs.existsSync(dshBinPath) || !fs.statSync(dshBinPath).isFile()) {
      throw new Error('安装校验失败：缺少 @deepseek-ai/dsh/lib/bin.js 入口文件');
    }

    report('done', 100, `DSH v${targetVersion} 槽位安装校验完成`);
    return {
      ok: true,
      version: targetVersion,
      stageDir: resolvedStageDir,
      packageCount: placedByRelDir.size,
      uniqueTarballs: downloadList.length,
      bytesWritten: totalExtractedBytes,
      registry: rootFetched.registry,
      durationMs: Date.now() - startedAt,
    };
  } catch (err) {
    try {
      fs.rmSync(resolvedStageDir, { recursive: true, force: true });
    } catch {}
    throw err;
  }
}
