/**
 * GrassBag Local Container Transport Resilience Module (`transport-resilience.mjs`)
 *
 * Shared by BOTH Android (`runtime/shims/android-shim.mjs`) and iOS (`runtime/shims/ios/ios-shim.mjs`)
 * local DSH containers. Zero external dependencies; zero weakening of TLS certificate verification.
 *
 * Eliminates high-frequency mobile/campus/VPN/proxy transport errors such as:
 *   `[TRANSPORT] Connection error.: Client network socket disconnected before secure TLS connection was established (ECONNRESET)`
 *
 * Defense-in-depth layers:
 * 1. Dual-stack & socket hardening (`ipv4first`, tuned Happy Eyeballs timeout, 15s TCP keep-alive).
 * 2. Proxy env normalization (downgrades loopback `https://127.0.0.1:...` to `http://...`, always
 *    preserves loopback `NO_PROXY` entries).
 * 3. `tls.connect` pre-handshake error tagging: distinguishes with 100% certainty between a socket
 *    disconnect BEFORE `secureConnect` (zero HTTP bytes ever sent — 100% idempotent-safe even for
 *    POST LLM turns) vs. a post-TLS socket hang-up (never blindly retried on non-idempotent POST).
 * 4. Safe Undici global & custom dispatcher pool draining (without destroying live `Agent`s ->
 *    never causes `UND_ERR_DESTROYED`), initial keep-alive timeout tightening (`15s` / `30s`), and
 *    idle `http(s).globalAgent.freeSockets` purging on network switches / foreground resume / faults.
 * 5. Resilient `globalThis.fetch` wrapper with AbortSignal-aware jittered backoff and privacy-safe
 *    structured diagnostic logging to `stderr`.
 */
import dns from 'node:dns';
import * as nodeModule from 'node:module';
import net from 'node:net';
import tls from 'node:tls';

const { createRequire, syncBuiltinESMExports } = nodeModule;

function loadBuiltinSync(specifier) {
  if (typeof process.getBuiltinModule === 'function') {
    const mod = process.getBuiltinModule(specifier);
    if (mod) return mod;
  }
  try {
    return createRequire(import.meta.url)(specifier);
  } catch {
    return null;
  }
}

export const PRE_TLS_HANDSHAKE_ERROR_SYM = Symbol.for('grassbag.preTlsHandshakeError');
const SOCKET_KEEPALIVE_PATCHED_SYM = Symbol.for('grassbag.socketKeepAlivePatched');
const TLS_CONNECT_PATCHED_SYM = Symbol.for('grassbag.tlsConnectPatched');
const FETCH_RESILIENCE_PATCHED_SYM = Symbol.for('grassbag.fetchResiliencePatched');

export const UNDICI_DISPATCHER_V7_SYM = Symbol.for('undici.globalDispatcher.2');
export const UNDICI_DISPATCHER_V6_SYM = Symbol.for('undici.globalDispatcher.1');

export const DEFAULT_KEEP_ALIVE_TIMEOUT_MS = 15_000;
export const DEFAULT_KEEP_ALIVE_MAX_TIMEOUT_MS = 30_000;
export const DEFAULT_CONNECT_TIMEOUT_MS = 15_000;
export const DEFAULT_AUTO_SELECT_FAMILY_TIMEOUT_MS = 1_000;
export const DEFAULT_LOOPBACK_NO_PROXY = '127.0.0.1,localhost,::1';

const UNDICI_POOL_CONTAINER_SYM_NAMES = new Set([
  'Symbol(clients)',
  'Symbol(no proxy agent)',
  'Symbol(http proxy agent)',
  'Symbol(https proxy agent)',
  'Symbol(proxy agent)',
  'Symbol(proxy client)',
]);

const PERMANENT_TLS_CODES = new Set([
  'CERT_HAS_EXPIRED',
  'CERT_NOT_YET_VALID',
  'DEPTH_ZERO_SELF_SIGNED_CERT',
  'SELF_SIGNED_CERT_IN_CHAIN',
  'UNABLE_TO_VERIFY_LEAF_SIGNATURE',
  'UNABLE_TO_GET_ISSUER_CERT',
  'UNABLE_TO_GET_ISSUER_CERT_LOCALLY',
  'ERR_TLS_CERT_ALTNAME_INVALID',
  'ERR_SSL_WRONG_VERSION_NUMBER',
  'ERR_TLS_INVALID_PROTOCOL_VERSION',
  'ERR_SSL_NO_PROTOCOLS_AVAILABLE',
  'ERR_SSL_UNSUPPORTED_PROTOCOL',
  'ERR_SSL_TLSV1_ALERT_UNKNOWN_CA',
  'ERR_SSL_TLSV1_ALERT_PROTOCOL_VERSION',
  'HOSTNAME_MISMATCH',
]);

const RETRYABLE_CODES = new Set([
  'UND_ERR_SOCKET',
  'UND_ERR_CONNECT_TIMEOUT',
  'UND_ERR_HEADERS_TIMEOUT',
  'UND_ERR_CLOSED',
  'UND_ERR_DESTROYED',
  'ECONNRESET',
  'EPIPE',
  'ETIMEDOUT',
  'EAI_AGAIN',
  'ENOTFOUND',
  'EHOSTUNREACH',
  'ENETUNREACH',
  'ENETDOWN',
  'EADDRNOTAVAIL',
  'ECONNABORTED',
  'ECONNREFUSED',
  'ERR_SOCKET_CLOSED',
  'ERR_TLS_HANDSHAKE_TIMEOUT',
  'ERR_SSL_DECRYPTION_FAILED_OR_BAD_RECORD_MAC',
  'ERR_SSL_UNEXPECTED_EOF_WHILE_READING',
]);

// Strictly pre-connect transport codes where zero HTTP request bytes could have reached the server.
const PRE_CONNECT_ONLY_CODES = new Set([
  'EAI_AGAIN',
  'ENOTFOUND',
  'ENETUNREACH',
  'EHOSTUNREACH',
  'ENETDOWN',
  'EADDRNOTAVAIL',
  'ECONNREFUSED',
  'UND_ERR_CONNECT_TIMEOUT',
  'ERR_TLS_HANDSHAKE_TIMEOUT',
]);

// Codes that are pre-request-transmission ONLY when proven to have fired before TLS `secureConnect`.
const PRE_TLS_SOCKET_CODES = new Set([
  'ECONNRESET',
  'EPIPE',
  'ETIMEDOUT',
  'ECONNABORTED',
  'ERR_SOCKET_CLOSED',
  'ERR_SSL_UNEXPECTED_EOF_WHILE_READING',
  'UND_ERR_SOCKET',
  'UND_ERR_CLOSED',
]);

const SAFE_RETRY_METHODS = new Set(['GET', 'HEAD', 'OPTIONS']);

let lastDispatcherResetAtMs = 0;
let initialDispatcherHardened = false;
let lastAppliedProxyUrl = String(
  process.env.HTTPS_PROXY ||
    process.env.HTTP_PROXY ||
    process.env.https_proxy ||
    process.env.http_proxy ||
    '',
).trim();

// Track caller-supplied `init.dispatcher` instances weakly so network switches can drain them too.
const trackedCustomDispatchers = new Set();
const MAX_TRACKED_CUSTOM_DISPATCHERS = 16;

function trackCustomDispatcher(dispatcher) {
  if (!dispatcher || typeof dispatcher !== 'object' || typeof WeakRef !== 'function') return;
  for (const ref of trackedCustomDispatchers) {
    const val = ref.deref();
    if (!val) {
      trackedCustomDispatchers.delete(ref);
    } else if (val === dispatcher) {
      return;
    }
  }
  if (trackedCustomDispatchers.size >= MAX_TRACKED_CUSTOM_DISPATCHERS) {
    const oldest = trackedCustomDispatchers.values().next().value;
    if (oldest) trackedCustomDispatchers.delete(oldest);
  }
  trackedCustomDispatchers.add(new WeakRef(dispatcher));
}

export function isLoopbackHostname(hostname) {
  if (typeof hostname !== 'string') return false;
  const h = hostname.trim().toLowerCase().replace(/^\[|\]$/g, '');
  return h === '127.0.0.1' || h === 'localhost' || h === '::1' || h === '::ffff:127.0.0.1';
}

export function isLoopbackUrl(urlStr) {
  try {
    const u = new URL(urlStr);
    return isLoopbackHostname(u.hostname);
  } catch {
    return false;
  }
}

/**
 * Normalizes a system/env HTTP proxy URL:
 * - Bare `host:port` / `[::1]:port` gets `http://`.
 * - Loopback `https://127.0.0.1:<port>` (common misconfiguration with Clash/Shadowrocket/Surge
 *   local HTTP CONNECT proxies that causes immediate TLS-pre-handshake ECONNRESET) is normalized
 *   to `http://127.0.0.1:<port>`.
 * - Rejects malformed URLs or invalid ports (returns `''`).
 */
export function normalizeProxyUrl(rawProxyUrl, { warnOnDowngrade = false } = {}) {
  const raw = String(rawProxyUrl || '').trim();
  if (!raw) return '';
  let candidate = raw;
  if (!/^[a-zA-Z][a-zA-Z0-9+.-]*:\/\//.test(candidate)) {
    candidate = `http://${candidate}`;
  }
  let parsed;
  try {
    parsed = new URL(candidate);
  } catch {
    return '';
  }
  const proto = parsed.protocol.toLowerCase();
  if (proto !== 'http:' && proto !== 'https:' && proto !== 'socks:' && proto !== 'socks4:' && proto !== 'socks5:') {
    return '';
  }
  if (!parsed.hostname) return '';
  if (parsed.port) {
    const p = Number(parsed.port);
    if (!Number.isInteger(p) || p < 1 || p > 65535) return '';
  }
  if (proto === 'https:' && isLoopbackHostname(parsed.hostname)) {
    parsed.protocol = 'http:';
    if (warnOnDowngrade) {
      try {
        console.warn(
          `[grassbag-transport] normalized loopback proxy scheme https:// -> http:// (${redactProxyForLog(parsed.origin)})`,
        );
      } catch {}
    }
  }
  // Strip trailing slash from bare origin so env vars stay canonical (`http://127.0.0.1:7890`).
  if (parsed.pathname === '/' && !parsed.search && !parsed.hash) {
    return `${parsed.protocol}//${parsed.username ? `${parsed.username}${parsed.password ? `:${parsed.password}` : ''}@` : ''}${parsed.host}`;
  }
  return parsed.href;
}

export function ensureNoProxyHasLoopback(rawNoProxy) {
  const items = [];
  const seen = new Set();
  const add = (entry) => {
    const clean = String(entry || '').trim();
    if (!clean) return;
    const key = clean.toLowerCase();
    if (!seen.has(key)) {
      seen.add(key);
      items.push(clean);
    }
  };
  add('127.0.0.1');
  add('localhost');
  add('::1');
  for (const part of String(rawNoProxy || '').split(',')) {
    add(part);
  }
  return items.join(',');
}

export function redactProxyForLog(proxyUrl) {
  const raw = String(proxyUrl || '').trim();
  if (!raw) return 'off';
  try {
    const u = new URL(raw);
    return `${u.protocol}//${u.host}`;
  } catch {
    return 'configured';
  }
}

/**
 * Sanitizes existing proxy environment variables at container boot:
 * - Normalizes malformed / loopback-HTTPS proxy URLs.
 * - Guarantees `NO_PROXY` / `no_proxy` always exempt loopback addresses when any proxy is set.
 */
export function sanitizeProcessProxyEnv(env = process.env) {
  if (!env || typeof env !== 'object') return false;
  let changed = false;
  let anyProxyActive = false;
  for (const key of ['HTTP_PROXY', 'HTTPS_PROXY', 'http_proxy', 'https_proxy']) {
    const prev = env[key];
    if (typeof prev !== 'string' || !prev.trim()) continue;
    const normalized = normalizeProxyUrl(prev, { warnOnDowngrade: true });
    if (!normalized) {
      delete env[key];
      changed = true;
    } else {
      anyProxyActive = true;
      if (normalized !== prev) {
        env[key] = normalized;
        changed = true;
      }
    }
  }
  for (const key of ['ALL_PROXY', 'all_proxy']) {
    const prev = env[key];
    if (typeof prev !== 'string' || !prev.trim()) continue;
    const normalized = normalizeProxyUrl(prev, { warnOnDowngrade: true });
    if (!normalized) {
      delete env[key];
      changed = true;
    } else {
      anyProxyActive = true;
      if (normalized !== prev) {
        env[key] = normalized;
        changed = true;
      }
    }
  }
  if (anyProxyActive) {
    const mergedNoProxy = ensureNoProxyHasLoopback(env.NO_PROXY || env.no_proxy || '');
    if (env.NO_PROXY !== mergedNoProxy) {
      env.NO_PROXY = mergedNoProxy;
      changed = true;
    }
    if (env.no_proxy !== mergedNoProxy) {
      env.no_proxy = mergedNoProxy;
      changed = true;
    }
  }
  lastAppliedProxyUrl = String(
    env.HTTPS_PROXY || env.HTTP_PROXY || env.https_proxy || env.http_proxy || '',
  ).trim();
  return changed;
}

export function getLastAppliedProxyUrl() {
  return lastAppliedProxyUrl;
}

function resolveAutoSelectFamilyConfig(env = process.env) {
  const enabled = String(env?.GBRIDGE_AUTO_SELECT_FAMILY ?? '1').trim() !== '0';
  const rawTimeout = Number(env?.GBRIDGE_AUTO_SELECT_FAMILY_TIMEOUT_MS);
  const timeoutMs = Number.isFinite(rawTimeout)
    ? Math.max(250, Math.min(5_000, Math.floor(rawTimeout)))
    : DEFAULT_AUTO_SELECT_FAMILY_TIMEOUT_MS;
  return { enabled, timeoutMs };
}

/**
 * Installs dual-stack DNS/Happy-Eyeballs defaults, outbound TCP keep-alive probes,
 * and `tls.connect` pre-handshake error tagging (zero weakening of TLS verification).
 */
export function installDualStackAndKeepAliveHardening({
  enableSocketKeepAlive = true,
  env = process.env,
} = {}) {
  try {
    dns.setDefaultResultOrder?.('ipv4first');
  } catch {}
  try {
    const { enabled, timeoutMs } = resolveAutoSelectFamilyConfig(env);
    net.setDefaultAutoSelectFamily?.(enabled);
    if (enabled) {
      net.setDefaultAutoSelectFamilyAttemptTimeout?.(timeoutMs);
    }
  } catch {}

  if (
    enableSocketKeepAlive &&
    typeof net.Socket?.prototype?.connect === 'function' &&
    !net.Socket.prototype.connect[SOCKET_KEEPALIVE_PATCHED_SYM]
  ) {
    const origSocketConnect = net.Socket.prototype.connect;
    const wrappedConnect = function grassbagKeepAliveConnect(...args) {
      const first = args[0];
      const isUnix =
        typeof first === 'string' ||
        (first && typeof first === 'object' && typeof first.path === 'string' && first.path.length > 0) ||
        (Array.isArray(first) && first[0] && typeof first[0].path === 'string');
      if (!isUnix) {
        const host =
          typeof first === 'object' && first !== null
            ? (Array.isArray(first) ? first[0]?.host : first.host)
            : (typeof args[1] === 'string' ? args[1] : undefined);
        if (!isLoopbackHostname(host)) {
          this.once('connect', () => {
            try {
              this.setKeepAlive(true, 15_000);
              this.setNoDelay(true);
            } catch {}
          });
        }
      }
      return Reflect.apply(origSocketConnect, this, args);
    };
    try {
      Object.defineProperty(wrappedConnect, SOCKET_KEEPALIVE_PATCHED_SYM, { value: true });
    } catch {}
    net.Socket.prototype.connect = wrappedConnect;
  }

  if (typeof tls.connect === 'function' && !tls.connect[TLS_CONNECT_PATCHED_SYM]) {
    const origTlsConnect = tls.connect;
    const wrappedTlsConnect = function grassbagTlsConnect(...args) {
      const sock = Reflect.apply(origTlsConnect, this, args);
      if (sock && typeof sock.once === 'function' && typeof sock.prependListener === 'function') {
        let handshakeDone = false;
        sock.once('secureConnect', () => {
          handshakeDone = true;
        });
        sock.prependListener('error', (err) => {
          if (!handshakeDone && err && typeof err === 'object') {
            try {
              Object.defineProperty(err, PRE_TLS_HANDSHAKE_ERROR_SYM, {
                value: true,
                configurable: true,
              });
            } catch {
              try {
                err[PRE_TLS_HANDSHAKE_ERROR_SYM] = true;
              } catch {}
            }
          }
        });
      }
      return sock;
    };
    try {
      Object.defineProperty(wrappedTlsConnect, TLS_CONNECT_PATCHED_SYM, { value: true });
    } catch {}
    tls.connect = wrappedTlsConnect;
    try {
      syncBuiltinESMExports?.();
    } catch {}
  }
}

function hasUndiciPoolInternals(dispatcher) {
  if (!dispatcher || typeof dispatcher !== 'object') return false;
  try {
    for (const sym of Reflect.ownKeys(dispatcher)) {
      if (typeof sym === 'symbol' && UNDICI_POOL_CONTAINER_SYM_NAMES.has(String(sym))) {
        return true;
      }
    }
  } catch {}
  return false;
}

function findOwnSymbolValue(obj, symbolDesc) {
  if (!obj || typeof obj !== 'object') return undefined;
  try {
    for (const sym of Reflect.ownKeys(obj)) {
      if (typeof sym === 'symbol' && String(sym) === symbolDesc) {
        return obj[sym];
      }
    }
  } catch {}
  return undefined;
}

/**
 * Gracefully drains per-origin keep-alive `Pool` / `Client` entries inside an Undici
 * `Agent`, `EnvHttpProxyAgent`, or `ProxyAgent` WITHOUT calling `agent.close()` / `agent.destroy()`.
 */
export function drainUndiciDispatcherPools(dispatcher, visited = new Set()) {
  if (!dispatcher || typeof dispatcher !== 'object' || visited.has(dispatcher)) {
    return 0;
  }
  visited.add(dispatcher);
  let drained = 0;
  try {
    for (const sym of Reflect.ownKeys(dispatcher)) {
      if (typeof sym !== 'symbol') continue;
      const desc = String(sym);
      if (desc === 'Symbol(clients)') {
        const clientsMap = dispatcher[sym];
        if (clientsMap instanceof Map && clientsMap.size > 0) {
          const entries = [...clientsMap.entries()];
          for (const [origin, pool] of entries) {
            clientsMap.delete(origin);
            drained++;
            try {
              if (pool && typeof pool.close === 'function') {
                Promise.resolve(pool.close()).catch(() => {});
              }
            } catch {}
          }
        }
      } else if (desc === 'Symbol(proxy client)') {
        const proxyClient = dispatcher[sym];
        if (proxyClient && typeof proxyClient.close === 'function') {
          drained++;
          try {
            Promise.resolve(proxyClient.close()).catch(() => {});
          } catch {}
        }
      } else if (
        desc === 'Symbol(no proxy agent)' ||
        desc === 'Symbol(http proxy agent)' ||
        desc === 'Symbol(https proxy agent)' ||
        desc === 'Symbol(proxy agent)'
      ) {
        drained += drainUndiciDispatcherPools(dispatcher[sym], visited);
      }
    }
  } catch {}
  return drained;
}

/**
 * Destroys ONLY idle `freeSockets` on `http.globalAgent` and `https.globalAgent` (never touching
 * active in-flight `sockets`), purging stale half-open sockets for `node:https` / `https-proxy-agent`.
 * Loads `node:http` / `node:https` lazily so importing this module at cold boot never eagerly
 * initializes Node 24's built-in Undici dispatcher.
 */
export function purgeIdleNodeHttpAgents({ skipIfMockDispatcher = false } = {}) {
  if (skipIfMockDispatcher) {
    const s2 = globalThis[UNDICI_DISPATCHER_V7_SYM];
    if (s2 && typeof s2 === 'object' && !hasUndiciPoolInternals(s2)) {
      return 0;
    }
  }
  const httpsMod = loadBuiltinSync('node:https');
  const httpMod = loadBuiltinSync('node:http');
  let purged = 0;
  for (const agent of [httpsMod?.globalAgent, httpMod?.globalAgent]) {
    if (!agent || typeof agent !== 'object') continue;
    const freeMap = agent.freeSockets;
    if (!freeMap || typeof freeMap !== 'object') continue;
    try {
      for (const key of Object.keys(freeMap)) {
        const list = freeMap[key];
        if (!Array.isArray(list)) continue;
        for (const sock of [...list]) {
          try {
            if (sock && !sock.destroyed && typeof sock.destroy === 'function') {
              sock.destroy();
              purged++;
            }
          } catch {}
        }
      }
    } catch {}
  }
  return purged;
}

export function instantiateFreshDispatcher(cur, { forceProxyEnvReload = false } = {}) {
  if (!cur || typeof cur !== 'object') return null;
  const Ctor = cur.constructor;
  if (typeof Ctor !== 'function' || Ctor === Object) return null;
  const origOpts = findOwnSymbolValue(cur, 'Symbol(options)');
  const baseOpts =
    origOpts && typeof origOpts === 'object' && !Array.isArray(origOpts)
      ? { ...origOpts }
      : {};
  if (forceProxyEnvReload && Ctor.name === 'EnvHttpProxyAgent') {
    delete baseOpts.httpProxy;
    delete baseOpts.httpsProxy;
    delete baseOpts.noProxy;
  }
  const baseConnect =
    baseOpts.connect && typeof baseOpts.connect === 'object'
      ? baseOpts.connect
      : {};
  const mergedOpts = {
    ...baseOpts,
    keepAliveTimeout: DEFAULT_KEEP_ALIVE_TIMEOUT_MS,
    keepAliveMaxTimeout: DEFAULT_KEEP_ALIVE_MAX_TIMEOUT_MS,
    connect: { timeout: DEFAULT_CONNECT_TIMEOUT_MS, ...baseConnect },
  };
  let next = null;
  try {
    next = new Ctor(mergedOpts);
  } catch {
    try {
      next = new Ctor();
    } catch {}
  }
  return next && next !== cur ? next : null;
}

function retirePreviousDispatcher(prev, visited = new Set()) {
  if (!prev || typeof prev !== 'object') return;
  if (hasUndiciPoolInternals(prev)) {
    drainUndiciDispatcherPools(prev, visited);
  } else {
    try {
      if (typeof prev.close === 'function') {
        Promise.resolve(prev.close()).catch(() => {});
      }
    } catch {}
  }
}

export function healDestroyedGlobalDispatcherSync() {
  try {
    const s2 = globalThis[UNDICI_DISPATCHER_V7_SYM];
    const s1 = globalThis[UNDICI_DISPATCHER_V6_SYM];
    const s2Dead = Boolean(s2 && (s2.destroyed === true || s2.closed === true));
    const s1IsWrapper = s1?.constructor?.name === 'Dispatcher1Wrapper';
    const s1Dead = Boolean(s1 && !s1IsWrapper && (s1.destroyed === true || s1.closed === true));
    let healed = false;
    if (s2Dead) {
      const next = instantiateFreshDispatcher(s2);
      if (next) {
        globalThis[UNDICI_DISPATCHER_V7_SYM] = next;
        if (s1IsWrapper && typeof s1.constructor === 'function') {
          try {
            globalThis[UNDICI_DISPATCHER_V6_SYM] = new s1.constructor(next);
          } catch {}
        } else if (s1 === s2) {
          globalThis[UNDICI_DISPATCHER_V6_SYM] = next;
        }
        drainUndiciDispatcherPools(s2);
        healed = true;
      }
    }
    if (s1Dead) {
      const nextS1 = instantiateFreshDispatcher(s1);
      if (nextS1) {
        globalThis[UNDICI_DISPATCHER_V6_SYM] = nextS1;
        drainUndiciDispatcherPools(s1);
        healed = true;
      }
    }
    return healed;
  } catch {}
  return false;
}

function hardenInitialGlobalDispatcherOnce() {
  if (initialDispatcherHardened) return false;
  try {
    const s2 = globalThis[UNDICI_DISPATCHER_V7_SYM];
    if (!s2 || typeof s2 !== 'object') return false;
    // Only tighten real built-in Undici dispatchers (avoid replacing test mock dispatchers before net-gen changes).
    if (!hasUndiciPoolInternals(s2)) {
      initialDispatcherHardened = true;
      return false;
    }
    const origOpts = findOwnSymbolValue(s2, 'Symbol(options)');
    if (
      origOpts &&
      typeof origOpts === 'object' &&
      origOpts.keepAliveTimeout === DEFAULT_KEEP_ALIVE_TIMEOUT_MS &&
      origOpts.keepAliveMaxTimeout === DEFAULT_KEEP_ALIVE_MAX_TIMEOUT_MS
    ) {
      initialDispatcherHardened = true;
      return false;
    }
    initialDispatcherHardened = true;
    const next = instantiateFreshDispatcher(s2);
    if (!next) return false;
    const s1 = globalThis[UNDICI_DISPATCHER_V6_SYM];
    const s1IsWrapper = s1?.constructor?.name === 'Dispatcher1Wrapper';
    globalThis[UNDICI_DISPATCHER_V7_SYM] = next;
    if (s1IsWrapper && typeof s1.constructor === 'function') {
      try {
        globalThis[UNDICI_DISPATCHER_V6_SYM] = new s1.constructor(next);
      } catch {}
    } else if (s1 === s2) {
      globalThis[UNDICI_DISPATCHER_V6_SYM] = next;
    }
    drainUndiciDispatcherPools(s2);
    return true;
  } catch {}
  return false;
}

/**
 * Recycles Undici global dispatcher(s), drains any custom/tracked dispatchers, purges idle
 * `http(s).globalAgent` sockets, and applies optional live proxy environment updates.
 */
export function resetTransportPools(proxyInfo = null, { force = false, extraDispatcher = null } = {}) {
  const now = Date.now();
  if (!proxyInfo && !force && now - lastDispatcherResetAtMs < 400) {
    // Still drain an explicit failing custom dispatcher & idle Node agents even during debounce.
    if (extraDispatcher) drainUndiciDispatcherPools(extraDispatcher);
    purgeIdleNodeHttpAgents({ skipIfMockDispatcher: true });
    return false;
  }
  lastDispatcherResetAtMs = now;
  try {
    let proxyChanged = false;
    if (proxyInfo && typeof proxyInfo === 'object' && typeof proxyInfo.proxyUrl === 'string') {
      const proxyUrl = normalizeProxyUrl(proxyInfo.proxyUrl, { warnOnDowngrade: true });
      const noProxy = ensureNoProxyHasLoopback(typeof proxyInfo.noProxy === 'string' ? proxyInfo.noProxy : '');
      proxyChanged = proxyUrl !== lastAppliedProxyUrl;
      lastAppliedProxyUrl = proxyUrl;
      if (proxyUrl) {
        process.env.HTTP_PROXY = proxyUrl;
        process.env.HTTPS_PROXY = proxyUrl;
        process.env.http_proxy = proxyUrl;
        process.env.https_proxy = proxyUrl;
        process.env.NO_PROXY = noProxy;
        process.env.no_proxy = noProxy;
        process.env.NODE_USE_ENV_PROXY = '1';
      } else {
        delete process.env.HTTP_PROXY;
        delete process.env.HTTPS_PROXY;
        delete process.env.http_proxy;
        delete process.env.https_proxy;
        delete process.env.ALL_PROXY;
        delete process.env.all_proxy;
        delete process.env.NO_PROXY;
        delete process.env.no_proxy;
        if (globalThis[UNDICI_DISPATCHER_V7_SYM]?.constructor?.name !== 'EnvHttpProxyAgent') {
          delete process.env.NODE_USE_ENV_PROXY;
        }
      }
    }

    const visited = new Set();
    let recycled = false;
    let drained = 0;
    const s2 = globalThis[UNDICI_DISPATCHER_V7_SYM];
    const s1 = globalThis[UNDICI_DISPATCHER_V6_SYM];
    const s1IsWrapper = s1?.constructor?.name === 'Dispatcher1Wrapper';

    if (s2 && typeof s2 === 'object') {
      const next = instantiateFreshDispatcher(s2, { forceProxyEnvReload: proxyChanged });
      if (next) {
        globalThis[UNDICI_DISPATCHER_V7_SYM] = next;
        if (s1IsWrapper && typeof s1.constructor === 'function') {
          try {
            globalThis[UNDICI_DISPATCHER_V6_SYM] = new s1.constructor(next);
          } catch {}
        } else if (s1 === s2) {
          globalThis[UNDICI_DISPATCHER_V6_SYM] = next;
        }
        retirePreviousDispatcher(s2, visited);
        recycled = true;
        initialDispatcherHardened = true;
      } else {
        drained += drainUndiciDispatcherPools(s2, visited);
      }
      if (s1 && typeof s1 === 'object' && !s1IsWrapper && s1 !== s2) {
        if (s1.destroyed === true || s1.closed === true) {
          const nextS1 = instantiateFreshDispatcher(s1, { forceProxyEnvReload: proxyChanged });
          if (nextS1) {
            globalThis[UNDICI_DISPATCHER_V6_SYM] = nextS1;
            recycled = true;
          }
        }
        drained += drainUndiciDispatcherPools(s1, visited);
      }
    } else if (s1 && typeof s1 === 'object') {
      const nextS1 = instantiateFreshDispatcher(s1, { forceProxyEnvReload: proxyChanged });
      if (nextS1) {
        globalThis[UNDICI_DISPATCHER_V6_SYM] = nextS1;
        retirePreviousDispatcher(s1, visited);
        recycled = true;
      } else {
        drained += drainUndiciDispatcherPools(s1, visited);
      }
    }

    // Drain any extra global undici dispatcher symbols (e.g. future `.3` or external undici).
    try {
      for (const sym of Object.getOwnPropertySymbols(globalThis)) {
        if (sym === UNDICI_DISPATCHER_V7_SYM || sym === UNDICI_DISPATCHER_V6_SYM) continue;
        if (/^Symbol\(undici\.globalDispatcher\.\d+\)$/.test(String(sym))) {
          drained += drainUndiciDispatcherPools(globalThis[sym], visited);
        }
      }
    } catch {}

    if (extraDispatcher) {
      drained += drainUndiciDispatcherPools(extraDispatcher, visited);
    }

    for (const ref of trackedCustomDispatchers) {
      const disp = ref.deref();
      if (!disp) {
        trackedCustomDispatchers.delete(ref);
      } else {
        drained += drainUndiciDispatcherPools(disp, visited);
      }
    }

    const purgedAgents = purgeIdleNodeHttpAgents({ skipIfMockDispatcher: true });
    return recycled || drained > 0 || purgedAgents > 0 || proxyChanged;
  } catch {}
  return false;
}

export function isPermanentTlsError(err) {
  if (!err || typeof err !== 'object') return false;
  let cur = err;
  for (let depth = 0; cur && depth < 6; depth++) {
    const code = typeof cur.code === 'string' ? cur.code : '';
    if (code && PERMANENT_TLS_CODES.has(code)) return true;
    const msg = typeof cur.message === 'string' ? cur.message.toLowerCase() : '';
    if (
      msg.includes('certificate') ||
      msg.includes('self signed') ||
      msg.includes('self-signed') ||
      msg.includes('altname') ||
      msg.includes('wrong version number') ||
      msg.includes('unable to verify') ||
      msg.includes('hostname/ip does not match') ||
      msg.includes('unsupported protocol') ||
      msg.includes('unknown ca')
    ) {
      return true;
    }
    cur = cur.cause;
  }
  return false;
}

export function isRetryableTransportError(err) {
  if (!err || typeof err !== 'object') return false;
  if (err.name === 'AbortError' || err.name === 'TimeoutError') return false;
  if (isPermanentTlsError(err)) return false;
  let sawGenericFetchFailed = false;
  let cur = err;
  for (let depth = 0; cur && depth < 6; depth++) {
    const code = typeof cur.code === 'string' ? cur.code : '';
    if (code && RETRYABLE_CODES.has(code)) return true;
    if (cur[PRE_TLS_HANDSHAKE_ERROR_SYM] === true) return true;
    const msg = typeof cur.message === 'string' ? cur.message.toLowerCase() : '';
    if (
      msg.includes('other side closed') ||
      msg.includes('socket hang up') ||
      msg.includes('econnreset') ||
      msg.includes('etimedout') ||
      msg.includes('eai_again') ||
      msg.includes('enotfound') ||
      msg.includes('ehostunreach') ||
      msg.includes('enetunreach') ||
      msg.includes('econnrefused') ||
      msg.includes('connect timeout') ||
      msg.includes('tls handshake timeout') ||
      msg.includes('unexpected eof') ||
      msg.includes('tls connection was disconnected') ||
      msg.includes('before secure tls connection was established')
    ) {
      return true;
    }
    if (msg === 'fetch failed') {
      sawGenericFetchFailed = true;
    }
    cur = cur.cause;
  }
  return sawGenericFetchFailed;
}

/**
 * Returns `true` ONLY when we have mathematical certainty that ZERO HTTP request bytes were
 * transmitted to the upstream server (DNS failure, TCP connect failure/refusal/timeout, OR TLS
 * socket disconnect BEFORE `secureConnect` completed).
 *
 * Safe to retry even for non-idempotent `POST` LLM chat turns (with replayable bodies).
 * Returns `false` for post-TLS `ECONNRESET` (`socket hang up` / `other side closed` /
 * `UND_ERR_SOCKET` / `UND_ERR_HEADERS_TIMEOUT`) and ALL permanent TLS certificate errors.
 */
export function isPreConnectOrPreTlsError(err) {
  if (!err || typeof err !== 'object') return false;
  if (err.name === 'AbortError' || err.name === 'TimeoutError') return false;
  if (isPermanentTlsError(err)) return false;
  let cur = err;
  for (let depth = 0; cur && depth < 6; depth++) {
    const code = typeof cur.code === 'string' ? cur.code : '';
    if (code && PRE_CONNECT_ONLY_CODES.has(code)) {
      return true;
    }
    const msg = typeof cur.message === 'string' ? cur.message.toLowerCase() : '';
    if (
      msg.includes('before secure tls connection was established') ||
      msg.includes('tls handshake timeout')
    ) {
      return true;
    }
    if (cur[PRE_TLS_HANDSHAKE_ERROR_SYM] === true) {
      if (
        (code && (PRE_TLS_SOCKET_CODES.has(code) || PRE_CONNECT_ONLY_CODES.has(code))) ||
        msg.includes('econnreset') ||
        msg.includes('socket') ||
        msg.includes('unexpected eof') ||
        msg.includes('hang up') ||
        msg.includes('timed out') ||
        msg.includes('disconnected')
      ) {
        return true;
      }
    }
    cur = cur.cause;
  }
  return false;
}

export function classifyTransportError(err) {
  if (!err || typeof err !== 'object') return { reason: 'unknown', code: '', message: '' };
  if (isPermanentTlsError(err)) {
    const detail = extractDeepestErrorDetail(err);
    return { reason: 'permanent_tls_error', ...detail };
  }
  let cur = err;
  for (let depth = 0; cur && depth < 6; depth++) {
    const code = typeof cur.code === 'string' ? cur.code : '';
    const msg = typeof cur.message === 'string' ? cur.message : '';
    const lower = msg.toLowerCase();
    if (
      lower.includes('before secure tls connection was established') ||
      lower.includes('tls handshake timeout') ||
      cur[PRE_TLS_HANDSHAKE_ERROR_SYM] === true
    ) {
      return { reason: 'pre_tls_handshake_reset', code: code || 'ECONNRESET', message: msg };
    }
    if (code === 'EAI_AGAIN' || code === 'ENOTFOUND') {
      return { reason: 'pre_connect_dns', code, message: msg };
    }
    if (code === 'UND_ERR_CONNECT_TIMEOUT' || code === 'ERR_TLS_HANDSHAKE_TIMEOUT') {
      return { reason: 'pre_connect_timeout', code, message: msg };
    }
    if (code === 'ECONNREFUSED') {
      return { reason: 'pre_connect_refused', code, message: msg };
    }
    if (code === 'ENETUNREACH' || code === 'EHOSTUNREACH' || code === 'ENETDOWN' || code === 'EADDRNOTAVAIL') {
      return { reason: 'pre_connect_network', code, message: msg };
    }
    cur = cur.cause;
  }
  const detail = extractDeepestErrorDetail(err);
  return { reason: 'post_connect_transport_fault', ...detail };
}

function extractDeepestErrorDetail(err) {
  let code = '';
  let message = '';
  let cur = err;
  for (let depth = 0; cur && depth < 6; depth++) {
    if (typeof cur.code === 'string' && cur.code) code = cur.code;
    if (typeof cur.message === 'string' && cur.message) message = cur.message;
    cur = cur.cause;
  }
  return { code, message };
}

function extractUrlString(input) {
  if (typeof input === 'string') return input;
  if (input instanceof URL) return input.href;
  if (input && typeof input === 'object' && typeof input.url === 'string') return input.url;
  return '';
}

function extractSafeHostForLog(urlStr) {
  try {
    const u = new URL(urlStr);
    return u.host || u.hostname || 'unknown';
  } catch {
    return 'unknown';
  }
}

function extractMethod(input, init) {
  const raw =
    init?.method ??
    (input && typeof input === 'object' && !(input instanceof URL) ? input.method : undefined) ??
    'GET';
  return String(raw).trim().toUpperCase() || 'GET';
}

function isBodyReplayable(input, init) {
  const body = init?.body;
  if (body !== undefined && body !== null) {
    if (
      typeof body === 'string' ||
      body instanceof ArrayBuffer ||
      ArrayBuffer.isView(body) ||
      body instanceof URLSearchParams ||
      (typeof Blob !== 'undefined' && body instanceof Blob)
    ) {
      return true;
    }
    return false;
  }
  if (
    input &&
    typeof input === 'object' &&
    !(input instanceof URL) &&
    input.body !== undefined &&
    input.body !== null
  ) {
    return false;
  }
  return true;
}

function withFreshConnectionHeader(input, init) {
  const sourceHeaders =
    init?.headers !== undefined
      ? init.headers
      : (input && typeof input === 'object' && !(input instanceof URL) ? input.headers : undefined);
  const headers = new Headers(sourceHeaders || undefined);
  headers.set('connection', 'close');
  return { ...(init || {}), headers };
}

function sleepWithSignal(ms, signal) {
  return new Promise((resolve, reject) => {
    if (signal?.aborted) {
      reject(signal.reason ?? Object.assign(new Error('Aborted'), { name: 'AbortError' }));
      return;
    }
    const onAbort = () => {
      clearTimeout(timer);
      reject(signal.reason ?? Object.assign(new Error('Aborted'), { name: 'AbortError' }));
    };
    const timer = setTimeout(() => {
      signal?.removeEventListener?.('abort', onAbort);
      resolve();
    }, ms);
    signal?.addEventListener?.('abort', onAbort, { once: true });
  });
}

function parseCustomRetryDelays(raw) {
  if (!raw || typeof raw !== 'string') return null;
  const nums = raw
    .split(',')
    .map((s) => Number(s.trim()))
    .filter((n) => Number.isFinite(n) && n >= 0 && n <= 15_000)
    .map((n) => Math.floor(n));
  return nums.length > 0 ? nums.slice(0, 5) : null;
}

/**
 * Wraps a `fetch` implementation with safe pre-TLS / pre-connect retry, Undici pool draining,
 * idle `http(s).globalAgent` purging, AbortSignal support, and privacy-safe diagnostic logging.
 */
export function createResilientFetch(
  origFetch,
  {
    platform = 'local',
    beforeRequestSync = null,
    onTransportFaultSync = null,
    allowLoopback = false,
    safeDelaysMs = [350, 900, 1800],
    preTlsDelaysMs = [300, 750, 1600],
    logger = (line) => {
      try {
        console.warn(line);
      } catch {}
    },
  } = {},
) {
  const envDelays = parseCustomRetryDelays(process.env.GBRIDGE_FETCH_RETRY_DELAYS_MS);
  const effectiveSafeDelays = envDelays || safeDelaysMs;
  const effectivePreTlsDelays = envDelays || preTlsDelaysMs;
  const allowLoopbackEffective =
    allowLoopback || process.env.GBRIDGE_TEST_ALLOW_LOOPBACK_FETCH_RETRY === '1';

  return async function grassbagResilientFetch(input, init) {
    const urlStr = extractUrlString(input);
    const method = extractMethod(input, init);
    const signal = init?.signal ?? (input && typeof input === 'object' ? input.signal : undefined);
    const customDispatcher =
      init && typeof init === 'object' && init.dispatcher && typeof init.dispatcher === 'object'
        ? init.dispatcher
        : null;
    if (customDispatcher) {
      trackCustomDispatcher(customDispatcher);
    }

    const isLoopback = Boolean(urlStr) && isLoopbackUrl(urlStr);
    const isOutboundTarget = Boolean(urlStr) && (!isLoopback || allowLoopbackEffective);
    const isSafeMethod = SAFE_RETRY_METHODS.has(method);
    const eligibleTarget = isOutboundTarget && isBodyReplayable(input, init);
    const delaysMs = isSafeMethod ? effectiveSafeDelays : effectivePreTlsDelays;

    if (isOutboundTarget) {
      healDestroyedGlobalDispatcherSync();
      try {
        beforeRequestSync?.();
      } catch {}
    }

    let attempt = 0;
    while (true) {
      try {
        const effectiveInit = attempt === 0 ? init : withFreshConnectionHeader(input, init);
        const response = await origFetch(input, effectiveInit);
        if (isOutboundTarget && !initialDispatcherHardened) {
          hardenInitialGlobalDispatcherOnce();
        }
        if (attempt > 0) {
          const host = extractSafeHostForLog(urlStr);
          const proxyTag = redactProxyForLog(
            process.env.HTTPS_PROXY || process.env.HTTP_PROXY || process.env.https_proxy || process.env.http_proxy || '',
          );
          logger(
            `[grassbag-transport] recovered platform=${platform} attempt=${attempt + 1} method=${method} host=${host} proxy=${proxyTag}`,
          );
        }
        return response;
      } catch (err) {
        const retryableTransport = isRetryableTransportError(err);
        if (retryableTransport && isOutboundTarget) {
          try {
            onTransportFaultSync?.();
          } catch {}
          resetTransportPools(null, { force: true, extraDispatcher: customDispatcher });
        }
        const canRetryThisError =
          eligibleTarget &&
          (isSafeMethod ? retryableTransport : isPreConnectOrPreTlsError(err));
        if (!canRetryThisError || attempt >= delaysMs.length || signal?.aborted) {
          if (isOutboundTarget && (attempt > 0 || (retryableTransport && !signal?.aborted))) {
            const detail = classifyTransportError(err);
            const host = extractSafeHostForLog(urlStr);
            const proxyTag = redactProxyForLog(
              process.env.HTTPS_PROXY || process.env.HTTP_PROXY || process.env.https_proxy || process.env.http_proxy || '',
            );
            logger(
              `[grassbag-transport] failed platform=${platform} retries=${attempt} method=${method} host=${host} proxy=${proxyTag} reason=${detail.reason} code=${detail.code || 'none'} msg=${JSON.stringify(detail.message || err?.message || '')}`,
            );
          }
          throw err;
        }
        const detail = classifyTransportError(err);
        const baseDelay = delaysMs[attempt++];
        const jittered = baseDelay > 0 ? Math.round(baseDelay * (0.85 + Math.random() * 0.3)) : 0;
        const host = extractSafeHostForLog(urlStr);
        const proxyTag = redactProxyForLog(
          process.env.HTTPS_PROXY || process.env.HTTP_PROXY || process.env.https_proxy || process.env.http_proxy || '',
        );
        logger(
          `[grassbag-transport] retry ${attempt}/${delaysMs.length} platform=${platform} method=${method} host=${host} proxy=${proxyTag} reason=${detail.reason} code=${detail.code || 'none'} delayMs=${jittered}`,
        );
        await sleepWithSignal(jittered, signal);
      }
    }
  };
}

export function installResilientFetch(options = {}) {
  if (
    typeof globalThis.fetch !== 'function' ||
    process.env.GBRIDGE_FETCH_RESILIENCE === '0' ||
    globalThis.fetch[FETCH_RESILIENCE_PATCHED_SYM]
  ) {
    return false;
  }
  const origFetch = globalThis.fetch.bind(globalThis);
  const wrapped = createResilientFetch(origFetch, options);
  try {
    Object.defineProperty(wrapped, FETCH_RESILIENCE_PATCHED_SYM, { value: true });
  } catch {}
  globalThis.fetch = wrapped;
  return true;
}
