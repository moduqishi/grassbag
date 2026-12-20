import { createServer, request as httpRequest } from 'node:http';
import { connect as netConnect } from 'node:net';
import { chmodSync, existsSync, mkdirSync, readFileSync, renameSync, unlinkSync, writeFileSync } from 'node:fs';
import { writeFile } from 'node:fs/promises';
import { homedir, hostname, networkInterfaces } from 'node:os';
import { dirname, join } from 'node:path';
import { randomBytes, randomUUID } from 'node:crypto';
import {
  GbridgeError,
  Router,
  admitRequest,
  applyLoopbackCors,
  createWebAdmission,
  lanCookieNameForPort,
  parseUrl,
  readRawBody,
  safeEqualString,
  sendError,
  sendJson,
  signLanCookieValue,
  validateSameOriginRequest,
} from './http-util.js';
import { rejectUpgrade, upgradeWebSocket } from './ws-server.js';
import { GatewayAdapter } from './gateway.js';
import { SessionNormalizer } from './normalizer.js';
import { StreamHub } from './stream-hub.js';
import { SduiRegistry } from './sdui.js';
import { mountPhoneTools } from './phone-tools.js';
import { mountMiniAppTools } from './miniapp-tools.js';
import { mountTodoGuidance } from './todo-guidance.js';
import { buildQrPathData, encodeQrMatrix } from './qr-svg.js';
import { detectDshVersion, registerMetaDomain, resolveLocalWebServerInfo } from './domains/meta.js';
import {
  registerChatAndInteractionsDomain,
  repairAllBrokenAttachmentSymlinksAsync,
  repairBrokenAttachmentSymlinksForDigestAsync,
} from './domains/chat.js';
import { registerWorkspaceDomain } from './domains/workspace.js';
import { registerSystemDomain } from './domains/system.js';
import { EphemeralSessionManager } from './ephemeral-sessions.js';
import { createPluginAutoUpdater } from './plugin-auto-update.js';
import { ignoreCleanupError, logSuppressed } from './diagnostics.js';

let presetManagerModulePromise = null;
function loadPresetManager() {
  if (!presetManagerModulePromise) {
    presetManagerModulePromise = import('./preset-manager.js').catch((err) => {
      presetManagerModulePromise = null;
      throw err;
    });
  }
  return presetManagerModulePromise;
}

let pairingUiModulePromise = null;
function loadPairingUi() {
  if (!pairingUiModulePromise) {
    pairingUiModulePromise = import('./pairing-ui.js').catch((err) => {
      pairingUiModulePromise = null;
      throw err;
    });
  }
  return pairingUiModulePromise;
}

let mdnsModulePromise = null;
function loadMdnsModule() {
  if (!mdnsModulePromise) {
    mdnsModulePromise = import('./mdns.js').catch((err) => {
      mdnsModulePromise = null;
      throw err;
    });
  }
  return mdnsModulePromise;
}

let modelsDevModulePromise = null;
function loadModelsDevModule() {
  if (!modelsDevModulePromise) {
    modelsDevModulePromise = import('./models-dev.js').catch((err) => {
      modelsDevModulePromise = null;
      throw err;
    });
  }
  return modelsDevModulePromise;
}

const DISCOVER_WRAPPED_SYM = Symbol.for('grassbag.gbridge.llmDiscoverWrapped');

export const name = 'gbridge';
export const PREFIX = '/gbridge/v1';
export const STREAM_PATH = `${PREFIX}/stream`;
export const UI_PATH = '/gbridge/ui';
export const PAIRING_API_PATH = '/api/gbridge/pairing';
export const PRESETS_API_PATH = '/api/gbridge/presets';
export const MODELS_DEV_API_PATH = '/api/gbridge/models-dev';

const PKG_VERSION = JSON.parse(readFileSync(new URL('../package.json', import.meta.url), 'utf8')).version;

function buildHtmlSecurityHeaders({ scriptNonce = '', allowInlineStyle = false, redirectOnly = false } = {}) {
  const csp = redirectOnly
    ? "default-src 'none'; base-uri 'none'; object-src 'none'; frame-ancestors 'none'"
    : [
        "default-src 'self'",
        scriptNonce ? `script-src 'nonce-${scriptNonce}'` : "script-src 'none'",
        allowInlineStyle ? "style-src 'self' 'unsafe-inline'" : "style-src 'self'",
        "img-src 'self' data:",
        "connect-src 'self'",
        "form-action 'self'",
        "base-uri 'none'",
        "object-src 'none'",
        "frame-ancestors 'none'",
      ].join('; ');
  return {
    'content-security-policy': csp,
    'x-frame-options': 'DENY',
    'x-content-type-options': 'nosniff',
    'referrer-policy': 'no-referrer',
  };
}

// Latch Android container secrets once in module-private memory before scrubbing `process.env`.
// Prefer one-time `0600` `GBRIDGE_SECRETS_FILE` (unlinked immediately after read) so `/proc/<pid>/environ`
// never exposes privileged bearer tokens to same-UID child/terminal processes.
const SECRETS_GLOBAL_SYM = Symbol.for('grassbag.gbridge.secrets');
const latchedAndroidEnv = (() => {
  const cached = globalThis[SECRETS_GLOBAL_SYM];
  let token = process.env.GBRIDGE_TOKEN || cached?.token || undefined;
  let phoneToken = process.env.GBRIDGE_PHONE_TOKEN || cached?.phoneToken || undefined;
  const secretsFile = process.env.GBRIDGE_SECRETS_FILE || undefined;
  if (secretsFile) {
    try {
      const raw = readFileSync(secretsFile, 'utf8');
      const parsed = JSON.parse(raw);
      if (typeof parsed?.token === 'string' && parsed.token.trim()) token = parsed.token.trim();
      if (typeof parsed?.phoneToken === 'string' && parsed.phoneToken.trim()) phoneToken = parsed.phoneToken.trim();
    } catch (err) {
      logSuppressed(console, 'boot', err, { detail: 'failed to read GBRIDGE_SECRETS_FILE' });
    }
    try { unlinkSync(secretsFile); } catch (err) { ignoreCleanupError(err); }
    delete process.env.GBRIDGE_SECRETS_FILE;
  }
  const env = {
    token,
    unixSocket: process.env.GBRIDGE_UNIX_SOCKET || cached?.unixSocket || undefined,
    phoneSocket: process.env.GBRIDGE_PHONE_SOCKET || cached?.phoneSocket || undefined,
    phoneToken,
    pidFile: process.env.GBRIDGE_PID_FILE || cached?.pidFile || undefined,
    isLocalAndroid: process.env.GBRIDGE_LOCAL_ANDROID === '1' || Boolean(cached?.isLocalAndroid),
  };
  try {
    Object.defineProperty(globalThis, SECRETS_GLOBAL_SYM, {
      value: Object.freeze({ ...env }),
      enumerable: false,
      configurable: true,
      writable: false,
    });
  } catch (err) {
    ignoreCleanupError(err);
  }
  return env;
})();
if (latchedAndroidEnv.unixSocket) {
  delete process.env.GBRIDGE_TOKEN;
  delete process.env.GBRIDGE_PHONE_TOKEN;
}

const LISTENER_REGISTRY_SYM = Symbol.for('grassbag.gbridge.listenerRegistry');
const sharedListenerRegistry = (globalThis[LISTENER_REGISTRY_SYM] ??= {
  activeUdsListeners: new Map(),
  activeLanListeners: new Map(),
  udsGen: 0,
  lanGen: 0,
  pidGen: 0,
});
const activeUdsListeners = sharedListenerRegistry.activeUdsListeners;
const activeLanListeners = sharedListenerRegistry.activeLanListeners;
const nextUdsGen = () => ++sharedListenerRegistry.udsGen;
const nextLanGen = () => ++sharedListenerRegistry.lanGen;
const nextPidGen = () => ++sharedListenerRegistry.pidGen;

function isLoopbackHost(rawHost) {
  const h = String(rawHost || '').trim().toLowerCase().replace(/^\[|\]$/g, '');
  if (!h) return true;
  return h === 'localhost' ||
    h.endsWith('.localhost') ||
    h === '::1' ||
    h === '0:0:0:0:0:0:0:1' ||
    h.startsWith('127.') ||
    h.startsWith('::ffff:127.');
}

function getLanTokenFilePath() {
  const dshHome = process.env.DSH_HOME || join(homedir(), '.dsh');
  return {
    dshHome,
    tokenFile: join(dshHome, 'gbridge-lan-token'),
    runtimeFile: join(dshHome, 'gbridge-runtime.json'),
  };
}

function writeLanRuntimeDescriptor({ host, port, surface, bridgeVersion, dshVersion }) {
  if (!Number.isInteger(port) || port <= 0) return;
  const { dshHome, runtimeFile } = getLanTokenFilePath();
  let tmp = '';
  try {
    mkdirSync(dshHome, { recursive: true, mode: 0o700 });
    const payload = JSON.stringify({
      v: 1,
      pid: process.pid,
      host: host || '0.0.0.0',
      port,
      surface: surface || 'desktop',
      bridgeVersion: bridgeVersion || '',
      dshVersion: dshVersion || '',
      hostName: hostname(),
      updatedAt: Date.now(),
    });
    tmp = `${runtimeFile}.tmp.${process.pid}.${Math.random().toString(16).slice(2)}`;
    writeFileSync(tmp, `${payload}\n`, { mode: 0o600 });
    renameSync(tmp, runtimeFile);
  } catch (err) {
    if (tmp) {
      try { unlinkSync(tmp); } catch (cleanupErr) { ignoreCleanupError(cleanupErr); }
    }
    logSuppressed(console, 'lan-runtime', err, { level: 'debug', detail: 'failed to write gbridge-runtime.json' });
  }
}

function cleanupLanRuntimeDescriptor(expectedPort) {
  const { runtimeFile } = getLanTokenFilePath();
  try {
    if (!existsSync(runtimeFile)) return;
    const raw = JSON.parse(readFileSync(runtimeFile, 'utf8'));
    if (raw && raw.pid === process.pid && (!expectedPort || raw.port === expectedPort)) {
      unlinkSync(runtimeFile);
    }
  } catch (err) {
    ignoreCleanupError(err);
  }
}

function resolveOrCreateLanToken(explicitToken) {
  if (typeof explicitToken === 'string' && explicitToken.trim().length >= 8) {
    return explicitToken.trim();
  }
  const { dshHome, tokenFile } = getLanTokenFilePath();
  try {
    if (existsSync(tokenFile)) {
      const saved = readFileSync(tokenFile, 'utf8').trim();
      if (saved.length >= 12) return saved;
    }
    mkdirSync(dshHome, { recursive: true, mode: 0o700 });
    const fresh = randomBytes(18).toString('base64url');
    const tmp = `${tokenFile}.tmp.${process.pid}.${Math.random().toString(16).slice(2)}`;
    writeFileSync(tmp, `${fresh}\n`, { mode: 0o600 });
    renameSync(tmp, tokenFile);
    return fresh;
  } catch {
    return randomBytes(18).toString('base64url');
  }
}

function persistRotatedLanToken() {
  const fresh = randomBytes(18).toString('base64url');
  const { dshHome, tokenFile } = getLanTokenFilePath();
  let tmp = '';
  try {
    mkdirSync(dshHome, { recursive: true, mode: 0o700 });
    tmp = `${tokenFile}.tmp.${process.pid}.${Math.random().toString(16).slice(2)}`;
    writeFileSync(tmp, `${fresh}\n`, { mode: 0o600 });
    renameSync(tmp, tokenFile);
  } catch (err) {
    if (tmp) {
      try { unlinkSync(tmp); } catch (cleanupErr) { ignoreCleanupError(cleanupErr); }
    }
    logSuppressed(console, 'lan-auth', err, { detail: 'failed to persist rotated LAN token' });
  }
  return fresh;
}

const IFACE_CACHE_TTL_MS = 4000;
let cachedReachableIfaces = null;
let cachedReachableIfacesAt = 0;

/**
 * Enumerate reachable LAN & Tailscale IPv4 addresses sorted by recommendation priority.
 * Cached briefly (`4s`) so periodic pairing status polls never hammer `os.networkInterfaces()`.
 */
export function listReachableNetworkInterfaces({ refresh = false } = {}) {
  const now = Date.now();
  if (!refresh && cachedReachableIfaces && now - cachedReachableIfacesAt <= IFACE_CACHE_TTL_MS) {
    return cachedReachableIfaces;
  }
  const lan = [];
  const tailscale = [];
  const other = [];
  const skipIfaceRe = /^(docker|br-|veth|virbr|vmnet|lo|awdl|llw|anpi|bridge)/i;
  const seen = new Set();
  try {
    const ifaces = networkInterfaces();
    for (const [ifaceName, addrs] of Object.entries(ifaces)) {
      if (skipIfaceRe.test(ifaceName)) continue;
      for (const a of addrs || []) {
        if (!a || a.family !== 'IPv4' || a.internal || !a.address) continue;
        const ip = a.address;
        if (seen.has(ip) || ip.startsWith('169.254.') || ip.startsWith('127.')) continue;
        seen.add(ip);
        const isTailscale = /^100\.(6[4-9]|[7-9]\d|1[01]\d|12[0-7])\./.test(ip) || /^tailscale/i.test(ifaceName);
        const isPrivate = ip.startsWith('192.168.') || ip.startsWith('10.') || /^172\.(1[6-9]|2\d|3[01])\./.test(ip);
        if (isTailscale) {
          tailscale.push({ iface: ifaceName, ip, label: 'Tailscale', kind: 'tailscale' });
        } else if (isPrivate) {
          const isWifi = /^(en0|wlan|wi-fi|wifi|wlp)/i.test(ifaceName);
          lan.push({ iface: ifaceName, ip, label: isWifi ? 'Wi-Fi 局域网' : '局域网', kind: 'lan' });
        } else if (!/^(utun|tun|tap|wg)/i.test(ifaceName)) {
          other.push({ iface: ifaceName, ip, label: ifaceName, kind: 'other' });
        }
      }
    }
  } catch (err) {
    logSuppressed(console, 'network', err, { detail: 'networkInterfaces() enumeration failed' });
  }
  const combined = [...lan, ...tailscale, ...other];
  const result = combined.map((item, idx) => ({ ...item, recommended: idx === 0 }));
  cachedReachableIfaces = result;
  cachedReachableIfacesAt = now;
  return result;
}

function inspectWebServerBinding(ctx) {
  const info = resolveLocalWebServerInfo(ctx);
  const conn = typeof ctx?.get === 'function' ? ctx.get('connection') : ctx?.connection;
  const rawHost = info.rawHost || info.host || null;
  const loopback = isLoopbackHost(rawHost);
  const allowsRemote = Boolean(conn?.allowsRemoteAuthorities);
  return {
    available: info.available,
    host: rawHost || '127.0.0.1',
    port: info.port,
    isLoopback: loopback,
    allowsRemote,
    isRemotelyReachable: Boolean(info.available && info.port && (!loopback || allowsRemote)),
  };
}

function destroyLanProxiedSockets(curEntry) {
  if (!curEntry?.proxiedSockets) return;
  for (const sock of curEntry.proxiedSockets) {
    try { sock.destroy(); } catch (err) { ignoreCleanupError(err); }
  }
  curEntry.proxiedSockets.clear();
}

export async function ensureUpstreamDshCookie(curEntry, ctx, wsInfo, { forceRefresh = false, timeoutMs = 2500 } = {}) {
  if (!wsInfo?.port) return '';
  const cache = curEntry.upstreamCookies ?? (curEntry.upstreamCookies = new Map());
  const cached = cache.get(wsInfo.port);
  if (!forceRefresh && cached && Date.now() - cached.fetchedAt < 10 * 60_000) {
    return cached.cookieHeader;
  }
  const conn = typeof ctx?.get === 'function' ? ctx.get('connection') : ctx?.connection;
  if (typeof conn?.authenticatedUrl !== 'function') {
    cache.set(wsInfo.port, { cookieHeader: '', fetchedAt: Date.now() });
    return '';
  }
  let authedUrl;
  try {
    authedUrl = new URL(String(conn.authenticatedUrl(`http://127.0.0.1:${wsInfo.port}/`)));
  } catch {
    return '';
  }
  const cookieHeader = await new Promise((resolve) => {
    let settled = false;
    const done = (val) => {
      if (settled) return;
      settled = true;
      resolve(val);
    };
    const req = httpRequest(
      {
        host: '127.0.0.1',
        port: wsInfo.port,
        method: 'GET',
        path: `${authedUrl.pathname}${authedUrl.search}`,
        headers: {
          host: `127.0.0.1:${wsInfo.port}`,
          connection: 'close',
        },
        timeout: timeoutMs,
      },
      (res) => {
        const rawSet = res.headers['set-cookie'];
        const list = Array.isArray(rawSet) ? rawSet : (typeof rawSet === 'string' ? [rawSet] : []);
        const pairs = [];
        for (const item of list) {
          const pair = String(item || '').split(';')[0]?.trim();
          if (pair && pair.includes('=')) pairs.push(pair);
        }
        res.resume();
        done(pairs.join('; '));
      },
    );
    req.on('timeout', () => {
      req.destroy();
      done('');
    });
    req.on('error', () => done(''));
    req.on('close', () => done(''));
    req.end();
  });
  if (cookieHeader) {
    cache.set(wsInfo.port, { cookieHeader, fetchedAt: Date.now() });
  } else if (forceRefresh) {
    cache.delete(wsInfo.port);
  }
  return cookieHeader;
}

const RFC7230_TOKEN_RE = /^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$/;
const UNSAFE_HEADER_CTRL_RE = /[\x00-\x08\x0a-\x1f\x7f]/;
const ANY_CTRL_RE = /[\x00-\x1f\x7f]/;
const URI_SCHEME_RE = /^[A-Za-z][A-Za-z0-9+.-]*:/;

const STRIPPED_UPSTREAM_HEADERS = new Set([
  'authorization',
  'cookie',
  'host',
  // Hop-by-hop headers (RFC 7230 / RFC 9110)
  'connection',
  'keep-alive',
  'proxy-authenticate',
  'proxy-authorization',
  'proxy-connection',
  'te',
  'trailer',
  'trailers',
  'transfer-encoding',
  'upgrade',
  // Forged forwarding / proxy identity headers
  'forwarded',
  'x-forwarded-for',
  'x-forwarded-host',
  'x-forwarded-proto',
  'x-forwarded-port',
  'x-forwarded-prefix',
  'x-real-ip',
  'via',
  'client-ip',
  'true-client-ip',
  'cf-connecting-ip',
]);

function isValidHeaderName(name) {
  return typeof name === 'string' && name.length > 0 && RFC7230_TOKEN_RE.test(name);
}

function sanitizeHeaderValue(value) {
  if (Array.isArray(value)) {
    const clean = [];
    for (const item of value) {
      if (item === undefined || item === null) continue;
      const str = String(item);
      if (!UNSAFE_HEADER_CTRL_RE.test(str)) {
        clean.push(str);
      }
    }
    return clean.length > 0 ? clean : undefined;
  }
  if (value === undefined || value === null) return undefined;
  const str = String(value);
  return UNSAFE_HEADER_CTRL_RE.test(str) ? undefined : str;
}

function sanitizeUpstreamLocation(rawLocation, upstreamPort) {
  if (typeof rawLocation !== 'string') return null;
  if (ANY_CTRL_RE.test(rawLocation)) return null;
  const trimmed = rawLocation.trim();
  if (!trimmed) return null;
  if (trimmed.startsWith('//') || trimmed.startsWith('/\\') || trimmed.startsWith('\\')) {
    return null;
  }
  if (URI_SCHEME_RE.test(trimmed)) {
    let loc;
    try {
      loc = new URL(trimmed);
    } catch {
      return null;
    }
    if (loc.protocol !== 'http:' && loc.protocol !== 'https:') {
      return null;
    }
    const host = loc.hostname.toLowerCase().replace(/^\[|\]$/g, '');
    const isLocalRewriteHost =
      host === '127.0.0.1' ||
      host === 'localhost' ||
      host === '::1' ||
      host === '0:0:0:0:0:0:0:1' ||
      host === '0.0.0.0' ||
      host.startsWith('127.');
    const locPort = loc.port ? Number(loc.port) : (loc.protocol === 'https:' ? 443 : 80);
    if (isLocalRewriteHost && locPort === Number(upstreamPort)) {
      const rewritten = `${loc.pathname}${loc.search}${loc.hash}` || '/';
      if (!rewritten.startsWith('/') || rewritten.startsWith('//') || rewritten.startsWith('/\\')) {
        return null;
      }
      return rewritten;
    }
    return trimmed;
  }
  return trimmed;
}

export function buildUpstreamWebHeaders(req, wsInfo, upstreamCookie, { allowUpgrade = false } = {}) {
  const upstreamOrigin = `http://127.0.0.1:${wsInfo.port}`;
  const out = {};
  const dynamicHopByHop = new Set();
  let hasUpgradeConnection = false;
  for (const [k, v] of Object.entries(req.headers || {})) {
    if (v === undefined || v === null || typeof k !== 'string') continue;
    if (k.toLowerCase() !== 'connection') continue;
    const rawList = Array.isArray(v) ? v : [v];
    for (const item of rawList) {
      const str = String(item);
      if (UNSAFE_HEADER_CTRL_RE.test(str)) continue;
      for (const token of str.split(',')) {
        const name = token.trim().toLowerCase();
        if (!name) continue;
        if (name === 'upgrade') {
          hasUpgradeConnection = true;
        } else if (isValidHeaderName(name)) {
          dynamicHopByHop.add(name);
        }
      }
    }
  }
  for (const [k, v] of Object.entries(req.headers || {})) {
    if (v === undefined || v === null) continue;
    if (!isValidHeaderName(k)) continue;
    const lower = k.toLowerCase();
    if (lower === 'origin') {
      out.origin = upstreamOrigin;
      continue;
    }
    if (lower === 'referer') {
      if (typeof v === 'string' && !UNSAFE_HEADER_CTRL_RE.test(v)) {
        try {
          const ref = new URL(v);
          const rewritten = `${upstreamOrigin}${ref.pathname}${ref.search}${ref.hash}`;
          if (!UNSAFE_HEADER_CTRL_RE.test(rewritten)) {
            out.referer = rewritten;
          }
        } catch {
          out.referer = `${upstreamOrigin}/`;
        }
      }
      continue;
    }
    if (allowUpgrade && lower === 'upgrade') {
      const cleanUpgrade = sanitizeHeaderValue(v);
      if (cleanUpgrade !== undefined) {
        out.upgrade = cleanUpgrade;
      }
      continue;
    }
    if (STRIPPED_UPSTREAM_HEADERS.has(lower) || dynamicHopByHop.has(lower)) continue;
    const cleanVal = sanitizeHeaderValue(v);
    if (cleanVal === undefined) continue;
    out[lower] = cleanVal;
  }
  if (allowUpgrade && (hasUpgradeConnection || out.upgrade !== undefined)) {
    out.connection = 'Upgrade';
  }
  out.host = `127.0.0.1:${wsInfo.port}`;
  const filteredCookies = String(req.headers?.cookie || '')
    .split(';')
    .map((c) => c.trim())
    .filter((c) => {
      if (!c || UNSAFE_HEADER_CTRL_RE.test(c)) return false;
      const lower = c.toLowerCase();
      return !lower.startsWith('gbridge-lan-auth') && !lower.startsWith('dsh-auth');
    });
  if (typeof upstreamCookie === 'string' && upstreamCookie && !UNSAFE_HEADER_CTRL_RE.test(upstreamCookie)) {
    filteredCookies.push(upstreamCookie);
  }
  if (filteredCookies.length > 0) {
    out.cookie = filteredCookies.join('; ');
  }
  return out;
}

export async function proxyHttpToLocalWebServer(
  req,
  res,
  curEntry,
  ctx,
  wsInfo,
  { upstreamTimeoutMs = 30_000, cookieTimeoutMs = 2500 } = {},
) {
  const method = (req.method || 'GET').toUpperCase();
  const isBodyless = method === 'GET' || method === 'HEAD';

  const forwardAttempt = (upstreamCookie, canRetry401) => new Promise((resolve, reject) => {
    if (req.destroyed || req.aborted || res.destroyed || res.writableEnded) {
      resolve({ retry401: false, aborted: true });
      return;
    }
    let settled = false;
    let upstreamResRef = null;
    let upstreamReq = null;

    const cleanupListeners = () => {
      res.removeListener('close', onClientClose);
      req.removeListener('aborted', onClientAbort);
      req.removeListener('error', onClientAbort);
    };
    const destroyUpstream = () => {
      if (!isBodyless && upstreamReq) {
        try { req.unpipe?.(upstreamReq); } catch (err) { ignoreCleanupError(err); }
      }
      try { upstreamReq?.destroy?.(); } catch (err) { ignoreCleanupError(err); }
      try { upstreamResRef?.destroy?.(); } catch (err) { ignoreCleanupError(err); }
    };
    const finishResolve = (value) => {
      if (settled) return;
      settled = true;
      cleanupListeners();
      resolve(value);
    };
    const finishReject = (err) => {
      if (settled) return;
      settled = true;
      cleanupListeners();
      reject(err);
    };
    const onClientClose = () => {
      const aborted = !res.writableEnded;
      finishResolve({ retry401: false, aborted });
      if (aborted) {
        destroyUpstream();
      }
    };
    const onClientAbort = () => {
      finishResolve({ retry401: false, aborted: true });
      destroyUpstream();
    };

    upstreamReq = httpRequest(
      {
        host: '127.0.0.1',
        port: wsInfo.port,
        method,
        path: req.url || '/',
        headers: buildUpstreamWebHeaders(req, wsInfo, upstreamCookie),
        timeout: upstreamTimeoutMs,
      },
      (upstreamRes) => {
        upstreamResRef = upstreamRes;
        if (settled || req.destroyed || req.aborted || res.destroyed || res.writableEnded) {
          upstreamRes.destroy();
          finishResolve({ retry401: false, aborted: true });
          return;
        }
        if ((upstreamRes.statusCode === 401 || upstreamRes.statusCode === 403) && canRetry401 && isBodyless) {
          upstreamRes.resume();
          finishResolve({ retry401: true });
          return;
        }
        if (upstreamRes.statusCode === 401) {
          curEntry.upstreamCookies?.delete?.(wsInfo.port);
        }
        const contentType = String(upstreamRes.headers?.['content-type'] || '').toLowerCase();
        if (contentType.includes('text/event-stream')) {
          upstreamReq.setTimeout(0);
        }
        const outHeaders = { ...upstreamRes.headers };
        if (outHeaders['set-cookie']) {
          const list = Array.isArray(outHeaders['set-cookie'])
            ? outHeaders['set-cookie']
            : [String(outHeaders['set-cookie'])];
          const kept = list.filter((c) => {
            const raw = String(c ?? '');
            if (UNSAFE_HEADER_CTRL_RE.test(raw)) return false;
            const lower = raw.trim().toLowerCase();
            return !lower.startsWith('dsh-auth') && !lower.startsWith('gbridge-lan-auth');
          });
          if (kept.length > 0) outHeaders['set-cookie'] = kept;
          else delete outHeaders['set-cookie'];
        }
        if (outHeaders.location !== undefined) {
          const safeLoc = sanitizeUpstreamLocation(outHeaders.location, wsInfo.port);
          if (safeLoc) outHeaders.location = safeLoc;
          else delete outHeaders.location;
        }
        if (!res.headersSent && !res.writableEnded) {
          res.writeHead(upstreamRes.statusCode || 200, outHeaders);
        }
        upstreamRes.pipe(res);
        upstreamRes.once('end', () => finishResolve({ retry401: false }));
        upstreamRes.once('close', () => finishResolve({ retry401: false }));
        upstreamRes.once('error', finishReject);
      },
    );
    res.once('close', onClientClose);
    req.once('aborted', onClientAbort);
    req.once('error', onClientAbort);
    upstreamReq.once('timeout', () => {
      const timeoutErr = new Error('upstream webServer request timed out');
      timeoutErr.code = 'ETIMEDOUT';
      finishReject(timeoutErr);
      destroyUpstream();
    });
    upstreamReq.once('error', finishReject);
    upstreamReq.once('close', () => {
      if (!upstreamResRef) {
        finishResolve({ retry401: false });
      }
    });
    if (isBodyless) {
      upstreamReq.end();
    } else {
      req.pipe(upstreamReq);
    }
  });

  try {
    let cookie = await ensureUpstreamDshCookie(curEntry, ctx, wsInfo, { timeoutMs: cookieTimeoutMs });
    if (req.destroyed || req.aborted || res.destroyed || res.writableEnded) return;
    const first = await forwardAttempt(cookie, true);
    if (first?.retry401 && !req.destroyed && !req.aborted && !res.destroyed && !res.writableEnded) {
      cookie = await ensureUpstreamDshCookie(curEntry, ctx, wsInfo, { forceRefresh: true, timeoutMs: cookieTimeoutMs });
      if (req.destroyed || req.aborted || res.destroyed || res.writableEnded) return;
      await forwardAttempt(cookie, false);
    }
  } catch (err) {
    if (!res.headersSent && !res.writableEnded) {
      sendError(res, new GbridgeError(502, 'gbridge/upstream_web_unreachable', err?.message || 'local DSH webServer unreachable'));
    } else {
      try { res.destroy(); } catch (destroyErr) { ignoreCleanupError(destroyErr); }
    }
  }
}

export async function proxyUpgradeToLocalWebServer(
  req,
  socket,
  head,
  curEntry,
  ctx,
  wsInfo,
  { connectTimeoutMs = 5_000, cookieTimeoutMs = 2500, connectImpl = netConnect } = {},
) {
  let upgraded = false;
  let connectTimer = null;
  const clearConnectTimer = () => {
    if (connectTimer) {
      clearTimeout(connectTimer);
      connectTimer = null;
    }
  };
  try {
    const method = req.method === undefined ? 'GET' : req.method;
    const url = req.url === undefined ? '/' : req.url;
    const httpVersion = req.httpVersion === undefined ? '1.1' : req.httpVersion;
    if (
      typeof method !== 'string' ||
      !RFC7230_TOKEN_RE.test(method) ||
      typeof url !== 'string' ||
      !url.startsWith('/') ||
      url.startsWith('//') ||
      url.startsWith('/\\') ||
      ANY_CTRL_RE.test(url) ||
      /\s/.test(url) ||
      httpVersion !== '1.1'
    ) {
      rejectUpgrade(socket, 400, 'Bad Request');
      return;
    }

    const rawHost = typeof req.headers?.host === 'string' ? req.headers.host.trim() : '';
    if (!rawHost || ANY_CTRL_RE.test(rawHost) || /\s/.test(rawHost) || rawHost.includes('/') || rawHost.includes('@')) {
      rejectUpgrade(socket, 400, 'Bad Request');
      return;
    }
    try {
      const parsedReqHost = new URL(`http://${rawHost}`);
      if (parsedReqHost.username || parsedReqHost.password || parsedReqHost.pathname !== '/' || parsedReqHost.search || parsedReqHost.hash) {
        rejectUpgrade(socket, 400, 'Bad Request');
        return;
      }
    } catch {
      rejectUpgrade(socket, 400, 'Bad Request');
      return;
    }

    if (req.headers?.origin !== undefined) {
      if (typeof req.headers.origin !== 'string' || !req.headers.origin.trim() || ANY_CTRL_RE.test(req.headers.origin)) {
        rejectUpgrade(socket, 403, 'Forbidden');
        return;
      }
      try {
        const orig = new URL(req.headers.origin.trim());
        if (
          (orig.protocol !== 'http:' && orig.protocol !== 'https:') ||
          orig.username ||
          orig.password ||
          orig.pathname !== '/' ||
          orig.search ||
          orig.hash
        ) {
          rejectUpgrade(socket, 403, 'Forbidden');
          return;
        }
        const expectedHost = new URL(`${orig.protocol}//${rawHost}`).host.toLowerCase();
        if (orig.host.toLowerCase() !== expectedHost) {
          rejectUpgrade(socket, 403, 'Forbidden');
          return;
        }
      } catch {
        rejectUpgrade(socket, 403, 'Forbidden');
        return;
      }
    }
    const cookie = await ensureUpstreamDshCookie(curEntry, ctx, wsInfo, { timeoutMs: cookieTimeoutMs });
    if (socket.destroyed) return;
    const headers = buildUpstreamWebHeaders(req, wsInfo, cookie, { allowUpgrade: true });
    const upstreamSocket = connectImpl(wsInfo.port, '127.0.0.1');
    curEntry.proxiedSockets?.add?.(socket);
    curEntry.proxiedSockets?.add?.(upstreamSocket);
    const cleanup = ({ destroyClient = true } = {}) => {
      clearConnectTimer();
      curEntry.proxiedSockets?.delete?.(socket);
      curEntry.proxiedSockets?.delete?.(upstreamSocket);
      if (destroyClient) {
        try { if (!socket.destroyed) socket.destroy(); } catch (err) { ignoreCleanupError(err); }
      }
      try { if (!upstreamSocket.destroyed) upstreamSocket.destroy(); } catch (err) { ignoreCleanupError(err); }
    };
    connectTimer = setTimeout(() => {
      connectTimer = null;
      if (!upgraded && !socket.destroyed && socket.writable) {
        try { rejectUpgrade(socket, 502, 'Bad Gateway'); } catch (err) { ignoreCleanupError(err); }
        cleanup({ destroyClient: false });
        return;
      }
      cleanup();
    }, connectTimeoutMs);
    connectTimer.unref?.();
    socket.on('error', () => cleanup());
    socket.on('close', () => cleanup());
    upstreamSocket.on('error', () => {
      if (!upgraded && !socket.destroyed && socket.writable) {
        try { rejectUpgrade(socket, 502, 'Bad Gateway'); } catch (err) { ignoreCleanupError(err); }
        cleanup({ destroyClient: false });
        return;
      }
      cleanup();
    });
    upstreamSocket.on('close', () => cleanup());
    upstreamSocket.once('connect', () => {
      clearConnectTimer();
      if (socket.destroyed) {
        cleanup();
        return;
      }
      upgraded = true;
      const lines = [`${method} ${url} HTTP/${httpVersion}`];
      for (const [k, v] of Object.entries(headers)) {
        if (!isValidHeaderName(k)) continue;
        if (Array.isArray(v)) {
          for (const item of v) {
            const s = String(item);
            if (!UNSAFE_HEADER_CTRL_RE.test(s)) lines.push(`${k}: ${s}`);
          }
        } else if (v !== undefined) {
          const s = String(v);
          if (!UNSAFE_HEADER_CTRL_RE.test(s)) lines.push(`${k}: ${s}`);
        }
      }
      lines.push('', '');
      upstreamSocket.write(lines.join('\r\n'));
      if (head && head.length > 0) {
        upstreamSocket.write(head);
      }
      upstreamSocket.pipe(socket);
      socket.pipe(upstreamSocket);
    });
  } catch {
    clearConnectTimer();
    if (!upgraded && !socket.destroyed && socket.writable) {
      rejectUpgrade(socket, 502, 'Bad Gateway');
    } else {
      try { if (!socket.destroyed) socket.destroy(); } catch (err) { ignoreCleanupError(err); }
    }
  }
}

function scheduleLanTeardown(listenKey, expectedGen, { immediate = false } = {}) {
  const entry = activeLanListeners.get(listenKey);
  if (!entry || entry.gen !== expectedGen) return Promise.resolve();
  entry.disposed = true;
  const closeNow = () => new Promise((resolve) => {
    const cur = activeLanListeners.get(listenKey);
    if (!cur || cur.gen !== expectedGen) {
      resolve();
      return;
    }
    activeLanListeners.delete(listenKey);
    cleanupLanRuntimeDescriptor(cur.boundPort);
    destroyLanProxiedSockets(cur);
    const srv = cur.server;
    if (!srv) {
      resolve();
      return;
    }
    let done = false;
    const finish = () => {
      if (done) return;
      done = true;
      resolve();
    };
    const guard = setTimeout(finish, 800);
    guard.unref?.();
    try { srv.closeAllConnections?.(); } catch (err) { ignoreCleanupError(err); }
    try {
      srv.close(() => {
        clearTimeout(guard);
        finish();
      });
    } catch {
      clearTimeout(guard);
      finish();
    }
  });
  if (immediate) {
    if (entry.closeTimer) {
      clearTimeout(entry.closeTimer);
      entry.closeTimer = null;
    }
    return closeNow();
  }
  const rawGrace = Number(process.env.GBRIDGE_LAN_RELOAD_GRACE_MS);
  const graceMs = Number.isFinite(rawGrace) && rawGrace >= 1000 ? Math.min(rawGrace, 60_000) : 15_000;
  try { entry.server?.unref?.(); } catch (err) { ignoreCleanupError(err); }
  entry.closeTimer = setTimeout(() => { closeNow(); }, graceMs);
  entry.closeTimer.unref?.();
  return Promise.resolve();
}

/**
 * Build ordered candidate port list avoiding `avoidPorts` (e.g. DSH's own `webServer.port`),
 * probing `preferredPort`, then `3081..3099`, and finally OS ephemeral port `0` so port
 * conflicts NEVER happen!
 */
export function buildZeroConflictPortCandidates(preferredPort = 3081, avoidPorts = []) {
  const avoid = new Set(
    (Array.isArray(avoidPorts) ? avoidPorts : [avoidPorts])
      .map((p) => Number(p))
      .filter((p) => Number.isInteger(p) && p > 0),
  );
  const out = [];
  const push = (p) => {
    if (!Number.isInteger(p) || p < 0 || p > 65535) return;
    if (p > 0 && avoid.has(p)) return;
    if (!out.includes(p)) out.push(p);
  };
  if (preferredPort === 0) {
    push(0);
    return out;
  }
  push(preferredPort);
  for (let p = 3081; p <= 3099; p++) push(p);
  push(0);
  return out;
}

/**
 * Standalone zero-conflict LAN HTTP + WebSocket bridge listener for DSH Desktop (which binds its own
 * webServer strictly to `127.0.0.1:0`). Reuses the live in-process `typertGateway` with 0ms startup,
 * automatically avoids `avoidPorts` and falls back through `3081..3099 -> :0` on `EADDRINUSE`!
 */
export function startLanBridgeListener(core, {
  host = '0.0.0.0',
  port = 3081,
  avoidPorts = [],
  token,
  surface = 'desktop',
  logger = console,
  getPairingSnapshot,
  verifyPairCode,
  onListening,
} = {}) {
  const bearerToken = resolveOrCreateLanToken(token);
  const preferredPort = Number.isFinite(Number(port)) && Number(port) >= 0 && Number(port) <= 65535
    ? Number(port)
    : 3081;
  const listenKey = `${host}:${preferredPort}`;
  const myGen = nextLanGen();
  const existing = activeLanListeners.get(listenKey);
  if (existing && existing.server?.listening) {
    if (existing.closeTimer) {
      clearTimeout(existing.closeTimer);
      existing.closeTimer = null;
    }
    try { existing.server?.ref?.(); } catch (err) { ignoreCleanupError(err); }
    existing.disposed = false;
    existing.gen = myGen;
    existing.core = core;
    existing.bearerToken = bearerToken;
    existing.surface = surface;
    existing.logger = logger;
    existing.getPairingSnapshot = getPairingSnapshot;
    existing.verifyPairCode = verifyPairCode;
    const bound = existing.server.address();
    const boundPort = typeof bound === 'object' && bound ? bound.port : existing.boundPort;
    writeLanRuntimeDescriptor({
      host,
      port: boundPort,
      surface,
      bridgeVersion: core?.version,
      dshVersion: detectDshVersion(core?.gateway?.ctx),
    });
    logger?.info?.(`[gbridge] LAN bridge hot-swapped on ${host}:${boundPort}`);
    onListening?.({ host, port: boundPort, preferredPort, conflictAvoided: boundPort !== preferredPort });
    return {
      get token() { return existing.bearerToken; },
      setToken(nextToken) {
        existing.bearerToken = nextToken;
        destroyLanProxiedSockets(existing);
      },
      address: () => existing.server?.address?.() ?? { address: host, port: boundPort },
      isListening: () => Boolean(existing.server?.listening),
      conflictAvoided: () => Boolean(existing.conflictAvoided),
      error: () => existing.lastError,
      ready: Promise.resolve({ host, port: boundPort, conflictAvoided: Boolean(existing.conflictAvoided) }),
      dispose: (opts) => scheduleLanTeardown(listenKey, myGen, opts),
    };
  }
  if (existing) {
    // Supersede any pending non-listening startup so its async onBound never leaks an untracked server!
    existing.disposed = true;
    if (existing.closeTimer) {
      clearTimeout(existing.closeTimer);
      existing.closeTimer = null;
    }
    try { existing.server?.closeAllConnections?.(); } catch (err) { ignoreCleanupError(err); }
    try { existing.server?.close?.(); } catch (err) { ignoreCleanupError(err); }
    destroyLanProxiedSockets(existing);
    activeLanListeners.delete(listenKey);
  }

  const entry = {
    gen: myGen,
    core,
    bearerToken,
    surface,
    logger,
    getPairingSnapshot,
    verifyPairCode,
    server: null,
    boundPort: preferredPort,
    preferredPort,
    conflictAvoided: false,
    lastError: null,
    closeTimer: null,
    upstreamCookies: new Map(),
    proxiedSockets: new Set(),
  };

  const server = createServer((req, res) => {
    if (entry.core?.hub?._disposed) {
      applyLoopbackCors(req, res);
      sendError(res, new GbridgeError(503, 'gbridge/reloading', 'bridge reloading, retry shortly', { retryable: true }));
      return;
    }
    let parsedUrl;
    try {
      parsedUrl = new URL(req.url || '/', 'http://gbridge.local');
    } catch {
      res.writeHead(400);
      res.end('Bad Request');
      return;
    }
    const rawPath = parsedUrl.pathname;
    const currentPort = entry.boundPort;

    // 1) Public unauthenticated LAN discovery probe (matching GrassBag LAN scanner),
    //    or authenticated Official WebUI SSE stream when proxying DSH Desktop's loopback webServer.
    if (rawPath === '/plugins/events' && (req.method === 'GET' || req.method === 'HEAD')) {
      const lanCtx = entry.core.gateway?.ctx ?? {};
      const wsInfo = resolveLocalWebServerInfo(lanCtx);
      if (
        wsInfo.canProxyOnLan &&
        parsedUrl.searchParams.get('probe') !== '1' &&
        admitRequest(req, {
          mode: 'lan',
          ctx: lanCtx,
          bearerToken: entry.bearerToken,
          lanPort: currentPort,
        }).ok
      ) {
        void proxyHttpToLocalWebServer(req, res, entry, lanCtx, wsInfo);
        return;
      }
      res.writeHead(200, {
        'content-type': 'text/event-stream; charset=utf-8',
        'cache-control': 'no-cache, no-store',
        'connection': 'close',
      });
      if (req.method === 'GET') {
        const dshVer = detectDshVersion(lanCtx);
        const payload = JSON.stringify({
          graph: { release: { version: dshVer !== 'unknown' ? dshVer : '' } },
          surface: entry.surface,
          hasGbridge: true,
          requiresAuth: true,
          bridgeVersion: entry.core.version,
          hostName: hostname(),
          port: currentPort,
        });
        res.write(`data: ${payload}\n\n`);
      }
      res.end();
      return;
    }

    // 2) Root launch-token -> 30-day port-scoped cookie exchange + authorized pairing status / HTML dashboard
    if (rawPath === '/' || rawPath === '/connect' || rawPath === UI_PATH) {
      const renderLoginHtml = (errMsg = '') =>
        `<!doctype html><html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>GrassBag 桌面端远程授权</title><style>body{font-family:-apple-system,BlinkMacSystemFont,sans-serif;background:#f4f7f6;color:#0f172a;display:flex;min-height:100vh;align-items:center;justify-content:center;margin:0;padding:20px}main{background:#fff;border-radius:22px;padding:26px;max-width:390px;width:100%;box-shadow:0 16px 40px rgba(0,0,0,.08)}h1{font-size:18px;margin:0 0 8px}p{font-size:13px;color:#64748b;line-height:1.5;margin:0 0 16px}.err{background:#fef2f2;color:#b91c1c;border:1px solid #fecaca;border-radius:10px;padding:9px 12px;font-size:12.5px;margin-bottom:12px}input{width:100%;box-sizing:border-box;padding:12px;border:1px solid #cbd5e1;border-radius:12px;font-size:14px;margin-bottom:12px}button{width:100%;padding:12px;border:0;border-radius:12px;background:#0f766e;color:#fff;font-size:14px;font-weight:600;cursor:pointer}</style></head><body><main><h1>GrassBag 连接授权</h1><p>输入电脑端 GrassBag 连接插件显示的连接令牌（Token），或直接使用手机 GrassBag 扫描二维码秒连。</p>${errMsg ? `<div class="err">${errMsg}</div>` : ''}<form method="POST" action="/connect"><input name="token" placeholder="粘贴连接 Token" autocomplete="off" required><button type="submit">验证并授权连接</button></form></main></body></html>`;

      const issueCookieRedirect = () => {
        const cookieVal = signLanCookieValue(entry.bearerToken);
        const cookieName = lanCookieNameForPort(currentPort);
        res.writeHead(303, {
          'set-cookie': `${cookieName}=${cookieVal}; Path=/; HttpOnly; SameSite=Strict; Max-Age=2592000`,
          'location': rawPath === UI_PATH ? UI_PATH : '/',
          'cache-control': 'no-store',
          ...buildHtmlSecurityHeaders({ redirectOnly: true }),
        });
        res.end();
      };

      if (req.method === 'POST') {
        readRawBody(req, 8192).then((rawBuf) => {
          const rawBody = rawBuf.toString('utf8');
          let submitted = '';
          const ct = String(req.headers['content-type'] || '').toLowerCase();
          if (ct.includes('application/json')) {
            try { submitted = String(JSON.parse(rawBody)?.token || '').trim(); } catch (_invalidLoginJson) { submitted = ''; }
          } else {
            submitted = String(new URLSearchParams(rawBody).get('token') || '').trim();
          }
          if (submitted && safeEqualString(submitted, entry.bearerToken)) {
            issueCookieRedirect();
            return;
          }
          res.writeHead(401, {
            'content-type': 'text/html; charset=utf-8',
            'cache-control': 'no-store',
            ...buildHtmlSecurityHeaders({ allowInlineStyle: true }),
          });
          res.end(renderLoginHtml('连接令牌（Token）不正确，请核对后重试。'));
        }).catch((err) => {
          sendError(res, err);
        });
        return;
      }

      const qToken = parsedUrl.searchParams.get('token');
      const qPairCode = (
        parsedUrl.searchParams.get('p') ||
        parsedUrl.searchParams.get('pair') ||
        parsedUrl.searchParams.get('pairCode') ||
        ''
      ).trim();
      if (qPairCode && typeof entry.verifyPairCode === 'function') {
        const pairCheck = entry.verifyPairCode(qPairCode, { touchConnecting: false });
        if (!pairCheck.ok) {
          res.writeHead(401, {
            'content-type': 'text/html; charset=utf-8',
            'cache-control': 'no-store',
            'x-gbridge-error': 'gbridge/pairing_code_expired',
            ...buildHtmlSecurityHeaders({ allowInlineStyle: true }),
          });
          res.end(renderLoginHtml('当前配对二维码已过期或已刷新，请在电脑端重新扫码。'));
          return;
        }
      }
      if (qToken && safeEqualString(qToken.trim(), entry.bearerToken)) {
        if (qPairCode && typeof entry.verifyPairCode === 'function') {
          entry.verifyPairCode(qPairCode, { touchConnecting: true });
        }
        issueCookieRedirect();
        return;
      }
      const auth = admitRequest(req, {
        mode: 'lan',
        ctx: entry.core.gateway?.ctx ?? {},
        bearerToken: entry.bearerToken,
        lanPort: currentPort,
      });
      if (auth.ok) {
        if (rawPath === UI_PATH && typeof entry.getPairingSnapshot === 'function') {
          loadPairingUi()
            .then(({ renderPairingDashboardHtml }) => {
              if (res.writableEnded || res.destroyed) return;
              const cspNonce = randomBytes(16).toString('base64');
              res.writeHead(200, {
                'content-type': 'text/html; charset=utf-8',
                'cache-control': 'no-store',
                ...buildHtmlSecurityHeaders({ scriptNonce: cspNonce, allowInlineStyle: true }),
              });
              res.end(renderPairingDashboardHtml(entry.getPairingSnapshot(), {
                apiPath: `${PREFIX}/pairing`,
                presetsApiPath: `${PREFIX}/presets`,
                modelsApiPath: `${PREFIX}/models/autocomplete`,
                cspNonce,
              }));
            })
            .catch((err) => {
              sendError(res, new GbridgeError(500, 'gbridge/ui_render_failed', err?.message || String(err)));
            });
          return;
        }
        if (rawPath === '/') {
          const lanCtx = entry.core.gateway?.ctx ?? {};
          const wsInfo = resolveLocalWebServerInfo(lanCtx);
          const wantsHtml =
            String(req.headers.accept || '').includes('text/html') ||
            String(req.headers['sec-fetch-mode'] || '') === 'navigate';
          if (wsInfo.canProxyOnLan && wantsHtml) {
            void proxyHttpToLocalWebServer(req, res, entry, lanCtx, wsInfo);
            return;
          }
        }
        sendJson(res, 200, {
          ok: true,
          surface: entry.surface,
          bridgeVersion: entry.core.version,
          port: currentPort,
          message: 'GrassBag Desktop LAN Bridge authorized',
        });
        return;
      }
      res.writeHead(401, {
        'content-type': 'text/html; charset=utf-8',
        'cache-control': 'no-store',
        ...buildHtmlSecurityHeaders({ allowInlineStyle: true }),
      });
      res.end(renderLoginHtml(qToken ? '链接中的 Token 已失效或不匹配，请重新输入。' : ''));
      return;
    }

    // 3) All `/gbridge/v1/*` routes served via LAN bearer/cookie auth.
    if (rawPath === PREFIX || rawPath.startsWith(`${PREFIX}/`)) {
      Promise.resolve(
        entry.core.handleHttp(req, res, { mode: 'lan', bearerToken: entry.bearerToken, lanPort: currentPort }),
      ).catch((err) => {
        entry.logger?.warn?.('[gbridge] LAN request error:', err?.message || err);
      });
      return;
    }

    // 4) Authenticated reverse-proxy to DSH Desktop's loopback webServer for Official WebUI & plugin UIs.
    const lanCtx = entry.core.gateway?.ctx ?? {};
    const wsInfo = resolveLocalWebServerInfo(lanCtx);
    if (wsInfo.canProxyOnLan) {
      const auth = admitRequest(req, {
        mode: 'lan',
        ctx: lanCtx,
        bearerToken: entry.bearerToken,
        lanPort: currentPort,
      });
      if (!auth.ok) {
        sendError(res, new GbridgeError(auth.status, auth.code, auth.message));
        return;
      }
      void proxyHttpToLocalWebServer(req, res, entry, lanCtx, wsInfo);
      return;
    }

    sendError(res, new GbridgeError(404, 'gbridge/route_not_found', `unknown LAN route ${rawPath}`));
  });

  server.keepAliveTimeout = 65_000;
  server.headersTimeout = 70_000;
  server.requestTimeout = 300_000;
  server.on('clientError', (err, socket) => {
    if (err?.code !== 'ECONNRESET' && socket?.writable) {
      try { socket.end('HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n'); } catch (endErr) { ignoreCleanupError(endErr); }
    }
    try { socket?.destroy?.(); } catch (destroyErr) { ignoreCleanupError(destroyErr); }
  });

  server.on('upgrade', (req, socket, head) => {
    try {
      if (entry.core?.hub?._disposed) {
        rejectUpgrade(socket, 503, 'Service Unavailable');
        return;
      }
      const { pathname } = parseUrl(req, PREFIX);
      if (pathname !== '/stream') {
        const lanCtx = entry.core.gateway?.ctx ?? {};
        const wsInfo = resolveLocalWebServerInfo(lanCtx);
        if (wsInfo.canProxyOnLan) {
          const auth = admitRequest(req, {
            mode: 'lan',
            ctx: lanCtx,
            bearerToken: entry.bearerToken,
            lanPort: entry.boundPort,
          });
          if (!auth.ok) {
            rejectUpgrade(socket, auth.status, auth.status === 401 ? 'Unauthorized' : 'Forbidden');
            return;
          }
          void proxyUpgradeToLocalWebServer(req, socket, head, entry, lanCtx, wsInfo);
          return;
        }
        rejectUpgrade(socket, 404, 'Not Found');
        return;
      }
      entry.core.handleUpgrade(req, socket, head, {
        mode: 'lan',
        bearerToken: entry.bearerToken,
        lanPort: entry.boundPort,
      });
    } catch {
      rejectUpgrade(socket, 400, 'Bad Request');
    }
  });

  entry.server = server;
  activeLanListeners.set(listenKey, entry);

  const candidates = buildZeroConflictPortCandidates(preferredPort, avoidPorts);
  let candIdx = 0;

  let resolveReady;
  const ready = new Promise((resolve) => {
    resolveReady = resolve;
  });

  const tryListenNext = () => {
    if (entry.disposed) {
      if (activeLanListeners.get(listenKey) === entry) activeLanListeners.delete(listenKey);
      resolveReady({ host, port: null, error: 'disposed' });
      return;
    }
    if (candIdx >= candidates.length) {
      if (activeLanListeners.get(listenKey) === entry) activeLanListeners.delete(listenKey);
      entry.lastError = 'no available port for LAN bridge';
      entry.logger?.warn?.(`[gbridge] LAN bridge failed on all candidate ports`);
      resolveReady({ host, port: null, error: entry.lastError });
      return;
    }
    const candidatePort = candidates[candIdx++];
    const onError = (err) => {
      server.removeListener('listening', onBound);
      if (entry.disposed) {
        if (activeLanListeners.get(listenKey) === entry) activeLanListeners.delete(listenKey);
        resolveReady({ host, port: null, error: 'disposed' });
        return;
      }
      const code = err?.code || '';
      if ((code === 'EADDRINUSE' || code === 'EACCES') && candIdx < candidates.length) {
        entry.logger?.info?.(`[gbridge] port ${candidatePort} busy (${code}), probing next conflict-free port...`);
        tryListenNext();
        return;
      }
      if (!server.listening && activeLanListeners.get(listenKey) === entry) {
        activeLanListeners.delete(listenKey);
      }
      entry.lastError = err?.message || String(err);
      entry.logger?.warn?.(`[gbridge] LAN bridge listen error on ${host}:${candidatePort}:`, entry.lastError);
      resolveReady({ host, port: null, error: entry.lastError });
    };
    const onBound = () => {
      server.removeListener('error', onError);
      if (entry.disposed) {
        if (activeLanListeners.get(listenKey) === entry) activeLanListeners.delete(listenKey);
        try { server.closeAllConnections?.(); } catch (err) { ignoreCleanupError(err); }
        try { server.close(); } catch (err) { ignoreCleanupError(err); }
        resolveReady({ host, port: null, error: 'disposed' });
        return;
      }
      server.on('error', (err) => {
        entry.lastError = err?.message || String(err);
        entry.logger?.warn?.(`[gbridge] LAN bridge runtime error:`, entry.lastError);
      });
      const bound = server.address();
      const actualPort = typeof bound === 'object' && bound ? bound.port : candidatePort;
      entry.boundPort = actualPort;
      entry.conflictAvoided = preferredPort > 0 && actualPort !== preferredPort;
      entry.lastError = null;
      writeLanRuntimeDescriptor({
        host,
        port: actualPort,
        surface: entry.surface,
        bridgeVersion: entry.core?.version,
        dshVersion: detectDshVersion(entry.core?.gateway?.ctx),
      });
      const ifaces = listReachableNetworkInterfaces();
      const sampleIp = ifaces[0]?.ip || '127.0.0.1';
      entry.logger?.info?.(
        `[gbridge] Zero-conflict LAN Bridge ready on :${actualPort}${entry.conflictAvoided ? ` (avoided busy :${preferredPort})` : ''}: http://${sampleIp}:${actualPort}/?token=***`,
      );
      onListening?.({ host, port: actualPort, preferredPort, conflictAvoided: entry.conflictAvoided });
      resolveReady({ host, port: actualPort, conflictAvoided: entry.conflictAvoided });
    };

    server.once('error', onError);
    server.once('listening', onBound);
    try {
      server.listen(candidatePort, host);
    } catch (err) {
      onError(err);
    }
  };

  tryListenNext();

  return {
    get token() { return entry.bearerToken; },
    setToken(nextToken) {
      entry.bearerToken = nextToken;
      destroyLanProxiedSockets(entry);
    },
    address: () => (server.listening ? server.address() : null),
    isListening: () => Boolean(server.listening),
    conflictAvoided: () => Boolean(entry.conflictAvoided),
    error: () => entry.lastError,
    ready,
    dispose: (opts) => scheduleLanTeardown(listenKey, myGen, opts),
  };
}

function registerIsolated(label, fn, logger) {
  try {
    fn();
  } catch (err) {
    logger?.warn?.(`[gbridge] domain "${label}" registration failed (isolated):`, err?.message || err);
  }
}

/**
 * Create the complete `/gbridge/v1` HTTP + WebSocket handler set.
 * Exported directly so unit/contract tests can run without spinning up full Cordis.
 */
export function createGbridgeCore(ctx, options = {}) {
  const bootId = options.bootId || randomUUID();
  const logger = options.logger ?? ctx.logger ?? console;
  const gateway = options.gateway ?? new GatewayAdapter(ctx);
  const isLocalAndroid = Boolean(options.isLocalAndroid ?? process.env.GBRIDGE_LOCAL_ANDROID === '1');
  const normalizer = new SessionNormalizer(
    isLocalAndroid
      ? { maxCachedToolOutputs: 250, maxCacheBytes: 8 * 1024 * 1024 }
      : undefined,
  );
  const ephemeralSessions = options.ephemeralSessions ?? new EphemeralSessionManager({
    bootId,
    dshHome: options.dshHome,
    ephemeralRootDir: options.ephemeralRootDir,
    orphanTtlMs: options.ephemeralOrphanTtlMs,
    logger,
  });
  const hub = new StreamHub({
    bootId,
    gateway,
    normalizer,
    ephemeralSessions,
    logger,
    ctx,
    ...(isLocalAndroid
      ? {
          replayCapacity: 800,
          replayMaxBytes: 2 * 1024 * 1024,
          durableReplayMaxBytes: 1024 * 1024,
        }
      : {}),
  });
  const sdui = new SduiRegistry();
  let legacyRepairPromise = null;
  let triggerLegacyRepairNow = null;
  const waitForLegacyImageRepair = async (timeoutMs = 2000) => {
    if (!legacyRepairPromise && typeof triggerLegacyRepairNow === 'function') {
      triggerLegacyRepairNow();
    }
    if (!legacyRepairPromise) return;
    let timer;
    try {
      await Promise.race([
        legacyRepairPromise.catch(() => {}),
        new Promise((resolve) => {
          timer = setTimeout(resolve, timeoutMs);
          timer.unref?.();
        }),
      ]);
    } finally {
      if (timer) clearTimeout(timer);
    }
  };

  if (process.env.GBRIDGE_TOKEN) latchedAndroidEnv.token = process.env.GBRIDGE_TOKEN;
  if (process.env.GBRIDGE_PHONE_TOKEN) latchedAndroidEnv.phoneToken = process.env.GBRIDGE_PHONE_TOKEN;
  if (process.env.GBRIDGE_PHONE_SOCKET && latchedAndroidEnv.isLocalAndroid) {
    latchedAndroidEnv.phoneSocket = process.env.GBRIDGE_PHONE_SOCKET;
  }

  const capturedUnixSocket = options.unixSocket ?? process.env.GBRIDGE_UNIX_SOCKET ?? (latchedAndroidEnv.isLocalAndroid ? latchedAndroidEnv.unixSocket : undefined);
  const capturedPhoneSocket = options.phoneSocket ?? process.env.GBRIDGE_PHONE_SOCKET ?? (latchedAndroidEnv.isLocalAndroid ? latchedAndroidEnv.phoneSocket : undefined);
  const capturedPidFile = options.pidFile ?? process.env.GBRIDGE_PID_FILE ?? (latchedAndroidEnv.isLocalAndroid ? latchedAndroidEnv.pidFile : undefined);
  const capturedBridgeToken =
    options.unixToken ??
    options.token ??
    process.env.GBRIDGE_TOKEN ??
    (capturedUnixSocket ? latchedAndroidEnv.token : undefined);
  const capturedPhoneToken =
    options.phoneToken ??
    process.env.GBRIDGE_PHONE_TOKEN ??
    (capturedPhoneSocket ? latchedAndroidEnv.phoneToken : undefined);

  const phoneState = mountPhoneTools(ctx, {
    socketPath: capturedPhoneSocket,
    token: capturedPhoneToken,
    logger,
    onContractViolation: (violation) => {
      normalizer.recordContractViolation(null, violation);
    },
  });
  const disposeTodoGuidance = mountTodoGuidance(ctx, logger);
  const miniAppToolsState = mountMiniAppTools(ctx, {
    hub,
    logger,
    dshHome: options.dshHome,
  });
  if (typeof phoneState.notifyTurnStart === 'function') {
    hub.setOnTurnStarted(({ sessionId, turnId }) => {
      phoneState.notifyTurnStart(sessionId, turnId);
    });
  }
  if (typeof phoneState.notifyTurnEnd === 'function') {
    hub.setOnTurnCompleted(({ sessionId, reason }) => {
      phoneState.notifyTurnEnd(sessionId, reason);
    });
  }
  if (typeof phoneState.notifyJobState === 'function') {
    hub.setOnJobStateChanged(({ jobId, status }) => {
      phoneState.notifyJobState(jobId, status);
    });
  }
  if (typeof phoneState.notifyTurnEnd === 'function') {
    ephemeralSessions.addSessionCleanupHook(async (targetSids) => {
      for (const sid of targetSids) {
        phoneState.notifyTurnEnd(sid, 'stopped');
      }
    });
  }

  // Live pairing controller wired by `apply(ctx)` (and safely usable standalone in tests).
  let pairingController = options.pairingController ?? null;

  const pluginAutoUpdater = options.pluginAutoUpdater ?? createPluginAutoUpdater({
    ctx,
    gateway,
    hub,
    ephemeralSessions,
    bridgeVersion: PKG_VERSION,
    isLocalAndroid,
    udsPath: capturedUnixSocket,
    dshHome: options.dshHome,
    ...(options.autoUpdaterOptions || {}),
    logger,
  });

  const router = new Router();
  const deps = {
    ctx,
    gateway,
    hub,
    normalizer,
    ephemeralSessions,
    sdui,
    bridgeVersion: PKG_VERSION,
    bootId,
    phoneState,
    miniAppToolsState,
    isLocalAndroid,
    waitForLegacyImageRepair,
    pluginAutoUpdater,
  };
  ephemeralSessions.attachRuntimeDeps(deps);
  ephemeralSessions.attachWorkingDirectoryGuard(ctx);
  ephemeralSessions.sweepOrphanedOnBoot();

  registerIsolated('meta', () => registerMetaDomain(router, deps), logger);
  registerIsolated('chat', () => registerChatAndInteractionsDomain(router, deps), logger);
  registerIsolated('workspace', () => registerWorkspaceDomain(router, deps), logger);
  registerIsolated('system', () => registerSystemDomain(router, deps), logger);

  // Bidirectional Mini-App Catalog & Skill RPC endpoints under `/gbridge/v1/miniapps/*`
  router.get('/miniapps/catalog', async (_req, res) => {
    sendJson(res, 200, {
      v: 1,
      active: miniAppToolsState.active,
      registeredTools: miniAppToolsState.registered,
      capabilities: miniAppToolsState.capabilities(),
      ...miniAppToolsState.getCatalog(),
    });
  }, { domain: 'meta' });

  router.post('/miniapps/catalog', async (req, res) => {
    const raw = await readRawBody(req, 512 * 1024);
    let body = {};
    if (raw.length > 0) {
      try {
        body = JSON.parse(raw.toString('utf8'));
      } catch {
        throw new GbridgeError(400, 'gbridge/invalid_json', 'invalid miniapps catalog payload');
      }
    }
    const updated = miniAppToolsState.updateCatalog(body);
    sendJson(res, 200, {
      v: 1,
      ok: true,
      appCount: updated.apps.length,
      skillCount: updated.skills.length,
      registeredTools: miniAppToolsState.registered,
      capabilities: miniAppToolsState.capabilities(),
    });
  }, { domain: 'meta' });

  router.post('/miniapps/rpc-result', async (req, res) => {
    const raw = await readRawBody(req, 2 * 1024 * 1024);
    let body = {};
    if (raw.length > 0) {
      try {
        body = JSON.parse(raw.toString('utf8'));
      } catch {
        throw new GbridgeError(400, 'gbridge/invalid_json', 'invalid miniapps rpc-result payload');
      }
    }
    const callId = String(body?.callId ?? '').trim();
    if (!callId) {
      throw new GbridgeError(400, 'gbridge/missing_call_id', 'callId is required');
    }
    const payload = body?.ok === false
      ? { ...(body?.result && typeof body.result === 'object' ? body.result : {}), ok: false, error: String(body?.error ?? 'miniapp RPC failed') }
      : (body?.result && typeof body.result === 'object' ? body.result : { ok: true, result: body?.result ?? null });
    const resolved = miniAppToolsState.resolveRpcResult(callId, payload);
    sendJson(res, 200, { v: 1, ok: true, resolved });
  }, { domain: 'meta' });

  // Pairing snapshot & live control endpoints under `/gbridge/v1/pairing`
  router.get('/pairing', async (_req, res) => {
    const snap = pairingController ? pairingController.getSnapshot() : {
      v: 1,
      bridgeVersion: PKG_VERSION,
      dshVersion: detectDshVersion(ctx),
      hostName: hostname(),
      platform: process.platform,
      arch: process.arch,
      surface: isLocalAndroid ? 'android' : 'web',
      mode: 'shared-webserver',
      connectedClients: hub.clients.size,
      endpoints: [],
    };
    sendJson(res, 200, snap);
  }, { domain: 'meta' });

  router.post('/pairing', async (req, res, { mode: reqMode, lanPort: reqLanPort } = {}) => {
    if (!pairingController) {
      throw new GbridgeError(501, 'gbridge/pairing_unavailable', 'pairing controller not attached');
    }
    const raw = await readRawBody(req, 16384);
    let body = {};
    if (raw.length > 0) {
      try { body = JSON.parse(raw.toString('utf8')); } catch {
        throw new GbridgeError(400, 'gbridge/invalid_json', 'invalid JSON payload');
      }
    }
    const action = String(body?.action || '').trim();
    const deferStop = reqMode === 'lan' && action === 'setLanEnabled' && !Boolean(body?.enabled);
    const deferPrevDispose = reqMode === 'lan' && action === 'setLanPort';
    let deferredDisposePrev = null;
    const next = await pairingController.applyAction(body, {
      deferLanStop: deferStop,
      deferPrevDispose,
      onDeferredDispose: (fn) => { deferredDisposePrev = fn; },
    });
    if (reqMode === 'lan' && action === 'rotateToken' && next?.token && reqLanPort) {
      const cookieName = lanCookieNameForPort(reqLanPort);
      const cookieVal = signLanCookieValue(next.token);
      res.setHeader(
        'set-cookie',
        `${cookieName}=${cookieVal}; Path=/; HttpOnly; SameSite=Strict; Max-Age=2592000`,
      );
    }
    if (deferStop || deferredDisposePrev) {
      res.once('finish', () => {
        const t = setTimeout(() => {
          try { if (deferStop) pairingController.stopLanIfDisabled?.(true); } catch (err) { logSuppressed(logger, 'pairing', err, { detail: 'deferred stopLanIfDisabled failed' }); }
          try { deferredDisposePrev?.(); } catch (err) { ignoreCleanupError(err); }
        }, 150);
        t.unref?.();
      });
    }
    sendJson(res, 200, next);
  }, { domain: 'meta' });

  const myPidGen = nextPidGen();
  if (capturedPidFile) {
    const tmpPid = `${capturedPidFile}.tmp.${process.pid}.${myPidGen}`;
    try {
      mkdirSync(dirname(capturedPidFile), { recursive: true, mode: 0o700 });
      writeFileSync(tmpPid, `${process.pid}\n`, { mode: 0o600 });
      renameSync(tmpPid, capturedPidFile);
    } catch (err) {
      try { unlinkSync(tmpPid); } catch (cleanupErr) { ignoreCleanupError(cleanupErr); }
      logSuppressed(logger, 'boot', err, { detail: `failed to write pid file ${capturedPidFile}` });
    }
    const pidCleanupKey = Symbol.for('grassbag.gbridge.pidCleanupRegistered');
    const registeredPids = (globalThis[pidCleanupKey] ??= new Set());
    if (!registeredPids.has(capturedPidFile)) {
      registeredPids.add(capturedPidFile);
      process.once('exit', () => {
        try {
          const cur = readFileSync(capturedPidFile, 'utf8').trim();
          if (cur === String(process.pid)) {
            unlinkSync(capturedPidFile);
          }
        } catch (err) {
          ignoreCleanupError(err);
        }
      });
    }
  }
  if (capturedUnixSocket) {
    // Prevent child agent shell / MCP / npm processes inside Android containers from inheriting privileged tokens.
    delete process.env.GBRIDGE_TOKEN;
    delete process.env.GBRIDGE_PHONE_TOKEN;
  }

  const handleHttp = async (req, res, { mode = 'webServer', bearerToken, lanPort, hostPeer } = {}) => {
    try {
      applyLoopbackCors(req, res);
      if (hub._disposed) {
        sendError(res, new GbridgeError(503, 'gbridge/reloading', 'bridge reloading, retry shortly', { retryable: true }));
        return;
      }
      if (req.method === 'OPTIONS') {
        res.writeHead(204, { 'content-length': 0 });
        res.end();
        return;
      }
      const auth = admitRequest(req, { mode, ctx, bearerToken: bearerToken ?? capturedBridgeToken, lanPort, hostPeer });
      if (!auth.ok) {
        sendError(res, new GbridgeError(auth.status, auth.code, auth.message));
        return;
      }
      const { pathname, searchParams } = parseUrl(req, PREFIX);
      const matched = router.match(req.method, pathname);
      if (matched.kind === 'not_found') {
        sendError(res, new GbridgeError(404, 'gbridge/route_not_found', `unknown route ${pathname}`));
        return;
      }
      if (matched.kind === 'method_not_allowed') {
        res.setHeader('allow', matched.allowed.join(', '));
        sendError(res, new GbridgeError(405, 'gbridge/method_not_allowed', `method ${req.method} not allowed`, {
          details: { allowed: matched.allowed },
        }));
        return;
      }
      await matched.route.handler(req, res, {
        params: matched.params,
        searchParams,
        peer: auth.peer,
        mode,
        lanPort,
        bearerToken: bearerToken ?? capturedBridgeToken,
      });
    } catch (err) {
      sendError(res, err);
    }
  };

  const handleUpgrade = (req, socket, head, { mode = 'webServer', bearerToken, lanPort, hostPeer } = {}) => {
    try {
      if (hub._disposed) {
        rejectUpgrade(socket, 503, 'Service Unavailable');
        return;
      }
      const auth = admitRequest(req, { mode, ctx, bearerToken: bearerToken ?? capturedBridgeToken, lanPort, hostPeer });
      if (!auth.ok) {
        rejectUpgrade(socket, auth.status, auth.status === 401 ? 'Unauthorized' : (auth.status === 503 ? 'Service Unavailable' : 'Forbidden'));
        return;
      }
      if (mode !== 'uds' && auth.authMethod !== 'token') {
        const originCheck = validateSameOriginRequest(req, { allowSafeTopNav: false });
        if (!originCheck.ok) {
          rejectUpgrade(socket, originCheck.status, 'Forbidden');
          return;
        }
      }
      const ws = upgradeWebSocket(req, socket, head, { peer: auth.peer });
      if (ws) {
        hub.attachClient(ws, { peer: auth.peer, mode });
      }
    } catch {
      rejectUpgrade(socket, 400, 'Bad Request');
    }
  };

  const dispose = ({ preserveActiveEphemeral = false } = {}) => {
    pluginAutoUpdater?.dispose?.();
    ephemeralSessions.dispose({ preserveActive: Boolean(preserveActiveEphemeral) });
    hub.dispose();
    phoneState.dispose();
    disposeTodoGuidance();
    miniAppToolsState.dispose();
    gateway.dispose?.();
    // Do NOT unlink `capturedPidFile` synchronously on Cordis plugin reload while the DSH Node
    // process itself is still alive — `process.once('exit')` handles final PID cleanup cleanly!
  };

  return {
    bootId,
    version: PKG_VERSION,
    udsPath: capturedUnixSocket,
    udsToken: capturedBridgeToken,
    gateway,
    normalizer,
    ephemeralSessions,
    hub,
    sdui,
    phoneState,
    pluginAutoUpdater,
    router,
    setPairingController(ctrl) { pairingController = ctrl; },
    setLegacyImageRepairPromise(p) { legacyRepairPromise = p; },
    setLegacyImageRepairTrigger(fn) { triggerLegacyRepairNow = typeof fn === 'function' ? fn : null; },
    handleHttp,
    handleUpgrade,
    dispose,
  };
}

function scheduleUdsTeardown(socketPath, expectedGen) {
  const entry = activeUdsListeners.get(socketPath);
  if (!entry || entry.gen !== expectedGen) return;
  const closeNow = () => {
    entry.closeTimer = null;
    if (entry.readyPoller) {
      clearInterval(entry.readyPoller);
      entry.readyPoller = null;
    }
    if (entry.retryTimer) {
      clearTimeout(entry.retryTimer);
      entry.retryTimer = null;
    }
    const cur = activeUdsListeners.get(socketPath);
    if (!cur || cur.gen !== expectedGen) return;
    activeUdsListeners.delete(socketPath);
    try { cur.server?.closeAllConnections?.(); } catch (err) { ignoreCleanupError(err); }
    try {
      cur.server?.close(() => {
        if (!activeUdsListeners.has(socketPath)) {
          try { unlinkSync(socketPath); } catch (err) { ignoreCleanupError(err); }
        }
      });
    } catch (_closeErr) {
      if (!activeUdsListeners.has(socketPath)) {
        try { unlinkSync(socketPath); } catch (err) { ignoreCleanupError(err); }
      }
    }
  };
  const rawGrace = Number(process.env.GBRIDGE_UDS_RELOAD_GRACE_MS);
  const graceMs = Number.isFinite(rawGrace) && rawGrace >= 1000 ? Math.min(rawGrace, 60_000) : 15_000;
  // Unref the idle grace-window server so process exit / test teardown never hangs for 15s,
  // while keeping the socket bound during Cordis hot-reload (re-ref'd on hot-swap!).
  try { entry.server?.unref?.(); } catch (err) { ignoreCleanupError(err); }
  entry.closeTimer = setTimeout(closeNow, graceMs);
  entry.closeTimer.unref?.();
}

/**
 * Start (or hot-swap) a private `0600` Unix Domain Socket listener for Android local host UID isolation.
 */
function startUdsListener(core, socketPath, bearerToken, logger) {
  const myGen = nextUdsGen();
  const existing = activeUdsListeners.get(socketPath);
  if (existing && existing.server?.listening && existsSync(socketPath)) {
    if (existing.closeTimer) {
      clearTimeout(existing.closeTimer);
      existing.closeTimer = null;
    }
    try { existing.server?.ref?.(); } catch (err) { ignoreCleanupError(err); }
    existing.gen = myGen;
    existing.core = core;
    existing.bearerToken = bearerToken;
    existing.logger = logger;
    logger?.info?.(`[gbridge] UDS listener hot-swapped on ${socketPath}`);
    return () => scheduleUdsTeardown(socketPath, myGen);
  }
  if (existing) {
    if (existing.closeTimer) {
      clearTimeout(existing.closeTimer);
      existing.closeTimer = null;
    }
    if (existing.readyPoller) {
      clearInterval(existing.readyPoller);
      existing.readyPoller = null;
    }
    if (existing.retryTimer) {
      clearTimeout(existing.retryTimer);
      existing.retryTimer = null;
    }
    activeUdsListeners.delete(socketPath);
    try { existing.server?.closeAllConnections?.(); } catch (err) { ignoreCleanupError(err); }
    try { existing.server?.close?.(); } catch (err) { ignoreCleanupError(err); }
  }

  const entry = {
    gen: myGen,
    core,
    bearerToken,
    logger,
    server: null,
    closeTimer: null,
    retryTimer: null,
    readyPoller: null,
  };

  try {
    mkdirSync(dirname(socketPath), { recursive: true, mode: 0o700 });
    try { chmodSync(dirname(socketPath), 0o700); } catch (err) { logSuppressed(logger, 'uds', err, { level: 'debug', detail: 'chmod 0700 on UDS parent dir failed' }); }
  } catch (err) {
    logger?.warn?.('[gbridge] failed to create UDS parent dir:', err?.message || err);
  }
  try { unlinkSync(socketPath); } catch (err) { ignoreCleanupError(err); }

  const server = createServer((req, res) => {
    if (entry.core?.hub?._disposed) {
      applyLoopbackCors(req, res);
      sendError(res, new GbridgeError(503, 'gbridge/reloading', 'bridge reloading, retry shortly', { retryable: true }));
      return;
    }
    Promise.resolve(
      entry.core.handleHttp(req, res, { mode: 'uds', bearerToken: entry.bearerToken }),
    ).catch((err) => {
      entry.logger?.warn?.('[gbridge] UDS request error:', err?.message || err);
    });
  });
  // Strictly exceed Dart `HttpClient.idleTimeout` so Node never closes a pooled UDS socket mid-flight!
  server.keepAliveTimeout = 65_000;
  server.headersTimeout = 70_000;
  server.requestTimeout = 0; // Local UDS may stream large uploads or long tool RPCs.
  server.on('clientError', (err, socket) => {
    if (err?.code !== 'ECONNRESET' && socket?.writable) {
      try { socket.end('HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n'); } catch (endErr) { ignoreCleanupError(endErr); }
    }
    try { socket?.destroy?.(); } catch (destroyErr) { ignoreCleanupError(destroyErr); }
  });
  let listenAttempts = 0;
  server.on('error', (err) => {
    if (err?.code === 'EADDRINUSE' && listenAttempts < 4 && activeUdsListeners.get(socketPath) === entry) {
      listenAttempts += 1;
      const probe = netConnect(socketPath);
      let handled = false;
      probe.once('connect', () => {
        if (handled) return;
        handled = true;
        probe.destroy();
        entry.logger?.warn?.(`[gbridge] UDS ${socketPath} already actively bound by another process`);
        activeUdsListeners.delete(socketPath);
      });
      probe.once('error', () => {
        if (handled) return;
        handled = true;
        probe.destroy();
        try { unlinkSync(socketPath); } catch (unlinkErr) { ignoreCleanupError(unlinkErr); }
        entry.retryTimer = setTimeout(() => {
          entry.retryTimer = null;
          if (activeUdsListeners.get(socketPath) !== entry) return;
          try { server.listen(socketPath); } catch (retryErr) { ignoreCleanupError(retryErr); }
        }, 120 * listenAttempts);
        entry.retryTimer.unref?.();
      });
      return;
    }
    if (!server.listening && activeUdsListeners.get(socketPath) === entry) {
      activeUdsListeners.delete(socketPath);
    }
    entry.logger?.warn?.('[gbridge] UDS listener error:', err?.message || err);
  });
  server.on('upgrade', (req, socket, head) => {
    try {
      if (entry.core?.hub?._disposed) {
        rejectUpgrade(socket, 503, 'Service Unavailable');
        return;
      }
      const { pathname } = parseUrl(req, PREFIX);
      if (pathname !== '/stream') {
        const lanCtx = entry.core.gateway?.ctx ?? {};
        const wsInfo = resolveLocalWebServerInfo(lanCtx);
        if (wsInfo.canProxyOnLan) {
          const auth = admitRequest(req, {
            mode: 'lan',
            ctx: lanCtx,
            bearerToken: entry.bearerToken,
            lanPort: entry.boundPort,
          });
          if (!auth.ok) {
            rejectUpgrade(socket, auth.status, auth.status === 401 ? 'Unauthorized' : 'Forbidden');
            return;
          }
          void proxyUpgradeToLocalWebServer(req, socket, head, entry, lanCtx, wsInfo);
          return;
        }
        rejectUpgrade(socket, 404, 'Not Found');
        return;
      }
      entry.core.handleUpgrade(req, socket, head, { mode: 'uds', bearerToken: entry.bearerToken });
    } catch {
      rejectUpgrade(socket, 400, 'Bad Request');
    }
  });
  entry.server = server;
  activeUdsListeners.set(socketPath, entry);

  try {
    server.listen(socketPath, () => {
      try { chmodSync(socketPath, 0o600); } catch (err) {
        entry.logger?.warn?.('[gbridge] failed to chmod 0600 on UDS:', err?.message || err);
      }
      entry.logger?.info?.(`[gbridge] UDS listener ready on ${socketPath}`);
      // Signal Android's stdout watcher the exact instant core chat/model endpoints AND the
      // `connection` owner Peer (`BrowserAuth.create()`) are both ready so `RuntimeController.kt`
      // never declares `DSH READY` before `assertPeerLive(peer)` can succeed!
      let endpointsReadyEmitted = false;
      const clearReadyPoller = () => {
        if (entry.readyPoller) {
          clearInterval(entry.readyPoller);
          entry.readyPoller = null;
        }
      };
      const checkAndEmitEndpointsReady = () => {
        if (endpointsReadyEmitted) return true;
        const gw = entry.core?.gateway;
        if (!gw || entry.core?.hub?._disposed) return true;
        const peerOk = typeof gw.peerReady === 'boolean'
          ? gw.peerReady
          : (typeof gw.ctx?.inject !== 'function' || Boolean(gw.resolvePeer?.()));
        const chatOk = gw.has('session/list') && gw.has('session/prompt');
        const modelsOk = gw.has('session/modelCatalog');
        if (peerOk && chatOk && (modelsOk || (typeof gw.countEndpoints === 'function' ? gw.countEndpoints() : gw.listEndpoints().length) >= 20)) {
          endpointsReadyEmitted = true;
          clearReadyPoller();
          entry.logger?.info?.('[gbridge] UDS endpoints ready');
          return true;
        }
        return false;
      };
      entry.checkEndpointsReady = checkAndEmitEndpointsReady;
      if (!checkAndEmitEndpointsReady()) {
        const startedAt = Date.now();
        entry.readyPoller = setInterval(() => {
          if (checkAndEmitEndpointsReady() || Date.now() - startedAt > 8000 || activeUdsListeners.get(socketPath) !== entry) {
            clearReadyPoller();
          }
        }, 25);
        entry.readyPoller.unref?.();
      }
    });
  } catch (err) {
    activeUdsListeners.delete(socketPath);
    logger?.warn?.('[gbridge] UDS listen failed:', err?.message || err);
  }
  return () => scheduleUdsTeardown(socketPath, myGen);
}

/**
 * Create the live zero-conflict Pairing & LAN Bridge controller shared by:
 *   - `/api/gbridge/pairing` (DSH Desktop Electron IPC + `dsh web` HTTP)
 *   - `/gbridge/v1/pairing` (GrassBag mobile API)
 *   - `/gbridge/ui` (standalone browser QR dashboard)
 *   - `/grassbag` slash command
 */
export function createPairingController(ctx, core, config = {}) {
  const logger = ctx.logger ?? console;
  const udsPath = core.udsPath;
  const profileName = ctx.get?.('profileContext')?.name;
  const isDesktopProfile = profileName === 'desktop';
  const surface = udsPath ? 'android' : (isDesktopProfile ? 'desktop' : 'web');

  const envLanPort = Number(process.env.GBRIDGE_LAN_PORT || 0);
  const cfgPort = Number(config.lanPort ?? (envLanPort > 0 ? envLanPort : 3081));
  let preferredPort = Number.isFinite(cfgPort) && cfgPort >= 0 && cfgPort <= 65535 ? cfgPort : 3081;
  const lanHost = typeof config.lanHost === 'string' && config.lanHost.trim()
    ? config.lanHost.trim()
    : (process.env.GBRIDGE_LAN_HOST || '0.0.0.0');
  // Lazy-resolve LAN token so Android UDS mode avoids synchronous token file I/O on cold boot.
  let lanToken = null;
  const getLanToken = () => {
    if (!lanToken) {
      lanToken = resolveOrCreateLanToken(config.lanToken ?? process.env.GBRIDGE_LAN_TOKEN);
    }
    return lanToken;
  };
  let lanHandle = null;
  let lanWanted = false;
  let lanPausedByUser = false;
  let lanOpChain = Promise.resolve();
  let disposed = false;
  let mdnsHandle = null;
  let mdnsStarting = false;
  const mdnsEnabled = config.mdns !== false && process.env.GBRIDGE_MDNS !== '0' && !udsPath;

  const PAIRING_CODE_TTL_MS = Number.isFinite(Number(config.pairingCodeTtlMs)) && Number(config.pairingCodeTtlMs) >= 1000
    ? Number(config.pairingCodeTtlMs)
    : 10 * 60 * 1000;
  const expiredPairCodes = new Set();
  const createFreshPairingSession = () => {
    const now = Date.now();
    return {
      code: randomBytes(6).toString('hex'),
      status: 'waiting', // 'waiting' | 'connecting' | 'connected'
      createdAt: now,
      expiresAt: now + PAIRING_CODE_TTL_MS,
      connectedAt: null,
      deviceLabel: null,
      clientConnId: null,
    };
  };
  let pairingSession = createFreshPairingSession();

  const retirePairingCode = (code) => {
    if (!code) return;
    expiredPairCodes.add(code);
    if (expiredPairCodes.size > 64) {
      const oldest = expiredPairCodes.values().next().value;
      if (oldest !== undefined) expiredPairCodes.delete(oldest);
    }
  };

  const rotatePairingSession = () => {
    retirePairingCode(pairingSession.code);
    pairingSession = createFreshPairingSession();
    qrCache.clear();
    return pairingSession;
  };

  const ensureActivePairingSession = () => {
    if (pairingSession.status === 'waiting' && Date.now() > pairingSession.expiresAt) {
      rotatePairingSession();
    }
    return pairingSession;
  };

  const inferDeviceLabel = (clientId) => {
    const raw = String(clientId || '').toLowerCase();
    if (raw.includes('ios') || raw.includes('iphone')) return '你的 iPhone';
    if (raw.includes('ipad')) return '你的 iPad';
    if (raw.includes('web')) return '你的浏览器';
    return '你的手机';
  };

  const verifyPairCode = (rawCode, { touchConnecting = false } = {}) => {
    const code = String(rawCode || '').trim();
    if (!code) return { ok: true };
    const now = Date.now();
    if (safeEqualString(code, pairingSession.code) && now <= pairingSession.expiresAt) {
      if (touchConnecting && pairingSession.status === 'waiting') {
        pairingSession.status = 'connecting';
      }
      return { ok: true };
    }
    return { ok: false, expired: true };
  };

  const prevOnClientWelcomed = core.hub.onClientWelcomed;
  core.hub.onClientWelcomed = (client, msg) => {
    if (typeof prevOnClientWelcomed === 'function') {
      try { prevOnClientWelcomed(client, msg); } catch (_) {}
    }
    if (disposed || client?.mode === 'uds') return;
    const msgCode = typeof msg?.pairCode === 'string' ? msg.pairCode.trim() : '';
    const now = Date.now();
    const matchedCode = msgCode &&
      safeEqualString(msgCode, pairingSession.code) &&
      now <= pairingSession.expiresAt;
    const matchedConnecting = !msgCode &&
      pairingSession.status === 'connecting' &&
      now <= pairingSession.expiresAt;
    if (matchedCode || matchedConnecting) {
      pairingSession.status = 'connected';
      pairingSession.connectedAt = now;
      pairingSession.clientConnId = client.id;
      pairingSession.deviceLabel = inferDeviceLabel(msg?.clientId || client.clientId);
    }
  };

  const syncMdnsAdvertisement = () => {
    if (!mdnsEnabled || disposed) return;
    const wsInfo = inspectWebServerBinding(ctx);
    const lanBound = lanHandle?.address?.();
    const lanPort = (lanBound && typeof lanBound === 'object') ? lanBound.port : null;
    const lanListening = Boolean(lanHandle?.isListening?.() && lanPort);
    const activePort = (wsInfo.isRemotelyReachable && !lanListening)
      ? wsInfo.port
      : (lanListening ? lanPort : (wsInfo.isRemotelyReachable ? wsInfo.port : null));
    if (!activePort) {
      if (mdnsHandle) {
        try { mdnsHandle.dispose(); } catch (err) { ignoreCleanupError(err); }
        mdnsHandle = null;
      }
      return;
    }
    const mdnsPayload = {
      hostName: hostname() || 'DSH',
      port: activePort,
      surface,
      dshVersion: detectDshVersion(ctx),
      bridgeVersion: core.version,
      requiresAuth: true,
    };
    if (!mdnsHandle && !mdnsStarting) {
      mdnsStarting = true;
      loadMdnsModule()
        .then(({ startMdnsAdvertiser }) => {
          mdnsStarting = false;
          if (disposed || mdnsHandle) return;
          mdnsHandle = startMdnsAdvertiser({
            ...mdnsPayload,
            getIpv4List: () => listReachableNetworkInterfaces().map((item) => item.ip),
            logger,
          });
        })
        .catch((err) => {
          mdnsStarting = false;
          logSuppressed(logger, 'mdns', err, { level: 'debug', detail: 'lazy mDNS module load failed' });
        });
    } else if (mdnsHandle) {
      mdnsHandle.update(mdnsPayload);
    }
  };

  const runLanOp = (fn) => {
    const next = lanOpChain.then(fn, fn);
    lanOpChain = next.catch(() => {});
    return next;
  };

  const resolveSharedWebToken = () => {
    const explicit = core.udsToken || process.env.GBRIDGE_TOKEN || null;
    if (explicit) return explicit;
    try {
      const conn = ctx?.get?.('connection');
      if (typeof conn?.authenticatedUrl === 'function') {
        const authed = conn.authenticatedUrl('http://127.0.0.1/');
        const t = new URL(authed).searchParams.get('token');
        if (t && t.trim()) return t.trim();
      }
    } catch (err) {
      logSuppressed(logger, 'pairing', err, { level: 'debug', detail: 'failed to extract shared web token' });
    }
    return null;
  };

  const computeShouldAutoEnableLan = () => {
    if (udsPath || lanPausedByUser) return false;
    if (config.lanEnabled === false || process.env.GBRIDGE_LAN_ENABLED === '0') return false;
    const wsInfo = inspectWebServerBinding(ctx);
    // ZERO-CONFLICT RULE: If `dsh web` is ALREADY bound to a non-loopback LAN/proxy host,
    // NEVER open a redundant second port unless the user explicitly forced `lanEnabled: true`!
    if (wsInfo.isRemotelyReachable && config.lanEnabled !== true && process.env.GBRIDGE_LAN_ENABLED !== '1') {
      return false;
    }
    return config.lanEnabled === true ||
      process.env.GBRIDGE_LAN_ENABLED === '1' ||
      (Number.isFinite(envLanPort) && envLanPort > 0) ||
      isDesktopProfile;
  };

  const stopLan = (immediate = true) => runLanOp(async () => {
    lanWanted = false;
    try { core.hub.disconnectByMode('lan', 4001, 'lan bridge stopped'); } catch (err) { logSuppressed(logger, 'pairing', err, { detail: 'disconnectByMode(lan) failed on stopLan' }); }
    const prev = lanHandle;
    lanHandle = null;
    if (prev) {
      try { await prev.dispose({ immediate }); } catch (err) { ignoreCleanupError(err); }
    }
    syncMdnsAdvertisement();
  });

  const stopLanIfDisabled = (immediate = true) => runLanOp(async () => {
    if (lanWanted || disposed) return;
    try { core.hub.disconnectByMode('lan', 4001, 'lan bridge stopped'); } catch (err) { logSuppressed(logger, 'pairing', err, { detail: 'disconnectByMode(lan) failed on stopLanIfDisabled' }); }
    const prev = lanHandle;
    lanHandle = null;
    if (prev) {
      try { await prev.dispose({ immediate }); } catch (err) { ignoreCleanupError(err); }
    }
    syncMdnsAdvertisement();
  });

  const startLan = (portOverride, { deferPrevDispose = false, onDeferredDispose } = {}) => runLanOp(async () => {
    if (udsPath || disposed) return;
    if (portOverride !== undefined) preferredPort = portOverride;
    const wsInfo = inspectWebServerBinding(ctx);
    const avoidPorts = wsInfo.port ? [wsInfo.port] : [];
    const prev = lanHandle;
    const prevPort = prev?.address?.()?.port;
    const canDeferPrev = Boolean(deferPrevDispose && prev && prevPort && prevPort !== preferredPort);
    lanHandle = null;
    if (prev && !canDeferPrev) {
      try { await prev.dispose({ immediate: true }); } catch (err) { ignoreCleanupError(err); }
    }
    if (disposed) {
      if (canDeferPrev) {
        try { await prev.dispose({ immediate: true }); } catch (err) { ignoreCleanupError(err); }
      }
      return;
    }
    lanWanted = true;
    const nextHandle = startLanBridgeListener(core, {
      host: lanHost,
      port: preferredPort,
      avoidPorts,
      token: getLanToken(),
      surface,
      logger,
      getPairingSnapshot: () => getSnapshot(),
      verifyPairCode,
    });
    if (disposed) {
      try { await nextHandle.dispose({ immediate: true }); } catch (err) { ignoreCleanupError(err); }
      if (canDeferPrev) {
        try { await prev.dispose({ immediate: true }); } catch (err) { ignoreCleanupError(err); }
      }
      return;
    }
    lanHandle = nextHandle;
    await nextHandle.ready;
    syncMdnsAdvertisement();
    if (canDeferPrev) {
      if (typeof onDeferredDispose === 'function') {
        onDeferredDispose(() => {
          try { prev.dispose({ immediate: true }); } catch (err) { ignoreCleanupError(err); }
        });
      } else {
        try { await prev.dispose({ immediate: true }); } catch (err) { ignoreCleanupError(err); }
      }
    }
    if (disposed) {
      lanHandle = null;
      try { await nextHandle.dispose({ immediate: true }); } catch (err) { ignoreCleanupError(err); }
    }
  });

  const qrCache = new Map();
  const buildEndpoints = (port, tokenForUrl, pairCode) => {
    if (!port) return [];
    const rawHostLabel = (hostname() || 'DSH').trim();
    const hostLabel = rawHostLabel.length > 24 ? rawHostLabel.slice(0, 24) : rawHostLabel;
    const ifaces = listReachableNetworkInterfaces();
    return ifaces.map((item) => {
      const base = `http://${item.ip}:${port}`;
      const qs = new URLSearchParams();
      if (tokenForUrl) qs.set('token', tokenForUrl);
      if (hostLabel) qs.set('name', hostLabel);
      if (pairCode) qs.set('p', pairCode);
      const url = qs.toString() ? `${base}/?${qs.toString()}` : base;
      const pairQs = new URLSearchParams({ url: base });
      if (tokenForUrl) pairQs.set('token', tokenForUrl);
      if (hostLabel) pairQs.set('name', hostLabel);
      if (pairCode) pairQs.set('p', pairCode);
      const pairUri = `grassbag://pair?${pairQs.toString()}`;
      let qrUrl = url;
      if (Buffer.byteLength(qrUrl, 'utf8') > 200) {
        const compactQs = new URLSearchParams();
        if (tokenForUrl) compactQs.set('token', tokenForUrl);
        if (pairCode) compactQs.set('p', pairCode);
        qrUrl = compactQs.toString() ? `${base}/?${compactQs.toString()}` : base;
      }
      let qr = qrCache.get(qrUrl) ?? null;
      if (qr === null) {
        try {
          qr = buildQrPathData(encodeQrMatrix(qrUrl), 3);
          if (qrCache.size >= 16) {
            const oldestKey = qrCache.keys().next().value;
            if (oldestKey !== undefined) qrCache.delete(oldestKey);
          }
          qrCache.set(qrUrl, qr);
        } catch (err) {
          logSuppressed(logger, 'pairing', err, { detail: 'QR code generation failed for pairing endpoint' });
        }
      }
      return {
        iface: item.iface,
        label: item.label,
        kind: item.kind,
        ip: item.ip,
        port,
        recommended: item.recommended,
        url,
        pairUri,
        qr,
      };
    });
  };

  const getSnapshot = () => {
    const activePair = ensureActivePairingSession();
    const wsInfo = inspectWebServerBinding(ctx);
    const lanBound = lanHandle?.address?.();
    const lanPort = (lanBound && typeof lanBound === 'object') ? lanBound.port : null;
    const lanListening = Boolean(lanHandle?.isListening?.() && lanPort);
    const lanError = lanHandle?.error?.() ?? null;

    let mode = 'loopback-only';
    let activePort = null;
    let activeToken = null;
    let portConflictAvoided = false;

    if (wsInfo.isRemotelyReachable && !lanListening) {
      mode = 'shared-webserver';
      activePort = wsInfo.port;
      activeToken = resolveSharedWebToken();
    } else if (lanListening) {
      mode = 'lan-bridge';
      activePort = lanPort;
      activeToken = lanHandle.token;
      portConflictAvoided = Boolean(lanHandle.conflictAvoided?.());
    } else if (wsInfo.isRemotelyReachable) {
      mode = 'shared-webserver';
      activePort = wsInfo.port;
      activeToken = resolveSharedWebToken();
    }

    if (activePort && !mdnsHandle && mdnsEnabled && !disposed) {
      syncMdnsAdvertisement();
    }

    const endpoints = buildEndpoints(activePort, activeToken, activePair.code);
    const activeDeviceConnected = Boolean(
      activePair.clientConnId && core.hub.clients.has(activePair.clientConnId),
    );
    const effectivePairStatus = (lanWanted && !lanListening && lanError)
      ? 'error'
      : activePair.status;

    return {
      v: 1,
      bridgeVersion: core.version,
      dshVersion: detectDshVersion(ctx),
      hostName: hostname() || 'DSH',
      platform: process.platform,
      arch: process.arch,
      surface,
      mode,
      activePort,
      portConflictAvoided,
      hasBridgeToken: mode === 'lan-bridge' || Boolean(activeToken),
      canRotateToken: mode === 'lan-bridge',
      token: activeToken,
      connectedClients: core.hub.clients.size,
      pairingSession: {
        code: activePair.code,
        status: effectivePairStatus,
        expiresAt: activePair.expiresAt,
        connectedAt: activePair.connectedAt,
        deviceLabel: activePair.deviceLabel,
        activeDeviceConnected,
      },
      webServer: {
        available: wsInfo.available,
        host: wsInfo.host,
        port: wsInfo.port,
        isLoopback: wsInfo.isLoopback,
        isRemotelyReachable: wsInfo.isRemotelyReachable,
      },
      lan: {
        enabled: lanWanted,
        listening: lanListening,
        host: lanHost,
        port: lanPort,
        preferredPort,
        error: lanError,
      },
      autoUpdate: core.pluginAutoUpdater?.getSummarySnapshot?.() ?? null,
      endpoints,
      primaryEndpoint: endpoints[0] ?? null,
    };
  };

  const applyAction = async (body = {}, { deferLanStop = false, deferPrevDispose = false, onDeferredDispose } = {}) => {
    const action = String(body?.action || '').trim();
    if (action === 'newPairingCode') {
      rotatePairingSession();
      return getSnapshot();
    }
    if (action === 'rotateToken') {
      lanToken = persistRotatedLanToken();
      if (lanHandle) lanHandle.setToken(lanToken);
      rotatePairingSession();
      // Immediately revoke active LAN WebSocket sessions so rotated-out devices must re-authorize.
      try { core.hub.disconnectByMode('lan', 4001, 'token rotated'); } catch (err) { logSuppressed(logger, 'pairing', err, { detail: 'disconnectByMode(lan) failed on token rotation' }); }
      return getSnapshot();
    }
    if (action === 'setLanEnabled') {
      const enabled = Boolean(body?.enabled);
      if (enabled) {
        lanPausedByUser = false;
        await startLan();
        return getSnapshot();
      }
      lanPausedByUser = true;
      if (deferLanStop) {
        lanWanted = false;
        const snap = getSnapshot();
        const sharedOk = Boolean(snap.webServer?.isRemotelyReachable);
        const sharedToken = resolveSharedWebToken();
        const sharedEndpoints = sharedOk ? buildEndpoints(snap.webServer.port, sharedToken, pairingSession.code) : [];
        return {
          ...snap,
          mode: sharedOk ? 'shared-webserver' : 'loopback-only',
          activePort: sharedOk ? snap.webServer.port : null,
          hasBridgeToken: Boolean(sharedToken),
          canRotateToken: false,
          token: sharedOk ? sharedToken : null,
          lan: {
            ...snap.lan,
            enabled: false,
            listening: false,
          },
          endpoints: sharedEndpoints,
          primaryEndpoint: sharedEndpoints[0] ?? null,
        };
      }
      await stopLan(true);
      return getSnapshot();
    }
    if (action === 'setLanPort') {
      const nextPort = Number(body?.port);
      if (!Number.isInteger(nextPort) || nextPort < 0 || nextPort > 65535) {
        throw new GbridgeError(400, 'gbridge/invalid_port', 'port must be an integer between 0 and 65535');
      }
      lanPausedByUser = false;
      await startLan(nextPort, {
        deferPrevDispose: Boolean(deferPrevDispose),
        onDeferredDispose,
      });
      return getSnapshot();
    }
    if (action === 'setAutoUpdate' && core.pluginAutoUpdater) {
      core.pluginAutoUpdater.setConfig({
        autoUpdateBridge: typeof body?.autoUpdateBridge === 'boolean' ? body.autoUpdateBridge : undefined,
        autoUpdatePlugins: typeof body?.autoUpdatePlugins === 'boolean' ? body.autoUpdatePlugins : undefined,
      });
      return getSnapshot();
    }
    if (action === 'checkPluginUpdates' && core.pluginAutoUpdater) {
      await core.pluginAutoUpdater.checkForUpdates();
      return getSnapshot();
    }
    if (action === 'applyPluginUpdates' && core.pluginAutoUpdater) {
      await core.pluginAutoUpdater.applyUpdates({
        target: typeof body?.target === 'string' ? body.target : 'all',
        force: Boolean(body?.force),
        detachBridgeSwap: true,
      });
      return getSnapshot();
    }
    throw new GbridgeError(400, 'gbridge/unknown_action', `unsupported pairing action: ${action || '(empty)'}`);
  };

  return {
    computeShouldAutoEnableLan,
    startLan,
    stopLan,
    stopLanIfDisabled,
    verifyPairCode,
    rotatePairingSession,
    getSnapshot,
    applyAction,
    dispose: () => {
      disposed = true;
      lanWanted = false;
      if (mdnsHandle) {
        try { mdnsHandle.dispose(); } catch (err) { ignoreCleanupError(err); }
        mdnsHandle = null;
      }
      if (lanHandle) {
        try { lanHandle.dispose({ immediate: false }); } catch (err) { ignoreCleanupError(err); }
        lanHandle = null;
      }
    },
  };
}

/**
 * Standard Cordis plugin entrypoint (`dsh plugin add` / `dsh web --patch`).
 */
export function apply(ctx, config = {}) {
  const logger = ctx.logger ?? console;
  const core = createGbridgeCore(ctx, config);
  const pairing = createPairingController(ctx, core, config);
  core.setPairingController(pairing);

  // Public Cordis service allowing other plugins to register native SDUI views on GrassBag.
  if (typeof ctx.provide === 'function') {
    ctx.provide('gbridge', {
      version: core.version,
      bootId: core.bootId,
      getPairingSnapshot: () => pairing.getSnapshot(),
      registerSurface: (surface) => core.sdui.register(surface),
      publishEvent: (channel, type, data) => core.hub.publish(channel, type, data),
      lookupModelSpec: async (query, opts = {}) => {
        const { ensureModelsDevCatalog, formatPublicSpec, lookupModelSpecFromCatalog } = await loadModelsDevModule();
        const catalog = await ensureModelsDevCatalog({ logger });
        return formatPublicSpec(lookupModelSpecFromCatalog(catalog, query, opts));
      },
      autoCompleteModels: async (models, opts = {}) => {
        const { handleModelsDevMutation } = await loadModelsDevModule();
        return handleModelsDevMutation({ action: 'enrich', models, ...opts }, { gateway: core.gateway, logger });
      },
    });
  }

  ctx.effect(() => () => {
    pairing.dispose();
    core.dispose({ preserveActiveEphemeral: true });
  }, 'gbridge: core lifecycle');

  if (typeof ctx.inject === 'function') {
    // Automatically migrate any historical session logs containing legacy inline `{ type: 'image', data }`
    // tool results (from older `phone_screenshot` calls) into durable `ctx.attachments` refs so poisoned
    // sessions recover cleanly on boot without crashing `dsh-llm-pi-ai` / `dsh-llm-deepseek`.
    let legacyImageRepairTriggered = false;
    ctx.inject(['attachments'], (attCtx) => {
      if (legacyImageRepairTriggered) return;
      legacyImageRepairTriggered = true;
      const dshHome = process.env.DSH_HOME || join(homedir(), '.dsh');
      let sweepTimer = null;
      let deferredRepairTimer = null;
      let attDisposed = false;
      attCtx.effect?.(() => () => {
        attDisposed = true;
        if (sweepTimer) {
          clearTimeout(sweepTimer);
          sweepTimer = null;
        }
        if (deferredRepairTimer) {
          clearTimeout(deferredRepairTimer);
          deferredRepairTimer = null;
        }
      }, 'gbridge: attachments background repair');
      // Defer one-time legacy attachment symlink sweep off the startup critical path;
      // individual uploads still self-heal on demand in `POST /uploads` if needed.
      const attSweepMarker = join(dshHome, 'attachments', 'v1', '.symlinks-repaired-v1');
      if (!existsSync(attSweepMarker)) {
        sweepTimer = setTimeout(() => {
          sweepTimer = null;
          if (attDisposed) return;
          void (async () => {
            try {
              const repaired = await repairAllBrokenAttachmentSymlinksAsync(dshHome, logger);
              if (repaired > 0) {
                logger?.info?.(`[gbridge] repaired ${repaired} legacy broken attachment symlink(s)`);
              }
              if (!attDisposed && existsSync(dirname(attSweepMarker))) {
                await writeFile(attSweepMarker, '1\n', 'utf8');
              }
            } catch (err) {
              logger?.warn?.('[gbridge] attachment symlink repair failed:', err?.message || err);
            }
          })();
        }, 4000);
        sweepTimer.unref?.();
      }
      // Fast-path O(1) skip once historical sessions have been migrated cleanly (avoids loading zlib & repair module).
      const legacyRepairMarker = join(dshHome, '.gbridge-legacy-image-repair-v1.json');
      if (process.env.GBRIDGE_FORCE_LEGACY_IMAGE_SCAN !== '1' && existsSync(legacyRepairMarker)) return;
      const attachments = attCtx.attachments ?? attCtx.get?.('attachments');
      let repairStarted = false;
      const startLegacyRepair = () => {
        if (repairStarted || attDisposed) return;
        repairStarted = true;
        if (deferredRepairTimer) {
          clearTimeout(deferredRepairTimer);
          deferredRepairTimer = null;
        }
        const repairPromise = import('./session-image-repair.js')
          .then(({ hasLegacyInlineImageRepairCompleted, repairLegacyInlineImageSessions }) => {
            if (attDisposed || hasLegacyInlineImageRepairCompleted(dshHome)) return null;
            return repairLegacyInlineImageSessions({
              dshHome,
              attachments,
              logger,
              onAttachmentWriteFailed: (digest) =>
                repairBrokenAttachmentSymlinksForDigestAsync(dshHome, digest, logger),
            });
          })
          .catch((err) => {
            logger?.warn?.('[gbridge] legacy inline image session scan failed:', err?.message || err);
          });
        core.setLegacyImageRepairPromise(repairPromise);
      };
      core.setLegacyImageRepairTrigger(startLegacyRepair);
      // Defer background legacy image scan off the startup critical path; `POST /sessions/:id/messages`
      // triggers it immediately via `waitForLegacyImageRepair` if a user sends before 5s!
      deferredRepairTimer = setTimeout(startLegacyRepair, 5000);
      deferredRepairTimer.unref?.();
    });

    // Start (or restart across Cordis service reloads) host event pump as soon as BOTH `typertGateway` & `connection` are mounted.
    ctx.inject(['typertGateway', 'connection'], (svcCtx) => {
      core.hub.restartHostEventPump();
      if (core.udsPath) {
        activeUdsListeners.get(core.udsPath)?.checkEndpointsReady?.();
      }
      svcCtx.effect?.(() => () => {
        if (!core.hub._disposed) {
          core.hub.restartHostEventPump();
        }
      }, 'gbridge: host $events pump');
    });
    ctx.inject(['typertGateway'], () => {
      if (core.gateway.resolvePeer()) {
        core.hub.startHostEventPump();
      }
    });

    // Automatically enrich `llm.discoverModels` across DSH Desktop, `dsh web` ("获取可用模型"), and RPC
    // callers so bare `/v1/models` listings receive `name`, `contextWindow`, `maxTokens`, and vision
    // `inputModalities` from `models.dev` without manual lookup!
    ctx.inject(['llm'], (llmCtx) => {
      const llmSvc = llmCtx.llm ?? llmCtx.get?.('llm');
      if (!llmSvc || typeof llmSvc.discoverModels !== 'function' || llmSvc.discoverModels[DISCOVER_WRAPPED_SYM]) {
        return;
      }
      llmCtx.effect(() => {
        const origDiscover = llmSvc.discoverModels;
        if (typeof origDiscover !== 'function' || origDiscover[DISCOVER_WRAPPED_SYM]) {
          return () => {};
        }
        const wrappedDiscover = async function gbridgeEnrichedDiscoverModels(settingsNs, request, signal) {
          const rawModels = await origDiscover.call(this, settingsNs, request, signal);
          if (!Array.isArray(rawModels) || rawModels.length === 0) return rawModels;
          try {
            const { enrichDiscoveredModels } = await loadModelsDevModule();
            return await enrichDiscoveredModels(rawModels, {
              providerHint: typeof request?.provider === 'string' ? request.provider : '',
              baseURL: typeof request?.baseURL === 'string'
                ? request.baseURL
                : (typeof request?.baseUrl === 'string' ? request.baseUrl : ''),
              logger,
            });
          } catch (err) {
            logSuppressed(logger, 'models-dev', err, { level: 'debug', detail: 'llm.discoverModels enrichment fallback' });
            return rawModels;
          }
        };
        Object.defineProperty(wrappedDiscover, DISCOVER_WRAPPED_SYM, { value: true });
        llmSvc.discoverModels = wrappedDiscover;
        return () => {
          if (llmSvc.discoverModels === wrappedDiscover) {
            llmSvc.discoverModels = origDiscover;
          }
        };
      }, 'gbridge: llm.discoverModels models.dev enrichment');
    });

    // Register `/api/gbridge/pairing` on DSH's `connection.fetch` so BOTH Electron Desktop (IPC)
    // and `dsh web` (HTTP cookie auth) can query & control QR pairing seamlessly!
    ctx.inject(['connection'], (connCtx) => {
      if (typeof connCtx.connection?.fetch?.register === 'function') {
        connCtx.effect(() => connCtx.connection.fetch.register({
          path: PAIRING_API_PATH,
          methods: ['GET', 'POST'],
          requestBody: 'buffered',
          fetch: async (request) => {
            try {
              if (request.method === 'POST') {
                const text = await request.text();
                let body = {};
                if (text) {
                  try { body = JSON.parse(text); } catch {
                    throw new GbridgeError(400, 'gbridge/invalid_json', 'invalid JSON payload');
                  }
                }
                const next = await pairing.applyAction(body);
                return new Response(JSON.stringify(next), {
                  status: 200,
                  headers: { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store' },
                });
              }
              return new Response(JSON.stringify(pairing.getSnapshot()), {
                status: 200,
                headers: { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store' },
              });
            } catch (err) {
              const status = err instanceof GbridgeError ? err.status : 500;
              const code = err instanceof GbridgeError ? err.code : 'gbridge/internal_error';
              return new Response(JSON.stringify({ error: { code, message: err?.message || String(err) } }), {
                status,
                headers: { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store' },
              });
            }
          },
        }), 'gbridge: /api/gbridge/pairing');

        // Register `/api/gbridge/presets` on DSH's `connection.fetch` so BOTH Desktop Electron (IPC)
        // and `dsh web` can list, export (`.zip` / YAML / batch `.zip`), and import presets inside
        // the `dsh-gbridge` plugin UI without extra auth setup!
        connCtx.effect(() => connCtx.connection.fetch.register({
          path: PRESETS_API_PATH,
          methods: ['GET', 'POST'],
          requestBody: 'buffered',
          fetch: async (request) => {
            try {
              const reqUrl = new URL(request.url, 'http://gbridge.local');
              const {
                ensurePresetsReady,
                exportAllPresetsZip,
                exportPresetYaml,
                exportPresetZip,
                importPresetPackage,
                listPresetsEnriched,
              } = await loadPresetManager();
              await ensurePresetsReady({ ctx, gateway: core.gateway, hub: core.hub, peer: null, logger });
              if (request.method === 'POST') {
                const text = await request.text();
                let body = {};
                if (text) {
                  try { body = JSON.parse(text); } catch {
                    throw new GbridgeError(400, 'gbridge/invalid_json', 'invalid JSON payload');
                  }
                }
                const imported = await importPresetPackage({
                  ctx,
                  gateway: core.gateway,
                  hub: core.hub,
                  peer: null,
                  body,
                });
                return new Response(JSON.stringify({ v: 1, ...imported }), {
                  status: 201,
                  headers: { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store' },
                });
              }

              const exportAll = reqUrl.searchParams.get('exportAll');
              if (exportAll === '1' || exportAll === 'true') {
                const allZip = await exportAllPresetsZip({ ctx, gateway: core.gateway, peer: null });
                const safeName = allZip.filename.replace(/["\\\r\n]/g, '_');
                return new Response(allZip.buffer, {
                  status: 200,
                  headers: {
                    'content-type': 'application/zip',
                    'content-disposition': `attachment; filename="${safeName}"`,
                    'cache-control': 'no-store',
                  },
                });
              }

              const exportId = (reqUrl.searchParams.get('export') || '').trim();
              if (exportId) {
                const format = (reqUrl.searchParams.get('format') || 'zip').trim().toLowerCase();
                if (format === 'yaml') {
                  const yamlPayload = await exportPresetYaml({ ctx, gateway: core.gateway, peer: null, presetId: exportId });
                  return new Response(JSON.stringify({ v: 1, ...yamlPayload }), {
                    status: 200,
                    headers: { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store' },
                  });
                }
                const exported = await exportPresetZip({ ctx, gateway: core.gateway, peer: null, presetId: exportId });
                const safeName = exported.filename.replace(/["\\\r\n]/g, '_');
                return new Response(exported.buffer, {
                  status: 200,
                  headers: {
                    'content-type': 'application/zip',
                    'content-disposition': `attachment; filename="${safeName}"`,
                    'cache-control': 'no-store',
                  },
                });
              }

              const enriched = await listPresetsEnriched({ ctx, gateway: core.gateway, peer: null });
              return new Response(JSON.stringify({ v: 1, presets: enriched.presets, selectedDefault: enriched.selectedDefault }), {
                status: 200,
                headers: { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store' },
              });
            } catch (err) {
              const status = err instanceof GbridgeError ? err.status : 500;
              const code = err instanceof GbridgeError ? err.code : 'gbridge/internal_error';
              return new Response(JSON.stringify({ error: { code, message: err?.message || String(err) } }), {
                status,
                headers: { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store' },
              });
            }
          },
        }), 'gbridge: /api/gbridge/presets');

        // Register `/api/gbridge/models-dev` on DSH's `connection.fetch` so BOTH Desktop Electron (IPC)
        // and `dsh web` can search `models.dev`, enrich draft model rows, and one-click auto-complete
        // configured provider models inside DSH's Models Settings page!
        connCtx.effect(() => connCtx.connection.fetch.register({
          path: MODELS_DEV_API_PATH,
          methods: ['GET', 'POST'],
          requestBody: 'buffered',
          fetch: async (request) => {
            try {
              const reqUrl = new URL(request.url, 'http://gbridge.local');
              const { handleModelsDevMutation, handleModelsDevQuery } = await loadModelsDevModule();
              if (request.method === 'POST') {
                const text = await request.text();
                let body = {};
                if (text) {
                  try { body = JSON.parse(text); } catch {
                    throw new GbridgeError(400, 'gbridge/invalid_json', 'invalid JSON payload');
                  }
                }
                const result = await handleModelsDevMutation(body, {
                  gateway: core.gateway,
                  peer: null,
                  logger,
                });
                return new Response(JSON.stringify(result), {
                  status: 200,
                  headers: { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store' },
                });
              }
              const result = await handleModelsDevQuery(reqUrl.searchParams, {
                gateway: core.gateway,
                peer: null,
                logger,
              });
              return new Response(JSON.stringify(result), {
                status: 200,
                headers: { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store' },
              });
            } catch (err) {
              const status = err instanceof GbridgeError ? err.status : 500;
              const code = err instanceof GbridgeError ? err.code : 'gbridge/internal_error';
              return new Response(JSON.stringify({ error: { code, message: err?.message || String(err) } }), {
                status,
                headers: { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store' },
              });
            }
          },
        }), 'gbridge: /api/gbridge/models-dev');
      }
    });

    // Mount `/gbridge/v1`, `/gbridge/v1/stream`, AND `/gbridge/ui` HTML QR dashboard on DSH's webServer!
    ctx.inject(['webServer'], (webCtx) => {
      const admission = createWebAdmission();
      webCtx.effect(() => webCtx.webServer.register({
        auth: admission.auth,
        kind: 'prefix',
        path: PREFIX,
        handler: (req, res, ...scope) => {
          return Promise.resolve(core.handleHttp(req, res, admission.options(scope))).catch((err) => {
            logger?.warn?.('[gbridge] webServer HTTP error:', err?.message || err);
          });
        },
      }), 'gbridge: HTTP /gbridge/v1');

      webCtx.effect(() => webCtx.webServer.registerUpgrade({
        path: STREAM_PATH,
        auth: admission.auth,
        handler: (req, socket, head, ...scope) => core.handleUpgrade(req, socket, head, admission.options(scope)),
      }), 'gbridge: WS /gbridge/v1/stream');

      webCtx.effect(() => webCtx.webServer.register({
        kind: 'exact',
        path: UI_PATH,
        auth: admission.auth,
        handler: (req, res, ...scope) => {
          const auth = admitRequest(req, { ...admission.options(scope), ctx: webCtx });
          if (!auth.ok) {
            sendError(res, new GbridgeError(auth.status, auth.code, auth.message));
            return;
          }
          return loadPairingUi()
            .then(({ renderPairingDashboardHtml }) => {
              if (res.writableEnded || res.destroyed) return;
              if (auth.peer?.signal?.aborted) {
                sendError(res, new GbridgeError(403, 'gbridge/forbidden', 'host identity expired'));
                return;
              }
              const cspNonce = randomBytes(16).toString('base64');
              res.writeHead(200, {
                'content-type': 'text/html; charset=utf-8',
                'cache-control': 'no-store',
                ...buildHtmlSecurityHeaders({ scriptNonce: cspNonce, allowInlineStyle: true }),
              });
              res.end(renderPairingDashboardHtml(pairing.getSnapshot(), {
                apiPath: PAIRING_API_PATH,
                presetsApiPath: PRESETS_API_PATH,
                modelsApiPath: MODELS_DEV_API_PATH,
                cspNonce,
              }));
            })
            .catch((err) => {
              sendError(res, new GbridgeError(500, 'gbridge/ui_render_failed', err?.message || String(err)));
            });
        },
      }), 'gbridge: HTML /gbridge/ui');
    });

    // Defer live registration of GrassBag local presets (`<dshHome>/grassbag-presets/*`) off the
    // cold-boot critical path (so mounting local preset Cordis subtrees never stalls `bridge.sock`
    // or `GET /bootstrap`). Any `/presets` or custom-preset `POST /sessions` request triggers
    // `ensureLiveLocalPresetsSynced()` immediately on demand if it arrives earlier!
    ctx.inject(['agentPresets'], (apCtx) => {
      const presetSyncTimer = setTimeout(() => {
        void loadPresetManager()
          .then(({ ensureLiveLocalPresetsSynced }) => ensureLiveLocalPresetsSynced(apCtx, logger))
          .catch((err) => {
            logSuppressed(logger, 'preset-manager', err, { detail: 'deferred syncLiveLocalPresets failed' });
          });
      }, 2500);
      presetSyncTimer.unref?.();
      apCtx.effect(() => () => {
        clearTimeout(presetSyncTimer);
        if (presetManagerModulePromise) {
          void presetManagerModulePromise
            .then(({ disposeAllLiveLocalPresets }) => disposeAllLiveLocalPresets())
            .catch(ignoreCleanupError);
        }
      }, 'gbridge: live local presets');
    });

    // Optional `/grassbag` slash command so users can inspect their QR/pairing URL from any chat!
    ctx.inject(['commands'], (cmdCtx) => {
      if (typeof cmdCtx.commands?.register === 'function') {
        try {
          cmdCtx.effect(() => cmdCtx.commands.register({
            name: 'grassbag',
            description: '显示 GrassBag 手机连接链接与端口状态',
            execute: async () => {
              const snap = pairing.getSnapshot();
              const lines = [
                `GrassBag 连接助手 v${snap.bridgeVersion}（${snap.mode === 'shared-webserver' ? `复用 DSH Web :${snap.activePort}` : snap.mode === 'lan-bridge' ? `内置局域网桥接 :${snap.activePort}` : '仅本机回环'}）`,
              ];
              if (snap.primaryEndpoint?.url) {
                lines.push(`推荐配对链接：${snap.primaryEndpoint.url}`);
              } else {
                lines.push('提示：请在左侧栏「手机连接」面板开启局域网桥接，即可显示扫码二维码。');
              }
              lines.push(`已连接手机客户端：${snap.connectedClients}`);
              return { message: lines.join('\n') };
            },
          }), 'gbridge: /grassbag command');
        } catch (err) {
          logSuppressed(logger, 'commands', err, { detail: 'failed to register /grassbag slash command' });
        }
      }
    });
  }

  // Optional Android local UID-isolated Unix Domain Socket listener.
  const udsPath = core.udsPath;
  const udsToken = core.udsToken;
  if (udsPath && udsToken) {
    if (ctx.get?.('typertGateway') || typeof ctx.inject !== 'function') {
      ctx.effect(() => startUdsListener(core, udsPath, udsToken, logger), 'gbridge: UDS listener');
    } else {
      ctx.inject(['typertGateway'], (readyCtx) => {
        readyCtx.effect(() => startUdsListener(core, udsPath, udsToken, logger), 'gbridge: UDS listener');
      });
    }
  }

  // Zero-conflict Desktop / loopback LAN Bridge startup:
  // Wait for `typertGateway` so Desktop's internal webServer binding is already known and avoided!
  const maybeStartLan = () => {
    if (pairing.computeShouldAutoEnableLan() && !pairing.getSnapshot()?.lan?.listening) {
      pairing.startLan().catch((err) => {
        logger?.warn?.('[gbridge] auto-start LAN bridge failed:', err?.message || err);
      });
    }
  };
  if (ctx.get?.('typertGateway') || typeof ctx.inject !== 'function') {
    maybeStartLan();
  } else {
    ctx.inject(['typertGateway'], () => {
      maybeStartLan();
    });
  }
}
