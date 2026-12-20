import { createHash } from 'node:crypto';
import { lookup as dnsLookup } from 'node:dns/promises';
import { request as httpsRequestDefault } from 'node:https';
import { isIP } from 'node:net';
import {
  existsSync,
  mkdirSync,
  readdirSync,
  readFileSync,
  renameSync,
  statSync,
  unlinkSync,
  writeFileSync,
} from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { GbridgeError } from './http-util.js';
import { ignoreCleanupError, logSuppressed } from './diagnostics.js';

const DEFAULT_GITHUB_REPO = 'moduqishi/grassbag';
const DEFAULT_STARTUP_DELAY_MS = 20_000;
const DEFAULT_CHECK_INTERVAL_MS = 6 * 60 * 60 * 1000; // 6 hours
const DEFAULT_IDLE_RETRY_MS = 30_000;
const MAX_TEXT_BYTES = 2 * 1024 * 1024;
const MAX_TARBALL_BYTES = 32 * 1024 * 1024;
const DEFAULT_MAX_REDIRECTS = 5;
const SEMVER_RE = /^v?(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?(?:\+[0-9A-Za-z.-]+)?$/;
const HEX64_RE = /^[a-f0-9]{64}$/i;
const REDIRECT_STATUSES = new Set([301, 302, 303, 307, 308]);
const ALLOWED_GITHUB_ASSET_HOSTS = new Set([
  'github.com',
  'objects.githubusercontent.com',
  'release-assets.githubusercontent.com',
]);
const ALLOWED_REDIRECT_HOSTS = new Set([
  'github.com',
  'api.github.com',
  'objects.githubusercontent.com',
  'release-assets.githubusercontent.com',
  'github-releases.githubusercontent.com',
  'gh-proxy.com',
]);

function isBlockedIpv4Octets(a, b, c, d) {
  if (
    !Number.isInteger(a) || !Number.isInteger(b) || !Number.isInteger(c) || !Number.isInteger(d) ||
    a < 0 || a > 255 || b < 0 || b > 255 || c < 0 || c > 255 || d < 0 || d > 255
  ) {
    return false;
  }
  if (a === 0) return true; // 0.0.0.0/8 (unspecified)
  if (a === 10) return true; // 10.0.0.0/8 (private)
  if (a === 100 && b >= 64 && b <= 127) return true; // 100.64.0.0/10 (CGNAT)
  if (a === 127) return true; // 127.0.0.0/8 (loopback)
  if (a === 169 && b === 254) return true; // 169.254.0.0/16 (link-local / cloud metadata)
  if (a === 172 && b >= 16 && b <= 31) return true; // 172.16.0.0/12 (private)
  if (a === 192 && b === 0 && c === 0) return true; // 192.0.0.0/24 (IETF Protocol Assignments / RFC 6890)
  if (a === 192 && b === 0 && c === 2) return true; // 192.0.2.0/24 (TEST-NET-1 / RFC 5737)
  if (a === 192 && b === 88 && c === 99) return true; // 192.88.99.0/24 (6to4 Relay Anycast / RFC 7526)
  if (a === 192 && b === 168) return true; // 192.168.0.0/16 (private)
  if (a === 198 && (b === 18 || b === 19)) return true; // 198.18.0.0/15 (benchmarking / RFC 2544)
  if (a === 198 && b === 51 && c === 100) return true; // 198.51.100.0/24 (TEST-NET-2 / RFC 5737)
  if (a === 203 && b === 0 && c === 113) return true; // 203.0.113.0/24 (TEST-NET-3 / RFC 5737)
  if (a >= 224) return true; // multicast / reserved / broadcast
  return false;
}

function parseIpv6Hextets(rawAddr) {
  let addr = rawAddr.toLowerCase();
  if (addr.includes('.')) {
    const lastColon = addr.lastIndexOf(':');
    if (lastColon === -1) return null;
    const v4Part = addr.slice(lastColon + 1);
    const m = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/.exec(v4Part);
    if (!m) return null;
    const octets = m.slice(1).map(Number);
    if (octets.some((n) => n < 0 || n > 255)) return null;
    const hi = ((octets[0] << 8) | octets[1]).toString(16);
    const lo = ((octets[2] << 8) | octets[3]).toString(16);
    addr = `${addr.slice(0, lastColon + 1)}${hi}:${lo}`;
  }
  const doubleColonParts = addr.split('::');
  if (doubleColonParts.length > 2) return null;
  let groups;
  if (doubleColonParts.length === 2) {
    const left = doubleColonParts[0] ? doubleColonParts[0].split(':') : [];
    const right = doubleColonParts[1] ? doubleColonParts[1].split(':') : [];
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

export function isBlockedIpOrLocalHost(hostname) {
  const normalized = String(hostname || '').trim().toLowerCase().replace(/\.+$/, '');
  if (!normalized) return true;
  if (normalized === 'localhost' || normalized.endsWith('.localhost')) return true;

  const v4Match = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/.exec(normalized);
  if (v4Match) {
    const octets = [
      Number(v4Match[1]),
      Number(v4Match[2]),
      Number(v4Match[3]),
      Number(v4Match[4]),
    ];
    if (octets.some((n) => n < 0 || n > 255)) return true; // Malformed IPv4 literal -> fail closed
    return isBlockedIpv4Octets(octets[0], octets[1], octets[2], octets[3]);
  }

  const unbracketed = normalized.startsWith('[') && normalized.endsWith(']')
    ? normalized.slice(1, -1)
    : normalized;
  if (unbracketed.includes(':')) {
    const zoneStripped = unbracketed.split('%')[0];
    const hextets = parseIpv6Hextets(zoneStripped);
    if (!hextets) return true; // Malformed IPv6 literal -> fail closed
    const [g0, g1, g2, g3, g4, g5, g6, g7] = hextets;
    const allZeroPrefix6 = g0 === 0 && g1 === 0 && g2 === 0 && g3 === 0 && g4 === 0 && g5 === 0;
    if (allZeroPrefix6 && g6 === 0 && (g7 === 0 || g7 === 1)) return true; // :: or ::1
    if ((g0 & 0xffc0) === 0xfe80) return true; // fe80::/10 (link-local)
    if ((g0 & 0xffc0) === 0xfec0) return true; // fec0::/10 (deprecated site-local / RFC 3879)
    if ((g0 & 0xfe00) === 0xfc00) return true; // fc00::/7 (ULA / private)
    if ((g0 & 0xff00) === 0xff00) return true; // ff00::/8 (multicast)
    if (g0 === 0x0100 && g1 === 0 && g2 === 0 && g3 === 0) return true; // 100::/64 (discard-only / RFC 6666)
    // IPv6 NAT64 (64:ff9b::/96, 64:ff9b:1::/48), 6to4 (2002::/16), Teredo (2001:0000::/32),
    // Benchmarking (2001:2::/48), ORCHID (2001:10::/28), ORCHIDv2 (2001:20::/28), Documentation (2001:db8::/32)
    if (g0 === 0x0064 && g1 === 0xff9b && g2 === 0 && g3 === 0 && g4 === 0 && g5 === 0) return true; // 64:ff9b::/96 (NAT64 well-known)
    if (g0 === 0x0064 && g1 === 0xff9b && g2 === 0x0001) return true; // 64:ff9b:1::/48 (NAT64 local-use)
    if (g0 === 0x2002) return true; // 2002::/16 (6to4)
    if (g0 === 0x2001 && g1 === 0x0000) return true; // 2001:0000::/32 (Teredo)
    if (g0 === 0x2001 && g1 === 0x0002 && g2 === 0x0000) return true; // 2001:2::/48 (benchmarking / RFC 5180)
    if (g0 === 0x2001 && (g1 & 0xfff0) === 0x0010) return true; // 2001:10::/28 (ORCHID / RFC 4843)
    if (g0 === 0x2001 && (g1 & 0xfff0) === 0x0020) return true; // 2001:20::/28 (ORCHIDv2 / RFC 7343)
    if (g0 === 0x2001 && g1 === 0x0db8) return true; // 2001:db8::/32 (documentation / RFC 3849)
    // IPv4-mapped IPv6 (::ffff:0:0/96), IPv4-translated (::ffff:0:0:0/96), or IPv4-compatible IPv6 (::/96)
    const isIpv4Mapped = g0 === 0 && g1 === 0 && g2 === 0 && g3 === 0 && g4 === 0 && g5 === 0xffff;
    const isIpv4Translated = g0 === 0 && g1 === 0 && g2 === 0 && g3 === 0 && g4 === 0xffff && g5 === 0;
    if (isIpv4Mapped || isIpv4Translated || allZeroPrefix6) {
      const a = (g6 >> 8) & 0xff;
      const b = g6 & 0xff;
      const c = (g7 >> 8) & 0xff;
      const d = g7 & 0xff;
      if (isBlockedIpv4Octets(a, b, c, d)) return true;
    }
  }
  return false;
}

function normalizeGithubRepo(expectedRepo) {
  return String(expectedRepo || DEFAULT_GITHUB_REPO)
    .trim()
    .replace(/^\/+|\/+$/g, '')
    .toLowerCase();
}

function isProxyUrl(rawUrl) {
  try {
    return new URL(String(rawUrl || '')).hostname.toLowerCase() === 'gh-proxy.com';
  } catch {
    return false;
  }
}

function validateTrustedTargetUrl(rawUrl, baseUrl, expectedRepo = DEFAULT_GITHUB_REPO, { allowProxyHost = true, allowCustomHost = false, kind = 'redirect' } = {}) {
  const raw = String(rawUrl || '').trim();
  if (!raw) {
    return { ok: false, reason: kind === 'redirect' ? 'missing redirect Location header' : 'empty request URL' };
  }
  let parsed;
  try {
    parsed = baseUrl ? new URL(raw, baseUrl) : new URL(raw);
  } catch {
    return { ok: false, reason: `malformed ${kind} URL` };
  }
  if (parsed.protocol !== 'https:') {
    return { ok: false, reason: `non-HTTPS ${kind} protocol (${parsed.protocol})` };
  }
  if (parsed.username || parsed.password) {
    return { ok: false, reason: `${kind} URL must not contain credentials` };
  }
  if (parsed.port && parsed.port !== '443') {
    return { ok: false, reason: `non-default port in ${kind} URL (${parsed.port})` };
  }
  const host = parsed.hostname.toLowerCase();
  if (isBlockedIpOrLocalHost(host)) {
    return { ok: false, reason: `blocked loopback/private/link-local ${kind} host (${host})` };
  }
  if (!ALLOWED_REDIRECT_HOSTS.has(host)) {
    if (allowCustomHost) {
      return { ok: true, url: parsed.href };
    }
    return { ok: false, reason: `untrusted ${kind} host (${host})` };
  }
  const normalizedRepo = normalizeGithubRepo(expectedRepo);
  if (host === 'gh-proxy.com') {
    if (!allowProxyHost) {
      return { ok: false, reason: `nested gh-proxy.com ${kind} URL is not allowed` };
    }
    const embeddedPath = parsed.pathname.startsWith('/') ? parsed.pathname.slice(1) : parsed.pathname;
    if (!embeddedPath.startsWith('https://')) {
      return { ok: false, reason: `gh-proxy.com ${kind} must embed an explicit https:// URL` };
    }
    const embeddedRaw = `${embeddedPath}${parsed.search}`;
    const inner = validateTrustedTargetUrl(embeddedRaw, undefined, expectedRepo, {
      allowProxyHost: false,
      allowCustomHost: false,
      kind: `gh-proxy embedded ${kind}`,
    });
    if (!inner.ok) {
      return { ok: false, reason: `blocked gh-proxy.com target: ${inner.reason}` };
    }
    return { ok: true, url: parsed.href };
  }
  if (host === 'github.com') {
    const expectedPrefix = `/${normalizedRepo}/releases/download/`;
    const normalizedPath = parsed.pathname.toLowerCase();
    if (
      !normalizedPath.startsWith(expectedPrefix) ||
      parsed.pathname.length <= expectedPrefix.length ||
      /(?:^|\/)(?:%2e){2}(?:\/|$)|%2f|%5c/i.test(parsed.pathname)
    ) {
      return { ok: false, reason: `GitHub ${kind} path outside expected repository (${expectedRepo})` };
    }
  } else if (host === 'api.github.com') {
    const expectedApiPrefix = `/repos/${normalizedRepo}/`;
    const normalizedPath = parsed.pathname.toLowerCase();
    if (
      !normalizedPath.startsWith(expectedApiPrefix) ||
      parsed.pathname.length <= expectedApiPrefix.length ||
      /(?:^|\/)(?:%2e){2}(?:\/|$)|%2f|%5c/i.test(parsed.pathname)
    ) {
      return { ok: false, reason: `GitHub API ${kind} path outside expected repository (${expectedRepo})` };
    }
  } else if (!parsed.pathname || parsed.pathname === '/') {
    return { ok: false, reason: `missing asset path for ${kind} host (${host})` };
  }
  return { ok: true, url: parsed.href };
}

export function validateRedirectTargetUrl(rawLocation, baseUrl, expectedRepo = DEFAULT_GITHUB_REPO) {
  return validateTrustedTargetUrl(rawLocation, baseUrl, expectedRepo, {
    allowProxyHost: true,
    allowCustomHost: false,
    kind: 'redirect',
  });
}

export function validateReleaseAssetUrl(rawUrl, expectedRepo = DEFAULT_GITHUB_REPO) {
  const raw = String(rawUrl || '').trim();
  if (!raw) {
    return { ok: false, reason: 'empty download URL' };
  }
  let parsed;
  try {
    parsed = new URL(raw);
  } catch {
    return { ok: false, reason: 'malformed download URL' };
  }
  if (parsed.protocol !== 'https:') {
    return { ok: false, reason: `non-HTTPS download URL protocol (${parsed.protocol})` };
  }
  if (parsed.username || parsed.password) {
    return { ok: false, reason: 'download URL must not contain credentials' };
  }
  if (parsed.port) {
    return { ok: false, reason: `unexpected port in download URL (${parsed.port})` };
  }
  const host = parsed.hostname.toLowerCase();
  if (!ALLOWED_GITHUB_ASSET_HOSTS.has(host)) {
    return { ok: false, reason: `untrusted download host (${host})` };
  }
  if (host === 'github.com') {
    const normalizedRepo = String(expectedRepo || DEFAULT_GITHUB_REPO)
      .trim()
      .replace(/^\/+|\/+$/g, '')
      .toLowerCase();
    const expectedPrefix = `/${normalizedRepo}/releases/download/`;
    const normalizedPath = parsed.pathname.toLowerCase();
    if (!normalizedPath.startsWith(expectedPrefix) || parsed.pathname.length <= expectedPrefix.length) {
      return { ok: false, reason: `GitHub download path outside expected repository (${expectedRepo})` };
    }
  } else if (!parsed.pathname || parsed.pathname === '/') {
    return { ok: false, reason: `missing asset path for host (${host})` };
  }
  return { ok: true, url: parsed.href };
}

export function parseSemver(raw) {
  const s = String(raw || '').trim();
  const m = SEMVER_RE.exec(s);
  if (!m) return null;
  return {
    major: Number(m[1]),
    minor: Number(m[2]),
    patch: Number(m[3]),
    prerelease: m[4] ? m[4].split('.') : [],
  };
}

export function compareSemver(aRaw, bRaw) {
  const a = parseSemver(aRaw);
  const b = parseSemver(bRaw);
  if (!a && !b) return 0;
  if (a && !b) return 1;
  if (!a && b) return -1;
  if (a.major !== b.major) return a.major > b.major ? 1 : -1;
  if (a.minor !== b.minor) return a.minor > b.minor ? 1 : -1;
  if (a.patch !== b.patch) return a.patch > b.patch ? 1 : -1;
  if (a.prerelease.length === 0 && b.prerelease.length === 0) return 0;
  if (a.prerelease.length === 0) return 1;
  if (b.prerelease.length === 0) return -1;
  const len = Math.max(a.prerelease.length, b.prerelease.length);
  for (let i = 0; i < len; i++) {
    const pa = a.prerelease[i];
    const pb = b.prerelease[i];
    if (pa === undefined) return -1;
    if (pb === undefined) return 1;
    if (pa === pb) continue;
    const na = /^\d+$/.test(pa) ? Number(pa) : NaN;
    const nb = /^\d+$/.test(pb) ? Number(pb) : NaN;
    if (!Number.isNaN(na) && !Number.isNaN(nb)) return na > nb ? 1 : -1;
    if (!Number.isNaN(na)) return -1;
    if (!Number.isNaN(nb)) return 1;
    return pa > pb ? 1 : -1;
  }
  return 0;
}

export function parseSha256SumsForAsset(sumsText, assetName = 'dsh-gbridge.tgz') {
  const lines = String(sumsText || '').split(/\r?\n/);
  for (const rawLine of lines) {
    const line = rawLine.trim();
    if (!line || line.startsWith('#')) continue;
    const m = /^([a-fA-F0-9]{64})\s+\*?(.+)$/.exec(line);
    if (!m) continue;
    const [, hash, fileField] = m;
    const cleanFile = fileField.trim().split(/[\\/]/).pop();
    if (cleanFile === assetName) {
      return hash.toLowerCase();
    }
  }
  return null;
}

export function parseReleaseBridgeMetadata(bodyText) {
  const body = String(bodyText || '');
  const pcMatch = /<!--\s*grassbag-pc-gbridge-v1\s+([^>]+?)-->/i.exec(body);
  if (pcMatch) {
    const attrs = pcMatch[1];
    const verMatch = /\bversion=([0-9A-Za-z._+-]+)/.exec(attrs);
    const shaMatch = /\bsha256=([a-fA-F0-9]{64})/.exec(attrs);
    return {
      version: verMatch?.[1] || null,
      sha256: shaMatch?.[1]?.toLowerCase() || null,
      source: 'pc-marker',
    };
  }
  const androidMatch = /<!--\s*grassbag-android-bridge-v1\s+([^>]+?)-->/i.exec(body);
  if (androidMatch) {
    const attrs = androidMatch[1];
    const verMatch = /\bversion=([0-9A-Za-z._+-]+)/.exec(attrs);
    return {
      version: verMatch?.[1] || null,
      sha256: null,
      source: 'android-marker',
    };
  }
  return { version: null, sha256: null, source: null };
}

function buildMirrorCandidates(rawUrl, { directFirst = false } = {}) {
  const u = String(rawUrl || '').trim();
  if (!u) return [];
  const isGitHub = /^https:\/\/(api\.)?github\.com\//i.test(u);
  if (!isGitHub) return [u];
  const mirrored = `https://gh-proxy.com/${u}`;
  return directFirst ? [u, mirrored] : [mirrored, u];
}

function pickNewestSafeRegistryVersion(versionsRaw, installedVersion = '') {
  const list = Array.isArray(versionsRaw)
    ? versionsRaw
    : (Array.isArray(versionsRaw?.versions) ? versionsRaw.versions : []);
  const installedIsPre = String(installedVersion || '').includes('-');
  let best = null;
  for (const item of list) {
    let ver = '';
    if (typeof item === 'string') {
      ver = item.trim();
      if (!ver || (!installedIsPre && ver.includes('-'))) continue;
    } else if (item && typeof item === 'object') {
      if (item.bundle === false || item.incompatible || item.deprecated) continue;
      ver = String(item.version || '').trim();
      if (!ver) continue;
      const isPre = item.prerelease === true || ver.includes('-');
      if (isPre && !installedIsPre) continue;
    }
    if (!ver) continue;
    if (!best || compareSemver(ver, best) > 0) {
      best = ver;
    }
  }
  return best;
}

function incomingMessageToWebStream(res, req) {
  let closed = false;
  return new ReadableStream({
    start(controller) {
      res.on('data', (chunk) => {
        if (closed) return;
        const buf = chunk instanceof Uint8Array ? chunk : Buffer.from(chunk);
        controller.enqueue(buf);
        if (controller.desiredSize !== null && controller.desiredSize <= 0) {
          res.pause?.();
        }
      });
      res.on('end', () => {
        if (closed) return;
        closed = true;
        controller.close();
      });
      res.on('error', (err) => {
        if (closed) return;
        closed = true;
        controller.error(err);
      });
      res.on('aborted', () => {
        if (closed) return;
        closed = true;
        controller.error(new Error('response aborted'));
      });
      res.on('close', () => {
        if (closed) return;
        closed = true;
        if (res.complete === false) {
          controller.error(new Error('response closed prematurely'));
        } else {
          controller.close();
        }
      });
    },
    pull() {
      if (!closed) {
        res.resume?.();
      }
    },
    cancel() {
      closed = true;
      try { res.destroy?.(); } catch (err) { ignoreCleanupError(err); }
      try { req?.destroy?.(); } catch (err) { ignoreCleanupError(err); }
    },
  });
}

export function createPluginAutoUpdater({
  ctx,
  gateway,
  hub,
  ephemeralSessions,
  bridgeVersion,
  isLocalAndroid = false,
  udsPath = undefined,
  dshHome: explicitDshHome = undefined,
  githubRepo = undefined,
  releaseApiUrls = undefined,
  fetchImpl = globalThis.fetch,
  httpsRequestImpl = httpsRequestDefault,
  dnsLookupImpl = undefined,
  enableTimers = undefined,
  startupDelayMs = DEFAULT_STARTUP_DELAY_MS,
  checkIntervalMs = DEFAULT_CHECK_INTERVAL_MS,
  idleRetryMs = DEFAULT_IDLE_RETRY_MS,
  fetchTimeoutMs = undefined,
  downloadTimeoutMs = undefined,
  maxTextBytes = MAX_TEXT_BYTES,
  maxTarballBytes = MAX_TARBALL_BYTES,
  onPluginMutated = undefined,
  logger = console,
} = {}) {
  const posInt = (v, fb) => (Number.isFinite(Number(v)) && Number(v) > 0 ? Math.floor(Number(v)) : fb);
  const textTimeoutMs = posInt(fetchTimeoutMs, 12_000);
  const jsonTimeoutMs = posInt(fetchTimeoutMs, 10_000);
  const dlTimeoutMs = posInt(downloadTimeoutMs ?? fetchTimeoutMs, 25_000);
  const textMaxBytes = posInt(maxTextBytes, MAX_TEXT_BYTES);
  const tarballMaxBytes = posInt(maxTarballBytes, MAX_TARBALL_BYTES);
  const dshHome = explicitDshHome || process.env.DSH_HOME || join(homedir(), '.dsh');
  const stateFilePath = join(dshHome, 'gbridge-auto-update.json');
  const cacheDirPath = join(dshHome, 'cache', 'gbridge-updates');
  const repo = (githubRepo || process.env.GRASSBAG_GITHUB_REPO || DEFAULT_GITHUB_REPO).trim();
  const isDefaultFetch = fetchImpl === globalThis.fetch;
  const effectiveDnsLookup = typeof dnsLookupImpl === 'function'
    ? dnsLookupImpl
    : (isDefaultFetch ? dnsLookup : null);

  const loadPersistedState = () => {
    const defaults = {
      v: 1,
      autoUpdateBridge: true,
      autoUpdatePlugins: true,
      installedVersion: bridgeVersion,
      installedSha256: null,
      installedReleaseTag: null,
      lastCheckedAt: null,
      lastUpdatedAt: null,
      lastError: null,
    };
    try {
      if (!existsSync(stateFilePath)) return defaults;
      const parsed = JSON.parse(readFileSync(stateFilePath, 'utf8'));
      if (!parsed || typeof parsed !== 'object') return defaults;
      const persistedVer = typeof parsed.installedVersion === 'string' ? parsed.installedVersion.trim() : '';
      const sameInstalledVer = persistedVer === bridgeVersion;
      return {
        v: 1,
        autoUpdateBridge: typeof parsed.autoUpdateBridge === 'boolean' ? parsed.autoUpdateBridge : true,
        autoUpdatePlugins: typeof parsed.autoUpdatePlugins === 'boolean' ? parsed.autoUpdatePlugins : true,
        installedVersion: bridgeVersion,
        installedSha256: sameInstalledVer && typeof parsed.installedSha256 === 'string' && HEX64_RE.test(parsed.installedSha256)
          ? parsed.installedSha256.toLowerCase()
          : null,
        installedReleaseTag: sameInstalledVer && typeof parsed.installedReleaseTag === 'string'
          ? parsed.installedReleaseTag
          : null,
        lastCheckedAt: typeof parsed.lastCheckedAt === 'number' ? parsed.lastCheckedAt : null,
        lastUpdatedAt: typeof parsed.lastUpdatedAt === 'number' ? parsed.lastUpdatedAt : null,
        lastError: typeof parsed.lastError === 'string' ? parsed.lastError : null,
      };
    } catch {
      return defaults;
    }
  };

  let persisted = loadPersistedState();
  let disposed = false;
  let startupTimer = null;
  let periodicTimer = null;
  let idleRetryTimer = null;
  let detachSwapTimer = null;
  let inFlightCheck = null;
  let inFlightApply = null;

  let runtimeStatus = {
    phase: 'idle', // 'idle' | 'checking' | 'staged-waiting-idle' | 'updating' | 'reloading' | 'restart-required' | 'error'
    bridgeUpdate: null, // { currentVersion, latestVersion, releaseTag, sha256, downloadUrl, updateAvailable }
    stagedBridgeTgzPath: null,
    pluginUpdates: [], // [{ name, title, currentVersion, latestVersion, updateAvailable, enabled }]
  };

  const savePersistedState = (patch = {}) => {
    persisted = { ...persisted, ...patch, v: 1 };
    let tmp = '';
    try {
      mkdirSync(dshHome, { recursive: true, mode: 0o700 });
      tmp = `${stateFilePath}.tmp.${process.pid}.${Math.random().toString(16).slice(2)}`;
      writeFileSync(tmp, `${JSON.stringify(persisted, null, 2)}\n`, { mode: 0o600 });
      renameSync(tmp, stateFilePath);
    } catch (err) {
      if (tmp) {
        try { unlinkSync(tmp); } catch (cleanupErr) { ignoreCleanupError(cleanupErr); }
      }
      logSuppressed(logger, 'auto-update', err, { level: 'debug', detail: 'failed to persist gbridge-auto-update.json' });
    }
    return persisted;
  };

  const getPluginManager = () => ctx?.get?.('pluginManager') ?? null;

  const listAllBundles = async (peer = null) => {
    const pm = getPluginManager();
    if (pm && typeof pm.listBundles === 'function') {
      const raw = await pm.listBundles();
      return Array.isArray(raw) ? raw : (Array.isArray(raw?.bundles) ? raw.bundles : []);
    }
    if (gateway?.has?.('pluginManager/listBundles')) {
      const raw = await gateway.call('pluginManager/listBundles', {}, { peer });
      return Array.isArray(raw) ? raw : (Array.isArray(raw?.bundles) ? raw.bundles : []);
    }
    return [];
  };

  const inspectSelfEligibility = async (bundlesOpt = null) => {
    if (isLocalAndroid || Boolean(udsPath)) {
      return { supported: false, reason: 'managed-mobile-container', selfBundle: null };
    }
    if (!ctx?.get?.('profileContext')) {
      return { supported: false, reason: 'no-profile-context', selfBundle: null };
    }
    const pm = getPluginManager();
    if (!pm || typeof pm.installBundle !== 'function') {
      return { supported: false, reason: 'plugin-manager-unavailable', selfBundle: null };
    }
    const bundles = bundlesOpt ?? await listAllBundles().catch(() => []);
    const selfBundle = bundles.find((b) => String(b?.name || '') === 'dsh-gbridge') ?? null;
    if (!selfBundle) {
      return { supported: false, reason: 'not-installed-in-profile', selfBundle: null };
    }
    if (selfBundle.installed === false) {
      return { supported: false, reason: 'bundle-not-installed', selfBundle };
    }
    if (selfBundle.availability && selfBundle.availability !== 'profile') {
      return { supported: false, reason: `availability-${selfBundle.availability}`, selfBundle };
    }
    if (selfBundle.removable === false) {
      return { supported: false, reason: 'bundle-not-removable', selfBundle };
    }
    return { supported: true, reason: null, selfBundle };
  };

  const isRegistryUpdateSupported = () => {
    if (isLocalAndroid || Boolean(udsPath)) return false;
    const pm = getPluginManager();
    if (pm && typeof pm.updateBundle === 'function' && typeof pm.listVersions === 'function') return true;
    return Boolean(gateway?.has?.('pluginManager/updateBundle') && gateway?.has?.('pluginManager/listVersions'));
  };

  const isHostIdle = () => {
    const activeTurns = hub?.activeTurns?.size ?? 0;
    const pendingTimers = hub?.pendingTurnEndTimers?.size ?? 0;
    const pendingInteractions = hub?.pendingInteractions?.size ?? 0;
    const activeEphemeral = ephemeralSessions?.records?.size ?? 0;
    return activeTurns === 0 && pendingTimers === 0 && pendingInteractions === 0 && activeEphemeral === 0;
  };

  const cancelStream = (s, reason) => {
    try { Promise.resolve(s?.cancel?.(reason)).catch(() => {}); } catch (e) { ignoreCleanupError(e); }
  };

  const cancelStreamAndWait = async (s, reason) => {
    if (!s || typeof s.cancel !== 'function') return;
    try {
      await Promise.race([
        Promise.resolve(s.cancel(reason)),
        new Promise((r) => setTimeout(r, 50).unref?.()),
      ]);
    } catch (e) {
      ignoreCleanupError(e);
    }
  };

  const getHeaderValue = (respHeaders, name) => {
    if (!respHeaders) return null;
    if (typeof respHeaders.get === 'function') return respHeaders.get(name);
    const lower = name.toLowerCase();
    for (const [k, v] of Object.entries(respHeaders)) {
      if (k.toLowerCase() === lower) return v;
    }
    return null;
  };

  const pinnedHttpsRequestOnce = (parsed, { hostname, pinned, headers: reqHeaders, signal }) => new Promise((resolve, reject) => {
    let settled = false;
    let req = null;
    let activeRes = null;

    const makeAbortErr = () => {
      if (signal?.reason instanceof Error) return signal.reason;
      const err = new Error('The operation was aborted');
      err.name = 'AbortError';
      return err;
    };

    const onAbort = () => {
      const abortErr = makeAbortErr();
      try { activeRes?.destroy?.(abortErr); } catch (err) { ignoreCleanupError(err); }
      try { req?.destroy?.(abortErr); } catch (err) { ignoreCleanupError(err); }
      if (!settled) {
        settled = true;
        reject(abortErr);
      }
    };

    const cleanupAbort = () => {
      if (signal && typeof signal.removeEventListener === 'function') {
        signal.removeEventListener('abort', onAbort);
      }
    };

    if (signal && typeof signal.addEventListener === 'function') {
      if (signal.aborted) {
        onAbort();
        return;
      }
      signal.addEventListener('abort', onAbort, { once: true });
    }

    const isIpHost = isIP(hostname) !== 0;
    const finalHeaders = {};
    for (const [k, v] of Object.entries(reqHeaders || {})) {
      if (k.toLowerCase() === 'host') continue;
      finalHeaders[k] = v;
    }
    finalHeaders.host = parsed.host;

    const reqOptions = {
      protocol: 'https:',
      hostname: pinned.address,
      port: parsed.port ? Number(parsed.port) : 443,
      family: pinned.family,
      path: `${parsed.pathname}${parsed.search}`,
      method: 'GET',
      headers: finalHeaders,
      ...(isIpHost ? {} : { servername: hostname }),
      lookup: (_lookupHost, lookupOpts, cb) => {
        const callback = typeof lookupOpts === 'function' ? lookupOpts : cb;
        if (typeof lookupOpts === 'object' && lookupOpts?.all) {
          callback(null, [{ address: pinned.address, family: pinned.family }]);
        } else {
          callback(null, pinned.address, pinned.family);
        }
      },
    };

    try {
      req = httpsRequestImpl(reqOptions);
    } catch (err) {
      cleanupAbort();
      settled = true;
      reject(err);
      return;
    }

    req.on('response', (res) => {
      if (settled || signal?.aborted) {
        cleanupAbort();
        try { res.destroy?.(); } catch (err) { ignoreCleanupError(err); }
        return;
      }
      settled = true;
      activeRes = res;
      res.once('close', cleanupAbort);
      res.once('end', cleanupAbort);
      res.once('error', cleanupAbort);
      const status = Number(res.statusCode || 0);
      const responseHeaders = new Headers();
      if (res.headers && typeof res.headers === 'object') {
        for (const [k, v] of Object.entries(res.headers)) {
          if (v === undefined) continue;
          if (Array.isArray(v)) {
            for (const item of v) responseHeaders.append(k, String(item));
          } else {
            responseHeaders.set(k, String(v));
          }
        }
      }
      resolve({
        ok: status >= 200 && status < 300,
        status,
        headers: responseHeaders,
        body: incomingMessageToWebStream(res, req),
      });
    });

    req.on('error', (err) => {
      cleanupAbort();
      if (!settled) {
        settled = true;
        reject(err);
      }
    });

    req.end();
  });

  const pinnedHttpsFetch = async (targetUrl, { headers: reqHeaders, signal, dnsInfo }) => {
    const parsed = new URL(targetUrl);
    if (parsed.protocol !== 'https:') {
      throw new Error(`non-HTTPS request protocol (${parsed.protocol})`);
    }
    const hostname = dnsInfo?.hostname || parsed.hostname.toLowerCase().replace(/\.+$/, '').replace(/^\[|\]$/g, '');
    const addresses = Array.isArray(dnsInfo?.addresses) ? dnsInfo.addresses : [];
    if (addresses.length === 0) {
      throw new Error(`DNS lookup returned no addresses for ${hostname}`);
    }
    let lastErr = null;
    for (let i = 0; i < addresses.length; i += 1) {
      if (signal?.aborted) {
        if (signal.reason instanceof Error) throw signal.reason;
        const abortErr = new Error('The operation was aborted');
        abortErr.name = 'AbortError';
        throw abortErr;
      }
      try {
        return await pinnedHttpsRequestOnce(parsed, {
          hostname,
          pinned: addresses[i],
          headers: reqHeaders,
          signal,
        });
      } catch (err) {
        lastErr = err;
        if (signal?.aborted) throw err;
      }
    }
    throw lastErr || new Error(`HTTPS request failed for ${hostname}`);
  };

  const fetchWithTimeout = async (url, { timeoutMs = textTimeoutMs, headers = {}, maxBytes = textMaxBytes, requireNonEmpty = false, maxRedirects = DEFAULT_MAX_REDIRECTS, allowCustomHost = false } = {}) => {
    if (isDefaultFetch) {
      if (typeof httpsRequestImpl !== 'function') throw new Error('https request implementation unavailable');
    } else if (typeof fetchImpl !== 'function') {
      throw new Error('fetch implementation unavailable');
    }
    const initialCheck = validateTrustedTargetUrl(url, undefined, repo, {
      allowProxyHost: true,
      allowCustomHost,
      kind: 'initial request',
    });
    if (!initialCheck.ok) {
      throw new Error(`blocked request URL ${url}: ${initialCheck.reason}`);
    }
    const redirectLimit = Number.isInteger(maxRedirects) && maxRedirects >= 0 ? maxRedirects : DEFAULT_MAX_REDIRECTS;
    const controller = new AbortController();
    const timeoutErr = Object.assign(new Error(`request timed out after ${timeoutMs}ms: ${url}`), { name: 'AbortError' });
    let activeReader = null;
    let timedOut = false;
    let rejectAbort;
    const abortPromise = new Promise((_, reject) => { rejectAbort = reject; });
    abortPromise.catch(() => {});
    const race = (p) => { const q = Promise.resolve(p); q.catch(() => {}); return Promise.race([q, abortPromise]); };
    const abortNow = (err) => {
      if (!controller.signal.aborted) controller.abort(err);
      rejectAbort(err);
      if (activeReader) { const r = activeReader; activeReader = null; cancelStream(r, err); }
    };
    const assertDnsSafe = async (targetUrl) => {
      if (!effectiveDnsLookup) return null;
      const rawHost = new URL(targetUrl).hostname.toLowerCase().replace(/\.+$/, '');
      const hostname = rawHost.startsWith('[') && rawHost.endsWith(']') ? rawHost.slice(1, -1) : rawHost;
      if (!hostname || isBlockedIpOrLocalHost(hostname)) {
        throw new Error(`blocked loopback/private/link-local host (${hostname || 'empty'})`);
      }
      const literalIpVersion = isIP(hostname);
      if (literalIpVersion !== 0) {
        return {
          hostname,
          addresses: [{ address: hostname, family: literalIpVersion }],
        };
      }
      let records;
      try {
        records = await race(effectiveDnsLookup(hostname, { all: true, verbatim: true }));
      } catch (err) {
        if (timedOut || controller.signal.aborted) throw err;
        throw new Error(`DNS lookup failed for ${hostname}: ${err?.message || err}`);
      }
      const list = Array.isArray(records) ? records : (records ? [records] : []);
      if (list.length === 0) {
        throw new Error(`DNS lookup returned no addresses for ${hostname}`);
      }
      const validated = [];
      const seen = new Set();
      for (const rec of list) {
        const rawAddr = typeof rec === 'string' ? rec : rec?.address;
        const addr = typeof rawAddr === 'string' ? rawAddr.trim() : '';
        const ipVersion = isIP(addr);
        if (!addr || ipVersion === 0 || isBlockedIpOrLocalHost(addr)) {
          throw new Error(`DNS resolution for ${hostname} returned blocked IP (${addr || 'empty'})`);
        }
        const family = rec?.family === 6 || ipVersion === 6 ? 6 : 4;
        const key = `${family}:${addr}`;
        if (!seen.has(key)) {
          seen.add(key);
          validated.push({ address: addr, family });
        }
      }
      return { hostname, addresses: validated };
    };
    const timer = setTimeout(() => { timedOut = true; abortNow(timeoutErr); }, timeoutMs);
    timer.unref?.();
    try {
      let currentUrl = initialCheck.url;
      let resp = null;
      for (let redirectCount = 0; ; redirectCount += 1) {
        if (timedOut || controller.signal.aborted) {
          throw timedOut ? timeoutErr : (controller.signal.reason || new Error('aborted'));
        }
        const dnsInfo = await assertDnsSafe(currentUrl);
        if (timedOut || controller.signal.aborted) {
          throw timedOut ? timeoutErr : (controller.signal.reason || new Error('aborted'));
        }
        const reqHeaders = { 'user-agent': `GrassBag-Gbridge/${bridgeVersion}`, ...headers };
        const fp = Promise.resolve().then(() => (
          isDefaultFetch
            ? pinnedHttpsFetch(currentUrl, {
              headers: reqHeaders,
              signal: controller.signal,
              dnsInfo,
            })
            : fetchImpl(currentUrl, {
              method: 'GET',
              headers: reqHeaders,
              redirect: 'manual',
              signal: controller.signal,
            })
        ));
        fp.then((r) => { if (controller.signal.aborted) cancelStream(r?.body, controller.signal.reason); }, () => {});
        resp = await race(fp);

        const status = Number(resp?.status);
        if (REDIRECT_STATUSES.has(status)) {
          await cancelStreamAndWait(resp?.body);
          if (redirectCount >= redirectLimit) {
            throw new Error(`too many redirects (max ${redirectLimit}) from ${url}`);
          }
          const location = getHeaderValue(resp?.headers, 'location');
          const check = validateRedirectTargetUrl(location, currentUrl, repo);
          if (!check.ok) {
            throw new Error(`blocked redirect from ${currentUrl}: ${check.reason}`);
          }
          currentUrl = check.url;
          continue;
        }
        break;
      }

      if (!resp?.ok) { cancelStream(resp?.body); throw new Error(`HTTP ${resp?.status ?? 'unknown'} from ${currentUrl}`); }

      const rawCl = getHeaderValue(resp.headers, 'content-length');
      const cl = rawCl != null && String(rawCl).trim() !== '' ? Number(rawCl) : NaN;
      if (Number.isFinite(cl) && cl > maxBytes) {
        const err = new Error(`response Content-Length (${cl} bytes) exceeds limit (${maxBytes} bytes)`);
        abortNow(err);
        cancelStream(resp.body, err);
        throw err;
      }

      let buf;
      if (typeof resp.body?.getReader === 'function') {
        const reader = resp.body.getReader();
        activeReader = reader;
        const chunks = [];
        let total = 0;
        try {
          while (true) {
            if (timedOut || controller.signal.aborted) throw timedOut ? timeoutErr : (controller.signal.reason || new Error('aborted'));
            const { done, value } = await race(reader.read());
            if (timedOut || controller.signal.aborted) throw timedOut ? timeoutErr : (controller.signal.reason || new Error('aborted'));
            if (done) break;
            if (value == null) continue;
            const c = value instanceof Uint8Array ? value : Buffer.from(value);
            total += c.byteLength;
            if (total > maxBytes) {
              const err = new Error(`response body exceeded limit (${maxBytes} bytes)`);
              activeReader = null;
              if (!controller.signal.aborted) controller.abort(err);
              try {
                await Promise.race([
                  Promise.resolve(reader.cancel?.(err)),
                  new Promise((r) => setTimeout(r, 50).unref?.()),
                ]);
              } catch (e) {
                ignoreCleanupError(e);
              }
              throw err;
            }
            chunks.push(c);
          }
        } finally {
          if (activeReader === reader) activeReader = null;
          try { reader.releaseLock?.(); } catch (e) { ignoreCleanupError(e); }
        }
        buf = Buffer.concat(chunks, total);
      } else {
        if (typeof resp.arrayBuffer === 'function') buf = Buffer.from(await race(resp.arrayBuffer()));
        else if (typeof resp.text === 'function') buf = Buffer.from(String((await race(resp.text())) ?? ''), 'utf8');
        else if (typeof resp.json === 'function') buf = Buffer.from(JSON.stringify(await race(resp.json())), 'utf8');
        else buf = Buffer.alloc(0);
        if (buf.length > maxBytes) {
          const err = new Error(`response body exceeded limit (${maxBytes} bytes)`);
          abortNow(err);
          throw err;
        }
      }
      if (timedOut || controller.signal.aborted) throw timedOut ? timeoutErr : (controller.signal.reason || new Error('aborted'));
      if (requireNonEmpty && buf.length === 0) throw new Error('invalid tarball size (0 bytes)');
      return buf;
    } finally {
      clearTimeout(timer);
      if (activeReader) { const r = activeReader; activeReader = null; cancelStream(r); }
    }
  };

  const fetchFirstOkWithSource = async (urls, opts, fallbackMsg) => {
    let lastErr = null;
    for (const u of urls) {
      try {
        const buf = await fetchWithTimeout(u, opts);
        return { buf, url: u };
      } catch (err) {
        lastErr = err;
      }
    }
    throw lastErr || new Error(fallbackMsg);
  };

  const fetchFirstOkTextWithSource = async (urls, { timeoutMs = textTimeoutMs, accept = 'text/plain, */*', maxBytes = textMaxBytes, allowCustomHost = false } = {}) => {
    const res = await fetchFirstOkWithSource(urls, { timeoutMs, headers: { accept }, maxBytes, allowCustomHost }, 'all download endpoints failed');
    return { text: res.buf.toString('utf8'), url: res.url };
  };

  const fetchFirstOkJsonWithSource = async (urls, { timeoutMs = jsonTimeoutMs, maxBytes = textMaxBytes, allowCustomHost = false } = {}) => {
    const res = await fetchFirstOkWithSource(urls, { timeoutMs, headers: { accept: 'application/vnd.github+json, application/json' }, maxBytes, allowCustomHost }, 'failed to fetch release metadata');
    return { data: JSON.parse(res.buf.toString('utf8')), url: res.url };
  };

  const fetchFirstOkBytes = async (urls, { timeoutMs = dlTimeoutMs, maxBytes = tarballMaxBytes } = {}) =>
    (await fetchFirstOkWithSource(urls, { timeoutMs, headers: { accept: 'application/octet-stream, */*' }, maxBytes, requireNonEmpty: true }, 'failed to download plugin tarball')).buf;

  const sortByMtimeDesc = (paths) => paths
    .map((full) => { let m = 0; try { m = statSync(full).mtimeMs; } catch (e) { ignoreCleanupError(e); } return { full, m }; })
    .sort((a, b) => (b.m - a.m) || b.full.localeCompare(a.full));

  const assertTrustedReleaseAssetUrl = (rawUrl, assetName) => {
    const check = validateReleaseAssetUrl(rawUrl, repo);
    if (!check.ok) {
      throw new GbridgeError(
        502,
        'gbridge/untrusted_download_url',
        `Rejected untrusted ${assetName} download URL: ${check.reason}`,
      );
    }
    return check.url;
  };

  const checkBridgeRelease = async () => {
    const hasCustomReleaseApiUrls = Array.isArray(releaseApiUrls) && releaseApiUrls.length > 0;
    const apiUrls = hasCustomReleaseApiUrls
      ? releaseApiUrls
      : buildMirrorCandidates(`https://api.github.com/repos/${repo}/releases/latest`, { directFirst: true });
    const releaseRes = await fetchFirstOkJsonWithSource(apiUrls, { allowCustomHost: hasCustomReleaseApiUrls });
    const release = releaseRes.data;
    const releaseFromProxy = isProxyUrl(releaseRes.url);
    const releaseTag = String(release?.tag_name || '').trim();
    const assets = Array.isArray(release?.assets) ? release.assets : [];
    const tgzAsset = assets.find((a) => String(a?.name || '').trim() === 'dsh-gbridge.tgz');
    const sumsAsset = assets.find((a) => String(a?.name || '').trim() === 'SHA256SUMS.txt');
    if (!tgzAsset?.browser_download_url) {
      return {
        currentVersion: bridgeVersion,
        latestVersion: bridgeVersion,
        releaseTag: releaseTag || null,
        sha256: null,
        downloadUrl: null,
        digestDirectAnchored: false,
        updateAvailable: false,
      };
    }
    const tgzDownloadUrl = assertTrustedReleaseAssetUrl(tgzAsset.browser_download_url, 'dsh-gbridge.tgz');
    if (!sumsAsset?.browser_download_url) {
      throw new GbridgeError(
        502,
        'gbridge/missing_sha256sums',
        `GitHub Release ${releaseTag || 'latest'} missing mandatory SHA256SUMS.txt`,
      );
    }
    const sumsDownloadUrl = assertTrustedReleaseAssetUrl(sumsAsset.browser_download_url, 'SHA256SUMS.txt');
    // Always query direct GitHub FIRST for SHA256SUMS.txt so mirrors cannot spoof expected digests.
    const sumsRes = await fetchFirstOkTextWithSource(
      buildMirrorCandidates(sumsDownloadUrl, { directFirst: true }),
      { timeoutMs: jsonTimeoutMs },
    );
    const sumsText = sumsRes.text;
    const sumsFromProxy = isProxyUrl(sumsRes.url);
    const expectedSha256 = parseSha256SumsForAsset(sumsText, 'dsh-gbridge.tgz');
    if (!expectedSha256 || !HEX64_RE.test(expectedSha256)) {
      throw new GbridgeError(
        502,
        'gbridge/missing_asset_digest',
        `SHA256SUMS.txt in ${releaseTag || 'latest'} does not contain a valid SHA-256 for dsh-gbridge.tgz`,
      );
    }
    const meta = parseReleaseBridgeMetadata(release?.body || '');
    if (meta.sha256 && meta.sha256 !== expectedSha256) {
      throw new GbridgeError(
        502,
        'gbridge/release_digest_mismatch',
        `Release metadata sha256 (${meta.sha256}) disagrees with SHA256SUMS.txt (${expectedSha256})`,
      );
    }
    // Digest is direct-anchored if SHA256SUMS.txt was fetched directly from GitHub,
    // or if direct release metadata explicitly anchored the same SHA-256 digest.
    const digestDirectAnchored = !sumsFromProxy || (!releaseFromProxy && Boolean(meta.sha256) && meta.sha256 === expectedSha256);

    const remoteVersion = meta.version || null;
    let updateAvailable = false;
    if (remoteVersion && parseSemver(remoteVersion)) {
      const cmp = compareSemver(remoteVersion, bridgeVersion);
      if (cmp > 0) {
        updateAvailable = true;
      } else if (cmp === 0 && persisted.installedSha256 && persisted.installedSha256 !== expectedSha256) {
        updateAvailable = true;
      }
    } else if (persisted.installedSha256 && persisted.installedSha256 !== expectedSha256) {
      updateAvailable = true;
    }

    return {
      currentVersion: bridgeVersion,
      latestVersion: remoteVersion || bridgeVersion,
      releaseTag: releaseTag || null,
      sha256: expectedSha256,
      downloadUrl: tgzDownloadUrl,
      digestDirectAnchored,
      updateAvailable,
    };
  };

  const downloadAndVerifyBridgeTarball = async (bridgeUpdate) => {
    if (!bridgeUpdate?.downloadUrl || !bridgeUpdate?.sha256 || !HEX64_RE.test(bridgeUpdate.sha256)) {
      throw new GbridgeError(400, 'gbridge/invalid_update_target', 'missing verified tarball URL or SHA-256 digest');
    }
    const trustedDownloadUrl = assertTrustedReleaseAssetUrl(bridgeUpdate.downloadUrl, 'dsh-gbridge.tgz');
    const expectedSha = bridgeUpdate.sha256.toLowerCase();
    mkdirSync(cacheDirPath, { recursive: true, mode: 0o700 });
    const finalPath = join(cacheDirPath, `dsh-gbridge-${expectedSha.slice(0, 12)}.tgz`);
    if (existsSync(finalPath)) {
      try {
        const existingBytes = readFileSync(finalPath);
        const existingSha = createHash('sha256').update(existingBytes).digest('hex').toLowerCase();
        if (existingBytes.length > 2 && existingBytes[0] === 0x1f && existingBytes[1] === 0x8b && existingSha === expectedSha) {
          return finalPath;
        }
      } catch {
        // Re-download below.
      }
    }

    // Never allow .tgz to fall back to the third-party proxy unless the expected SHA-256
    // was anchored by a direct (non-proxy) GitHub fetch; prevents single-point proxy forgery.
    const tarballUrls = bridgeUpdate.digestDirectAnchored === true
      ? buildMirrorCandidates(trustedDownloadUrl, { directFirst: false })
      : [trustedDownloadUrl];
    const buf = await fetchFirstOkBytes(tarballUrls);
    if (buf.length < 3 || buf[0] !== 0x1f || buf[1] !== 0x8b) {
      throw new GbridgeError(502, 'gbridge/invalid_tarball', 'downloaded dsh-gbridge.tgz is not a valid gzip archive');
    }
    const actualSha = createHash('sha256').update(buf).digest('hex').toLowerCase();
    if (actualSha !== expectedSha) {
      throw new GbridgeError(
        502,
        'gbridge/sha256_mismatch',
        `dsh-gbridge.tgz SHA-256 verification failed (expected ${expectedSha}, got ${actualSha})`,
      );
    }

    const tmpPath = `${finalPath}.tmp.${process.pid}.${Math.random().toString(16).slice(2)}`;
    try {
      writeFileSync(tmpPath, buf, { mode: 0o600 });
      renameSync(tmpPath, finalPath);
    } catch (err) {
      try { unlinkSync(tmpPath); } catch (cleanupErr) { ignoreCleanupError(cleanupErr); }
      throw err;
    }

    // Prune older staged tarballs by mtimeMs descending (keep finalPath + newest prior file).
    try {
      const prior = sortByMtimeDesc(
        readdirSync(cacheDirPath)
          .filter((f) => f.startsWith('dsh-gbridge-') && f.endsWith('.tgz'))
          .map((f) => join(cacheDirPath, f))
          .filter((full) => full !== finalPath),
      );
      for (const old of prior.slice(1)) {
        try { unlinkSync(old.full); } catch (e) { ignoreCleanupError(e); }
      }
    } catch (e) {
      ignoreCleanupError(e);
    }

    return finalPath;
  };

  const listBundleVersionsSafe = async (name, peer = null) => {
    const pm = getPluginManager();
    if (pm && typeof pm.listVersions === 'function') {
      return pm.listVersions(name);
    }
    if (gateway?.has?.('pluginManager/listVersions')) {
      return gateway.call('pluginManager/listVersions', { name }, { peer });
    }
    return null;
  };

  const updateRegistryBundleSafe = async (name, version, peer = null) => {
    const pm = getPluginManager();
    if (pm && typeof pm.updateBundle === 'function') {
      return pm.updateBundle(name, version);
    }
    if (gateway?.has?.('pluginManager/updateBundle')) {
      return gateway.call('pluginManager/updateBundle', { name, version }, { peer });
    }
    throw new GbridgeError(501, 'gbridge/unsupported', 'pluginManager/updateBundle unavailable');
  };

  const checkRegistryPluginUpdates = async (bundlesOpt = null, peer = null) => {
    if (!isRegistryUpdateSupported()) return [];
    const bundles = bundlesOpt ?? await listAllBundles(peer).catch(() => []);
    const candidates = bundles.filter((b) => {
      const name = String(b?.name || '').trim();
      if (!name || name === 'dsh-gbridge') return false;
      if (b.installed === false) return false;
      if (b.availability && b.availability !== 'profile') return false;
      if (b.updateRefusal) return false;
      if (b.update && b.update !== 'registry') return false;
      return true;
    });

    const results = [];
    const concurrency = 3;
    for (let i = 0; i < candidates.length; i += concurrency) {
      const slice = candidates.slice(i, i + concurrency);
      const chunk = await Promise.all(slice.map(async (b) => {
        const name = String(b.name);
        const currentVersion = String(b.version || '').trim();
        try {
          const vers = await listBundleVersionsSafe(name, peer);
          const installedVer = String(vers?.installed || currentVersion || '').trim();
          const latestVersion = pickNewestSafeRegistryVersion(vers, installedVer) || installedVer;
          const updateAvailable = Boolean(
            latestVersion &&
            installedVer &&
            compareSemver(latestVersion, installedVer) > 0,
          );
          const rawTitle = b.meta?.title;
          const title = typeof rawTitle === 'string'
            ? rawTitle
            : String(rawTitle?.zh ?? rawTitle?.['zh-CN'] ?? rawTitle?.en ?? name);
          return {
            name,
            title,
            currentVersion: installedVer,
            latestVersion,
            updateAvailable,
            enabled: b.enabled !== false,
          };
        } catch (err) {
          logSuppressed(logger, 'auto-update', err, { level: 'debug', detail: `listVersions(${name}) failed` });
          return {
            name,
            title: String(b.meta?.title?.zh ?? b.meta?.title ?? name),
            currentVersion,
            latestVersion: currentVersion,
            updateAvailable: false,
            enabled: b.enabled !== false,
          };
        }
      }));
      results.push(...chunk);
    }
    return results;
  };

  const getStatus = async ({ check = false, peer = null } = {}) => {
    if (check) {
      await checkForUpdates({ peer });
    }
    const bundles = await listAllBundles(peer).catch(() => []);
    const selfElig = await inspectSelfEligibility(bundles);
    const updatablePluginCount = runtimeStatus.pluginUpdates.filter((p) => p.updateAvailable).length;
    const bridgeHasUpdate = Boolean(selfElig.supported && runtimeStatus.bridgeUpdate?.updateAvailable);
    return {
      v: 1,
      phase: runtimeStatus.phase,
      autoUpdateBridge: persisted.autoUpdateBridge,
      autoUpdatePlugins: persisted.autoUpdatePlugins,
      selfUpdateSupported: selfElig.supported,
      selfUpdateUnsupportedReason: selfElig.reason,
      registryUpdateSupported: isRegistryUpdateSupported(),
      hostIdle: isHostIdle(),
      currentBridgeVersion: bridgeVersion,
      installedSha256: persisted.installedSha256,
      installedReleaseTag: persisted.installedReleaseTag,
      lastCheckedAt: persisted.lastCheckedAt,
      lastUpdatedAt: persisted.lastUpdatedAt,
      lastError: persisted.lastError,
      bridgeUpdate: selfElig.supported
        ? (runtimeStatus.bridgeUpdate ?? {
            currentVersion: bridgeVersion,
            latestVersion: bridgeVersion,
            releaseTag: persisted.installedReleaseTag,
            sha256: persisted.installedSha256,
            downloadUrl: null,
            updateAvailable: false,
          })
        : null,
      pluginUpdates: runtimeStatus.pluginUpdates,
      totalUpdatesAvailable: (bridgeHasUpdate ? 1 : 0) + updatablePluginCount,
    };
  };

  const checkForUpdates = async ({ peer = null } = {}) => {
    if (inFlightCheck) return inFlightCheck;
    inFlightCheck = (async () => {
      const prevPhase = runtimeStatus.phase;
      if (prevPhase !== 'updating' && prevPhase !== 'reloading') {
        runtimeStatus.phase = 'checking';
      }
      let checkErr = null;
      try {
        const bundles = await listAllBundles(peer).catch(() => []);
        const selfElig = await inspectSelfEligibility(bundles);
        const [bridgeRes, pluginsRes] = await Promise.all([
          selfElig.supported
            ? checkBridgeRelease().catch((err) => {
                checkErr = err;
                return runtimeStatus.bridgeUpdate;
              })
            : Promise.resolve(null),
          checkRegistryPluginUpdates(bundles, peer).catch((err) => {
            if (!checkErr) checkErr = err;
            return runtimeStatus.pluginUpdates;
          }),
        ]);
        if (bridgeRes) runtimeStatus.bridgeUpdate = bridgeRes;
        if (Array.isArray(pluginsRes)) runtimeStatus.pluginUpdates = pluginsRes;
        savePersistedState({
          lastCheckedAt: Date.now(),
          lastError: checkErr ? String(checkErr?.message || checkErr) : null,
        });
        if (runtimeStatus.phase === 'checking') {
          runtimeStatus.phase = checkErr ? 'error' : 'idle';
        }
      } finally {
        inFlightCheck = null;
      }
      return getStatus({ check: false, peer });
    })();
    return inFlightCheck;
  };

  const clearIdleRetryTimer = () => {
    if (idleRetryTimer) {
      clearTimeout(idleRetryTimer);
      idleRetryTimer = null;
    }
  };

  const clearDetachSwapTimer = () => {
    if (detachSwapTimer) {
      clearTimeout(detachSwapTimer);
      detachSwapTimer = null;
    }
  };

  const scheduleIdleRetry = () => {
    if (disposed || idleRetryTimer) return;
    idleRetryTimer = setTimeout(() => {
      idleRetryTimer = null;
      if (disposed) return;
      if (runtimeStatus.phase === 'staged-waiting-idle' && persisted.autoUpdateBridge) {
        void applyUpdates({ target: 'bridge', background: true }).catch((err) => {
          logSuppressed(logger, 'auto-update', err, { detail: 'idle-retry bridge update failed' });
        });
      }
    }, idleRetryMs);
    idleRetryTimer.unref?.();
  };

  const resolveRollbackSpec = (selfBundle, currentStagedPath) => {
    const rawSource = typeof selfBundle?.source === 'string' ? selfBundle.source.trim() : '';
    if (rawSource && !rawSource.startsWith('http://') && !rawSource.startsWith('https://')) {
      const cleaned = rawSource.startsWith('file:') ? rawSource.slice('file:'.length) : rawSource;
      if (existsSync(cleaned)) return cleaned;
    }
    try {
      if (existsSync(cacheDirPath)) {
        const backups = sortByMtimeDesc(
          readdirSync(cacheDirPath)
            .map((f) => join(cacheDirPath, f))
            .filter((full) => full.endsWith('.tgz') && full !== currentStagedPath && existsSync(full)),
        );
        if (backups.length > 0) return backups[0].full;
      }
    } catch {
      // No cached fallback tarball available.
    }
    return rawSource || null;
  };

  const performBridgeSwap = async ({ stagedTgzPath, bridgeUpdate, selfBundle, detachDelayMs = 0 }) => {
    const pm = getPluginManager();
    if (!pm || typeof pm.installBundle !== 'function') {
      throw new GbridgeError(501, 'gbridge/unsupported', 'pluginManager/installBundle unavailable');
    }
    const hasHmr = ctx?.get?.('hmr') !== undefined && typeof pm.removeBundle === 'function';
    const rollbackSpec = resolveRollbackSpec(selfBundle, stagedTgzPath);
    const prevPersisted = { ...persisted };

    const executeSwap = async () => {
      savePersistedState({
        installedVersion: bridgeUpdate.latestVersion || bridgeVersion,
        installedSha256: bridgeUpdate.sha256,
        installedReleaseTag: bridgeUpdate.releaseTag,
        lastUpdatedAt: Date.now(),
        lastError: null,
      });
      try {
        if (hasHmr) {
          const rmRes = await pm.removeBundle('dsh-gbridge');
          if (rmRes?.application === 'failed' || rmRes?.application === 'cancelled') {
            throw new Error(String(rmRes?.error || rmRes?.reason || `removeBundle returned ${rmRes.application}`));
          }
          const insRes = await pm.installBundle(stagedTgzPath, { enabled: true });
          if (insRes?.application === 'failed' || insRes?.application === 'cancelled') {
            throw new Error(String(insRes?.error || insRes?.reason || `installBundle returned ${insRes.application}`));
          }
          runtimeStatus.phase = insRes?.application === 'restart-required' ? 'restart-required' : 'idle';
          runtimeStatus.bridgeUpdate = {
            ...bridgeUpdate,
            currentVersion: bridgeUpdate.latestVersion || bridgeVersion,
            updateAvailable: false,
          };
          onPluginMutated?.();
          return { ok: true, application: insRes?.application || 'applied', reloading: true };
        }
        const insRes = await pm.installBundle(stagedTgzPath, { enabled: true });
        if (insRes?.application === 'failed' || insRes?.application === 'cancelled') {
          throw new Error(String(insRes?.error || insRes?.reason || `installBundle returned ${insRes.application}`));
        }
        runtimeStatus.phase = 'restart-required';
        runtimeStatus.bridgeUpdate = {
          ...bridgeUpdate,
          updateAvailable: false,
        };
        onPluginMutated?.();
        return { ok: true, application: insRes?.application || 'restart-required', restartRequired: true };
      } catch (err) {
        const errMsg = String(err?.message || err);
        if (hasHmr && rollbackSpec) {
          try {
            await pm.installBundle(rollbackSpec, { enabled: true });
          } catch (rbErr) {
            logger?.error?.('[gbridge] auto-update rollback failed:', rbErr?.message || rbErr);
          }
        }
        savePersistedState({
          installedVersion: prevPersisted.installedVersion,
          installedSha256: prevPersisted.installedSha256,
          installedReleaseTag: prevPersisted.installedReleaseTag,
          lastUpdatedAt: prevPersisted.lastUpdatedAt,
          lastError: errMsg,
        });
        runtimeStatus.phase = 'error';
        throw err;
      }
    };

    hub?.publish?.('host', 'plugins.updating', {
      target: 'dsh-gbridge',
      fromVersion: bridgeVersion,
      toVersion: bridgeUpdate.latestVersion,
      releaseTag: bridgeUpdate.releaseTag,
      reloading: hasHmr,
    });

    if (hasHmr && detachDelayMs > 0) {
      if (disposed) {
        return {
          ok: false,
          cancelled: true,
          reason: 'disposed',
        };
      }
      runtimeStatus.phase = 'reloading';
      clearDetachSwapTimer();
      detachSwapTimer = setTimeout(() => {
        if (disposed) return;
        detachSwapTimer = null;
        void executeSwap().catch((err) => {
          logger?.warn?.('[gbridge] detached HMR self-update failed:', err?.message || err);
        });
      }, detachDelayMs);
      detachSwapTimer.unref?.();
      return {
        ok: true,
        scheduled: true,
        reloading: true,
        application: 'reloading',
        fromVersion: bridgeVersion,
        toVersion: bridgeUpdate.latestVersion,
      };
    }

    runtimeStatus.phase = 'updating';
    return executeSwap();
  };

  const applyUpdates = async ({
    target = 'all', // 'all' | 'bridge' | 'plugins'
    names = null,
    force = false,
    detachBridgeSwap = false,
    background = false,
    peer = null,
  } = {}) => {
    if (inFlightApply) return inFlightApply;
    inFlightApply = (async () => {
      try {
        if (!runtimeStatus.bridgeUpdate && runtimeStatus.pluginUpdates.length === 0) {
          await checkForUpdates({ peer });
        }

        const updatedPlugins = [];
        let bridgeOutcome = null;

        // 1) Update general registry plugins FIRST (before any self-reload of `dsh-gbridge`).
        if (target === 'all' || target === 'plugins') {
          const nameFilter = Array.isArray(names) && names.length > 0
            ? new Set(names.map((n) => String(n || '').trim()).filter(Boolean))
            : null;
          const toUpdate = runtimeStatus.pluginUpdates.filter(
            (p) => p.updateAvailable && (!nameFilter || nameFilter.has(p.name)),
          );
          for (const item of toUpdate) {
            try {
              const res = await updateRegistryBundleSafe(item.name, item.latestVersion, peer);
              const app = String(res?.application || 'applied');
              if (app === 'failed' || app === 'cancelled') {
                updatedPlugins.push({
                  name: item.name,
                  fromVersion: item.currentVersion,
                  toVersion: item.latestVersion,
                  ok: false,
                  application: app,
                  error: String(res?.error || res?.reason || app),
                });
              } else {
                const prevVer = item.currentVersion;
                item.currentVersion = item.latestVersion;
                item.updateAvailable = false;
                updatedPlugins.push({
                  name: item.name,
                  fromVersion: prevVer,
                  toVersion: item.latestVersion,
                  ok: true,
                  application: app,
                });
              }
            } catch (err) {
              updatedPlugins.push({
                name: item.name,
                fromVersion: item.currentVersion,
                toVersion: item.latestVersion,
                ok: false,
                error: String(err?.message || err),
              });
            }
          }
          if (updatedPlugins.some((u) => u.ok)) {
            savePersistedState({ lastUpdatedAt: Date.now(), lastError: null });
            onPluginMutated?.();
            hub?.publish?.('host', 'plugins.updated', { updated: updatedPlugins });
          }
        }

        // 2) Self-update `dsh-gbridge` from verified GitHub Release tarball + SHA256SUMS.txt.
        if (target === 'all' || target === 'bridge') {
          const selfElig = await inspectSelfEligibility();
          if (selfElig.supported) {
            if (!runtimeStatus.bridgeUpdate || (!runtimeStatus.bridgeUpdate.updateAvailable && !background)) {
              const freshBridge = await checkBridgeRelease();
              runtimeStatus.bridgeUpdate = freshBridge;
            }
            const bUp = runtimeStatus.bridgeUpdate;
            if (bUp?.updateAvailable) {
              const stagedTgzPath = await downloadAndVerifyBridgeTarball(bUp);
              runtimeStatus.stagedBridgeTgzPath = stagedTgzPath;
              if (!force && !isHostIdle()) {
                runtimeStatus.phase = 'staged-waiting-idle';
                scheduleIdleRetry();
                bridgeOutcome = {
                  ok: true,
                  staged: true,
                  waitingForIdle: true,
                  application: 'staged-waiting-idle',
                  toVersion: bUp.latestVersion,
                };
              } else {
                clearIdleRetryTimer();
                bridgeOutcome = await performBridgeSwap({
                  stagedTgzPath,
                  bridgeUpdate: bUp,
                  selfBundle: selfElig.selfBundle,
                  detachDelayMs: detachBridgeSwap ? 60 : 0,
                });
              }
            } else {
              bridgeOutcome = {
                ok: true,
                upToDate: true,
                currentVersion: bridgeVersion,
              };
            }
          } else if (target === 'bridge') {
            bridgeOutcome = {
              ok: false,
              unsupported: true,
              reason: selfElig.reason,
            };
          }
        }

        return {
          v: 1,
          ok: true,
          bridge: bridgeOutcome,
          plugins: updatedPlugins,
          status: await getStatus({ check: false, peer }),
        };
      } catch (err) {
        savePersistedState({ lastError: String(err?.message || err) });
        runtimeStatus.phase = 'error';
        throw err;
      } finally {
        inFlightApply = null;
      }
    })();
    return inFlightApply;
  };

  const setConfig = ({ autoUpdateBridge, autoUpdatePlugins } = {}) => {
    const patch = {};
    if (typeof autoUpdateBridge === 'boolean') patch.autoUpdateBridge = autoUpdateBridge;
    if (typeof autoUpdatePlugins === 'boolean') patch.autoUpdatePlugins = autoUpdatePlugins;
    if (Object.keys(patch).length > 0) {
      savePersistedState(patch);
    }
    if (!persisted.autoUpdateBridge) {
      clearIdleRetryTimer();
      if (runtimeStatus.phase === 'staged-waiting-idle') runtimeStatus.phase = 'idle';
    }
    return persisted;
  };

  const runAutoTick = async () => {
    if (disposed) return null;
    if (!persisted.autoUpdateBridge && !persisted.autoUpdatePlugins) return null;
    await checkForUpdates();
    if (disposed) return null;
    const wantPlugins = persisted.autoUpdatePlugins &&
      runtimeStatus.pluginUpdates.some((p) => p.updateAvailable);
    const wantBridge = persisted.autoUpdateBridge &&
      Boolean(runtimeStatus.bridgeUpdate?.updateAvailable);
    if (!wantPlugins && !wantBridge) return getStatus({ check: false });
    const target = wantPlugins && wantBridge ? 'all' : (wantBridge ? 'bridge' : 'plugins');
    return applyUpdates({
      target,
      background: true,
      detachBridgeSwap: true,
    });
  };

  const shouldEnableTimers = typeof enableTimers === 'boolean'
    ? enableTimers
    : (!isLocalAndroid && !udsPath && !process.env.NODE_TEST_CONTEXT && process.env.GBRIDGE_AUTO_UPDATE !== '0');

  if (shouldEnableTimers) {
    startupTimer = setTimeout(() => {
      startupTimer = null;
      void runAutoTick().catch((err) => {
        logSuppressed(logger, 'auto-update', err, { detail: 'startup auto-update tick failed' });
      });
    }, startupDelayMs);
    startupTimer.unref?.();

    periodicTimer = setInterval(() => {
      void runAutoTick().catch((err) => {
        logSuppressed(logger, 'auto-update', err, { detail: 'periodic auto-update tick failed' });
      });
    }, checkIntervalMs);
    periodicTimer.unref?.();
  }

  const dispose = () => {
    disposed = true;
    if (startupTimer) {
      clearTimeout(startupTimer);
      startupTimer = null;
    }
    if (periodicTimer) {
      clearInterval(periodicTimer);
      periodicTimer = null;
    }
    clearIdleRetryTimer();
    clearDetachSwapTimer();
  };

  return {
    getConfig: () => ({
      autoUpdateBridge: persisted.autoUpdateBridge,
      autoUpdatePlugins: persisted.autoUpdatePlugins,
      installedVersion: persisted.installedVersion,
      installedSha256: persisted.installedSha256,
      installedReleaseTag: persisted.installedReleaseTag,
      lastCheckedAt: persisted.lastCheckedAt,
      lastUpdatedAt: persisted.lastUpdatedAt,
      lastError: persisted.lastError,
    }),
    getSummarySnapshot: () => ({
      autoUpdateBridge: persisted.autoUpdateBridge,
      autoUpdatePlugins: persisted.autoUpdatePlugins,
      phase: runtimeStatus.phase,
      installedSha256: persisted.installedSha256,
      lastCheckedAt: persisted.lastCheckedAt,
      lastUpdatedAt: persisted.lastUpdatedAt,
      lastError: persisted.lastError,
      bridgeUpdateAvailable: Boolean(runtimeStatus.bridgeUpdate?.updateAvailable),
      bridgeLatestVersion: runtimeStatus.bridgeUpdate?.latestVersion ?? bridgeVersion,
      pluginUpdatesAvailable: runtimeStatus.pluginUpdates.filter((p) => p.updateAvailable).length,
    }),
    setConfig,
    getStatus,
    checkForUpdates,
    applyUpdates,
    runAutoTick,
    dispose,
  };
}
