import { randomBytes } from 'node:crypto';
import { lookup as dnsLookupAsync } from 'node:dns/promises';
import { closeSync, constants as fsConstants, existsSync, fstatSync, lstatSync, openSync, readSync, realpathSync } from 'node:fs';
import { lstat, mkdir, open, readFile, realpath, rename, unlink } from 'node:fs/promises';
import { request as httpsRequestDefault } from 'node:https';
import { isIP } from 'node:net';
import { homedir } from 'node:os';
import { dirname, extname, join, resolve, sep } from 'node:path';
import { fileURLToPath } from 'node:url';

import { DEFAULT_MAX_UPLOAD_BYTES, GbridgeError, isPlainObject, readJsonBody, sendBinary, sendJson } from '../http-util.js';
import { GatewayAdapter, patchToSettingsOps, writeSettingsPatch } from '../gateway.js';
import { detectDshVersion, resolveLocalWebServerInfo } from './meta.js';
import { ignoreCleanupError, logSuppressed } from '../diagnostics.js';
import { modelCatalogEndpoint } from '../model-catalog.js';
import { checkDshRegistryUpdate } from '../dsh-update-check.js';

let _presetManagerPromise = null;
function loadPresetManager() {
  if (!_presetManagerPromise) {
    _presetManagerPromise = import('../preset-manager.js').catch((err) => {
      _presetManagerPromise = null;
      throw err;
    });
  }
  return _presetManagerPromise;
}

let _modelsDevPromise = null;
function loadModelsDev() {
  if (!_modelsDevPromise) {
    _modelsDevPromise = import('../models-dev.js').catch((err) => {
      _modelsDevPromise = null;
      throw err;
    });
  }
  return _modelsDevPromise;
}

const MODULE_DIR = dirname(fileURLToPath(import.meta.url));
const CLIENT_UI_INSPECT_CACHE = new Map();
let clientUiDiskCacheLoadedPath = null;
let clientUiDiskPersistTimer = null;
const MODELS_PAYLOAD_MEM_CACHE = new WeakMap();
const MODELS_INFLIGHT_MAP = new WeakMap(); // gateway -> Map<authenticated peer, Map<endpoint, Promise>>
const MODELS_INVALIDATED = new WeakSet(); // Ignore pre-refresh disk snapshots until a fresh read.
const NODE_MODULES_ROOTS_CACHE = new WeakMap(); // ctx -> { ts, roots }
let fallbackRootsCache = null;
const MODELS_DISK_CACHE_MAX_BYTES = 16 * 1024 * 1024;
const CLIENT_UI_DISK_CACHE_MAX_BYTES = 4 * 1024 * 1024;

function readDiskCacheJsonSync(cachePath, maxBytes) {
  let fd = -1;
  try {
    if (!fsConstants.O_NOFOLLOW && lstatSync(cachePath).isSymbolicLink()) return null;
    fd = openSync(cachePath, fsConstants.O_RDONLY | (fsConstants.O_NOFOLLOW || 0) | (fsConstants.O_NONBLOCK || 0));
    const st = fstatSync(fd);
    if (!st.isFile() || st.size > maxBytes) return null;
    const cap = maxBytes + 1;
    const buf = Buffer.allocUnsafe(Math.min(65_536, cap));
    const chunks = [];
    let total = 0;
    while (total < cap) {
      const n = readSync(fd, buf, 0, Math.min(buf.length, cap - total), null);
      if (n === 0) break;
      total += n;
      if (total > maxBytes) return null;
      chunks.push(Buffer.from(buf.subarray(0, n)));
    }
    return JSON.parse((chunks.length === 1 ? chunks[0] : Buffer.concat(chunks, total)).toString('utf8'));
  } catch (err) {
    ignoreCleanupError(err);
    return null;
  } finally {
    if (fd !== -1) {
      try { closeSync(fd); } catch (err) { ignoreCleanupError(err); }
    }
  }
}

async function writeDiskCacheAtomic(cachePath, serialized, isCurrent = () => true) {
  const dir = dirname(cachePath);
  let tmpPath = null;
  let createdTmp = false;
  try {
    try {
      const st = await lstat(dir);
      if (st.isSymbolicLink() || !st.isDirectory()) return;
    } catch (err) {
      if (err?.code !== 'ENOENT') throw err;
      await mkdir(dir, { recursive: true, mode: 0o700 });
      const st = await lstat(dir);
      if (st.isSymbolicLink() || !st.isDirectory()) return;
    }
    tmpPath = `${cachePath}.${randomBytes(6).toString('hex')}.tmp`;
    const flags = fsConstants.O_WRONLY | fsConstants.O_CREAT | fsConstants.O_EXCL | (fsConstants.O_NOFOLLOW || 0);
    const fh = await open(tmpPath, flags, 0o600);
    createdTmp = true;
    try {
      await fh.writeFile(serialized, 'utf8');
    } finally {
      await fh.close();
    }
    if (!isCurrent()) {
      await unlink(tmpPath).catch(ignoreCleanupError);
      return;
    }
    try {
      const st = await lstat(cachePath);
      if (st.isSymbolicLink() || st.isDirectory() || !st.isFile()) {
        await unlink(tmpPath).catch(ignoreCleanupError);
        return;
      }
    } catch (err) {
      if (err?.code !== 'ENOENT') throw err;
    }
    await rename(tmpPath, cachePath);
  } catch (err) {
    ignoreCleanupError(err);
    if (createdTmp && tmpPath) await unlink(tmpPath).catch(ignoreCleanupError);
  }
}

function resolveModelsDiskCachePath({ isLocalAndroid = false, ctx = null } = {}) {
  const explicit = process.env.GBRIDGE_MODELS_CACHE_FILE?.trim();
  if (explicit === '0' || explicit === 'off' || explicit === 'false') return null;
  if (explicit) return explicit;
  if (
    !isLocalAndroid &&
    process.env.GBRIDGE_LOCAL_ANDROID !== '1' &&
    !ctx?.get?.('profileContext') &&
    !process.env.DSH_HOME
  ) {
    return null;
  }
  const dshHome = process.env.DSH_HOME || join(homedir(), '.dsh');
  return join(dshHome, '.gbridge-models-cache.json');
}

function invalidatesModelCatalog(keys) {
  return !keys || keys.length === 0 ||
    keys.includes('session/modelCatalog') || keys.includes('models/catalog');
}

function invalidateModelsPayload(gateway) {
  if (!gateway) return;
  MODELS_PAYLOAD_MEM_CACHE.delete(gateway);
  // Drop stale per-peer in-flight promises on host invalidation.
  MODELS_INFLIGHT_MAP.delete(gateway);
  MODELS_INVALIDATED.add(gateway);
}

export function readCachedModelsPayload({ gateway = null, ctx = null, isLocalAndroid = false } = {}) {
  if (gateway && MODELS_PAYLOAD_MEM_CACHE.has(gateway)) {
    return MODELS_PAYLOAD_MEM_CACHE.get(gateway);
  }
  if (gateway && MODELS_INVALIDATED.has(gateway)) return null;
  const cachePath = resolveModelsDiskCachePath({ isLocalAndroid, ctx });
  if (!cachePath) return null;
  const parsed = readDiskCacheJsonSync(cachePath, MODELS_DISK_CACHE_MAX_BYTES);
  if (parsed && parsed.v === 1 && parsed.catalog && typeof parsed.catalog === 'object') {
    const payload = {
      v: 1,
      catalog: parsed.catalog,
      providers: Array.isArray(parsed.providers) ? parsed.providers : [],
      configurable: Array.isArray(parsed.configurable) ? parsed.configurable : [],
      cached: true,
    };
    if (gateway) MODELS_PAYLOAD_MEM_CACHE.set(gateway, payload);
    return payload;
  }
  return null;
}

export function writeCachedModelsPayload({
  gateway = null, ctx = null, payload = null, isLocalAndroid = false, isCurrent = () => true,
} = {}) {
  if (!isCurrent() || !payload || !payload.catalog || typeof payload.catalog !== 'object') return;
  const hasRealModels =
    (Array.isArray(payload.catalog.groups) &&
      payload.catalog.groups.some((g) => Array.isArray(g?.models) && g.models.length > 0)) ||
    (Array.isArray(payload.catalog.models) && payload.catalog.models.length > 0);
  // Skip empty catalogs during cold boot or hot-reload.
  if (!hasRealModels) return;
  if (gateway) {
    MODELS_PAYLOAD_MEM_CACHE.set(gateway, { ...payload, cached: false });
    MODELS_INVALIDATED.delete(gateway);
  }
  const cachePath = resolveModelsDiskCachePath({ isLocalAndroid, ctx });
  if (!cachePath) return;
  const serialized = JSON.stringify({
    v: 1,
    savedAt: Date.now(),
    catalog: payload.catalog,
    providers: Array.isArray(payload.providers) ? payload.providers : [],
    configurable: Array.isArray(payload.configurable) ? payload.configurable : [],
  });
  return writeDiskCacheAtomic(cachePath, serialized, isCurrent);
}

function resolveClientUiDiskCachePath(ctx, isLocalAndroid = false) {
  if (!isLocalAndroid && process.env.GBRIDGE_LOCAL_ANDROID !== '1' && !ctx?.get?.('profileContext')) {
    return null;
  }
  const dshHome = process.env.DSH_HOME || join(homedir(), '.dsh');
  return join(dshHome, '.gbridge-client-ui-cache-v1.json');
}

function hydrateClientUiDiskCacheOnce(ctx, isLocalAndroid = false) {
  const cachePath = resolveClientUiDiskCachePath(ctx, isLocalAndroid);
  if (!cachePath || clientUiDiskCacheLoadedPath === cachePath) return cachePath;
  clientUiDiskCacheLoadedPath = cachePath;
  const parsed = readDiskCacheJsonSync(cachePath, CLIENT_UI_DISK_CACHE_MAX_BYTES);
  if (parsed && parsed.v === 1 && parsed.entries && typeof parsed.entries === 'object') {
    for (const [k, v] of Object.entries(parsed.entries)) {
      if (v && typeof v === 'object' && !CLIENT_UI_INSPECT_CACHE.has(k)) {
        CLIENT_UI_INSPECT_CACHE.set(k, v);
      }
    }
  }
  return cachePath;
}

function schedulePersistClientUiDiskCache(cachePath) {
  if (!cachePath || clientUiDiskPersistTimer) return;
  clientUiDiskPersistTimer = setTimeout(() => {
    clientUiDiskPersistTimer = null;
    try {
      const entries = Object.fromEntries(CLIENT_UI_INSPECT_CACHE.entries());
      writeDiskCacheAtomic(cachePath, JSON.stringify({ v: 1, savedAt: Date.now(), entries }));
    } catch (err) {
      ignoreCleanupError(err);
    }
  }, 500);
  clientUiDiskPersistTimer.unref?.();
}

function collectNodeModulesRoots(ctx) {
  const now = Date.now();
  if (ctx && typeof ctx === 'object') {
    const cached = NODE_MODULES_ROOTS_CACHE.get(ctx);
    if (cached && (now - cached.ts) < 30_000) return cached.roots;
  } else if (fallbackRootsCache && (now - fallbackRootsCache.ts) < 30_000) {
    return fallbackRootsCache.roots;
  }
  const roots = new Set();
  const profileCtx = ctx?.get?.('profileContext');
  const profileDir = profileCtx?.dir || profileCtx?.root || profileCtx?.path;
  if (typeof profileDir === 'string' && profileDir) {
    roots.add(join(profileDir, 'node_modules'));
  }
  const dshHome = process.env.DSH_HOME || join(homedir(), '.dsh');
  const profileName = profileCtx?.name || process.env.DSH_PROFILE;
  if (profileName) {
    roots.add(join(dshHome, 'profiles', profileName, 'node_modules'));
  }
  for (const cand of ['default', 'web', 'desktop', 'android']) {
    roots.add(join(dshHome, 'profiles', cand, 'node_modules'));
  }
  roots.add(join(process.cwd(), 'node_modules'));
  let cur = MODULE_DIR;
  for (let i = 0; i < 6; i++) {
    const nm = join(cur, 'node_modules');
    if (existsSync(nm)) roots.add(nm);
    const parent = dirname(cur);
    if (parent === cur) break;
    cur = parent;
  }
  const out = [...roots].filter((r) => existsSync(r));
  if (ctx && typeof ctx === 'object') {
    NODE_MODULES_ROOTS_CACHE.set(ctx, { ts: now, roots: out });
  } else {
    fallbackRootsCache = { ts: now, roots: out };
  }
  return out;
}

const ASCII_CONTROL_OR_NUL_RE = /[\x00-\x1f\x7f]/;
const MAX_NPM_SEARCH_BYTES = 1024 * 1024; // 1 MiB
const NATIVE_FETCH = globalThis.fetch;

function hasControlChars(value) {
  return typeof value === 'string' && ASCII_CONTROL_OR_NUL_RE.test(value);
}

function expandIpv6Groups(rawIp) {
  let ip = String(rawIp || '').toLowerCase();
  const zoneIdx = ip.indexOf('%');
  if (zoneIdx !== -1) ip = ip.slice(0, zoneIdx);
  const lastColon = ip.lastIndexOf(':');
  if (lastColon !== -1 && ip.slice(lastColon + 1).includes('.')) {
    const v4Parts = ip.slice(lastColon + 1).split('.').map((p) => Number(p));
    if (v4Parts.length !== 4 || v4Parts.some((n) => !Number.isInteger(n) || n < 0 || n > 255)) {
      return null;
    }
    const hi = ((v4Parts[0] << 8) | v4Parts[1]).toString(16);
    const lo = ((v4Parts[2] << 8) | v4Parts[3]).toString(16);
    ip = `${ip.slice(0, lastColon + 1)}${hi}:${lo}`;
  }
  const halves = ip.split('::');
  if (halves.length > 2) return null;
  const left = halves[0] ? halves[0].split(':') : [];
  const right = halves.length === 2 && halves[1] ? halves[1].split(':') : [];
  let parts;
  if (halves.length === 2) {
    const missing = 8 - (left.length + right.length);
    if (missing < 1) return null;
    parts = [...left, ...Array(missing).fill('0'), ...right];
  } else {
    if (left.length !== 8) return null;
    parts = left;
  }
  const groups = parts.map((p) => (/^[0-9a-f]{1,4}$/.test(p) ? parseInt(p, 16) : NaN));
  if (groups.some((n) => !Number.isInteger(n))) return null;
  return groups;
}

function parseIpv4Octets(rawIp) {
  const m = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/.exec(rawIp);
  if (!m) return null;
  const octets = [Number(m[1]), Number(m[2]), Number(m[3]), Number(m[4])];
  if (octets.some((n) => !Number.isInteger(n) || n < 0 || n > 255)) return 'invalid';
  return octets;
}

function isCloudMetadataOrLinkLocalIpv4(a, b, c, d) {
  if (a === 169 && b === 254) return true; // 169.254.0.0/16 (link-local & AWS/GCP/Azure IMDS)
  if (a === 100 && b === 100 && c === 100 && d === 200) return true; // Alibaba Cloud IMDS
  return false;
}

function isBlockedMarketIpv4(a, b, c, d) {
  if (a === 0) return true; // 0.0.0.0/8 (unspecified / "this network")
  if (a === 10) return true; // 10.0.0.0/8 (RFC 1918 private)
  if (a === 100 && b >= 64 && b <= 127) return true; // 100.64.0.0/10 (CGNAT, incl. Alibaba Cloud IMDS 100.100.100.200)
  if (a === 127) return true; // 127.0.0.0/8 (loopback)
  if (a === 169 && b === 254) return true; // 169.254.0.0/16 (link-local / cloud metadata)
  if (a === 172 && b >= 16 && b <= 31) return true; // 172.16.0.0/12 (RFC 1918 private)
  if (a === 192 && b === 0 && c === 0) return true; // 192.0.0.0/24 (IANA IETF Protocol Assignments)
  if (a === 192 && b === 0 && c === 2) return true; // 192.0.2.0/24 (TEST-NET-1, RFC 5737)
  if (a === 192 && b === 168) return true; // 192.168.0.0/16 (RFC 1918 private)
  if (a === 198 && (b === 18 || b === 19)) return true; // 198.18.0.0/15 (Benchmarking, RFC 2544)
  if (a === 198 && b === 51 && c === 100) return true; // 198.51.100.0/24 (TEST-NET-2, RFC 5737)
  if (a === 203 && b === 0 && c === 113) return true; // 203.0.113.0/24 (TEST-NET-3, RFC 5737)
  if (a >= 224) return true; // 224.0.0.0/4 (multicast) & 240.0.0.0/4 (reserved / broadcast)
  return false;
}

function isBlockedHost(hostname, blockLocal = false) {
  let host = String(hostname || '').trim().toLowerCase().replace(/\.+$/, '');
  if (!host) return true;
  if (host === 'metadata.google.internal' || host === 'metadata.goog') return true;
  if (blockLocal && (host === 'localhost' || host.endsWith('.localhost'))) return true;
  if (host.startsWith('[') && host.endsWith(']')) host = host.slice(1, -1);

  const v4 = parseIpv4Octets(host);
  if (v4 === 'invalid') return true;
  if (v4) {
    const [a, b, c, d] = v4;
    return blockLocal ? isBlockedMarketIpv4(a, b, c, d) : isCloudMetadataOrLinkLocalIpv4(a, b, c, d);
  }
  // Malformed dotted-quad with >3 digit octet -> fail closed
  if (/^\d+\.\d+\.\d+\.\d+$/.test(host)) return true;

  if (host.includes(':')) {
    const g = expandIpv6Groups(host);
    if (!g) return true;
    const [g0, g1, g2, g3, g4, g5, g6, g7] = g;

    // Link-local fe80::/10 (always blocked)
    if ((g0 & 0xffc0) === 0xfe80) return true;
    // AWS IPv6 IMDS fd00:ec2::254 (always blocked)
    if (g0 === 0xfd00 && g1 === 0x0ec2 && g2 === 0 && g3 === 0 && g4 === 0 && g5 === 0 && g6 === 0 && g7 === 0x0254) {
      return true;
    }

    const z4 = !g0 && !g1 && !g2 && !g3;
    const isIpv4Mapped = z4 && !g4 && g5 === 0xffff; // ::ffff:0:0/96
    const isIpv4Translated = z4 && g4 === 0xffff && !g5; // ::ffff:0:0:0/96
    const isIpv4Compatible = z4 && !g4 && !g5 && (g6 !== 0 || g7 > 1); // ::/96 (excluding :: and ::1)
    const isNat64WellKnown = g0 === 0x0064 && g1 === 0xff9b && !g2 && !g3 && !g4 && !g5; // 64:ff9b::/96
    const isNat64LocalUse = g0 === 0x0064 && g1 === 0xff9b && g2 === 0x0001; // 64:ff9b:1::/48 (incl. 64:ff9b:1::/96)
    const is6to4 = g0 === 0x2002; // 2002::/16
    const isTeredo = g0 === 0x2001 && g1 === 0x0000; // 2001:0000::/32

    if (blockLocal) {
      if (z4 && !g4 && !g5 && !g6 && (g7 === 0 || g7 === 1)) return true; // :: and ::1
      if ((g0 & 0xfe00) === 0xfc00) return true; // fc00::/7 (ULA / private)
      if ((g0 & 0xffc0) === 0xfec0) return true; // fec0::/10 (deprecated site-local)
      if ((g0 & 0xff00) === 0xff00) return true; // ff00::/8 (multicast)
      if (isNat64WellKnown || isNat64LocalUse || is6to4 || isTeredo) return true;
      if (isIpv4Mapped || isIpv4Translated || isIpv4Compatible) {
        const a = (g6 >> 8) & 0xff;
        const b = g6 & 0xff;
        const c = (g7 >> 8) & 0xff;
        const d = g7 & 0xff;
        if (isBlockedMarketIpv4(a, b, c, d)) return true;
      }
    } else {
      // Discover mode: allow local/LAN IPv6, but strictly block metadata embedded in
      // IPv4-mapped/translated/compatible, NAT64, 6to4, and Teredo addresses.
      if (isIpv4Mapped || isIpv4Translated || isIpv4Compatible || isNat64WellKnown || isNat64LocalUse) {
        const a = (g6 >> 8) & 0xff;
        const b = g6 & 0xff;
        const c = (g7 >> 8) & 0xff;
        const d = g7 & 0xff;
        if (isCloudMetadataOrLinkLocalIpv4(a, b, c, d)) return true;
      }
      if (is6to4) {
        const a = (g1 >> 8) & 0xff;
        const b = g1 & 0xff;
        const c = (g2 >> 8) & 0xff;
        const d = g2 & 0xff;
        if (isCloudMetadataOrLinkLocalIpv4(a, b, c, d)) return true;
      }
      if (isTeredo) {
        // Teredo embeds obfuscated client IPv4 in g6:g7 (XOR 0xffff) and server IPv4 in g2:g3.
        const cHi = g6 ^ 0xffff;
        const cLo = g7 ^ 0xffff;
        if (isCloudMetadataOrLinkLocalIpv4((cHi >> 8) & 0xff, cHi & 0xff, (cLo >> 8) & 0xff, cLo & 0xff)) {
          return true;
        }
        if (isCloudMetadataOrLinkLocalIpv4((g2 >> 8) & 0xff, g2 & 0xff, (g3 >> 8) & 0xff, g3 & 0xff)) {
          return true;
        }
      }
    }
  }
  return false;
}

function isLinkLocalOrMetadataHost(hostname) {
  return isBlockedHost(hostname, false);
}

export function isBlockedMarketOrRegistryHost(hostname) {
  return isBlockedHost(hostname, true);
}

export function normalizeDiscoverUrl(raw) {
  if (typeof raw !== 'string' || !raw.trim()) return null;
  try {
    const u = new URL(raw.trim());
    if (u.protocol !== 'http:' && u.protocol !== 'https:') return null;
    if (u.username || u.password) return null;
    if (isLinkLocalOrMetadataHost(u.hostname)) return null;
    return `${u.origin}${u.pathname.replace(/\/+$/, '')}`;
  } catch {
    return null;
  }
}

export function validateHttpMarketUrl(raw) {
  const fail = (msg) => { throw new GbridgeError(400, 'gbridge/validation_error', msg); };
  if (typeof raw !== 'string' || hasControlChars(raw)) fail('无效的插件市场索引 URL');
  const trimmed = raw.trim();
  if (!trimmed) fail('无效的插件市场索引 URL');
  let parsed;
  try { parsed = new URL(trimmed); } catch { fail(`无效的插件市场索引 URL: ${trimmed}`); }
  if (parsed.protocol !== 'https:' && parsed.protocol !== 'http:') {
    fail(`插件市场索引必须使用 http 或 https: ${trimmed}`);
  }
  if (parsed.username || parsed.password) fail('插件市场索引 URL 不允许包含凭据');
  if (isBlockedMarketOrRegistryHost(parsed.hostname)) fail('插件市场索引 URL 不允许指向本机、回环、内网或元数据地址');
  return trimmed;
}

export async function validateHttpMarketUrlWithDns(raw, { lookup = dnsLookupAsync } = {}) {
  const trimmed = validateHttpMarketUrl(raw);
  if (lookup === null) return trimmed;
  const parsed = new URL(trimmed);
  const rawHost = parsed.hostname.trim().toLowerCase().replace(/\.+$/, '');
  const unbracketed = rawHost.startsWith('[') && rawHost.endsWith(']')
    ? rawHost.slice(1, -1)
    : rawHost;
  // Literal IP addresses are already validated by validateHttpMarketUrl -> isBlockedMarketOrRegistryHost.
  if (isIP(unbracketed) !== 0) {
    return trimmed;
  }
  const fail = (msg) => { throw new GbridgeError(400, 'gbridge/validation_error', msg); };
  if (typeof lookup !== 'function') {
    fail('插件市场索引 URL DNS 解析校验不可用');
  }
  let records;
  try {
    records = await lookup(unbracketed, { all: true });
  } catch {
    fail(`插件市场索引 URL 域名解析失败: ${unbracketed}`);
  }
  const list = Array.isArray(records) ? records : (records ? [records] : []);
  if (list.length === 0) {
    fail(`插件市场索引 URL 域名未解析到有效地址: ${unbracketed}`);
  }
  for (const record of list) {
    const addr = typeof record === 'string' ? record.trim() : String(record?.address || '').trim();
    if (!addr || isIP(addr) === 0 || isBlockedMarketOrRegistryHost(addr)) {
      fail('插件市场索引 URL 域名解析到受限内网、回环或元数据地址');
    }
  }
  return trimmed;
}

function getHeaderValue(respHeaders, name) {
  if (!respHeaders) return null;
  if (typeof respHeaders.get === 'function') return respHeaders.get(name);
  const lower = name.toLowerCase();
  for (const [k, v] of Object.entries(respHeaders)) {
    if (k.toLowerCase() === lower) {
      return Array.isArray(v) ? v.join(', ') : (v == null ? null : String(v));
    }
  }
  return null;
}

function raceAbortSignal(promise, signal) {
  const p = Promise.resolve(promise);
  p.catch(() => {});
  if (!signal) return p;
  const makeAbortError = () => (
    signal.reason instanceof Error
      ? signal.reason
      : Object.assign(new Error('搜索插件市场超时'), { name: 'AbortError' })
  );
  if (signal.aborted) return Promise.reject(makeAbortError());
  return new Promise((resolve, reject) => {
    const onAbort = () => reject(makeAbortError());
    signal.addEventListener('abort', onAbort, { once: true });
    p.then(
      (val) => { signal.removeEventListener('abort', onAbort); resolve(val); },
      (err) => { signal.removeEventListener('abort', onAbort); reject(err); },
    );
  });
}

async function resolvePinnedMarketNpmAddresses(targetUrl, { dnsLookupImpl = dnsLookupAsync, signal } = {}) {
  let parsed;
  try {
    parsed = new URL(targetUrl);
  } catch {
    throw new Error('插件仓库地址无效');
  }
  if (parsed.protocol !== 'https:' || parsed.username || parsed.password) {
    throw new Error('插件仓库地址被安全策略拦截');
  }
  const rawHost = parsed.hostname.trim().toLowerCase().replace(/\.+$/, '');
  const hostname = rawHost.startsWith('[') && rawHost.endsWith(']') ? rawHost.slice(1, -1) : rawHost;
  if (!hostname || isBlockedMarketOrRegistryHost(hostname)) {
    throw new Error('插件仓库地址被安全策略拦截');
  }
  const literalFamily = isIP(hostname);
  if (literalFamily) {
    return { hostname, addresses: [{ address: hostname, family: literalFamily }] };
  }
  if (typeof dnsLookupImpl !== 'function') {
    throw new Error('插件仓库 DNS 解析校验不可用');
  }
  let records;
  try {
    records = await raceAbortSignal(dnsLookupImpl(hostname, { all: true, verbatim: true }), signal);
  } catch (err) {
    if (signal?.aborted || err?.name === 'AbortError') throw err;
    throw new Error(`插件仓库 DNS 解析失败: ${err?.message || err}`);
  }
  const list = Array.isArray(records) ? records : (records ? [records] : []);
  if (!list.length) {
    throw new Error('插件仓库 DNS 解析未返回有效地址');
  }
  const addresses = [];
  const seen = new Set();
  for (const rec of list) {
    const addr = String((typeof rec === 'string' ? rec : rec?.address) || '').trim();
    const v = isIP(addr);
    if (!addr || !v || isBlockedMarketOrRegistryHost(addr)) {
      throw new Error('插件仓库地址解析到受限内网、回环、保留或元数据地址');
    }
    const family = rec?.family === 6 || v === 6 ? 6 : 4;
    if (!seen.has(addr)) {
      seen.add(addr);
      addresses.push({ address: addr, family });
    }
  }
  return { hostname, addresses };
}

async function pinnedHttpsGet(targetUrl, { headers: reqHeaders, signal, dnsInfo, httpsRequestImpl = httpsRequestDefault }) {
  if (typeof httpsRequestImpl !== 'function') {
    throw new Error('插件仓库 HTTPS 请求实现不可用');
  }
  const u = new URL(targetUrl);
  const host = dnsInfo?.hostname || u.hostname.trim().toLowerCase().replace(/\.+$|^\[|\]$/g, '');
  const addrs = dnsInfo?.addresses || [];
  if (!addrs.length) throw new Error('插件仓库 DNS 解析未返回有效地址');
  const abortErr = () => (
    signal?.reason instanceof Error
      ? signal.reason
      : Object.assign(new Error('搜索插件市场超时'), { name: 'AbortError' })
  );
  const hdrs = {
    ...Object.fromEntries(Object.entries(reqHeaders || {}).filter(([k]) => k.toLowerCase() !== 'host')),
    host: u.host,
  };
  let lastErr = null;
  for (const { address, family } of addrs) {
    if (signal?.aborted) throw abortErr();
    try {
      return await new Promise((resolve, reject) => {
        let done = false;
        let req;
        let res;
        let abortStream = null;
        const off = () => signal?.removeEventListener?.('abort', onAbort);
        const onAbort = () => {
          const e = abortErr();
          abortStream?.(e);
          try { res?.destroy?.(e); req?.destroy?.(e); } catch (ce) { ignoreCleanupError(ce); }
          if (!done) { done = true; reject(e); }
        };
        if (signal?.aborted) return onAbort();
        signal?.addEventListener?.('abort', onAbort, { once: true });
        try {
          req = httpsRequestImpl({
            protocol: 'https:',
            hostname: address,
            port: u.port ? Number(u.port) : 443,
            family,
            path: `${u.pathname}${u.search}`,
            method: 'GET',
            headers: hdrs,
            ...(isIP(host) ? {} : { servername: host }),
            lookup: (_h, o, cb) => (typeof o === 'function' ? o : cb)(null, o?.all ? [{ address, family }] : address, o?.all ? undefined : family),
          });
        } catch (e) { off(); done = true; reject(e); return; }
        req.on('response', (r) => {
          if (done || signal?.aborted) {
            off();
            try { r.destroy?.(); req.destroy?.(); } catch (ce) { ignoreCleanupError(ce); }
            return;
          }
          done = true;
          res = r;
          r.once('close', off);
          r.once('end', off);
          r.once('error', off);
          const status = Number(r.statusCode || 0);
          const rawHeaders = r.headers || {};
          const body = new ReadableStream({
            start(c) {
              let cDone = false;
              const fin = (e) => { if (!cDone) { cDone = true; off(); e ? c.error(e) : c.close(); } };
              abortStream = fin;
              r.on('data', (d) => {
                if (!cDone) {
                  c.enqueue(d instanceof Uint8Array ? d : Buffer.from(d));
                  if (c.desiredSize <= 0) r.pause?.();
                }
              });
              r.on('end', () => fin());
              r.on('error', fin);
              r.on('aborted', () => fin(new Error('aborted')));
              r.on('close', () => fin(r.complete === false ? new Error('aborted') : null));
            },
            pull() { r.resume?.(); },
            cancel() {
              off();
              try { r.destroy?.(); req.destroy?.(); } catch (ce) { ignoreCleanupError(ce); }
            },
          });
          resolve({
            ok: status >= 200 && status < 300,
            status,
            headers: { get: (name) => getHeaderValue(rawHeaders, name) },
            body,
          });
        });
        req.on('error', (e) => { off(); if (!done) { done = true; reject(e); } });
        req.end();
      });
    } catch (e) {
      lastErr = e;
      if (signal?.aborted) throw e;
    }
  }
  throw lastErr || new Error('无法连接插件仓库');
}

async function readJsonResponseWithLimit(resp, maxBytes) {
  if (resp.body && typeof resp.body.getReader === 'function') {
    const reader = resp.body.getReader();
    const chunks = [];
    let total = 0;
    try {
      while (true) {
        const { done, value } = await reader.read();
        if (done) break;
        if (!value) continue;
        const buf = Buffer.isBuffer(value)
          ? value
          : Buffer.from(value.buffer, value.byteOffset, value.byteLength);
        total += buf.byteLength;
        if (total > maxBytes) {
          await reader.cancel().catch(() => {});
          throw new Error(`插件市场响应体超过 ${maxBytes} 字节上限`);
        }
        chunks.push(buf);
      }
    } finally {
      reader.releaseLock?.();
    }
    return JSON.parse(Buffer.concat(chunks, total).toString('utf8'));
  }
  const text = await resp.text();
  if (Buffer.byteLength(text, 'utf8') > maxBytes) {
    throw new Error(`插件市场响应体超过 ${maxBytes} 字节上限`);
  }
  return JSON.parse(text);
}

const NPM_BUNDLE_NAME_RE = /^(?:@[a-z0-9][a-z0-9._-]*\/)?[a-z0-9][a-z0-9._-]*$/;

export function isValidNpmBundleName(name) {
  return (
    typeof name === 'string' &&
    name.length > 0 &&
    name.length <= 214 &&
    !hasControlChars(name) &&
    !name.includes('..') &&
    NPM_BUNDLE_NAME_RE.test(name)
  );
}

function isWithinRoot(targetPath, rootPath) {
  if (!targetPath || !rootPath) return false;
  return targetPath.startsWith(rootPath.endsWith(sep) ? rootPath : `${rootPath}${sep}`);
}

export function resolveBundleDirectory(bundleName, roots) {
  if (!isValidNpmBundleName(bundleName)) return null;
  if (bundleName === 'dsh-gbridge') {
    const selfDir = resolve(MODULE_DIR, '..', '..');
    if (existsSync(join(selfDir, 'package.json'))) return selfDir;
  }
  const segs = bundleName.split('/');
  for (const root of Array.isArray(roots) ? roots : []) {
    if (typeof root !== 'string' || !root) continue;
    const cand = join(root, ...segs);
    const pkgPath = join(cand, 'package.json');
    if (!existsSync(pkgPath)) continue;
    try {
      const realRoot = realpathSync(root);
      const realCand = realpathSync(cand);
      const realPkg = realpathSync(pkgPath);
      if (isWithinRoot(realCand, realRoot) && isWithinRoot(realPkg, realCand)) return cand;
    } catch { /* ignore */ }
  }
  return null;
}

export async function resolveBundlePackageAsync(bundleName, roots) {
  if (!isValidNpmBundleName(bundleName)) return null;
  if (bundleName === 'dsh-gbridge') {
    const selfDir = resolve(MODULE_DIR, '..', '..');
    try {
      return { bundleDir: selfDir, pkg: JSON.parse(await readFile(join(selfDir, 'package.json'), 'utf8')) };
    } catch (err) {
      if (err?.code !== 'ENOENT' && err?.code !== 'ENOTDIR') ignoreCleanupError(err);
    }
  }
  const segs = bundleName.split('/');
  for (const root of Array.isArray(roots) ? roots : []) {
    if (typeof root !== 'string' || !root) continue;
    const realRoot = await realpath(root).catch(() => null);
    if (!realRoot) continue;
    const dir = join(root, ...segs);
    try {
      const realDir = await realpath(dir);
      if (!isWithinRoot(realDir, realRoot)) continue;
      const realPkg = await realpath(join(dir, 'package.json'));
      if (!isWithinRoot(realPkg, realDir)) continue;
      return { bundleDir: dir, pkg: JSON.parse(await readFile(realPkg, 'utf8')) };
    } catch (err) {
      if (err?.code !== 'ENOENT' && err?.code !== 'ENOTDIR') ignoreCleanupError(err);
    }
  }
  return null;
}

const MAX_BUNDLE_README_BYTES = 2 * 1024 * 1024;
const MAX_DETAIL_FILE_BYTES = 2 * 1024 * 1024;
const MAX_CLIENT_ENTRY_SCAN_BYTES = 256_000;
const PROTOTYPE_POLLUTION_KEYS = new Set(['__proto__', 'constructor', 'prototype']);
const PLUGIN_UPDATE_OPTION_URL_KEYS = new Set([
  'registry',
  'registryUrl',
  'url',
  'tarball',
  'tarballUrl',
  'marketUrl',
  'indexUrl',
  'proxy',
  'httpProxy',
  'httpsProxy',
]);

function sanitizeOptionsValue(value, depth = 0) {
  if (depth > 8) {
    throw new GbridgeError(400, 'gbridge/validation_error', 'options 嵌套层级过深');
  }
  if (Array.isArray(value)) {
    return value.map((item) => sanitizeOptionsValue(item, depth + 1));
  }
  if (isPlainObject(value)) {
    const clean = {};
    for (const key of Object.keys(value)) {
      if (PROTOTYPE_POLLUTION_KEYS.has(key)) continue;
      const val = value[key];
      if (val === undefined) continue;
      clean[key] = sanitizeOptionsValue(val, depth + 1);
    }
    return clean;
  }
  return value;
}

export async function readRegularFileBytesBounded(
  filePath,
  maxBytes,
  { rejectIfExceeds = true, expectedStat = null } = {},
) {
  const openFlags = fsConstants.O_RDONLY | (fsConstants.O_NOFOLLOW || 0) | (fsConstants.O_NONBLOCK || 0);
  let fh = null;
  try {
    try {
      fh = await open(filePath, openFlags);
    } catch (err) {
      if (err?.code === 'EISDIR') {
        throw new GbridgeError(400, 'gbridge/validation_error', 'detail asset must be a regular file');
      }
      if (err?.code === 'ENOENT' || err?.code === 'ENOTDIR' || err?.code === 'ELOOP' || err?.code === 'EMLINK') {
        throw new GbridgeError(404, 'gbridge/not_found', 'detail asset not found');
      }
      throw err;
    }
    const fdStat = await fh.stat();
    if (!fdStat.isFile()) {
      throw new GbridgeError(400, 'gbridge/validation_error', 'detail asset must be a regular file');
    }
    if (expectedStat && (fdStat.dev !== expectedStat.dev || fdStat.ino !== expectedStat.ino)) {
      throw new GbridgeError(404, 'gbridge/not_found', 'detail asset not found');
    }
    if (rejectIfExceeds && fdStat.size > maxBytes) {
      throw new GbridgeError(413, 'gbridge/file_too_large', 'detail asset exceeds 2 MiB limit');
    }
    const readCap = rejectIfExceeds ? maxBytes + 1 : maxBytes;
    if (readCap <= 0) return Buffer.alloc(0);
    const chunkSize = Math.min(65_536, readCap);
    const buf = Buffer.allocUnsafe(chunkSize);
    const chunks = [];
    let total = 0;
    while (total < readCap) {
      const toRead = Math.min(buf.length, readCap - total);
      const { bytesRead } = await fh.read(buf, 0, toRead, null);
      if (bytesRead === 0) break;
      total += bytesRead;
      if (rejectIfExceeds && total > maxBytes) {
        throw new GbridgeError(413, 'gbridge/file_too_large', 'detail asset exceeds 2 MiB limit');
      }
      chunks.push(Buffer.from(buf.subarray(0, bytesRead)));
    }
    return chunks.length === 0
      ? Buffer.alloc(0)
      : (chunks.length === 1 ? chunks[0] : Buffer.concat(chunks, total));
  } finally {
    if (fh) {
      await fh.close().catch(ignoreCleanupError);
    }
  }
}

async function readRegularFileUtf8Bounded(
  filePath,
  maxBytes,
  { rejectIfExceeds = true, expectedStat = null } = {},
) {
  try {
    const data = await readRegularFileBytesBounded(filePath, maxBytes, {
      rejectIfExceeds,
      expectedStat,
    });
    return data.toString('utf8');
  } catch (err) {
    if (err instanceof GbridgeError) return null;
    throw err;
  }
}

export async function scanClientEntrySlots(bundleDir, pkg) {
  const clientSlots = new Set();
  const clientPanelIds = new Set();
  const clientSettingsSectionIds = new Set();

  const rawExport = pkg?.exports?.['./client'];
  let relClient = null;
  if (typeof rawExport === 'string') {
    relClient = rawExport;
  } else if (rawExport && typeof rawExport === 'object') {
    relClient = rawExport.browser || rawExport.import || rawExport.default || null;
  }
  if (!relClient || typeof relClient !== 'string' || hasControlChars(relClient)) {
    return { clientSlots: [], clientPanelIds: [], clientSettingsSectionIds: [] };
  }
  const realBundleDir = await realpath(bundleDir).catch(() => null);
  if (!realBundleDir) {
    return { clientSlots: [], clientPanelIds: [], clientSettingsSectionIds: [] };
  }
  const absClient = resolve(realBundleDir, relClient);
  const realClient = await realpath(absClient).catch(() => null);
  if (!realClient || !isWithinRoot(realClient, realBundleDir)) {
    return { clientSlots: [], clientPanelIds: [], clientSettingsSectionIds: [] };
  }
  try {
    const text = await readRegularFileUtf8Bounded(realClient, MAX_CLIENT_ENTRY_SCAN_BYTES, {
      rejectIfExceeds: false,
    });
    if (typeof text !== 'string' || !text) {
      return { clientSlots: [], clientPanelIds: [], clientSettingsSectionIds: [] };
    }
    const slotRe = /name\s*:\s*['"]([a-z0-9._-]+)['"]/g;
    let m;
    while ((m = slotRe.exec(text)) !== null) {
      const slot = m[1];
      if (
        slot === 'main' ||
        slot.startsWith('sidebar.') ||
        slot.startsWith('plugins.') ||
        slot.startsWith('settings.') ||
        slot.startsWith('chat.') ||
        slot.startsWith('header.') ||
        slot.startsWith('topbar.')
      ) {
        clientSlots.add(slot);
      }
    }
    const collectRef = (re, target) => {
      while ((m = re.exec(text)) !== null) {
        if (m[1]) target.add(m[1]);
        else if (m[2]) {
          const cm = new RegExp(`(?:var|const|let)\\s+${m[2]}\\s*=\\s*['"]([^'"]+)['"]`).exec(text);
          if (cm?.[1]) target.add(cm[1]);
        }
      }
    };
    collectRef(/name\s*:\s*['"]sidebar\.panellist['"][^}]{0,260}\bid\s*:\s*(?:['"]([a-zA-Z0-9._:-]+)['"]|([A-Z0-9_]+))/g, clientPanelIds);
    collectRef(/name\s*:\s*['"]main['"][^}]{0,160}\bkey\s*:\s*(?:['"]([a-zA-Z0-9._:-]+)['"]|([A-Z0-9_]+))/g, clientPanelIds);
    collectRef(/name\s*:\s*['"]settings\.section['"][^}]{0,260}\bid\s*:\s*(?:['"]([a-zA-Z0-9._:-]+)['"]|([A-Z0-9_]+))/g, clientSettingsSectionIds);
  } catch (err) {
    ignoreCleanupError(err);
  }
  return {
    clientSlots: [...clientSlots],
    clientPanelIds: [...clientPanelIds],
    clientSettingsSectionIds: [...clientSettingsSectionIds],
  };
}

async function inspectBundleClientUi(bundle, roots, liveGraphByPkg, sduiSurfaces, diskCachePath = null) {
  const pkgName = String(bundle?.name || '');
  const version = String(bundle?.version || '');
  const liveEntries = liveGraphByPkg.get(pkgName) || [];
  const sduiViewIds = sduiSurfaces
    .filter((s) => String(s?.pluginName || s?.bundleName || s?.owner || '') === pkgName)
    .map((s) => String(s.viewId || s.id || ''))
    .filter(Boolean);

  const cacheKey = `${pkgName}@${version}`;
  let diskInfo = CLIENT_UI_INSPECT_CACHE.get(cacheKey);
  if (!diskInfo) {
    diskInfo = {
      hasClientUi: false,
      clientPlatform: null,
      clientSlots: [],
      clientPanelIds: [],
      clientSettingsSectionIds: [],
    };
    const resolved = await resolveBundlePackageAsync(pkgName, roots);
    if (resolved) {
      const { bundleDir, pkg } = resolved;
      try {
        const clientMeta = pkg?.dsh?.client;
        const hasClientExport = Boolean(pkg?.exports?.['./client']);
        if (clientMeta || hasClientExport) {
          const scanned = await scanClientEntrySlots(bundleDir, pkg);
          diskInfo = {
            hasClientUi: true,
            clientPlatform: typeof clientMeta?.platform === 'string' ? clientMeta.platform : 'web',
            ...scanned,
          };
        }
      } catch (err) {
        ignoreCleanupError(err);
      }
    }
    if (CLIENT_UI_INSPECT_CACHE.size > 400) CLIENT_UI_INSPECT_CACHE.clear();
    CLIENT_UI_INSPECT_CACHE.set(cacheKey, diskInfo);
    if (diskCachePath) schedulePersistClientUiDiskCache(diskCachePath);
  }

  const hasClientUi = Boolean(diskInfo.hasClientUi || liveEntries.length > 0);
  return {
    ...bundle,
    hasClientUi,
    clientPlatform: diskInfo.clientPlatform || (liveEntries.length > 0 ? 'web' : null),
    clientSlots: diskInfo.clientSlots,
    clientPanelIds: diskInfo.clientPanelIds,
    clientSettingsSectionIds: diskInfo.clientSettingsSectionIds,
    clientModuleIds: liveEntries.map((e) => String(e?.id || e?.specifier || '')).filter(Boolean),
    sduiViewIds,
  };
}

async function enrichBundlesWithClientUi(bundles, ctx, sdui, isLocalAndroid = false) {
  if (!Array.isArray(bundles)) return [];
  const diskCachePath = hydrateClientUiDiskCacheOnce(ctx, isLocalAndroid);
  const roots = collectNodeModulesRoots(ctx);
  const liveGraphByPkg = new Map();
  try {
    const graph = ctx?.get?.('clientModules')?.graph?.();
    const entries = Array.isArray(graph?.entries) ? graph.entries : [];
    for (const entry of entries) {
      const pkg = String(entry?.packageName || entry?.bundleName || entry?.id || '');
      if (!pkg) continue;
      if (!liveGraphByPkg.has(pkg)) liveGraphByPkg.set(pkg, []);
      liveGraphByPkg.get(pkg).push(entry);
    }
  } catch (err) {
    logSuppressed(ctx?.logger, 'system', err, { level: 'debug', detail: 'clientModules.graph() inspection skipped' });
  }
  const sduiSurfaces = typeof sdui?.listSurfaces === 'function' ? sdui.listSurfaces() : [];
  return Promise.all(bundles.map((b) => inspectBundleClientUi(b, roots, liveGraphByPkg, sduiSurfaces, diskCachePath)));
}

function guessMimeForDetailFile(filePath) {
  const ext = extname(filePath).toLowerCase();
  const map = {
    '.png': 'image/png',
    '.jpg': 'image/jpeg',
    '.jpeg': 'image/jpeg',
    '.gif': 'image/gif',
    '.webp': 'image/webp',
    '.avif': 'image/avif',
    '.ico': 'image/x-icon',
    '.md': 'text/markdown; charset=utf-8',
    '.txt': 'text/plain; charset=utf-8',
    '.json': 'application/json; charset=utf-8',
  };
  return map[ext] || 'application/octet-stream';
}

const DEFAULT_CREDENTIAL_REFS = [
  'DEEPSEEK_API_KEY',
  'OPENAI_API_KEY',
  'ANTHROPIC_API_KEY',
  'GEMINI_API_KEY',
  'OPENROUTER_API_KEY',
  'GOOGLE_API_KEY',
  'TAVILY_API_KEY',
  'EXA_API_KEY',
];

function pickLocalizedText(val, fallback = '') {
  if (typeof val === 'string') return val;
  if (val && typeof val === 'object') {
    return String(val.zh ?? val['zh-CN'] ?? val.en ?? Object.values(val)[0] ?? fallback);
  }
  return fallback;
}

const BUILTIN_SECTION_NAMESPACES = {
  general: ['ui-chat', 'ui-conversation', 'ui-theme', 'locale', 'session-log-deepseek', 'permission', 'agent-preset-registry', 'ui-settings-account'],
  models: ['agent-default-model', 'llm-deepseek', 'llm-deepseek-account', 'llm-pi-ai'],
  'web-search': ['web', 'web-deepseek-api', 'web-search-deepseek'],
  'agent-runtime': ['subagent', 'subagent-model-selection-settings', 'agent-loop', 'bash-sandbox'],
  mcp: ['mcp-manager'],
  hidden: ['ui-settings', 'ui-settings-general'],
};

const KNOWN_NS_SET = new Set(Object.values(BUILTIN_SECTION_NAMESPACES).flat());

async function readFirstStreamFrame(gateway, endpoint, args, peer, timeoutMs = 1500) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    const iterable = await gateway.openStream(endpoint, args, { signal: controller.signal, peer });
    for await (const frame of iterable) {
      controller.abort();
      return frame;
    }
    return null;
  } finally {
    clearTimeout(timer);
  }
}

export function buildAccountClientMeta(input) {
  return {
    version: String(input?.version || '0.1.0'),
    locale: String(input?.locale || 'zh-CN'),
    timezoneOffsetSeconds: Number.isFinite(Number(input?.timezoneOffsetSeconds))
      ? Number(input.timezoneOffsetSeconds)
      : -new Date().getTimezoneOffset() * 60,
  };
}

export async function fetchModelsPayload({ gateway, peer, ctx = null, isLocalAndroid = false } = {}) {
  const endpoint = modelCatalogEndpoint(gateway);
  if (!endpoint) {
    throw new GbridgeError(501, 'gbridge/endpoint_unsupported', 'host DSH does not expose a model catalog');
  }
  let byPeer = MODELS_INFLIGHT_MAP.get(gateway);
  if (!byPeer) MODELS_INFLIGHT_MAP.set(gateway, byPeer = new Map());
  const isCurrent = () => MODELS_INFLIGHT_MAP.get(gateway) === byPeer;
  // Isolate in-flight RPCs per peer.
  let byEndpoint = byPeer.get(peer);
  if (!byEndpoint) byPeer.set(peer, byEndpoint = new Map());
  if (byEndpoint.has(endpoint)) return byEndpoint.get(endpoint);
  const run = (async () => {
    const [catalog, providers, configurable] = await Promise.allSettled([
      gateway.call(endpoint, {}, { peer }),
      gateway.has('llm/listProviders') ? gateway.call('llm/listProviders', {}, { peer }) : [],
      gateway.has('llm/listConfigurableProviders') ? gateway.call('llm/listConfigurableProviders', {}, { peer }) : [],
    ]);
    if (catalog.status === 'rejected') throw catalog.reason;
    if (!isCurrent()) {
      // Reject stale refresh invalidated while in flight.
      throw new GbridgeError(409, 'gbridge/model_catalog_changed', 'DSH model catalog changed during refresh');
    }
    const payload = {
      v: 1,
      catalog: catalog.value,
      providers: providers.status === 'fulfilled' ? providers.value : [],
      configurable: configurable.status === 'fulfilled' ? configurable.value : [],
    };
    writeCachedModelsPayload({ gateway, ctx, payload, isLocalAndroid, isCurrent });
    return payload;
  })();
  byEndpoint.set(endpoint, run);
  // Avoid unhandled rejection from detached finally().
  const cleanup = () => {
    if (byEndpoint.get(endpoint) === run) byEndpoint.delete(endpoint);
    if (!byEndpoint.size) byPeer.delete(peer);
  };
  run.then(cleanup, cleanup);
  return run;
}

export async function fetchAccountPayload({ gateway, peer, fast = false } = {}) {
  if (fast) {
    const stateRes = gateway.has('account/getState')
      ? await gateway.call('account/getState', {}, { peer }).catch(() => null)
      : null;
    return {
      v: 1,
      fast: true,
      state: stateRes,
      profile: null,
      balance: null,
    };
  }
  const clientMeta = buildAccountClientMeta();
  const [state, profile, balance] = await Promise.allSettled([
    gateway.has('account/getState') ? gateway.call('account/getState', {}, { peer }) : null,
    gateway.has('account/getProfile') ? gateway.call('account/getProfile', { client: clientMeta }, { peer }) : null,
    gateway.has('account/getBalance') ? gateway.call('account/getBalance', { client: clientMeta }, { peer }) : null,
  ]);
  return {
    v: 1,
    state: state.status === 'fulfilled' ? state.value : null,
    profile: profile.status === 'fulfilled' ? profile.value : null,
    balance: balance.status === 'fulfilled' ? balance.value : null,
  };
}

export function registerSystemDomain(router, {
  ctx,
  gateway,
  hub = null,
  sdui = null,
  isLocalAndroid = false,
  ephemeralSessions = null,
  pluginAutoUpdater = null,
  dnsLookup = undefined,
  dnsLookupImpl = undefined,
  httpsRequestImpl = undefined,
}) {
  const resolvedDnsOption = dnsLookup !== undefined ? dnsLookup : dnsLookupImpl;
  const effectiveDnsLookup = typeof resolvedDnsOption === 'function'
    ? resolvedDnsOption
    : (resolvedDnsOption === null
      ? null
      : (gateway instanceof GatewayAdapter ? dnsLookupAsync : null));
  const npmDnsLookup = dnsLookupImpl !== undefined
    ? dnsLookupImpl
    : (dnsLookup !== undefined ? dnsLookup : dnsLookupAsync);
  const npmHttpsRequest = httpsRequestImpl !== undefined ? httpsRequestImpl : httpsRequestDefault;
  const hasExplicitNpmTransport = dnsLookupImpl !== undefined || httpsRequestImpl !== undefined || dnsLookup !== undefined;
  const validateMarketUrl = (raw) => validateHttpMarketUrlWithDns(raw, { lookup: effectiveDnsLookup });
  const validateNestedPluginUrls = async (value, pathLabel = '') => {
    if (Array.isArray(value)) {
      for (let i = 0; i < value.length; i++) {
        await validateNestedPluginUrls(value[i], `${pathLabel}[${i}]`);
      }
      return value;
    }
    if (!isPlainObject(value)) return value;
    for (const key of Object.keys(value)) {
      const fieldPath = pathLabel ? `${pathLabel}.${key}` : key;
      const val = value[key];
      if (PLUGIN_UPDATE_OPTION_URL_KEYS.has(key)) {
        if (val === null || val === undefined || val === '') {
          delete value[key];
          continue;
        }
        if (typeof val !== 'string' || hasControlChars(val) || val.trim() === '') {
          throw new GbridgeError(400, 'gbridge/validation_error', `无效的 ${fieldPath} URL`);
        }
        value[key] = await validateMarketUrl(val);
      } else if (key === 'registries') {
        if (val === null || val === undefined) {
          delete value[key];
          continue;
        }
        if (!Array.isArray(val)) {
          throw new GbridgeError(400, 'gbridge/validation_error', `无效的 ${fieldPath} 参数`);
        }
        const validatedList = [];
        for (const item of val) {
          if (typeof item !== 'string' || hasControlChars(item) || item.trim() === '') {
            throw new GbridgeError(400, 'gbridge/validation_error', `无效的 ${fieldPath} URL`);
          }
          validatedList.push(await validateMarketUrl(item));
        }
        value[key] = validatedList;
      } else if (isPlainObject(val) || Array.isArray(val)) {
        await validateNestedPluginUrls(val, fieldPath);
      }
    }
    return value;
  };
  const isLocalPathSpec = (s) => (
    s === '.' ||
    s === '..' ||
    s === '~' ||
    s.startsWith('/') ||
    s.startsWith('./') ||
    s.startsWith('../') ||
    s.startsWith('~/') ||
    s.startsWith('~\\') ||
    s.includes('\\') ||
    /^[a-zA-Z]:/.test(s) ||
    /^file:/i.test(s)
  );
  const isSchemeOrProtocolRelative = (s) => (
    /^[a-z][a-z0-9+.-]*:/i.test(s) || s.startsWith('//')
  );
  const validatePluginSpec = async (rawSpec) => {
    if (typeof rawSpec !== 'string' || hasControlChars(rawSpec)) {
      throw new GbridgeError(400, 'gbridge/validation_error', '无效的插件 spec');
    }
    const trimmedSpec = rawSpec.trim();
    if (!trimmedSpec || trimmedSpec.startsWith('-')) {
      throw new GbridgeError(400, 'gbridge/validation_error', '无效的插件 spec');
    }
    if (isLocalPathSpec(trimmedSpec)) {
      throw new GbridgeError(400, 'gbridge/validation_error', '插件 spec 不允许使用本地文件路径');
    }
    if (isSchemeOrProtocolRelative(trimmedSpec)) {
      return validateMarketUrl(trimmedSpec);
    }
    const atIdx = trimmedSpec.startsWith('@')
      ? trimmedSpec.indexOf('@', 1)
      : trimmedSpec.indexOf('@');
    if (atIdx !== -1) {
      const namePart = trimmedSpec.slice(0, atIdx);
      const rawTargetPart = trimmedSpec.slice(atIdx + 1);
      const targetPart = rawTargetPart.trim();
      if (!isValidNpmBundleName(namePart) || !targetPart || rawTargetPart !== targetPart) {
        throw new GbridgeError(400, 'gbridge/validation_error', '无效的插件 spec');
      }
      if (isLocalPathSpec(targetPart)) {
        throw new GbridgeError(400, 'gbridge/validation_error', '插件 spec 不允许使用本地文件路径');
      }
      if (isSchemeOrProtocolRelative(targetPart) || targetPart.includes('://')) {
        const validatedTarget = await validateMarketUrl(targetPart);
        return `${namePart}@${validatedTarget}`;
      }
      if (
        targetPart.length > 128 ||
        /\s/.test(targetPart) ||
        targetPart.startsWith('-') ||
        targetPart.includes('..') ||
        targetPart.includes('/') ||
        targetPart.includes('\\') ||
        targetPart.includes(':') ||
        targetPart.includes('@')
      ) {
        throw new GbridgeError(400, 'gbridge/validation_error', '无效的插件 spec');
      }
      return `${namePart}@${targetPart}`;
    }
    if (!isValidNpmBundleName(trimmedSpec)) {
      throw new GbridgeError(400, 'gbridge/validation_error', '无效的插件 spec');
    }
    return trimmedSpec;
  };
  const validatePluginTargetBody = async (body) => {
    if (!isPlainObject(body)) {
      throw new GbridgeError(400, 'gbridge/validation_error', '无效的请求体，必须是对象');
    }
    const out = sanitizeOptionsValue(body);
    if ('options' in out && !isPlainObject(out.options)) {
      throw new GbridgeError(400, 'gbridge/validation_error', '无效的 options 参数，必须是对象');
    }
    await validateNestedPluginUrls(out);
    if ('spec' in out && out.spec !== null) {
      out.spec = await validatePluginSpec(out.spec);
    }
    return out;
  };
  // Use gateway coalescing cache when available; fallback to local Map in tests.
  const localShortCache = new Map(); // key -> { ts, value, promise }
  const callCoalesced = (key, fn, ttlMs = 10_000) => {
    if (typeof gateway?.callCoalesced === 'function') {
      return gateway.callCoalesced(key, fn, ttlMs);
    }
    const now = Date.now();
    const cur = localShortCache.get(key);
    if (cur) {
      if (cur.promise) return cur.promise;
      if (now - cur.ts < ttlMs) return Promise.resolve(cur.value);
    }
    const p = Promise.resolve()
      .then(fn)
      .then((val) => {
        localShortCache.set(key, { ts: Date.now(), value: val, promise: null });
        return val;
      })
      .catch((err) => {
        localShortCache.delete(key);
        throw err;
      });
    localShortCache.set(key, { ts: now, value: undefined, promise: p });
    return p;
  };
  gateway?.onInvalidateCache?.((keys) => {
    if (invalidatesModelCatalog(keys)) invalidateModelsPayload(gateway);
  });

  const invalidateShortCache = (...keys) => {
    if (invalidatesModelCatalog(keys)) invalidateModelsPayload(gateway);
    if (typeof gateway?.invalidateCache === 'function') {
      gateway.invalidateCache(...keys);
    }
    if (keys.length === 0) localShortCache.clear();
    else {
      for (const k of keys) localShortCache.delete(k);
    }
  };

  // ---------------- Accounts, Models & Providers ----------------
  router.get('/models', async (_req, res, { searchParams, peer }) => {
    const payload = await fetchModelsPayload({
      gateway,
      peer,
      ctx,
      sessionId: searchParams.get('sessionId') || null,
      isLocalAndroid,
    });
    sendJson(res, 200, payload);
  }, { domain: 'settings' });

  router.put('/sessions/:id/model', async (req, res, { params, peer }) => {
    if (ephemeralSessions?.isEphemeralSession(params.id)) {
      throw new GbridgeError(409, 'gbridge/ephemeral_model_selection_unsupported',
        'DSH 模型切换会写入主机默认配置，临时会话未切换');
    }
    const body = await readJsonBody(req);
    const selectArgs = {
      sessionId: params.id,
      provider: String(body.provider ?? ''),
      model: String(body.model ?? ''),
      ...(typeof body.reasoningEffort === 'string' && body.reasoningEffort.trim()
        ? { reasoningEffort: body.reasoningEffort.trim() }
        : {}),
    };
    const result = await gateway.call('session/selectModel', selectArgs, { peer });
    sendJson(res, 200, { v: 1, result });
  }, { domain: 'settings' });

  router.get('/providers', async (_req, res, { peer }) => {
    const [providers, configurable] = await Promise.allSettled([
      gateway.has('llm/listProviders') ? gateway.call('llm/listProviders', {}, { peer }) : [],
      gateway.has('llm/listConfigurableProviders') ? gateway.call('llm/listConfigurableProviders', {}, { peer }) : [],
    ]);
    sendJson(res, 200, {
      v: 1,
      providers: providers.status === 'fulfilled' ? providers.value : [],
      configurable: configurable.status === 'fulfilled' ? configurable.value : [],
    });
  }, { domain: 'settings' });

  const VALID_CRED_REF_RE = /^[A-Za-z_][A-Za-z0-9_]*$/;
  const LOOPBACK_ORIGIN_RE = /^http:\/\/(?:localhost|127\.0\.0\.1|\[::1\]):([0-9]+)\/?$/i;

  router.post('/providers/discover', async (req, res, { peer }) => {
    const body = await readJsonBody(req);
    const settingsNs = typeof (body.settingsNs ?? body.ns) === 'string' && String(body.settingsNs ?? body.ns).trim()
      ? String(body.settingsNs ?? body.ns).trim()
      : 'llm-pi-ai';
    const rawSource = isPlainObject(body.request) ? body.request : body;
    // Whitelist provider, baseURL, api, apiKey only.
    let requestObj = {};
    for (const k of ['provider', 'api', 'apiKey']) {
      if (typeof rawSource[k] === 'string' && rawSource[k] !== '') {
        requestObj[k] = rawSource[k];
      }
    }
    const rawTargetUrl = rawSource.baseURL ?? rawSource.baseUrl ?? rawSource.apiBase;
    const hasTargetUrl = rawTargetUrl !== undefined && rawTargetUrl !== null && String(rawTargetUrl).trim() !== '';
    const requestedNormUrl = hasTargetUrl ? normalizeDiscoverUrl(String(rawTargetUrl)) : null;
    if (hasTargetUrl && !requestedNormUrl) {
      throw new GbridgeError(400, 'gbridge/invalid_base_url', 'baseURL must be a valid http(s) URL');
    }
    if (requestedNormUrl) {
      requestObj.baseURL = requestedNormUrl;
    }
    // Resolve stored apiKeyEnv only when baseURL/provider matches builtin or saved config.
    const BUILTIN_CRED_DEFAULT_URLS = {
      DEEPSEEK_API_KEY: ['https://api.deepseek.com', 'https://api.deepseek.com/v1'],
      OPENAI_API_KEY: ['https://api.openai.com', 'https://api.openai.com/v1'],
      ANTHROPIC_API_KEY: ['https://api.anthropic.com', 'https://api.anthropic.com/v1'],
      GEMINI_API_KEY: [
        'https://generativelanguage.googleapis.com',
        'https://generativelanguage.googleapis.com/v1beta',
        'https://generativelanguage.googleapis.com/v1beta/openai',
      ],
      OPENROUTER_API_KEY: ['https://openrouter.ai/api/v1'],
    };
    const BUILTIN_CRED_PROVIDERS = {
      DEEPSEEK_API_KEY: ['deepseek', 'deepseek-official'],
      OPENAI_API_KEY: ['openai'],
      ANTHROPIC_API_KEY: ['anthropic'],
      GEMINI_API_KEY: ['gemini', 'google'],
      OPENROUTER_API_KEY: ['openrouter'],
    };
    const envRef = typeof body.apiKeyEnv === 'string' ? body.apiKeyEnv.trim() : '';
    const requestedProvider = typeof requestObj.provider === 'string' ? requestObj.provider.trim().toLowerCase() : '';
    if (!requestObj.apiKey && envRef && VALID_CRED_REF_RE.test(envRef)) {
      let authorized = false;
      const defaultAllowed = (BUILTIN_CRED_DEFAULT_URLS[envRef] ?? [])
        .map((u) => normalizeDiscoverUrl(u))
        .filter(Boolean);
      const builtinProviders = BUILTIN_CRED_PROVIDERS[envRef] ?? [];
      if (requestedNormUrl) {
        if (defaultAllowed.includes(requestedNormUrl)) {
          authorized = true;
        }
      } else if (requestedProvider && builtinProviders.includes(requestedProvider)) {
        authorized = true;
      }

      const matchesSavedProvider = (entry, entryKey) => {
        if (!requestedProvider) return false;
        const candidates = [entryKey, entry?.id, entry?.provider, entry?.name]
          .filter((v) => typeof v === 'string' && v.trim())
          .map((v) => v.trim().toLowerCase());
        return candidates.includes(requestedProvider);
      };

      const matchesNamespaceConfig = (nsName, val) => {
        if (!val || typeof val !== 'object') return false;
        const rootEnv = typeof val.apiKeyEnv === 'string' ? val.apiKeyEnv.trim() : '';
        if (rootEnv && rootEnv === envRef) {
          if (requestedNormUrl) {
            const rootSavedNorm = normalizeDiscoverUrl(val.baseURL ?? val.apiBase);
            if (rootSavedNorm && rootSavedNorm === requestedNormUrl) return true;
          } else {
            const nsLower = typeof nsName === 'string' ? nsName.trim().toLowerCase() : '';
            const valProvider = typeof val.provider === 'string' ? val.provider.trim().toLowerCase() : '';
            if (
              nsName === settingsNs &&
              (!requestedProvider ||
                requestedProvider === nsLower ||
                nsLower === `llm-${requestedProvider}` ||
                (valProvider && valProvider === requestedProvider))
            ) {
              return true;
            }
          }
        }
        const customEntries = Array.isArray(val.customProviders)
          ? val.customProviders.map((entry) => [null, entry])
          : (val.customProviders && typeof val.customProviders === 'object'
            ? Object.entries(val.customProviders)
            : []);
        const providerEntries = val.providers && typeof val.providers === 'object'
          ? Object.entries(val.providers)
          : [];
        for (const [entryKey, entry] of [...customEntries, ...providerEntries]) {
          if (!entry || typeof entry !== 'object') continue;
          const entryEnv = typeof entry.apiKeyEnv === 'string' ? entry.apiKeyEnv.trim() : '';
          if (entryEnv !== envRef) continue;
          if (requestedNormUrl) {
            const savedNorm = normalizeDiscoverUrl(entry.baseURL ?? entry.baseUrl ?? entry.apiBase);
            if (savedNorm && savedNorm === requestedNormUrl) return true;
          } else if (matchesSavedProvider(entry, entryKey)) {
            return true;
          }
        }
        return false;
      };

      if (!authorized && gateway.has('settings/describe')) {
        try {
          const desc = await gateway.call('settings/describe', {}, { peer });
          for (const ns of desc?.namespaces ?? []) {
            const nsName = ns?.ns ?? ns?.name ?? ns?.id ?? '';
            if (matchesNamespaceConfig(nsName, ns?.value)) {
              authorized = true;
              break;
            }
          }
        } catch (err) {
          logSuppressed(ctx?.logger, 'system', err, { detail: `settings/describe failed while verifying apiKeyEnv=${envRef}` });
        }
      } else if (!authorized && gateway.has('settings/read')) {
        const candidateNamespaces = [...new Set([settingsNs, 'llm-pi-ai'].filter(Boolean))];
        for (const nsName of candidateNamespaces) {
          try {
            const readRes = await gateway.call('settings/read', { ns: nsName }, { peer });
            const val = readRes?.value ?? readRes;
            if (matchesNamespaceConfig(nsName, val)) {
              authorized = true;
              break;
            }
          } catch (err) {
            logSuppressed(ctx?.logger, 'system', err, { detail: `settings/read(${nsName}) failed while verifying apiKeyEnv=${envRef}` });
          }
        }
      }
      if (!authorized) {
        throw new GbridgeError(
          403,
          'gbridge/credential_base_url_mismatch',
          requestedNormUrl
            ? 'stored apiKeyEnv may only be resolved against its saved provider baseURL'
            : 'stored apiKeyEnv requires a matching builtin provider or saved provider configuration',
        );
      }
      if (authorized) {
        try {
          const credsSvc = ctx.get?.('credentials');
          let resolved =
            (typeof credsSvc?.resolve === 'function' ? await credsSvc.resolve(envRef) : null) ??
            (typeof credsSvc?.get === 'function' ? await credsSvc.get(envRef) : null) ??
            (typeof credsSvc?.getValue === 'function' ? await credsSvc.getValue(envRef) : null);
          if (resolved == null && gateway.has('credentials/read')) {
            resolved = await gateway.call('credentials/read', { key: envRef, name: envRef }, { peer });
          }
          const secret = typeof resolved === 'string' ? resolved : (resolved?.value ?? resolved?.secret);
          if (typeof secret === 'string' && secret.trim()) {
            requestObj = { ...requestObj, apiKey: secret.trim() };
          }
        } catch (err) {
          logSuppressed(ctx?.logger, 'system', err, { detail: `credential lookup failed for ${envRef}` });
        }
      }
    }
    const rawResult = await gateway.call('llm/discoverModels', {
      settingsNs,
      request: requestObj,
    }, { peer });
    let models = rawResult;
    if (Array.isArray(rawResult) && body.autoComplete !== false && body.skipAutoComplete !== true) {
      try {
        const { enrichDiscoveredModels } = await loadModelsDev();
        models = await enrichDiscoveredModels(rawResult, {
          providerHint: typeof requestObj?.provider === 'string' ? requestObj.provider : '',
          baseURL: requestedNormUrl || '',
          logger: ctx?.logger,
        });
      } catch (err) {
        logSuppressed(ctx?.logger, 'models-dev', err, { level: 'debug', detail: 'discoverModels enrichment skipped' });
      }
    }
    sendJson(res, 200, { v: 1, models });
  }, { domain: 'settings' });

  router.get('/models/autocomplete', async (_req, res, { searchParams, peer }) => {
    const { handleModelsDevQuery } = await loadModelsDev();
    const payload = await handleModelsDevQuery(searchParams, {
      gateway,
      peer,
      logger: ctx?.logger,
    });
    sendJson(res, 200, payload);
  }, { domain: 'settings' });

  router.post('/models/autocomplete', async (req, res, { peer }) => {
    const body = await readJsonBody(req);
    const { handleModelsDevMutation } = await loadModelsDev();
    const payload = await handleModelsDevMutation(body, {
      gateway,
      peer,
      invalidateCache: (...keys) => invalidateShortCache(...keys),
      logger: ctx?.logger,
    });
    sendJson(res, 200, payload);
  }, { domain: 'settings' });

  router.get('/credentials', async (_req, res, { searchParams, peer }) => {
    const rawRefs = searchParams.get('refs');
    const refSet = new Set();
    const addValidRef = (r) => {
      const clean = typeof r === 'string' ? r.trim() : '';
      if (clean && VALID_CRED_REF_RE.test(clean)) refSet.add(clean);
    };
    for (const r of DEFAULT_CREDENTIAL_REFS) addValidRef(r);
    if (rawRefs) {
      for (const r of rawRefs.split(',')) addValidRef(r);
    }
    if (gateway.has('settings/describe')) {
      try {
        const desc = await callCoalesced('settings/describe', () => gateway.call('settings/describe', {}, { peer }));
        for (const ns of desc?.namespaces ?? []) {
          if (Array.isArray(ns?.secrets)) {
            for (const sec of ns.secrets) {
              addValidRef(typeof sec === 'string' ? sec : (sec?.ref ?? sec?.name));
            }
          }
          // Collect custom apiKeyEnv refs.
          const val = ns?.value;
          if (val && typeof val === 'object') {
            addValidRef(val.apiKeyEnv);
            if (val.providers && typeof val.providers === 'object') {
              for (const cfg of Object.values(val.providers)) {
                addValidRef(cfg?.apiKeyEnv);
              }
            }
            const customProvs = Array.isArray(val.customProviders)
              ? val.customProviders
              : (val.customProviders && typeof val.customProviders === 'object' ? Object.values(val.customProviders) : []);
            for (const cfg of customProvs) {
              addValidRef(cfg?.apiKeyEnv);
            }
          }
        }
      } catch (err) {
        logSuppressed(ctx?.logger, 'system', err, { level: 'debug', detail: 'settings/describe failed while collecting credential refs' });
      }
    }
    const allRefs = [...refSet];
    let credentials;
    if (allRefs.length <= 64) {
      credentials = await gateway.call('credentials/describe', { refs: allRefs }, { peer });
    } else {
      const mergedMap = {};
      const mergedEntries = [];
      let sawMapShape = false;
      for (let i = 0; i < allRefs.length; i += 64) {
        const batch = await gateway.call('credentials/describe', { refs: allRefs.slice(i, i + 64) }, { peer });
        const list = Array.isArray(batch) ? batch : (batch?.entries ?? batch?.credentials ?? batch?.items ?? null);
        if (Array.isArray(list)) {
          for (const item of list) {
            mergedEntries.push(item);
            const k = item?.ref ?? item?.name ?? item?.key;
            if (typeof k === 'string' && k) mergedMap[k] = item;
          }
        } else if (batch && typeof batch === 'object') {
          sawMapShape = true;
          for (const [k, v] of Object.entries(batch)) {
            if (k === 'v') continue;
            mergedMap[k] = v;
          }
        }
      }
      credentials = sawMapShape || Object.keys(mergedMap).length > 0 ? mergedMap : { entries: mergedEntries };
    }
    sendJson(res, 200, { v: 1, credentials });
  }, { domain: 'settings' });

  router.put('/credentials', async (req, res, { peer }) => {
    const body = await readJsonBody(req);
    const result = await gateway.call('credentials/set', body, { peer });
    invalidateShortCache('settings/describe', 'session/modelCatalog');
    sendJson(res, 200, { v: 1, result });
  }, { domain: 'settings' });

  router.delete('/credentials', async (req, res, { peer }) => {
    const body = await readJsonBody(req);
    const result = await gateway.call('credentials/unset', body, { peer });
    invalidateShortCache('settings/describe', 'session/modelCatalog');
    sendJson(res, 200, { v: 1, result });
  }, { domain: 'settings' });

  // ---------------- DeepSeek Account ----------------
  router.get('/account', async (_req, res, { searchParams, peer }) => {
    const fast = searchParams?.get('fast') === '1' || searchParams?.get('fast') === 'true';
    const payload = await fetchAccountPayload({ gateway, peer, fast });
    sendJson(res, 200, payload);
  }, { domain: 'settings' });

  router.post('/account/:action', async (req, res, { params, peer, mode }) => {
    const allowed = new Set(['startSignIn', 'cancelSignIn', 'signOut', 'getBalance', 'getProfile', 'completeCallback']);
    if (!allowed.has(params.action)) {
      throw new GbridgeError(400, 'gbridge/validation_error', `unsupported account action "${params.action}"`);
    }
    const body = await readJsonBody(req);
    const wsInfo = resolveLocalWebServerInfo(ctx);
    if (params.action === 'completeCallback') {
      const rawUrl = typeof body.callbackUrl === 'string' ? body.callbackUrl.trim() : '';
      if (!rawUrl) {
        throw new GbridgeError(400, 'gbridge/validation_error', 'callbackUrl is required');
      }
      let parsedCb;
      try {
        parsedCb = new URL(rawUrl);
      } catch {
        throw new GbridgeError(400, 'gbridge/validation_error', 'callbackUrl must be a valid URL');
      }
      const cleanHost = parsedCb.hostname.toLowerCase().replace(/^\[|\]$/g, '');
      const isLoopback = cleanHost === '127.0.0.1' || cleanHost === 'localhost' || cleanHost === '::1';
      const cbPort = Number(parsedCb.port || 0);
      if (parsedCb.protocol !== 'http:' || !isLoopback || !Number.isInteger(cbPort) || cbPort < 1024 || cbPort > 65535) {
        throw new GbridgeError(400, 'gbridge/validation_error', 'callbackUrl must target an http loopback port');
      }
      if (!wsInfo.port || !Number.isInteger(wsInfo.port) || wsInfo.port < 1 || wsInfo.port > 65535) {
        throw new GbridgeError(503, 'gbridge/webserver_unavailable', 'host local webServer port is unavailable for OAuth callback relay');
      }
      if (cbPort !== wsInfo.port) {
        throw new GbridgeError(403, 'gbridge/callback_port_mismatch', `callbackUrl port ${cbPort} does not match host webServer port ${wsInfo.port}`);
      }
      let decodedPathname;
      try {
        decodedPathname = decodeURIComponent(parsedCb.pathname);
      } catch {
        throw new GbridgeError(400, 'gbridge/validation_error', 'callbackUrl pathname contains invalid percent-encoding');
      }
      const isAllowedCallbackPath =
        !decodedPathname.includes('..') &&
        !decodedPathname.includes('\\') &&
        !decodedPathname.includes('\0') &&
        (
          decodedPathname === '/callback' ||
          decodedPathname.startsWith('/callback/') ||
          decodedPathname.startsWith('/oauth/') ||
          decodedPathname.startsWith('/auth/') ||
          decodedPathname.startsWith('/api/oauth/') ||
          decodedPathname.startsWith('/api/auth/') ||
          decodedPathname.startsWith('/api/account/')
        );
      if (!isAllowedCallbackPath) {
        throw new GbridgeError(403, 'gbridge/callback_path_forbidden', `callbackUrl path "${parsedCb.pathname}" is not an allowed OAuth callback path`);
      }
      const relayUrl = `http://127.0.0.1:${wsInfo.port}${parsedCb.pathname}${parsedCb.search}`;
      const controller = new AbortController();
      const timer = setTimeout(() => controller.abort(), 8000);
      let cbResp = null;
      let callbackStatus = 0;
      try {
        cbResp = await fetch(relayUrl, {
          method: 'GET',
          redirect: 'manual',
          signal: controller.signal,
        });
        callbackStatus = cbResp.status;
      } catch (err) {
        throw new GbridgeError(502, 'gbridge/callback_relay_failed', err?.message || 'failed to deliver OAuth callback to local webServer');
      } finally {
        clearTimeout(timer);
        await cbResp?.body?.cancel?.().catch(() => {});
      }
      invalidateShortCache('settings/describe', 'session/modelCatalog');
      if (gateway.has('account/getState')) {
        const deadline = Date.now() + 2500;
        while (Date.now() < deadline && !req.destroyed && !res.writableEnded) {
          const st = await gateway.call('account/getState', {}, { peer }).catch(() => null);
          const phase = String(st?.status ?? st?.phase ?? '').toLowerCase();
          if (phase === 'signed-in' || phase === 'authenticated' || phase === 'ready') break;
          await new Promise((r) => setTimeout(r, 150));
        }
      }
      invalidateShortCache('settings/describe', 'session/modelCatalog');
      hub?.publish?.('host', 'models.changed', { reason: 'account_signin_callback' });
      const account = await fetchAccountPayload({ gateway, peer, fast: false });
      sendJson(res, 200, { v: 1, ok: true, callbackStatus, result: account, account });
      return;
    }
    const clientMeta = buildAccountClientMeta(body.client);
    let payload;
    if (params.action === 'cancelSignIn') {
      payload = { attemptId: body.attemptId };
    } else if (params.action === 'startSignIn') {
      const requestedOrigin = typeof body.callbackOrigin === 'string' ? body.callbackOrigin.trim() : '';
      // Require HTTP loopback callbackOrigin (resolved via local webServer).
      let safeLoopbackOrigin = `http://127.0.0.1:${wsInfo.port || 3080}`;
      if (wsInfo.origin && LOOPBACK_ORIGIN_RE.test(wsInfo.origin)) {
        safeLoopbackOrigin = wsInfo.origin;
      }
      const callbackOrigin = LOOPBACK_ORIGIN_RE.test(requestedOrigin)
        ? requestedOrigin
        : safeLoopbackOrigin;
      const isDesktopProfile = ctx?.get?.('profileContext')?.name === 'desktop';
      const defaultLoginSource = process.env.GBRIDGE_LOCAL_IOS === '1'
        ? 'web'
        : (isDesktopProfile || mode === 'lan' ? 'desktop' : 'web');
      payload = {
        client: clientMeta,
        callbackOrigin,
        loginSource: body.loginSource === 'desktop' || body.loginSource === 'web'
          ? body.loginSource
          : defaultLoginSource,
      };
    } else {
      payload = { client: clientMeta };
    }
    let result = await gateway.call(`account/${params.action}`, payload, { peer });
    // Poll briefly up to 8s until authorizeUrl is ready.
    if (params.action === 'startSignIn' && gateway.has('account/getState')) {
      const hasUrl = (r) => Boolean(r?.authorizeUrl || r?.attempt?.authorizeUrl);
      const isInit = (r) => {
        const phase = String(r?.attempt?.phase ?? r?.phase ?? '').toLowerCase();
        return !hasUrl(r) && (phase === '' || phase === 'initializing' || phase === 'starting');
      };
      if (isInit(result)) {
        const deadline = Date.now() + 8000;
        while (Date.now() < deadline && isInit(result) && !req.destroyed && !res.writableEnded && !res.destroyed) {
          await new Promise((r) => setTimeout(r, 200));
          if (req.destroyed || res.writableEnded || res.destroyed) break;
          try {
            const nextState = await gateway.call('account/getState', {}, { peer });
            if (nextState && typeof nextState === 'object') {
              result = nextState;
            }
          } catch {
            break;
          }
        }
      }
    }
    if (params.action === 'signOut' || params.action === 'startSignIn') {
      invalidateShortCache('settings/describe', 'session/modelCatalog');
    }
    sendJson(res, 200, { v: 1, result });
  }, { domain: 'settings' });

  router.get('/auth/subscriptions', async (_req, res, { peer }) => {
    if (!gateway.has('appAuth/list')) {
      sendJson(res, 200, { v: 1, subscriptions: [] });
      return;
    }
    const list = await gateway.call('appAuth/list', {}, { peer });
    sendJson(res, 200, { v: 1, subscriptions: list });
  }, { domain: 'settings' });

  router.post('/auth/subscriptions/:action', async (req, res, { params, peer }) => {
    const allowed = new Set(['begin', 'answer', 'poll', 'cancel', 'signOut']);
    if (!allowed.has(params.action)) {
      throw new GbridgeError(400, 'gbridge/validation_error', `unsupported subscription action "${params.action}"`);
    }
    const body = await readJsonBody(req);
    const result = await gateway.call(`appAuth/${params.action}`, body, { peer });
    sendJson(res, 200, { v: 1, result });
  }, { domain: 'settings' });

  router.get('/auth/usage', async (_req, res, { peer }) => {
    if (gateway.has('appAuth/usage')) {
      const usage = await gateway.call('appAuth/usage', {}, { peer });
      sendJson(res, 200, { v: 1, usage });
      return;
    }
    const clientMeta = buildAccountClientMeta();
    const balance = gateway.has('account/getBalance')
      ? await gateway.call('account/getBalance', { client: clientMeta }, { peer }).catch(() => null)
      : null;
    sendJson(res, 200, { v: 1, usage: balance });
  }, { domain: 'settings' });

  // ---------------- MCP Manager & Web Search Providers ----------------
  router.get('/mcp', async (_req, res, { peer }) => {
    const svc = ctx.get?.('mcpManager');
    if (svc && typeof svc.list === 'function') {
      const servers = await Promise.resolve(svc.list());
      sendJson(res, 200, { v: 1, servers });
      return;
    }
    if (gateway.has('mcpManager/watch')) {
      const servers = await readFirstStreamFrame(gateway, 'mcpManager/watch', {}, peer).catch(() => []);
      sendJson(res, 200, { v: 1, servers: Array.isArray(servers) ? servers : [] });
      return;
    }
    sendJson(res, 200, { v: 1, servers: [] });
  }, { domain: 'plugins' });

  router.post('/mcp/:name/:action', async (_req, res, { params, peer }) => {
    if (params.action !== 'probe' && params.action !== 'restart') {
      throw new GbridgeError(400, 'gbridge/validation_error', `unsupported mcp action "${params.action}"`);
    }
    const result = await gateway.call(`mcpManager/${params.action}`, { name: params.name }, { peer });
    sendJson(res, 200, { v: 1, result });
  }, { domain: 'plugins' });

  router.get('/web/providers', async (_req, res, { peer }) => {
    const providers = gateway.has('web/listProviders')
      ? await gateway.call('web/listProviders', {}, { peer })
      : [];
    sendJson(res, 200, { v: 1, providers });
  }, { domain: 'settings' });

  // ---------------- Plugins, Market & Dynamic Cordis ----------------
  router.get('/plugins/bundles', async (_req, res, { peer }) => {
    const rawBundles = await callCoalesced('pluginManager/listBundles', () => gateway.call('pluginManager/listBundles', {}, { peer }));
    const bundles = await enrichBundlesWithClientUi(rawBundles, ctx, sdui, isLocalAndroid);
    sendJson(res, 200, { v: 1, bundles });
  }, { domain: 'plugins' });

  const handleReadBundleDetail = async (name, searchParams, res, peer) => {
    const rawName = String(name || '');
    const pkgName = rawName.trim();
    if (!pkgName || hasControlChars(rawName)) {
      throw new GbridgeError(400, 'gbridge/validation_error', 'bundle name is required');
    }
    const language = searchParams.get('lang') || searchParams.get('language') || 'zh-CN';
    const refresh = searchParams.get('refresh') === '1' || searchParams.get('refresh') === 'true';
    if (gateway.has('pluginManager/readBundleDetail')) {
      const detail = await gateway.call('pluginManager/readBundleDetail', {
        name: pkgName,
        language,
        ...(refresh ? { options: { refresh: true } } : {}),
      }, { peer });
      sendJson(res, 200, { v: 1, name: pkgName, detail });
      return;
    }
    // Disk README fallback if upstream DSH doesn't expose readBundleDetail
    const roots = collectNodeModulesRoots(ctx);
    const dir = resolveBundleDirectory(pkgName, roots);
    if (dir) {
      const realDir = await realpath(dir).catch(() => null);
      if (realDir) {
        for (const candidate of ['README.zh-CN.md', 'README.zh.md', 'README.md', 'readme.md']) {
          const fp = join(realDir, candidate);
          try {
            const lst = await lstat(fp);
            if (lst.isSymbolicLink() || !lst.isFile()) continue;
            const realFp = await realpath(fp).catch(() => null);
            if (!realFp || !isWithinRoot(realFp, realDir)) continue;
            const markdown = await readRegularFileUtf8Bounded(fp, MAX_BUNDLE_README_BYTES, {
              rejectIfExceeds: true,
              expectedStat: lst,
            });
            if (markdown !== null) {
              sendJson(res, 200, { v: 1, name: pkgName, detail: { status: 'found', origin: 'disk', path: candidate, markdown } });
              return;
            }
          } catch (err) {
            if (err?.code !== 'ENOENT' && err?.code !== 'ELOOP' && err?.code !== 'ENOTDIR') {
              ignoreCleanupError(err);
            }
          }
        }
      }
    }
    sendJson(res, 200, { v: 1, name: pkgName, detail: { status: 'none' } });
  };

  router.get('/plugins/bundle-detail', async (_req, res, { searchParams, peer }) => {
    await handleReadBundleDetail(searchParams.get('name'), searchParams, res, peer);
  }, { domain: 'plugins' });

  router.get('/plugins/bundles/:name/detail', async (_req, res, { params, searchParams, peer }) => {
    await handleReadBundleDetail(params.name, searchParams, res, peer);
  }, { domain: 'plugins' });

  router.get('/plugins/detail-file', async (_req, res, { searchParams }) => {
    const rawBundle = searchParams.get('bundle') ?? '';
    const rawDoc = searchParams.get('document');
    const rawRel = searchParams.get('path') ?? '';
    const bundleName = String(rawBundle).trim();
    const docPath = String(rawDoc === null ? 'README.md' : rawDoc).trim();
    const relPath = String(rawRel).trim();
    if (
      !bundleName ||
      !relPath ||
      hasControlChars(rawBundle) ||
      (rawDoc !== null && hasControlChars(rawDoc)) ||
      hasControlChars(rawRel) ||
      hasControlChars(bundleName) ||
      hasControlChars(docPath) ||
      hasControlChars(relPath) ||
      bundleName.includes('..') ||
      bundleName.includes('\\') ||
      relPath.includes('..') ||
      relPath.includes('\\') ||
      relPath.startsWith('/') ||
      docPath.includes('..') ||
      docPath.includes('\\')
    ) {
      throw new GbridgeError(400, 'gbridge/validation_error', 'valid bundle and relative path are required');
    }
    const normalizedDoc = docPath.replace(/^\/+/, '');
    if (!normalizedDoc) {
      throw new GbridgeError(400, 'gbridge/validation_error', 'valid bundle and relative path are required');
    }
    const roots = collectNodeModulesRoots(ctx);
    const dir = resolveBundleDirectory(bundleName, roots);
    if (!dir) {
      throw new GbridgeError(404, 'gbridge/not_found', `bundle "${bundleName}" directory not found`);
    }
    const realDir = await realpath(dir).catch(() => null);
    if (!realDir) {
      throw new GbridgeError(404, 'gbridge/not_found', 'detail asset not found');
    }
    const baseDir = dirname(resolve(realDir, normalizedDoc));
    const realBaseDir = await realpath(baseDir).catch(() => null);
    if (!realBaseDir || (realBaseDir !== realDir && !isWithinRoot(realBaseDir, realDir))) {
      throw new GbridgeError(404, 'gbridge/not_found', 'detail asset not found');
    }
    const targetFile = resolve(realBaseDir, relPath);
    const lst = await lstat(targetFile).catch(() => null);
    if (!lst || lst.isSymbolicLink()) {
      throw new GbridgeError(404, 'gbridge/not_found', 'detail asset not found');
    }
    const realTarget = await realpath(targetFile).catch(() => null);
    if (!realTarget || !isWithinRoot(realTarget, realDir)) {
      throw new GbridgeError(404, 'gbridge/not_found', 'detail asset not found');
    }
    if (!lst.isFile()) {
      throw new GbridgeError(400, 'gbridge/validation_error', 'detail asset must be a regular file');
    }
    const bytes = await readRegularFileBytesBounded(realTarget, MAX_DETAIL_FILE_BYTES, {
      rejectIfExceeds: true,
      expectedStat: lst,
    });
    sendBinary(res, 200, bytes, guessMimeForDetailFile(realTarget), {
      'content-disposition': 'inline',
      'cache-control': 'private, max-age=300',
    });
  }, { domain: 'plugins' });

  const handleListBundleVersions = async (name, searchParams, res, peer) => {
    const pkgName = String(name || '').trim();
    if (!pkgName) throw new GbridgeError(400, 'gbridge/validation_error', 'bundle name is required');
    const rawRegistry = searchParams.get('registry');
    const registry = rawRegistry !== null && (hasControlChars(rawRegistry) || rawRegistry.trim() !== '')
      ? await validateMarketUrl(rawRegistry)
      : undefined;
    if (!gateway.has('pluginManager/listVersions')) {
      sendJson(res, 200, { v: 1, name: pkgName, versions: [] });
      return;
    }
    const result = await gateway.call('pluginManager/listVersions', {
      name: pkgName,
      ...(registry ? { options: { registry } } : {}),
    }, { peer });
    const versions = Array.isArray(result) ? result : (Array.isArray(result?.versions) ? result.versions : []);
    sendJson(res, 200, { v: 1, name: pkgName, versions, raw: result });
  };

  router.get('/plugins/bundle-versions', async (_req, res, { searchParams, peer }) => {
    await handleListBundleVersions(searchParams.get('name'), searchParams, res, peer);
  }, { domain: 'plugins' });

  router.get('/plugins/bundles/:name/versions', async (_req, res, { params, searchParams, peer }) => {
    await handleListBundleVersions(params.name, searchParams, res, peer);
  }, { domain: 'plugins' });

  router.get('/plugins/client-modules', async (_req, res, { peer, mode } = {}) => {
    const rawBundles = gateway.has('pluginManager/listBundles')
      ? await callCoalesced('pluginManager/listBundles', () => gateway.call('pluginManager/listBundles', {}, { peer })).catch(() => [])
      : [];
    const enriched = await enrichBundlesWithClientUi(rawBundles, ctx, sdui, isLocalAndroid);
    const uiPlugins = enriched
      .filter((b) => b.hasClientUi || (Array.isArray(b.sduiViewIds) && b.sduiViewIds.length > 0))
      .map((b) => ({
        name: b.name,
        title: pickLocalizedText(b.meta?.title, b.name),
        description: pickLocalizedText(b.meta?.description, b.description || ''),
        icon: b.meta?.icon || null,
        enabled: b.enabled !== false,
        official: Boolean(b.official),
        hasClientUi: Boolean(b.hasClientUi),
        clientPlatform: b.clientPlatform,
        clientSlots: b.clientSlots,
        clientPanelIds: b.clientPanelIds,
        clientSettingsSectionIds: b.clientSettingsSectionIds,
        clientModuleIds: b.clientModuleIds,
        sduiViewIds: b.sduiViewIds,
      }));
    const wsInfo = resolveLocalWebServerInfo(ctx);
    sendJson(res, 200, {
      v: 1,
      webUiMounted: mode === 'lan' ? wsInfo.canProxyOnLan : wsInfo.available,
      isLocalAndroid: Boolean(isLocalAndroid),
      plugins: uiPlugins,
    });
  }, { domain: 'plugins' });

  router.get('/plugins/entries', async (_req, res, { peer }) => {
    const entries = await gateway.call('pluginManager/listPlugins', {}, { peer });
    sendJson(res, 200, { v: 1, entries });
  }, { domain: 'plugins' });

  router.get('/plugins/inventory', async (_req, res, { peer }) => {
    const inventory = await gateway.call('pluginInventory/list', {}, { peer });
    sendJson(res, 200, { v: 1, inventory });
  }, { domain: 'plugins' });

  router.get('/plugins/registries', async (_req, res, { peer }) => {
    const registries = await gateway.call('pluginManager/registries', {}, { peer });
    sendJson(res, 200, { v: 1, registries });
  }, { domain: 'plugins' });

  router.get('/plugins/registries/fastest', async (_req, res, { peer }) => {
    if (gateway.has('pluginRegistryProbe/fastest')) {
      const fastest = await gateway.call('pluginRegistryProbe/fastest', {}, { peer });
      sendJson(res, 200, { v: 1, fastest });
      return;
    }
    const registries = gateway.has('pluginManager/registries')
      ? await gateway.call('pluginManager/registries', {}, { peer }).catch(() => [])
      : [];
    const list = Array.isArray(registries) ? registries : (registries?.registries ?? []);
    sendJson(res, 200, { v: 1, fastest: list[0] ?? null, registries: list });
  }, { domain: 'plugins' });

  router.get('/plugins/market/indexes', async (_req, res, { peer }) => {
    const indexes = gateway.has('pluginMarket/listIndexes')
      ? await gateway.call('pluginMarket/listIndexes', {}, { peer })
      : [];
    sendJson(res, 200, { v: 1, indexes });
  }, { domain: 'plugins' });

  router.put('/plugins/market/indexes', async (req, res, { peer }) => {
    const body = await readJsonBody(req);
    const rawUrls = Array.isArray(body.urls)
      ? body.urls.filter((u) => u !== null && u !== undefined && (hasControlChars(String(u)) || String(u).trim() !== ''))
      : [];
    const urls = [];
    for (const u of rawUrls) {
      urls.push(await validateMarketUrl(typeof u === 'string' ? u : String(u)));
    }
    if (!gateway.has('pluginMarket/setIndexes')) {
      throw new GbridgeError(501, 'gbridge/unsupported', '当前 DSH 版本不支持自定义插件市场索引');
    }
    const result = await gateway.call('pluginMarket/setIndexes', { urls }, { peer });
    sendJson(res, 200, { v: 1, result });
  }, { domain: 'plugins' });

  router.post('/plugins/market/detail', async (req, res, { peer }) => {
    const body = await readJsonBody(req);
    const name = String(body.name || '').trim();
    if (!name) throw new GbridgeError(400, 'gbridge/validation_error', 'plugin name is required');
    const hasBodyUrl = body.url !== undefined && body.url !== null && (hasControlChars(String(body.url)) || String(body.url).trim() !== '');
    let url = hasBodyUrl ? await validateMarketUrl(typeof body.url === 'string' ? body.url : '') : null;
    const version = typeof body.version === 'string' && body.version.trim() ? body.version.trim() : undefined;
    const language = typeof body.language === 'string' && body.language.trim() ? body.language.trim() : 'zh-CN';
    const refresh = Boolean(body.refresh);

    if (!url && gateway.has('pluginMarket/listIndexes')) {
      const indexes = await gateway.call('pluginMarket/listIndexes', {}, { peer }).catch(() => []);
      if (Array.isArray(indexes) && indexes.length > 0 && indexes[0]?.url) {
        url = await validateMarketUrl(String(indexes[0].url));
      }
    }

    let resolvedVersion = version;
    let entry = null;
    if (url && gateway.has('pluginMarket/entry')) {
      entry = await gateway.call('pluginMarket/entry', { url, name }, { peer }).catch((err) => {
        logSuppressed(ctx?.logger, 'system', err, { level: 'debug', detail: `pluginMarket/entry(${name}) failed` });
        return null;
      });
      if (!resolvedVersion && entry?.version) {
        resolvedVersion = String(entry.version);
      }
    }
    if (url && !resolvedVersion && gateway.has('pluginMarket/search')) {
      const searchRes = await gateway.call('pluginMarket/search', {
        url,
        query: { sort: { kind: 'relevance' }, offset: 0, limit: 10, text: name },
      }, { peer }).catch(() => null);
      const items = Array.isArray(searchRes) ? searchRes : (searchRes?.items ?? searchRes?.entries ?? []);
      const hit = items.find((it) => String(it?.name ?? '') === name) ?? items[0];
      if (hit) {
        entry ??= hit;
        const v = hit.version ?? hit.latestVersion;
        if (typeof v === 'string' && v.trim()) resolvedVersion = v.trim();
      }
    }
    let detail = null;
    if (url && resolvedVersion && gateway.has('pluginMarket/readEntryDetail')) {
      detail = await gateway.call('pluginMarket/readEntryDetail', {
        url,
        name,
        version: resolvedVersion,
        language,
        ...(refresh ? { options: { refresh: true } } : {}),
      }, { peer }).catch((err) => {
        logSuppressed(ctx?.logger, 'system', err, { level: 'debug', detail: `pluginMarket/readEntryDetail(${name}) failed` });
        return null;
      });
    }
    sendJson(res, 200, { v: 1, url, name, entry, detail: detail || { status: 'none' } });
  }, { domain: 'plugins' });

  router.post('/plugins/market/search', async (req, res, { peer }) => {
    const body = await readJsonBody(req);
    const rawQuery = typeof body.query === 'string'
      ? body.query
      : (typeof body.q === 'string' ? body.q : String(body.query?.text ?? ''));
    const text = rawQuery.trim();
    const rawLimit = Number(body.limit ?? body.query?.limit ?? 20);
    const limit = Number.isFinite(rawLimit) ? Math.max(1, Math.min(50, Math.round(rawLimit))) : 20;

    const hasBodyUrl = body.url !== undefined && body.url !== null && (hasControlChars(String(body.url)) || String(body.url).trim() !== '');
    let validatedBodyUrl = hasBodyUrl ? await validateMarketUrl(typeof body.url === 'string' ? body.url : '') : null;

    if (gateway.has('pluginMarket/search')) {
      let url = validatedBodyUrl;
      if (!url && gateway.has('pluginMarket/listIndexes')) {
        const indexes = await gateway.call('pluginMarket/listIndexes', {}, { peer }).catch(() => []);
        if (Array.isArray(indexes) && indexes.length > 0 && indexes[0]?.url) {
          url = await validateMarketUrl(String(indexes[0].url));
        }
      }
      if (url) {
        try {
          const qInput = (typeof body.query === 'object' && body.query !== null) ? body.query : {};
          const rawOff = Number(qInput.offset ?? body.offset ?? 0);
          const offset = Number.isFinite(rawOff) ? Math.max(0, Math.round(rawOff)) : 0;
          const category = typeof (qInput.category ?? body.category) === 'string' && String(qInput.category ?? body.category).trim()
            ? String(qInput.category ?? body.category).trim()
            : undefined;
          const labels = Array.isArray(qInput.labels ?? body.labels)
            ? (qInput.labels ?? body.labels).map((l) => String(l)).filter(Boolean)
            : undefined;
          const sort = qInput.sort ?? body.sort ?? (text ? { kind: 'relevance' } : { kind: 'index' });
          const queryObj = {
            sort,
            offset,
            limit,
            ...(text ? { text } : {}),
            ...(category ? { category } : {}),
            ...(labels && labels.length > 0 ? { labels } : {}),
          };
          const result = await gateway.call('pluginMarket/search', {
            url,
            query: queryObj,
          }, { peer });
          sendJson(res, 200, { v: 1, result });
          return;
        } catch (err) {
          logSuppressed(ctx?.logger, 'system', err, { detail: 'pluginMarket/search failed, falling back to npm registry' });
        }
      }
    }

    // Live npm registry fallback (China npmmirror first -> official npmjs fallback)
    const searchTerm = text || '@deepseek-ai/dsh';
    const searchRegistries = [
      'https://registry.npmmirror.com',
      'https://registry.npmjs.org',
    ];
    const useLegacyPatchedFetch = !hasExplicitNpmTransport && globalThis.fetch !== NATIVE_FETCH;
    let lastSearchError = null;
    try {
      let data = null;
      for (const regBase of searchRegistries) {
        const controller = new AbortController();
        const timer = setTimeout(() => {
          controller.abort(Object.assign(new Error('搜索插件市场超时'), { name: 'AbortError' }));
        }, 5000);
        timer.unref?.();
        try {
          const npmUrl = `${regBase}/-/v1/search?text=${encodeURIComponent(searchTerm)}&size=${limit}`;
          let resp;
          if (useLegacyPatchedFetch) {
            resp = await fetch(npmUrl, {
              headers: { accept: 'application/json' },
              redirect: 'error',
              signal: controller.signal,
            });
          } else {
            const dnsInfo = await resolvePinnedMarketNpmAddresses(npmUrl, {
              dnsLookupImpl: npmDnsLookup,
              signal: controller.signal,
            });
            resp = await pinnedHttpsGet(npmUrl, {
              headers: { accept: 'application/json' },
              signal: controller.signal,
              dnsInfo,
              httpsRequestImpl: npmHttpsRequest,
            });
          }
          if (resp.status >= 300 && resp.status < 400) {
            await resp.body?.cancel?.().catch(() => {});
            lastSearchError = `插件仓库返回非法重定向: HTTP ${resp.status}`;
            continue;
          }
          if (!resp.ok) {
            await resp.body?.cancel?.().catch(() => {});
            lastSearchError = `HTTP ${resp.status}`;
            continue;
          }
          const contentType = String(resp.headers?.get?.('content-type') || '').toLowerCase();
          if (!/^application\/(?:json|[a-z0-9.+-]+\+json)(?:\s*;|$)/i.test(contentType.trim())) {
            await resp.body?.cancel?.().catch(() => {});
            lastSearchError = `非预期的响应类型: ${contentType || 'unknown'}`;
            continue;
          }
          const rawCl = resp.headers?.get?.('content-length');
          const contentLength = rawCl != null && String(rawCl).trim() !== '' ? Number(rawCl) : NaN;
          if (Number.isFinite(contentLength) && contentLength > MAX_NPM_SEARCH_BYTES) {
            await resp.body?.cancel?.().catch(() => {});
            lastSearchError = `插件市场响应体超过 ${MAX_NPM_SEARCH_BYTES} 字节上限`;
            continue;
          }
          data = await readJsonResponseWithLimit(resp, MAX_NPM_SEARCH_BYTES);
          break;
        } catch (err) {
          lastSearchError = (controller.signal.aborted || err?.name === 'AbortError')
            ? '搜索插件市场超时'
            : String(err?.message || err);
        } finally {
          clearTimeout(timer);
        }
      }
      if (!data) {
        sendJson(res, 200, { v: 1, result: { source: 'npm-registry', items: [], error: lastSearchError || '无法连接插件仓库' } });
        return;
      }
      const objects = Array.isArray(data?.objects) ? data.objects : [];
      const items = objects.map((o) => {
        const pkg = o?.package ?? {};
        return {
          name: String(pkg.name ?? ''),
          version: String(pkg.version ?? ''),
          description: String(pkg.description ?? ''),
          author: typeof pkg.author === 'string'
            ? pkg.author
            : String(pkg.author?.name ?? pkg.publisher?.username ?? ''),
          keywords: Array.isArray(pkg.keywords) ? pkg.keywords : [],
          homepage: pkg.links?.homepage ?? pkg.links?.npm ?? null,
          date: pkg.date ?? null,
        };
      }).filter((it) => it.name);
      sendJson(res, 200, { v: 1, result: { source: 'npm-registry', items } });
    } catch (err) {
      sendJson(res, 200, {
        v: 1,
        result: {
          source: 'npm-registry',
          items: [],
          error: err?.name === 'AbortError' ? '搜索插件市场超时' : String(err?.message || err),
        },
      });
    }
  }, { domain: 'plugins' });

  router.post('/plugins/inspect', async (req, res, { peer }) => {
    const body = await validatePluginTargetBody(await readJsonBody(req));
    const result = await gateway.call('pluginManager/inspect', body, { peer });
    sendJson(res, 200, { v: 1, inspection: result });
  }, { domain: 'plugins' });

  router.post('/plugins/install', async (req, res, { peer }) => {
    const body = await validatePluginTargetBody(await readJsonBody(req));
    const result = await gateway.call('pluginManager/installBundle', body, { peer });
    CLIENT_UI_INSPECT_CACHE.clear();
    invalidateShortCache('pluginManager/listBundles', 'settings/describe', 'session/modelCatalog', 'agentPresets/list');
    sendJson(res, 200, { v: 1, result });
  }, { domain: 'plugins' });

  router.post('/plugins/install/:reqId/cancel', async (_req, res, { params, peer }) => {
    const result = await gateway.call('pluginManager/cancelInstall', { requestId: params.reqId }, { peer });
    sendJson(res, 200, { v: 1, result });
  }, { domain: 'plugins' });

  router.patch('/plugins/bundles/:name', async (req, res, { params, peer }) => {
    const body = await readJsonBody(req);
    const result = await gateway.call('pluginManager/setBundleEnabled', {
      name: params.name,
      enabled: Boolean(body.enabled),
    }, { peer });
    invalidateShortCache('pluginManager/listBundles', 'settings/describe', 'session/modelCatalog', 'agentPresets/list');
    sendJson(res, 200, { v: 1, result });
  }, { domain: 'plugins' });

  const validatePluginUpdateOptions = async (rawOptions) => {
    if (rawOptions === undefined) return undefined;
    if (!isPlainObject(rawOptions)) {
      throw new GbridgeError(400, 'gbridge/validation_error', '无效的 options 参数，必须是对象');
    }
    const sanitized = sanitizeOptionsValue(rawOptions);
    await validateNestedPluginUrls(sanitized, 'options');
    return sanitized;
  };

  router.post('/plugins/bundles/:name/update', async (req, res, { params, peer }) => {
    const rawName = params.name;
    if (
      typeof rawName !== 'string' ||
      hasControlChars(rawName) ||
      rawName !== rawName.trim() ||
      !isValidNpmBundleName(rawName)
    ) {
      throw new GbridgeError(400, 'gbridge/validation_error', '无效的插件包名');
    }
    const pkgName = rawName;
    const body = await readJsonBody(req);
    let version = 'latest';
    if (body.version !== undefined && body.version !== null) {
      if (typeof body.version !== 'string' || hasControlChars(body.version)) {
        throw new GbridgeError(400, 'gbridge/validation_error', '无效的插件版本号');
      }
      if (body.version.length > 0) {
        const trimmedVersion = body.version.trim();
        if (
          !trimmedVersion ||
          trimmedVersion.length > 128 ||
          /\s/.test(trimmedVersion) ||
          trimmedVersion.startsWith('-') ||
          /^[a-z][a-z0-9+.-]*:/i.test(trimmedVersion) ||
          trimmedVersion.startsWith('//') ||
          trimmedVersion.includes('..') ||
          trimmedVersion.includes('/') ||
          trimmedVersion.includes('\\')
        ) {
          throw new GbridgeError(400, 'gbridge/validation_error', '无效的插件版本号');
        }
        version = trimmedVersion;
      }
    }
    const sanitizedOptions = await validatePluginUpdateOptions(body.options);
    if (pkgName === 'dsh-gbridge' && pluginAutoUpdater) {
      const applied = await pluginAutoUpdater.applyUpdates({
        target: 'bridge',
        force: true,
        detachBridgeSwap: true,
        peer,
      });
      CLIENT_UI_INSPECT_CACHE.clear();
      invalidateShortCache('pluginManager/listBundles', 'settings/describe', 'session/modelCatalog', 'agentPresets/list');
      const bRes = applied?.bridge ?? {};
      const application = bRes.reloading
        ? 'applied'
        : (bRes.restartRequired ? 'restart-required' : (bRes.application || 'applied'));
      sendJson(res, bRes.scheduled ? 202 : 200, {
        v: 1,
        result: {
          application,
          ...bRes,
        },
        status: applied?.status ?? null,
      });
      return;
    }
    if (version === 'latest' && gateway.has('pluginManager/listVersions')) {
      const listVersionsArgs = {
        name: pkgName,
        ...(sanitizedOptions?.registry ? { options: { registry: sanitizedOptions.registry } } : {}),
      };
      const vers = await gateway.call('pluginManager/listVersions', listVersionsArgs, { peer }).catch(() => null);
      const installedVer = typeof vers?.installed === 'string' ? vers.installed : '';
      const installedIsPre = installedVer.includes('-');
      const list = Array.isArray(vers) ? vers : (vers?.versions ?? []);
      if (list.length > 0) {
        const pick = list.find((v) => {
          if (typeof v === 'string') return installedIsPre || !v.includes('-');
          if (!v || typeof v !== 'object') return false;
          if (v.bundle === false || v.incompatible || v.deprecated) return false;
          if (v.prerelease === true && !installedIsPre) return false;
          return typeof v.version === 'string' && v.version.trim().length > 0;
        }) ?? list[0];
        version = typeof pick === 'string' ? pick : String(pick?.version ?? 'latest');
      }
    }
    const result = await gateway.call('pluginManager/updateBundle', {
      name: pkgName,
      version,
      ...(sanitizedOptions !== undefined ? { options: sanitizedOptions } : {}),
    }, { peer });
    CLIENT_UI_INSPECT_CACHE.clear();
    invalidateShortCache('pluginManager/listBundles', 'settings/describe', 'session/modelCatalog', 'agentPresets/list');
    sendJson(res, 200, { v: 1, result });
  }, { domain: 'plugins' });

  router.patch('/plugins/entries/:id', async (req, res, { params, peer }) => {
    const body = await readJsonBody(req);
    const result = await gateway.call('pluginManager/setPluginEnabled', {
      id: params.id,
      enabled: Boolean(body.enabled),
    }, { peer });
    invalidateShortCache('pluginManager/listBundles', 'settings/describe', 'session/modelCatalog', 'agentPresets/list');
    sendJson(res, 200, { v: 1, result });
  }, { domain: 'plugins' });

  router.delete('/plugins/bundles/:name', async (_req, res, { params, peer }) => {
    const result = await gateway.call('pluginManager/removeBundle', { name: params.name }, { peer });
    CLIENT_UI_INSPECT_CACHE.clear();
    invalidateShortCache('pluginManager/listBundles', 'settings/describe', 'session/modelCatalog', 'agentPresets/list');
    sendJson(res, 200, { v: 1, result });
  }, { domain: 'plugins' });

  // ---------------- Plugin Auto-Update (dsh-gbridge + Registry Bundles) ----------------
  router.get('/system/plugin-updates', async (_req, res, { searchParams, peer }) => {
    if (!pluginAutoUpdater) {
      throw new GbridgeError(501, 'gbridge/unsupported', 'plugin auto-updater is not mounted');
    }
    const check = searchParams.get('check') === '1' || searchParams.get('check') === 'true';
    const status = await pluginAutoUpdater.getStatus({ check, peer });
    sendJson(res, 200, status);
  }, { domain: 'plugins' });

  router.patch('/system/plugin-updates', async (req, res, { peer }) => {
    if (!pluginAutoUpdater) {
      throw new GbridgeError(501, 'gbridge/unsupported', 'plugin auto-updater is not mounted');
    }
    const body = await readJsonBody(req);
    pluginAutoUpdater.setConfig({
      autoUpdateBridge: typeof body.autoUpdateBridge === 'boolean' ? body.autoUpdateBridge : undefined,
      autoUpdatePlugins: typeof body.autoUpdatePlugins === 'boolean' ? body.autoUpdatePlugins : undefined,
    });
    const status = await pluginAutoUpdater.getStatus({ check: false, peer });
    sendJson(res, 200, status);
  }, { domain: 'plugins' });

  router.post('/system/plugin-updates/apply', async (req, res, { peer }) => {
    if (!pluginAutoUpdater) {
      throw new GbridgeError(501, 'gbridge/unsupported', 'plugin auto-updater is not mounted');
    }
    const body = await readJsonBody(req);
    const target = ['all', 'bridge', 'plugins'].includes(body.target) ? body.target : 'all';
    const names = Array.isArray(body.names) ? body.names : null;
    const force = Boolean(body.force);
    const applied = await pluginAutoUpdater.applyUpdates({
      target,
      names,
      force,
      detachBridgeSwap: true,
      peer,
    });
    CLIENT_UI_INSPECT_CACHE.clear();
    invalidateShortCache('pluginManager/listBundles', 'settings/describe', 'session/modelCatalog', 'agentPresets/list');
    sendJson(res, applied?.bridge?.scheduled ? 202 : 200, applied);
  }, { domain: 'plugins' });

  router.get('/cordis/dynamic', async (_req, res, { peer }) => {
    const inventory = await gateway.call('dynamicCordisRunner/inventory', {}, { peer });
    sendJson(res, 200, { v: 1, inventory });
  }, { domain: 'plugins' });

  router.post('/cordis/dynamic/:id/:action', async (req, res, { params, peer }) => {
    const action = String(params.action || '').trim().toLowerCase();
    const map = {
      stop: 'dynamicCordisRunner/stopFromPanel',
      undefine: 'dynamicCordisRunner/undefineFromPanel',
      run: 'dynamicCordisRunner/runHostHalf',
      start: 'dynamicCordisRunner/runHostHalf',
    };
    const ep = map[action];
    if (!ep) throw new GbridgeError(400, 'gbridge/validation_error', `unsupported cordis action "${params.action}"`);
    if (!gateway.has(ep)) {
      throw new GbridgeError(400, 'gbridge/unsupported', `当前 DSH 宿主机未暴露动态模块操作 "${action}"`);
    }
    const body = await readJsonBody(req);
    let agentId = body.agentId ? String(body.agentId) : null;
    let invHit = null;
    if (gateway.has('dynamicCordisRunner/inventory')) {
      const inv = await gateway.call('dynamicCordisRunner/inventory', {}, { peer }).catch(() => []);
      const list = Array.isArray(inv) ? inv : (inv?.items ?? inv?.plugins ?? []);
      invHit = list.find((it) => String(it?.pluginId ?? it?.id ?? '') === params.id) ?? null;
      if (!agentId && invHit?.agentId) agentId = String(invHit.agentId);
    }
    if (ep === 'dynamicCordisRunner/runHostHalf') {
      const packageId = String(
        body.packageId ?? invHit?.latestPackageId ?? invHit?.currentPackageId ?? invHit?.packageId ?? '',
      ).trim();
      const mode = body.mode === 'update'
        ? 'update'
        : ((invHit?.currentPackageId && invHit?.latestPackageId && invHit.currentPackageId !== invHit.latestPackageId)
            ? 'update'
            : 'run');
      const result = await gateway.call(ep, {
        agentId: agentId || '',
        pluginId: params.id,
        packageId,
        mode,
        requestId: body.requestId ?? null,
        approveFutureVersions: Boolean(body.approveFutureVersions),
      }, { peer });
      sendJson(res, 200, { v: 1, result });
      return;
    }
    const result = await gateway.call(ep, {
      pluginId: params.id,
      ...(agentId ? { agentId } : {}),
    }, { peer });
    sendJson(res, 200, { v: 1, result });
  }, { domain: 'plugins' });

  // ---------------- Settings (Schemastery), Dynamic Manifest & Agent Presets ----------------
  router.get('/settings/schema', async (_req, res, { peer, searchParams }) => {
    const read = () => gateway.call('settings/describe', {}, { peer });
    const fresh = searchParams.get('fresh') === 'true';
    const description = fresh ? await read() : await callCoalesced('settings/describe', read);
    sendJson(res, 200, { v: 1, description, ...(fresh ? { fresh: true } : {}) });
  }, { domain: 'settings' });

  router.get('/settings/manifest', async (_req, res, { peer }) => {
    // Run catalog reads in parallel.
    const [descRes, webProvRes, presetsRes, permsRes, bundlesRes] = await Promise.allSettled([
      gateway.has('settings/describe')
        ? callCoalesced('settings/describe', () => gateway.call('settings/describe', {}, { peer }))
        : null,
      gateway.has('web/listProviders') ? gateway.call('web/listProviders', {}, { peer }) : null,
      gateway.has('agentPresets/list')
        ? (async () => {
            const { ensurePresetsReady } = await loadPresetManager();
            await ensurePresetsReady({ ctx, gateway, hub, peer, logger: ctx?.logger });
            return callCoalesced('agentPresets/list', async () => {
              const val = await gateway.call('agentPresets/list', {}, { peer });
              const items = Array.isArray(val) ? val : (val?.presets ?? []);
              if (items.length === 0) {
                // Never pin an empty startup roster in cache.
                queueMicrotask(() => invalidateShortCache('agentPresets/list'));
              }
              return val;
            });
          })()
        : null,
      gateway.has('permissionPresets/catalog')
        ? callCoalesced('permissionPresets/catalog', () => gateway.call('permissionPresets/catalog', {}, { peer }))
        : null,
      gateway.has('pluginManager/listBundles')
        ? callCoalesced('pluginManager/listBundles', () => gateway.call('pluginManager/listBundles', {}, { peer }))
        : null,
    ]);

    const desc = descRes.status === 'fulfilled' ? descRes.value : null;
    const allNamespaces = Array.isArray(desc?.namespaces) ? desc.namespaces : [];
    const nsNames = allNamespaces.map((n) => String(n?.ns || '')).filter(Boolean);
    const nsSet = new Set(nsNames);

    const WEB_PROVIDER_META = {
      'deepseek-official': {
        label: 'DeepSeek 官方联网搜索',
        description: '使用 DeepSeek 官方账号或 API Key 的内置搜索能力，不单独按次计费。',
      },
      'deepseek-search-api': {
        label: 'DeepSeek Search API',
        description: '调用独立搜索 API 接口，按实际请求计费并支持 QPS 速率控制。',
      },
      commandcode: {
        label: 'CommandCode 聚合搜索',
        description: '通过 CommandCode 渠道提供高速联网搜索能力，适合代码与技术文档检索。',
      },
      'deepseek-fetch-api': {
        label: 'DeepSeek 网页抓取 API',
        description: '支持动态渲染网页与 PDF 解析，需消耗对应 API 额度（不可访问本机内网）。',
      },
      http: {
        label: '直连 HTTP 抓取（免费）',
        description: '直接由本机 HTTP 客户端拉取静态网页内容，支持内网与本机地址，免费无额度消耗。',
      },
    };
    const webProv = webProvRes.status === 'fulfilled' ? webProvRes.value : null;
    const normalizeWebOpts = (list) => (Array.isArray(list) ? list : []).map((p) => {
      const id = String(p?.id ?? p?.name ?? '');
      const meta = WEB_PROVIDER_META[id];
      const rawLabel = pickLocalizedText(p?.title ?? p?.name, '');
      const rawDesc = pickLocalizedText(p?.description, '');
      const label = (rawLabel && rawLabel !== id) ? rawLabel : (meta?.label || id);
      const description = rawDesc || meta?.description || '';
      return { value: id, label, description };
    }).filter((o) => o.value);

    const searchProviders = normalizeWebOpts(webProv?.search);
    const fetchProviders = normalizeWebOpts(webProv?.fetch);

    const rawPerms = permsRes.status === 'fulfilled' ? permsRes.value : null;
    const permissionOptions = (Array.isArray(rawPerms?.options) ? rawPerms.options : []).map((o) => ({
      value: String(o?.value ?? ''),
      label: String(o?.name ?? o?.value ?? ''),
    })).filter((o) => o.value);
    const defaultPermissionOptions = (
      Array.isArray(rawPerms?.defaultOptions) ? rawPerms.defaultOptions : (Array.isArray(rawPerms?.options) ? rawPerms.options : [])
    ).map((o) => ({
      value: String(o?.value ?? ''),
      label: String(o?.name ?? o?.value ?? ''),
    })).filter((o) => o.value && o.value !== 'auto');

    const rawPresetsWrap = presetsRes.status === 'fulfilled' ? presetsRes.value : null;
    const rawPresets = Array.isArray(rawPresetsWrap) ? rawPresetsWrap : (rawPresetsWrap?.presets ?? []);
    const presetOptions = (Array.isArray(rawPresets) ? rawPresets : []).map((p) => ({
      value: String(p?.id ?? ''),
      label: String(p?.title ?? p?.name ?? p?.id ?? ''),
      description: String(p?.description ?? ''),
    })).filter((o) => o.value);

    const bundles = bundlesRes.status === 'fulfilled' && Array.isArray(bundlesRes.value) ? bundlesRes.value : [];
    const customNamespaces = nsNames.filter((n) => !KNOWN_NS_SET.has(n));

    // Build dynamic settings sections.
    const sections = [];
    if (gateway.has('account/getState') || nsSet.has('ui-settings-account')) {
      sections.push({
        id: 'account',
        group: 'dsh',
        title: '账号与余额',
        subtitle: 'DeepSeek 官方登录、额度与 API 凭据',
        icon: 'person',
        order: 10,
        namespaces: ['ui-settings-account'].filter((n) => nsSet.has(n)),
      });
    }
    const generalNs = BUILTIN_SECTION_NAMESPACES.general.filter((n) => nsSet.has(n));
    if (generalNs.length > 0 || permissionOptions.length > 0 || presetOptions.length > 0) {
      sections.push({
        id: 'general',
        group: 'dsh',
        title: '通用与对话',
        subtitle: '对话展示密度、回车行为、权限预设、角色与日志上传',
        icon: 'chat',
        order: 20,
        namespaces: generalNs,
      });
    }
    const modelNs = [
      ...BUILTIN_SECTION_NAMESPACES.models.filter((n) => nsSet.has(n)),
      ...customNamespaces.filter((n) => n.startsWith('llm-')),
    ];
    if (modelNs.length > 0 || modelCatalogEndpoint(gateway)) {
      sections.push({
        id: 'models',
        group: 'dsh',
        title: '模型与渠道',
        subtitle: '默认模型、推理深度、官方与自定义渠道配置',
        icon: 'sparkles',
        order: 30,
        namespaces: modelNs,
      });
    }
    const webNs = [
      ...BUILTIN_SECTION_NAMESPACES['web-search'].filter((n) => nsSet.has(n)),
      ...customNamespaces.filter((n) => n.startsWith('web-')),
    ];
    if (webNs.length > 0 || searchProviders.length > 0 || fetchProviders.length > 0) {
      sections.push({
        id: 'web-search',
        group: 'dsh-capabilities',
        title: '联网搜索与抓取',
        subtitle: '搜索与网页抓取提供方、计费模式与速率限制',
        icon: 'globe',
        order: 40,
        namespaces: webNs,
      });
    }
    const agentNs = BUILTIN_SECTION_NAMESPACES['agent-runtime'].filter((n) => nsSet.has(n));
    if (agentNs.length > 0) {
      sections.push({
        id: 'agent-runtime',
        group: 'dsh-capabilities',
        title: '智能体与终端',
        subtitle: '子智能体层级与选模、并发工具上限、Shell 超时与输出',
        icon: 'cpu',
        order: 50,
        namespaces: agentNs,
      });
    }
    const mcpNs = BUILTIN_SECTION_NAMESPACES.mcp.filter((n) => nsSet.has(n));
    if (mcpNs.length > 0 || gateway.has('mcpManager/watch')) {
      sections.push({
        id: 'mcp',
        group: 'dsh-capabilities',
        title: 'MCP 工具服务',
        subtitle: '配置 stdio / HTTP MCP 服务器并实时探测连接状态',
        icon: 'antenna',
        order: 60,
        namespaces: mcpNs,
      });
    }
    const thirdPartyNs = customNamespaces.filter((n) => !n.startsWith('llm-') && !n.startsWith('web-'));
    sections.push({
      id: 'plugins',
      group: 'dsh-capabilities',
      title: '插件与扩展',
      subtitle: thirdPartyNs.length > 0
        ? `已安装 ${bundles.length} 个扩展 · ${thirdPartyNs.length} 组自定义插件配置`
        : '管理已安装插件、浏览市场与动态 Cordis 模块',
      icon: 'stack',
      order: 70,
      namespaces: thirdPartyNs,
    });

    sendJson(res, 200, {
      v: 1,
      writable: desc?.writable !== false,
      sections,
      dynamicOptions: {
        'web.searchProvider': searchProviders,
        'web.fetchProvider': fetchProviders,
        'permission.defaultPreset': defaultPermissionOptions,
        'permissionPresets': permissionOptions,
        'agent-preset-registry.selectedDefault': presetOptions,
      },
      namespacesCount: nsNames.length,
    });
  }, { domain: 'settings' });

  router.get('/system/check-update', async (_req, res) => {
    sendJson(res, 200, await checkDshRegistryUpdate(detectDshVersion(ctx)));
  }, { domain: 'meta' });

  router.patch('/settings', async (req, res, { peer }) => {
    const body = await readJsonBody(req);
    const ns = body.ns ?? body.namespace;
    let ep;
    let args;
    if (Array.isArray(body.ops) && gateway.has('settings/mutate')) {
      ep = 'settings/mutate';
      args = {
        ns,
        ops: body.ops,
        ...(body.expectedRevision !== undefined ? { expectedRevision: body.expectedRevision } : {}),
      };
    } else if (body.section !== undefined && gateway.has('settings/replace')) {
      ep = 'settings/replace';
      args = {
        ns,
        section: body.section,
        ...(body.expectedRevision !== undefined ? { expectedRevision: body.expectedRevision } : {}),
      };
    } else if (gateway.has('settings/update')) {
      ep = 'settings/update';
      args = {
        ns,
        patch: body.patch ?? body.value ?? {},
        ...(body.expectedRevision !== undefined ? { expectedRevision: body.expectedRevision } : {}),
      };
    } else {
      ep = 'settings/mutate';
      args = {
        ns,
        ops: patchToSettingsOps(body.patch ?? body.value ?? {}),
        ...(body.expectedRevision !== undefined ? { expectedRevision: body.expectedRevision } : {}),
      };
    }
    try {
      const result = await gateway.call(ep, args, { peer });
      invalidateShortCache('settings/describe', 'session/modelCatalog', 'agentPresets/list', 'permissionPresets/catalog');
      sendJson(res, 200, { v: 1, result });
    } catch (err) {
      // Retry mutate/update once without stale expectedRevision (keep strict conflict for replace).
      const upCode = String(err?.details?.upstreamCode || err?.code || '').toLowerCase();
      const msg = String(err?.message || '').toLowerCase();
      const isConflict =
        (err?.status === 409 ||
          upCode.includes('settings/conflict') ||
          upCode.includes('settings_conflict') ||
          msg.includes('changed since it was read')) &&
        args &&
        args.expectedRevision !== undefined &&
        (ep === 'settings/mutate' || ep === 'settings/update');
      if (!isConflict) throw err;
      const retryArgs = { ...args };
      delete retryArgs.expectedRevision;
      const result = await gateway.call(ep, retryArgs, { peer });
      invalidateShortCache('settings/describe', 'session/modelCatalog', 'agentPresets/list', 'permissionPresets/catalog');
      sendJson(res, 200, { v: 1, result, conflictRecovered: true });
    }
  }, { domain: 'settings' });

  router.get('/presets', async (_req, res, { peer }) => {
    const { ensurePresetsReady, listPresetsEnriched } = await loadPresetManager();
    await ensurePresetsReady({ ctx, gateway, hub, peer, logger: ctx?.logger });
    const enriched = await listPresetsEnriched({ ctx, gateway, peer });
    sendJson(res, 200, { v: 1, presets: enriched, selectedDefault: enriched.selectedDefault });
  }, { domain: 'settings' });

  router.post('/presets/import', async (req, res, { peer }) => {
    const body = await readJsonBody(req, 24 * 1024 * 1024);
    const { ensurePresetsReady, importPresetPackage } = await loadPresetManager();
    await ensurePresetsReady({ ctx, gateway, hub, peer, logger: ctx?.logger });
    const result = await importPresetPackage({ ctx, gateway, hub, peer, body });
    invalidateShortCache('agentPresets/list', 'pluginManager/listBundles', 'settings/describe');
    sendJson(res, 201, { v: 1, ...result });
  }, { domain: 'settings' });

  router.post('/presets', async (req, res, { peer }) => {
    const body = await readJsonBody(req, 10 * 1024 * 1024);
    const { createLocalPreset, ensurePresetsReady } = await loadPresetManager();
    await ensurePresetsReady({ ctx, gateway, hub, peer, logger: ctx?.logger });
    const result = await createLocalPreset({ ctx, gateway, hub, peer, body });
    invalidateShortCache('agentPresets/list', 'pluginManager/listBundles', 'settings/describe');
    sendJson(res, 201, { v: 1, ...result });
  }, { domain: 'settings' });

  router.post('/presets/select', async (req, res, { peer, searchParams }) => {
    const body = await readJsonBody(req);
    // Locked-session fallback writes host default; block ephemeral sessions.
    if (searchParams?.get('ephemeral') === 'true' || body.ephemeral === true ||
        body.ephemeralLease != null ||
        [body.sessionId, body.agentId].some(id => id && ephemeralSessions?.isEphemeralSession?.(String(id)))) {
      throw new GbridgeError(409, 'gbridge/ephemeral_preset_locked',
        '临时聊天只能在发送首条消息前选择角色，未更改默认角色。');
    }
    const agentPreset = String(body.agentPreset ?? body.preset ?? body.id ?? '').trim();
    if (!agentPreset) {
      throw new GbridgeError(400, 'gbridge/validation_error', 'agentPreset is required');
    }
    const { ensurePresetsReady } = await loadPresetManager();
    await ensurePresetsReady({ ctx, gateway, hub, peer, logger: ctx?.logger });
    const agentId = body.agentId ?? body.sessionId;
    if (agentId && gateway.has('agentPresets/select')) {
      try {
        const result = await gateway.call('agentPresets/select', {
          agentId: String(agentId),
          agentPreset,
        }, { peer });
        invalidateShortCache('agentPresets/list', 'settings/describe');
        sendJson(res, 200, { v: 1, scope: 'session', agentPreset, result });
        return;
      } catch (err) {
        const msg = String(err?.message || '');
        const upCode = String(err?.details?.upstreamCode || '');
        const isLocked = upCode === 'agent-preset/locked' || msg.includes('already started');
        if (!isLocked || (!gateway.has('settings/update') && !gateway.has('settings/mutate'))) throw err;
        const result = await writeSettingsPatch(gateway, 'agent-preset-registry', { selectedDefault: agentPreset }, { peer });
        invalidateShortCache('agentPresets/list', 'settings/describe');
        if (hub && typeof hub.publish === 'function') {
          hub.publish('host', 'presets.changed', { action: 'default', presetId: agentPreset });
        }
        sendJson(res, 200, { v: 1, scope: 'default', lockedSession: true, agentPreset, result });
        return;
      }
    }
    if (gateway.has('settings/update') || gateway.has('settings/mutate')) {
      const result = await writeSettingsPatch(gateway, 'agent-preset-registry', { selectedDefault: agentPreset }, { peer });
      invalidateShortCache('agentPresets/list', 'settings/describe');
      if (hub && typeof hub.publish === 'function') {
        hub.publish('host', 'presets.changed', { action: 'default', presetId: agentPreset });
      }
      sendJson(res, 200, { v: 1, scope: 'default', agentPreset, result });
      return;
    }
    throw new GbridgeError(400, 'gbridge/validation_error', 'sessionId is required to select an agent preset');
  }, { domain: 'settings' });

  router.get('/presets/export-all', async (_req, res, { peer }) => {
    const { ensurePresetsReady, exportAllPresetsZip } = await loadPresetManager();
    await ensurePresetsReady({ ctx, gateway, hub, peer, logger: ctx?.logger });
    const exported = await exportAllPresetsZip({ ctx, gateway, peer });
    const safeName = exported.filename.replace(/["\\\r\n]/g, '_');
    sendBinary(res, 200, exported.buffer, 'application/zip', {
      'content-disposition': `attachment; filename="${safeName}"`,
    });
  }, { domain: 'settings' });

  router.get('/presets/:id/export', async (_req, res, { params, searchParams, peer }) => {
    const { ensurePresetsReady, exportPresetYaml, exportPresetZip } = await loadPresetManager();
    await ensurePresetsReady({ ctx, gateway, hub, peer, logger: ctx?.logger });
    if (searchParams.get('format') === 'yaml') {
      const yamlPayload = await exportPresetYaml({ ctx, gateway, peer, presetId: params.id });
      sendJson(res, 200, { v: 1, ...yamlPayload });
      return;
    }
    const exported = await exportPresetZip({ ctx, gateway, peer, presetId: params.id });
    const safeName = exported.filename.replace(/["\\\r\n]/g, '_');
    sendBinary(res, 200, exported.buffer, 'application/zip', {
      'content-disposition': `attachment; filename="${safeName}"`,
    });
  }, { domain: 'settings' });

  router.get('/presets/:id', async (_req, res, { params, peer }) => {
    const { ensurePresetsReady, readPresetEnriched } = await loadPresetManager();
    await ensurePresetsReady({ ctx, gateway, hub, peer, logger: ctx?.logger });
    const preset = await readPresetEnriched({ ctx, gateway, peer, presetId: params.id });
    sendJson(res, 200, { v: 1, preset });
  }, { domain: 'settings' });

  router.put('/presets/:id', async (req, res, { params, peer }) => {
    const body = await readJsonBody(req, 10 * 1024 * 1024);
    const { ensurePresetsReady, updateLocalPreset } = await loadPresetManager();
    await ensurePresetsReady({ ctx, gateway, hub, peer, logger: ctx?.logger });
    const result = await updateLocalPreset({ ctx, gateway, hub, peer, presetId: params.id, body });
    invalidateShortCache('agentPresets/list', 'pluginManager/listBundles', 'settings/describe');
    sendJson(res, 200, { v: 1, ...result });
  }, { domain: 'settings' });

  router.delete('/presets/:id', async (_req, res, { params, peer }) => {
    const { deleteLocalPreset, ensurePresetsReady } = await loadPresetManager();
    await ensurePresetsReady({ ctx, gateway, hub, peer, logger: ctx?.logger });
    const result = await deleteLocalPreset({ ctx, gateway, hub, peer, presetId: params.id });
    invalidateShortCache('agentPresets/list', 'pluginManager/listBundles', 'settings/describe');
    sendJson(res, 200, { v: 1, ...result });
  }, { domain: 'settings' });

  // ---------------- Experimental (CoT Translation & Speech) ----------------
  router.post('/tools/translate-cot', async (req, res, { peer }) => {
    const body = await readJsonBody(req);
    const result = await gateway.call('cotTranslation/translate', {
      text: String(body.text ?? ''),
      targetLanguage: String(body.targetLanguage ?? body.targetLang ?? 'zh-CN'),
    }, { peer });
    sendJson(res, 200, { v: 1, result });
  }, { domain: 'experimental' });

  router.get('/speech/catalog', async (_req, res, { peer }) => {
    const catalog = await gateway.call('speech/catalog', {}, { peer });
    sendJson(res, 200, { v: 1, catalog });
  }, { domain: 'experimental' });

  router.get('/speech/config', async (_req, res, { peer }) => {
    if (!gateway.has('speech/catalog')) {
      sendJson(res, 200, { v: 1, available: false, configured: false, catalog: null });
      return;
    }
    const catalog = await gateway.call('speech/catalog', {}, { peer }).catch(() => null);
    const selectedId = catalog?.selection?.providerId;
    const configured = Boolean(
      catalog?.configured ||
      (selectedId && Array.isArray(catalog?.providers) &&
        catalog.providers.some((p) => p?.id === selectedId && (p?.preparation?.phase === 'ready' || p?.ready === true))),
    );
    sendJson(res, 200, { v: 1, available: Boolean(catalog), configured, catalog });
  }, { domain: 'experimental' });

  router.put('/speech/config', async (req, res, { peer }) => {
    const body = await readJsonBody(req);
    const patch = isPlainObject(body?.patch) ? body.patch : body;
    const result = await gateway.call('speech/configure', { patch }, { peer });
    sendJson(res, 200, { v: 1, result });
  }, { domain: 'experimental' });

  router.post('/speech/transcribe', async (req, res, { peer }) => {
    const body = await readJsonBody(req, DEFAULT_MAX_UPLOAD_BYTES);
    const src = isPlainObject(body?.request) ? body.request : body;
    const reqPayload = {
      audioBase64: String(src?.audioBase64 ?? src?.audio ?? src?.data ?? ''),
      ...(typeof src?.providerId === 'string' && src.providerId.trim()
        ? { providerId: src.providerId.trim() }
        : {}),
      ...(typeof src?.language === 'string' && src.language.trim()
        ? { language: src.language.trim() }
        : {}),
    };
    const result = await gateway.call('speech/transcribe', { request: reqPayload }, { peer });
    sendJson(res, 200, { v: 1, result });
  }, { domain: 'experimental' });
}
