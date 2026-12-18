/**
 * GrassBag Android Container Compatibility & Fast-Boot Shim (`android-shim.mjs`)
 * Loaded via: `--import=/opt/shims/android-shim.mjs` (for DSH engine)
 *
 * Solves Android unprivileged container (tawcroot / PRoot) compatibility and cold-start
 * bottlenecks without patching `@deepseek-ai/dsh`:
 * 1. Missing or unreadable `/etc/resolv.conf` -> safe DNS server fallback
 * 2. Cross-mount `EXDEV` errors on `fs.rename` between `/root`, `/tmp`, `/sdcard`
 * 3. Restricted `/proc/stat` or `/proc/net` causing `os.cpus()` / `os.networkInterfaces()` errors
 * 4. High-hit self-uninstalling boot-time fs cache (`realpathSync`, `existsSync`, `statSync`,
 *    `lstatSync`, `readFileSync` for `package.json`, URL path support, pre-populated `node_modules`
 *    index, and negative caching of `/opt/node_modules`, `/node_modules`, `/root/.dsh/profiles/...`)
 * 5. Automatic V8 `module.flushCompileCache()` persistence after `dsh web:` boots
 */
import dns from 'node:dns';
import fs from 'node:fs';
import * as nodeModule from 'node:module';
import net from 'node:net';
import os from 'node:os';
import { basename as pathBasename, dirname as pathDirname, join as pathJoin, resolve as pathResolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { isMainThread } from 'node:worker_threads';

const { syncBuiltinESMExports } = nodeModule;

// 0. Android mobile dual-stack & TCP keep-alive hardening:
// - Prefer IPv4 first so glibc `getaddrinfo()` never stalls on blackholed mobile/Wi-Fi AAAA routes.
// - Enable Happy Eyeballs (`autoSelectFamily`) with a brisk 500ms fallback timeout.
// - Enable 15s TCP keep-alive probes on outbound non-loopback sockets so mobile carrier NATs
//   and Android OEM background firewalls (OriginOS / HyperOS / ColorOS) never silently reap
//   long-lived DeepSeek reasoning/SSE connections while operating other apps!
try {
  dns.setDefaultResultOrder?.('ipv4first');
} catch {}
try {
  net.setDefaultAutoSelectFamily?.(true);
  net.setDefaultAutoSelectFamilyAttemptTimeout?.(500);
} catch {}

const isLocalAndroid = process.env.GBRIDGE_LOCAL_ANDROID === '1';

if (isLocalAndroid && typeof net.Socket?.prototype?.connect === 'function') {
  const origSocketConnect = net.Socket.prototype.connect;
  net.Socket.prototype.connect = function grassbagKeepAliveConnect(...args) {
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
      const isLoopback =
        host === '127.0.0.1' || host === '::1' || host === 'localhost' || host === '::ffff:127.0.0.1';
      if (!isLoopback) {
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
}

// Schedule V8 compile-cache flushes for long-running DSH daemons that never exit cleanly
// (force-stop / kill bypasses Node's default exit-only compile-cache flush).
let compileCacheFlushScheduled = false;
function flushCompileCacheNow() {
  if (!isMainThread || !process.env.NODE_COMPILE_CACHE) return;
  const flushFn = nodeModule.flushCompileCache ?? nodeModule.default?.flushCompileCache;
  if (typeof flushFn === 'function') {
    try { flushFn(); } catch {}
  }
}
function scheduleCompileCacheFlush(delaysMs = [1200, 6000, 22000]) {
  if (compileCacheFlushScheduled || !isMainThread || !process.env.NODE_COMPILE_CACHE) return;
  const flushFn = nodeModule.flushCompileCache ?? nodeModule.default?.flushCompileCache;
  if (typeof flushFn !== 'function') return;
  compileCacheFlushScheduled = true;
  for (const ms of delaysMs) {
    const t = setTimeout(() => {
      flushCompileCacheNow();
    }, ms);
    t.unref?.();
  }
}
if (isMainThread && process.env.NODE_COMPILE_CACHE) {
  for (const sig of ['SIGTERM', 'SIGINT']) {
    try {
      process.prependListener(sig, () => {
        flushCompileCacheNow();
      });
    } catch {}
  }
}

// 1. Ensure DNS servers stay populated and track `/etc/resolv.conf` changes across Wi-Fi/5G/VPN switches.
// Also monitor `/run/grassbag/net-gen` (atomically updated by Android ConnectivityManager / proxy toggle)
// so `undici`'s global HTTP/TLS keep-alive pool is immediately recycled on Wi-Fi <-> 5G / VPN / proxy
// handoffs — preventing `POST /v1/messages` LLM turns from picking up poisoned half-open sockets!
let lastResolvKey = '';
let lastNetGenKey = '';
const NET_GEN_FILE = process.env.GBRIDGE_NET_GEN_FILE || '/run/grassbag/net-gen';
// Node 24 (Undici v7) stores its live Agent on `undici.globalDispatcher.2` while keeping a v6
// `Dispatcher1Wrapper` on `undici.globalDispatcher.1`; Node 20/22 (Undici v6) uses `.1` directly.
const UNDICI_DISPATCHER_V7_SYM = Symbol.for('undici.globalDispatcher.2');
const UNDICI_DISPATCHER_V6_SYM = Symbol.for('undici.globalDispatcher.1');
let lastDispatcherResetAtMs = 0;
let lastAppliedProxyUrl = String(
  process.env.HTTPS_PROXY ||
    process.env.HTTP_PROXY ||
    process.env.https_proxy ||
    process.env.http_proxy ||
    '',
).trim();

const UNDICI_POOL_CONTAINER_SYM_NAMES = new Set([
  'Symbol(clients)',
  'Symbol(no proxy agent)',
  'Symbol(http proxy agent)',
  'Symbol(https proxy agent)',
  'Symbol(proxy agent)',
  'Symbol(proxy client)',
]);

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
 *
 * CRITICAL: Calling `.close()` on a real Undici `Agent` marks the `Agent` itself as
 * `closed = true` / `destroyed = true`, causing any cached SDK dispatcher reference or
 * unsynchronized `Dispatcher1Wrapper` to fail permanently with `UND_ERR_DESTROYED`!
 * Evicting and closing only the inner `Symbol(clients)` / `Symbol(proxy client)` entries
 * recycles 100% of poisoned sockets while keeping the previous `Agent` alive (`destroyed === false`).
 */
function drainUndiciDispatcherPools(dispatcher, visited = new Set()) {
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

function instantiateFreshDispatcher(cur) {
  if (!cur || typeof cur !== 'object') return null;
  const Ctor = cur.constructor;
  if (typeof Ctor !== 'function' || Ctor === Object) return null;
  const origOpts = findOwnSymbolValue(cur, 'Symbol(options)');
  const baseOpts =
    origOpts && typeof origOpts === 'object' && !Array.isArray(origOpts)
      ? origOpts
      : {};
  const baseConnect =
    baseOpts.connect && typeof baseOpts.connect === 'object'
      ? baseOpts.connect
      : {};
  const mergedOpts = {
    ...baseOpts,
    keepAliveTimeout: 15_000,
    keepAliveMaxTimeout: 30_000,
    connect: { timeout: 15_000, ...baseConnect },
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
    // Real Undici Agent / EnvHttpProxyAgent: drain only inner per-origin Pools so any SDK
    // holding a cached reference to `prev` NEVER hits `UND_ERR_DESTROYED`!
    drainUndiciDispatcherPools(prev, visited);
  } else {
    // Non-Undici custom/mock dispatcher without `Symbol(clients)` internals: close gracefully.
    try {
      if (typeof prev.close === 'function') {
        Promise.resolve(prev.close()).catch(() => {});
      }
    } catch {}
  }
}

function healDestroyedGlobalDispatcherSync() {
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

function resetUndiciGlobalDispatcher(proxyInfo = null) {
  const now = Date.now();
  if (!proxyInfo && now - lastDispatcherResetAtMs < 400) return false;
  lastDispatcherResetAtMs = now;
  try {
    let proxyChanged = false;
    if (proxyInfo && typeof proxyInfo === 'object' && typeof proxyInfo.proxyUrl === 'string') {
      const proxyUrl = proxyInfo.proxyUrl.trim();
      const noProxy = typeof proxyInfo.noProxy === 'string' ? proxyInfo.noProxy.trim() : '';
      proxyChanged = proxyUrl !== lastAppliedProxyUrl;
      lastAppliedProxyUrl = proxyUrl;
      if (proxyUrl) {
        process.env.HTTP_PROXY = proxyUrl;
        process.env.HTTPS_PROXY = proxyUrl;
        process.env.http_proxy = proxyUrl;
        process.env.https_proxy = proxyUrl;
        process.env.NO_PROXY = noProxy || '127.0.0.1,localhost,::1';
        process.env.no_proxy = process.env.NO_PROXY;
        process.env.NODE_USE_ENV_PROXY = '1';
      } else {
        delete process.env.HTTP_PROXY;
        delete process.env.HTTPS_PROXY;
        delete process.env.http_proxy;
        delete process.env.https_proxy;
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
        retirePreviousDispatcher(s2, visited);
        recycled = true;
      } else {
        drained += drainUndiciDispatcherPools(s2, visited);
      }
      // If DSH installed a separate non-wrapper v6 policy Agent on `.1`, preserve its custom
      // policy (unless already destroyed) and drain only its stale per-origin pools.
      if (s1 && typeof s1 === 'object' && !s1IsWrapper && s1 !== s2) {
        if (s1.destroyed === true || s1.closed === true) {
          const nextS1 = instantiateFreshDispatcher(s1);
          if (nextS1) {
            globalThis[UNDICI_DISPATCHER_V6_SYM] = nextS1;
            recycled = true;
          }
        }
        drained += drainUndiciDispatcherPools(s1, visited);
      }
    } else if (s1 && typeof s1 === 'object') {
      const nextS1 = instantiateFreshDispatcher(s1);
      if (nextS1) {
        globalThis[UNDICI_DISPATCHER_V6_SYM] = nextS1;
        retirePreviousDispatcher(s1, visited);
        recycled = true;
      } else {
        drained += drainUndiciDispatcherPools(s1, visited);
      }
    }

    return recycled || drained > 0 || proxyChanged;
  } catch {}
  return false;
}

function parseNetGenContent(raw) {
  const text = String(raw || '').trim();
  if (!text) return null;
  if (text.startsWith('{')) {
    try {
      const parsed = JSON.parse(text);
      return {
        gen: String(parsed?.gen ?? text),
        proxyUrl: typeof parsed?.proxyUrl === 'string' ? parsed.proxyUrl : undefined,
        noProxy: typeof parsed?.noProxy === 'string' ? parsed.noProxy : undefined,
      };
    } catch {}
  }
  return { gen: text };
}

function shouldApplyNetGenReset(hadPrev, force, info) {
  if (hadPrev || force) return true;
  if (info && typeof info.proxyUrl === 'string') {
    return info.proxyUrl.trim() !== lastAppliedProxyUrl;
  }
  return false;
}

function syncNetGenSync(force = false) {
  if (!isLocalAndroid && !process.env.GBRIDGE_NET_GEN_FILE) return false;
  try {
    const st = fs.statSync(NET_GEN_FILE);
    const key = `${st.ino}:${st.mtimeMs}:${st.size}`;
    if (!force && key === lastNetGenKey) return false;
    const raw = fs.readFileSync(NET_GEN_FILE, 'utf8');
    const hadPrev = lastNetGenKey.length > 0;
    lastNetGenKey = key;
    const info = parseNetGenContent(raw);
    if (shouldApplyNetGenReset(hadPrev, force, info)) {
      syncDnsFromResolvConf(true);
      return resetUndiciGlobalDispatcher(info);
    }
  } catch {}
  return false;
}

function syncNetGenAsync(force = false) {
  if (!isLocalAndroid && !process.env.GBRIDGE_NET_GEN_FILE) return;
  fs.promises.stat(NET_GEN_FILE)
    .then((st) => {
      const key = `${st.ino}:${st.mtimeMs}:${st.size}`;
      if (!force && key === lastNetGenKey) return null;
      return fs.promises.readFile(NET_GEN_FILE, 'utf8').then((raw) => ({ key, raw }));
    })
    .then((res) => {
      if (!res) return;
      const hadPrev = lastNetGenKey.length > 0;
      lastNetGenKey = res.key;
      const info = parseNetGenContent(res.raw);
      if (shouldApplyNetGenReset(hadPrev, force, info)) {
        syncDnsFromResolvConfAsync(true);
        resetUndiciGlobalDispatcher(info);
      }
    })
    .catch(() => {});
}

function applyDnsServersList(parsed) {
  const fallback = (process.env.GBRIDGE_DNS_SERVERS || '223.5.5.5,8.8.8.8,1.1.1.1')
    .split(',')
    .map((s) => s.trim())
    .filter(Boolean);
  const effective = parsed.length > 0 ? parsed : fallback;
  if (effective.length > 0) {
    const current = dns.getServers();
    const same = Array.isArray(current) &&
      current.length === effective.length &&
      current.every((v, idx) => v === effective[idx]);
    if (!same) dns.setServers(effective);
  }
}
function parseResolvConfText(raw) {
  const parsed = [];
  for (const line of raw.split('\n')) {
    const m = /^\s*nameserver\s+([^\s#]+)/.exec(line);
    if (!m) continue;
    const ip = m[1].trim();
    if (!ip || ip === '127.0.0.1' || ip === '127.0.0.53' || ip === '::1') continue;
    if (ip.toLowerCase().startsWith('fe80:')) continue; // Unscoped IPv6 link-local is unroutable.
    if (!parsed.includes(ip)) parsed.push(ip);
  }
  return parsed;
}
function syncDnsFromResolvConf(force = false) {
  try {
    let parsed = [];
    let nextKey = '';
    try {
      const st = fs.statSync('/etc/resolv.conf');
      nextKey = `${st.ino}:${st.mtimeMs}:${st.size}`;
      if (!force && nextKey === lastResolvKey) return;
      parsed = parseResolvConfText(fs.readFileSync('/etc/resolv.conf', 'utf8'));
    } catch {}
    // Commit `lastResolvKey` strictly AFTER `applyDnsServersList` succeeds so a transient
    // `ERR_DNS_SET_SERVERS_FAILED` during an in-flight c-ares lookup retries on the next tick!
    applyDnsServersList(parsed);
    if (nextKey) lastResolvKey = nextKey;
  } catch {
    // Ignore if runtime locks DNS resolver; will retry on next poll.
  }
}
function syncDnsFromResolvConfAsync(force = false) {
  fs.promises.stat('/etc/resolv.conf')
    .then((st) => {
      const nextKey = `${st.ino}:${st.mtimeMs}:${st.size}`;
      if (!force && nextKey === lastResolvKey) return null;
      return fs.promises.readFile('/etc/resolv.conf', 'utf8').then((raw) => ({ nextKey, raw }));
    })
    .then((res) => {
      if (!res) return;
      try {
        applyDnsServersList(parseResolvConfText(res.raw));
        lastResolvKey = res.nextKey;
      } catch {}
    })
    .catch(() => {
      if (force) {
        try { applyDnsServersList([]); } catch {}
      }
    });
}
if (isMainThread) {
  setImmediate(() => {
    syncDnsFromResolvConfAsync(true);
    syncNetGenAsync(false);
  });
  const dnsTimer = setInterval(() => {
    syncDnsFromResolvConfAsync(false);
    syncNetGenAsync(false);
  }, 5000);
  dnsTimer.unref?.();
} else {
  setImmediate(() => {
    syncDnsFromResolvConfAsync(true);
    syncNetGenAsync(false);
  });
}

// 1b. Resilient `globalThis.fetch` wrapper on Android local runtime:
// When GrassBag moves to the background (e.g. controlling another app via Accessibility or
// user switching apps on OriginOS/HyperOS/ColorOS), OEM firewalls and NATs often drop or
// half-close pooled undici keep-alive TLS sockets, causing `fetch()` to reject BEFORE headers
// arrive (`UND_ERR_SOCKET` / `ECONNRESET` / `other side closed` -> `[TRANSPORT] DeepSeek Messages transport failed`).
// Retrying pre-response socket failures on a FRESH connection (`connection: close`) with DNS
// refresh transparently recovers without duplicating responses or corrupting streams.
if (isLocalAndroid && typeof globalThis.fetch === 'function' && process.env.GBRIDGE_FETCH_RESILIENCE !== '0') {
  const origFetch = globalThis.fetch.bind(globalThis);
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
    'ECONNABORTED',
    'ECONNREFUSED',
    'ERR_SOCKET_CLOSED',
    'ERR_SSL_DECRYPTION_FAILED_OR_BAD_RECORD_MAC',
    'ERR_SSL_UNEXPECTED_EOF_WHILE_READING',
  ]);

  const extractUrlString = (input) => {
    if (typeof input === 'string') return input;
    if (input instanceof URL) return input.href;
    if (input && typeof input === 'object' && typeof input.url === 'string') return input.url;
    return '';
  };

  const isLoopbackUrl = (urlStr) => {
    try {
      const u = new URL(urlStr);
      const h = u.hostname.toLowerCase();
      return h === '127.0.0.1' || h === 'localhost' || h === '::1' || h === '[::1]';
    } catch {
      return false;
    }
  };

  const isBodyReplayable = (input, init) => {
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
    // If caller passed a Request object with a body stream, avoid replaying consumed Request.
    if (input && typeof input === 'object' && !(input instanceof URL) && input.body !== undefined && input.body !== null) {
      return false;
    }
    return true;
  };

  const PERMANENT_TLS_CODES = new Set([
    'CERT_HAS_EXPIRED',
    'CERT_NOT_YET_VALID',
    'DEPTH_ZERO_SELF_SIGNED_CERT',
    'SELF_SIGNED_CERT_IN_CHAIN',
    'UNABLE_TO_VERIFY_LEAF_SIGNATURE',
    'ERR_TLS_CERT_ALTNAME_INVALID',
    'ERR_SSL_WRONG_VERSION_NUMBER',
    'HOSTNAME_MISMATCH',
  ]);

  const isRetryableTransportError = (err) => {
    if (!err || typeof err !== 'object') return false;
    if (err.name === 'AbortError' || err.name === 'TimeoutError') return false;
    let sawGenericFetchFailed = false;
    let cur = err;
    for (let depth = 0; cur && depth < 5; depth++) {
      const code = typeof cur.code === 'string' ? cur.code : '';
      if (code && PERMANENT_TLS_CODES.has(code)) return false;
      if (code && RETRYABLE_CODES.has(code)) return true;
      const msg = typeof cur.message === 'string' ? cur.message.toLowerCase() : '';
      if (
        msg.includes('certificate') ||
        msg.includes('self signed') ||
        msg.includes('altname') ||
        msg.includes('wrong version number')
      ) {
        return false;
      }
      if (
        msg.includes('other side closed') ||
        msg.includes('socket hang up') ||
        msg.includes('econnreset') ||
        msg.includes('etimedout') ||
        msg.includes('eai_again') ||
        msg.includes('enotfound') ||
        msg.includes('ehostunreach') ||
        msg.includes('enetunreach') ||
        msg.includes('connect timeout') ||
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
  };

  const sleepWithSignal = (ms, signal) => new Promise((resolve, reject) => {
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

  const SAFE_RETRY_METHODS = new Set(['GET', 'HEAD', 'OPTIONS']);

  // Strictly pre-connect transport codes where zero request bytes could have reached the server.
  // Post-connect errors (`ECONNRESET`, `UND_ERR_SOCKET`, `UND_ERR_HEADERS_TIMEOUT`, etc.) are
  // intentionally EXCLUDED here so non-idempotent POST requests never risk duplicate execution.
  const PRE_CONNECT_ONLY_CODES = new Set([
    'EAI_AGAIN',
    'ENETUNREACH',
    'EHOSTUNREACH',
    'UND_ERR_CONNECT_TIMEOUT',
  ]);

  const isPreConnectOnlyError = (err) => {
    if (!err || typeof err !== 'object') return false;
    if (err.name === 'AbortError' || err.name === 'TimeoutError') return false;
    let sawPreConnectCode = false;
    let cur = err;
    for (let depth = 0; cur && depth < 5; depth++) {
      const code = typeof cur.code === 'string' ? cur.code : '';
      if (code && PERMANENT_TLS_CODES.has(code)) return false;
      if (code && PRE_CONNECT_ONLY_CODES.has(code)) {
        sawPreConnectCode = true;
      }
      cur = cur.cause;
    }
    return sawPreConnectCode;
  };

  const extractMethod = (input, init) => {
    const raw = init?.method ?? (input && typeof input === 'object' && !(input instanceof URL) ? input.method : undefined) ?? 'GET';
    return String(raw).trim().toUpperCase() || 'GET';
  };

  const withFreshConnectionHeader = (input, init) => {
    // Follow the Fetch spec: when `init.headers` is omitted for `fetch(Request)`, preserve all
    // headers carried on the original Request object instead of replacing them with an empty set.
    const sourceHeaders = init?.headers !== undefined
      ? init.headers
      : (input && typeof input === 'object' && !(input instanceof URL) ? input.headers : undefined);
    const headers = new Headers(sourceHeaders || undefined);
    // Force a clean non-pooled TCP/TLS handshake on retry so a poisoned undici pool slot is bypassed!
    headers.set('connection', 'close');
    return { ...(init || {}), headers };
  };

  globalThis.fetch = async function grassbagResilientFetch(input, init) {
    const urlStr = extractUrlString(input);
    const method = extractMethod(input, init);
    const signal = init?.signal ?? (input && typeof input === 'object' ? input.signal : undefined);
    // Automatic transport retries:
    // 1. Read-only RFC-safe methods (GET/HEAD/OPTIONS) retry up to 3 times on any pre-response transport fault.
    // 2. Non-idempotent methods with replayable bodies (e.g. POST LLM turns during Wi-Fi <-> 5G handoff)
    //    retry up to 2 times STRICTLY on pre-connect errors (`EAI_AGAIN`, `ENETUNREACH`, `EHOSTUNREACH`,
    //    `UND_ERR_CONNECT_TIMEOUT`) where no TCP connection was established and zero bytes reached the server.
    const isSafeMethod = SAFE_RETRY_METHODS.has(method);
    const eligibleTarget = Boolean(urlStr) && !isLoopbackUrl(urlStr) && isBodyReplayable(input, init);
    const delaysMs = isSafeMethod ? [350, 900, 1800] : [350, 900];
    // Before initiating an outbound non-loopback request (including POST LLM turns), check whether
    // Android signalled a Wi-Fi/5G/VPN/proxy transition so we never pick a poisoned pooled socket!
    if (urlStr && !isLoopbackUrl(urlStr)) {
      healDestroyedGlobalDispatcherSync();
      syncNetGenSync(false);
    }
    let attempt = 0;
    while (true) {
      try {
        const effectiveInit = attempt === 0 ? init : withFreshConnectionHeader(input, init);
        return await origFetch(input, effectiveInit);
      } catch (err) {
        const retryableTransport = isRetryableTransportError(err);
        if (retryableTransport) {
          // Refresh DNS AND recycle the stale undici pool immediately after a transport fault
          // so either the immediate retry or the caller's next turn uses fresh sockets!
          syncDnsFromResolvConf(true);
          resetUndiciGlobalDispatcher();
        }
        const canRetryThisError =
          eligibleTarget &&
          (isSafeMethod ? retryableTransport : isPreConnectOnlyError(err));
        if (
          !canRetryThisError ||
          attempt >= delaysMs.length ||
          signal?.aborted
        ) {
          throw err;
        }
        const baseDelay = delaysMs[attempt++];
        const jittered = Math.round(baseDelay * (0.85 + Math.random() * 0.3));
        await sleepWithSignal(jittered, signal);
      }
    }
  };
}

// 2. Patch fs.promises.rename, fs.rename & fs.renameSync to fall back cleanly & atomically on EXDEV across bind mounts.
let exdevNonce = 0;
function makeExdevTempSibling(newPath) {
  const target =
    typeof newPath === 'string'
      ? newPath
      : Buffer.isBuffer(newPath)
        ? newPath.toString('utf8')
        : fileURLToPath(newPath);
  const dir = pathDirname(target);
  const base = pathBasename(target);
  exdevNonce = (exdevNonce + 1) & 0x7fffffff;
  return pathJoin(dir, `.${base}.gb-exdev-${process.pid}-${exdevNonce}.tmp`);
}

const origRenameAsync = fs.promises.rename.bind(fs.promises);
fs.promises.rename = async function grassbagSafeRename(oldPath, newPath) {
  try {
    return await origRenameAsync(oldPath, newPath);
  } catch (err) {
    if (err && err.code === 'EXDEV') {
      const tmp = makeExdevTempSibling(newPath);
      const cpSrc = Buffer.isBuffer(oldPath) ? oldPath.toString('utf8') : oldPath;
      try {
        await fs.promises.cp(cpSrc, tmp, { recursive: true, force: true, verbatimSymlinks: true });
        await origRenameAsync(tmp, newPath);
      } catch (copyErr) {
        try { await fs.promises.rm(tmp, { recursive: true, force: true }); } catch {}
        throw copyErr;
      }
      await fs.promises.rm(oldPath, { recursive: true, force: true });
      return;
    }
    throw err;
  }
};

const origRenameCb = fs.rename.bind(fs);
fs.rename = function grassbagSafeRenameCb(oldPath, newPath, callback) {
  origRenameCb(oldPath, newPath, (err) => {
    if (err && err.code === 'EXDEV') {
      fs.promises
        .rename(oldPath, newPath)
        .then(() => callback(null), (e) => callback(e));
      return;
    }
    callback(err);
  });
};

const origRenameSync = fs.renameSync.bind(fs);
fs.renameSync = function grassbagSafeRenameSync(oldPath, newPath) {
  try {
    return origRenameSync(oldPath, newPath);
  } catch (err) {
    if (err && err.code === 'EXDEV') {
      const tmp = makeExdevTempSibling(newPath);
      const cpSrc = Buffer.isBuffer(oldPath) ? oldPath.toString('utf8') : oldPath;
      try {
        fs.cpSync(cpSrc, tmp, { recursive: true, force: true, verbatimSymlinks: true });
        origRenameSync(tmp, newPath);
      } catch (copyErr) {
        try { fs.rmSync(tmp, { recursive: true, force: true }); } catch {}
        throw copyErr;
      }
      fs.rmSync(oldPath, { recursive: true, force: true });
      return;
    }
    throw err;
  }
};

// 3. Guard os.cpus() against empty array on SELinux-restricted Android /proc/stat.
const origCpus = os.cpus.bind(os);
os.cpus = function grassbagSafeCpus() {
  try {
    const list = origCpus();
    if (Array.isArray(list) && list.length > 0) return list;
  } catch {
    // Fall through to synthetic quad-core descriptor so libuv/Node pools scale normally.
  }
  return [
    { model: 'ARMv8 Android', speed: 2200, times: { user: 0, nice: 0, sys: 0, idle: 0, irq: 0 } },
    { model: 'ARMv8 Android', speed: 2200, times: { user: 0, nice: 0, sys: 0, idle: 0, irq: 0 } },
  ];
};

// 4. Guard os.networkInterfaces() against EACCES netlink restrictions on Android 14/15 SELinux.
const origNetIfaces = os.networkInterfaces.bind(os);
os.networkInterfaces = function grassbagSafeNetworkInterfaces() {
  try {
    const ifaces = origNetIfaces();
    if (ifaces && Object.keys(ifaces).length > 0) return ifaces;
  } catch {
    // Fall through to safe loopback descriptor.
  }
  return {
    lo: [{
      address: '127.0.0.1',
      netmask: '255.0.0.0',
      family: 'IPv4',
      mac: '00:00:00:00:00:00',
      internal: true,
      cidr: '127.0.0.1/8',
    }],
  };
};

// 5. High-hit self-uninstalling boot-time fs cache + Unified Zero-Syscall Raw Binary
// Boot Snapshot (`GBSNAP01`) + Runtime `zod` singleton deduplicator via Node 24's synchronous
// `module.registerHooks({ resolve, load })`.
//
// Why this cuts real Android boot from 5-15s down to <1.5s without patching `@deepseek-ai/dsh`:
// - Deduplicating nested `zod@4.6.6` copies collapses 46 copies (4,372 files / 38.4 MB JS) -> 1 copy (97 files).
// - On Boot #1, records immutable `/opt/dsh-slots/<slot>/` ESM/CJS resolves, module bytes, and
//   `package.json`/`.yml` manifests into ONE contiguous binary file (`gbridge-boot-snapshot-v1.bin`).
// - On Boot #2+, ONE single `readFileSync` (~10ms) preloads ~2,500 resolves + ~850 module sources +
//   ~600 manifests with zero-copy `Buffer.subarray()` views, eliminating >15,000 trapped `tawcroot`/`PRoot`
//   `openat`/`fstatat`/`readlinkat` syscalls, then frees 100% of snapshot RAM the instant `dsh web:` prints!
const isDshBoot =
  isMainThread &&
  (process.env.GBRIDGE_DSH_BOOT === '1' ||
    (process.env.GBRIDGE_LOCAL_ANDROID === '1' && process.argv[1]?.includes('@deepseek-ai/dsh')));

const SNAPSHOT_MAGIC = Buffer.from('GBSNAP01', 'ascii');
let bootSlotReal = null;
let bootSnapshotPath = null;
let bootSnapshotKey = null;
let bootSnapshotLoaded = false;
let bootSnapshotActive = false;
let snapResolves = null; // Map<string, [string, string]>
let snapModules = null; // Map<string, { format: string, source: Buffer }>
let snapManifestsObj = null; // Record<string, string> transferred into boot fs cache
let recResolves = null; // Record<string, [string, string]>
let recModules = null; // Map<string, { format: string, buf: Buffer }>
let recModulesBytes = 0;

if (isMainThread && (process.env.GBRIDGE_ZOD_DEDUPE !== '0' || isDshBoot)) {
  const registerHooksFn = nodeModule.registerHooks ?? nodeModule.default?.registerHooks;
  const origExists0 = fs.existsSync;
  const origStat0 = fs.statSync;
  const origReadFile0 = fs.readFileSync;
  const origRealpathNative0 = fs.realpathSync.native;
  try {
    const explicitRoot = process.env.GBRIDGE_ZOD_DEDUPE_ROOT;
    if (explicitRoot && origExists0.call(fs, explicitRoot)) {
      bootSlotReal = origRealpathNative0.call(fs.realpathSync, explicitRoot);
    } else if (isDshBoot || isLocalAndroid) {
      try {
        const sr = origRealpathNative0.call(fs.realpathSync, '/opt/dsh-slots/current');
        if (sr && sr.startsWith('/opt/dsh-slots/')) bootSlotReal = sr;
      } catch {}
    }

    // Attempt to hydrate Unified Binary Boot Snapshot when booting DSH
    if (isDshBoot && bootSlotReal && process.env.GBRIDGE_BOOT_SNAPSHOT !== '0' && process.env.GBRIDGE_BOOT_CACHE !== '0') {
      try {
        const cacheDir = process.env.GBRIDGE_BOOT_MANIFEST_CACHE_DIR ||
          (process.env.NODE_COMPILE_CACHE ? pathDirname(process.env.NODE_COMPILE_CACHE) : '/root/.cache');
        const safeMtime = (fp) => {
          try { return Math.trunc(origStat0.call(fs, fp).mtimeMs); } catch { return 0; }
        };
        const dshMt = safeMtime(pathJoin(bootSlotReal, 'node_modules/@deepseek-ai/dsh/package.json'));
        const rootPkgMt = safeMtime(pathJoin(bootSlotReal, 'package.json'));
        // Scope snapshot key strictly to immutable DSH core slot (exclude `dsh-gbridge/` and
        // `cordis.patch.yml` so APK gbridge updates & WebUI toggles never blow away the 830-module DSH cache!).
        bootSnapshotKey = `${bootSlotReal}|${dshMt}|${rootPkgMt}|${process.version}`;
        bootSnapshotPath = process.env.GBRIDGE_BOOT_SNAPSHOT_FILE || pathJoin(cacheDir, 'gbridge-boot-snapshot-v1.bin');
        if (origExists0.call(fs, bootSnapshotPath)) {
          const raw = origReadFile0.call(fs, bootSnapshotPath);
          if (raw.length > 16 && raw.subarray(0, 8).equals(SNAPSHOT_MAGIC)) {
            const headerLen = raw.readUInt32LE(8);
            const bodyStart = 12 + headerLen;
            if (headerLen > 0 && bodyStart <= raw.length) {
              const header = JSON.parse(raw.subarray(12, bodyStart).toString('utf8'));
              if (header && (header.v === 1 || header.v === 2) && header.key === bootSnapshotKey && Array.isArray(header.modules)) {
                let off = bodyStart;
                const modMap = new Map();
                let valid = true;
                for (const entry of header.modules) {
                  const [url, fmt, byteLen] = entry;
                  if (typeof url !== 'string' || typeof fmt !== 'string' || typeof byteLen !== 'number' || byteLen < 0 || off + byteLen > raw.length) {
                    valid = false;
                    break;
                  }
                  modMap.set(url, { format: fmt, source: raw.subarray(off, off + byteLen) });
                  off += byteLen;
                }
                let loadedManifests = null;
                if (valid && header.v === 2 && Array.isArray(header.manifestSlices)) {
                  // v2 stores manifest bytes raw in the binary body to avoid multi-MB JSON escaping/parse!
                  loadedManifests = new Map();
                  for (const entry of header.manifestSlices) {
                    const [fp, byteLen] = entry;
                    if (typeof fp !== 'string' || typeof byteLen !== 'number' || byteLen < 0 || off + byteLen > raw.length) {
                      valid = false;
                      break;
                    }
                    loadedManifests.set(fp, raw.subarray(off, off + byteLen));
                    off += byteLen;
                  }
                } else if (valid && header.manifests && typeof header.manifests === 'object') {
                  loadedManifests = header.manifests;
                }
                if (valid && off === raw.length && modMap.size > 0) {
                  snapModules = modMap;
                  snapResolves = new Map(Object.entries(header.resolves || {}));
                  snapManifestsObj = loadedManifests;
                  bootSnapshotLoaded = true;
                  bootSnapshotActive = true;
                }
              }
            }
          }
        }
        if (!bootSnapshotLoaded) {
          recResolves = Object.create(null);
          recModules = new Map();
          recModulesBytes = 0;
          bootSnapshotActive = true;
        }
      } catch {
        snapModules = null;
        snapResolves = null;
        snapManifestsObj = null;
        bootSnapshotLoaded = false;
      }
    }

    if (typeof registerHooksFn === 'function' && bootSlotReal) {
      const rootZodPkgPath = pathJoin(bootSlotReal, 'node_modules/zod/package.json');
      const hasRootZod =
        process.env.GBRIDGE_ZOD_DEDUPE !== '0' &&
        origExists0.call(fs, rootZodPkgPath);
      let rootZodMajor = '4';
      if (hasRootZod) {
        try {
          const rootZodVer = String(JSON.parse(fs.readFileSync(rootZodPkgPath, 'utf8'))?.version || '');
          const m = rootZodVer.split('.')[0];
          if (m) rootZodMajor = m;
        } catch {}
      }
      const nestedZodMajorCache = new Map();
      const readNestedZodMajor = (resolvedUrl) => {
        try {
          const fp = fileURLToPath(resolvedUrl);
          const marker = `${pathJoin('node_modules', 'zod')}`;
          const idx = fp.lastIndexOf(marker);
          if (idx < 0) return rootZodMajor;
          const zodDir = fp.slice(0, idx + marker.length);
          if (nestedZodMajorCache.has(zodDir)) return nestedZodMajorCache.get(zodDir);
          const pkgJson = JSON.parse(fs.readFileSync(pathJoin(zodDir, 'package.json'), 'utf8'));
          const major = String(pkgJson?.version || '').split('.')[0] || rootZodMajor;
          nestedZodMajorCache.set(zodDir, major);
          return major;
        } catch {
          return rootZodMajor;
        }
      };
      const rootAnchorUrl = pathToFileURL(pathJoin(bootSlotReal, 'package.json')).href;
      const rootUrlPrefix = pathToFileURL(bootSlotReal).href.replace(/\/?$/, '/');
      const slotsUrlPrefix = 'file:///opt/dsh-slots/';
      const MAX_REC_MODULE_BYTES = 2 * 1024 * 1024;
      const MAX_REC_TOTAL_BYTES = 32 * 1024 * 1024;

      if (hasRootZod || bootSnapshotActive) {
        registerHooksFn({
          resolve(specifier, context, nextResolve) {
            const parent = context?.parentURL;
            const inSlotParent =
              typeof parent === 'string' &&
              (parent.startsWith(rootUrlPrefix) || parent.startsWith(slotsUrlPrefix));
            if (bootSnapshotActive && snapResolves && inSlotParent) {
              const hit = snapResolves.get(parent + '\0' + specifier);
              if (hit !== undefined) {
                return { url: hit[0], format: hit[1] || undefined, shortCircuit: true };
              }
            }
            let res;
            if (hasRootZod && inSlotParent && (specifier === 'zod' || specifier.startsWith('zod/'))) {
              if (parent.includes('/node_modules/@deepseek-ai/')) {
                res = nextResolve(specifier, { ...context, parentURL: rootAnchorUrl });
              } else {
                // Third-party plugin: preserve private `zod` ONLY if it bundles a different major version (e.g. zod@3.x);
                // otherwise deduplicate same-major zod or supply root zod when nested zod is absent.
                let natural = null;
                try {
                  natural = nextResolve(specifier, context);
                } catch {}
                if (natural?.url && readNestedZodMajor(natural.url) !== rootZodMajor) {
                  res = natural;
                } else {
                  res = nextResolve(specifier, { ...context, parentURL: rootAnchorUrl });
                }
              }
            } else {
              res = nextResolve(specifier, context);
            }
            if (
              bootSnapshotActive &&
              recResolves &&
              inSlotParent &&
              !parent.includes('/dsh-gbridge/') &&
              res?.url &&
              typeof res.url === 'string' &&
              res.url.startsWith(rootUrlPrefix) &&
              !res.url.includes('/dsh-gbridge/')
            ) {
              recResolves[parent + '\0' + specifier] = [res.url, res.format || ''];
            }
            return res;
          },
          load(url, context, nextLoad) {
            if (bootSnapshotActive && snapModules && url.startsWith(rootUrlPrefix) && !url.includes('/dsh-gbridge/')) {
              const hit = snapModules.get(url);
              if (hit !== undefined) {
                return { format: hit.format, source: hit.source, shortCircuit: true };
              }
            }
            const res = nextLoad(url, context);
            if (
              bootSnapshotActive &&
              recModules &&
              url.startsWith(rootUrlPrefix) &&
              !url.includes('/dsh-gbridge/') &&
              res?.source != null &&
              (res.format === 'module' || res.format === 'commonjs' || res.format === 'json')
            ) {
              const buf = typeof res.source === 'string'
                ? Buffer.from(res.source, 'utf8')
                : Buffer.from(res.source.buffer, res.source.byteOffset, res.source.byteLength);
              if (buf.length <= MAX_REC_MODULE_BYTES && recModulesBytes + buf.length <= MAX_REC_TOTAL_BYTES) {
                if (!recModules.has(url)) {
                  recModules.set(url, { format: res.format, buf });
                  recModulesBytes += buf.length;
                }
              }
            }
            return res;
          },
        });
      }
    }
  } catch {}
}

const WRITEV_MAX_BATCH = 256;

function collectWritevBatch(buffers, startIdx, startOffset) {
  const batch = [];
  let idx = startIdx;
  let off = startOffset;
  while (idx < buffers.length && batch.length < WRITEV_MAX_BATCH) {
    const buf = buffers[idx];
    if (!buf || buf.byteLength <= off) {
      idx++;
      off = 0;
      continue;
    }
    batch.push(off > 0 ? buf.subarray(off) : buf);
    idx++;
    off = 0;
  }
  return batch;
}

function advanceWritevCursor(buffers, startIdx, startOffset, bytesWritten) {
  let idx = startIdx;
  let off = startOffset;
  let remaining = bytesWritten;
  while (idx < buffers.length && remaining > 0) {
    const buf = buffers[idx];
    const avail = buf ? buf.byteLength - off : 0;
    if (avail <= 0) {
      idx++;
      off = 0;
      continue;
    }
    if (remaining >= avail) {
      remaining -= avail;
      idx++;
      off = 0;
    } else {
      off += remaining;
      remaining = 0;
    }
  }
  while (idx < buffers.length && (!buffers[idx] || buffers[idx].byteLength <= off)) {
    idx++;
    off = 0;
  }
  return { idx, off };
}

function writeAllBuffersSync(fd, buffers) {
  let idx = 0;
  let off = 0;
  let totalWritten = 0;
  while (idx < buffers.length) {
    const batch = collectWritevBatch(buffers, idx, off);
    if (batch.length === 0) break;
    const written = fs.writevSync(fd, batch);
    if (!Number.isFinite(written) || written <= 0) {
      throw new Error(`writevSync made no progress (written=${written})`);
    }
    totalWritten += written;
    ({ idx, off } = advanceWritevCursor(buffers, idx, off, written));
  }
  return totalWritten;
}

async function writeAllBuffersAsync(fh, buffers) {
  let idx = 0;
  let off = 0;
  let totalWritten = 0;
  while (idx < buffers.length) {
    const batch = collectWritevBatch(buffers, idx, off);
    if (batch.length === 0) break;
    const res = await fh.writev(batch);
    const written = typeof res === 'number' ? res : res?.bytesWritten;
    if (!Number.isFinite(written) || written <= 0) {
      throw new Error(`FileHandle.writev made no progress (written=${written})`);
    }
    totalWritten += written;
    ({ idx, off } = advanceWritevCursor(buffers, idx, off, written));
  }
  return totalWritten;
}

function finalizeBootSnapshot(collectedManifests) {
  let pendingWrite = null;
  if (bootSnapshotActive && !bootSnapshotLoaded && bootSnapshotPath && bootSnapshotKey && recModules && recModules.size > 0) {
    const slotPrefix = bootSlotReal ? `${bootSlotReal}/` : '';
    const manifestSlices = [];
    const manifestChunks = [];
    if (collectedManifests && slotPrefix) {
      for (const [k, v] of collectedManifests.entries()) {
        if (
          k.startsWith(slotPrefix) &&
          !k.startsWith('/opt/dsh-slots/current/') &&
          !k.includes('/dsh-gbridge/') &&
          (k.endsWith('/package.json') || k.endsWith('.yml') || k.endsWith('.yaml'))
        ) {
          const buf = Buffer.isBuffer(v) ? v : Buffer.from(String(v), 'utf8');
          if (buf.length <= 128 * 1024) {
            manifestSlices.push([k, buf.length]);
            manifestChunks.push(buf);
          }
        }
      }
    }
    const modEntries = [];
    const chunks = [];
    for (const [url, { format, buf }] of recModules.entries()) {
      modEntries.push([url, format, buf.length]);
      chunks.push(buf);
    }
    pendingWrite = {
      path: bootSnapshotPath,
      key: bootSnapshotKey,
      resolves: recResolves || Object.create(null),
      manifestSlices,
      modEntries,
      chunks: [...chunks, ...manifestChunks],
    };
  }
  bootSnapshotActive = false;
  if (snapResolves) snapResolves.clear();
  if (snapModules) snapModules.clear();
  if (recModules) recModules.clear();
  snapResolves = null;
  snapModules = null;
  snapManifestsObj = null;
  recResolves = null;
  recModules = null;
  recModulesBytes = 0;

  if (pendingWrite) {
    const writeSnapshot = () => {
      try {
        const hdrBuf = Buffer.from(
          JSON.stringify({
            v: 2,
            key: pendingWrite.key,
            resolves: pendingWrite.resolves,
            modules: pendingWrite.modEntries,
            manifestSlices: pendingWrite.manifestSlices,
          }),
          'utf8',
        );
        const lenBuf = Buffer.allocUnsafe(4);
        lenBuf.writeUInt32LE(hdrBuf.length, 0);
        const buffers = [SNAPSHOT_MAGIC, lenBuf, hdrBuf, ...pendingWrite.chunks];
        const tmpPath = `${pendingWrite.path}.tmp.${process.pid}`;
        if (process.env.GBRIDGE_BOOT_SNAPSHOT_SYNC_FLUSH === '1') {
          fs.mkdirSync(pathDirname(pendingWrite.path), { recursive: true });
          const fd = fs.openSync(tmpPath, 'w');
          let writeOk = false;
          try {
            writeAllBuffersSync(fd, buffers);
            writeOk = true;
          } finally {
            try { fs.closeSync(fd); } catch {}
            if (!writeOk) {
              try { fs.unlinkSync(tmpPath); } catch {}
            }
          }
          fs.renameSync(tmpPath, pendingWrite.path);
        } else {
          fs.promises.mkdir(pathDirname(pendingWrite.path), { recursive: true })
            .then(async () => {
              const fh = await fs.promises.open(tmpPath, 'w');
              try {
                await writeAllBuffersAsync(fh, buffers);
              } finally {
                await fh.close();
              }
            })
            .then(() => fs.promises.rename(tmpPath, pendingWrite.path))
            .catch(() => {
              fs.promises.unlink(tmpPath).catch(() => {});
            });
        }
      } catch {}
    };
    if (process.env.GBRIDGE_BOOT_SNAPSHOT_SYNC_FLUSH === '1') {
      writeSnapshot();
    } else {
      const wt = setTimeout(writeSnapshot, 2000);
      wt.unref?.();
    }
  }
}

if (isDshBoot && process.env.GBRIDGE_BOOT_CACHE !== '0') {
  try {
    const ROOTS = [
      '/opt/dsh-slots/',
      '/opt/shims/',
      '/usr/local/lib/node_modules/',
      '/opt/node_modules/',
      '/node_modules/',
      ...(bootSlotReal && !bootSlotReal.startsWith('/opt/dsh-slots/') ? [`${bootSlotReal}/`] : []),
    ];
    const PASS = Symbol('pass');
    const origLstat = fs.lstatSync;
    const origStat = fs.statSync;
    const origRealpath = fs.realpathSync;
    const origRealpathNative = fs.realpathSync.native;
    const origExists = fs.existsSync;
    const origReadFile = fs.readFileSync;
    const origReaddir = fs.readdirSync;
    const origStdoutWrite = process.stdout.write;
    const origStderrWrite = process.stderr.write;

    const components = new Map();
    const statsCache = new Map(); // resolved path -> Stats | { code }
    const manifests = new Map();
    const dirCache = new Map(); // `${mode}\0${resolvedPath}` -> Dirent[] | string[]

    // Pre-seed truly immutable absent parent node_modules trees (never negative-cache
    // mutable `/root/.dsh/profiles/web/node_modules` so plugin installs work immediately!).
    for (const absentDir of ['/opt/node_modules', '/node_modules']) {
      try {
        origLstat.call(fs, absentDir);
      } catch (err) {
        if (err?.code === 'ENOENT' || err?.code === 'ENOTDIR') {
          components.set(absentDir, { code: err.code, at: absentDir });
        }
      }
    }

    // Hydrate manifests & resolved component paths from Unified Binary Boot Snapshot (0 syscalls!),
    // plus pre-index top-level `node_modules` and `@deepseek-ai`.
    try {
      const slotReal = bootSlotReal || origRealpathNative.call(fs.realpathSync, '/opt/dsh-slots/current');
      if (typeof slotReal === 'string' && slotReal.length > 1) {
        if (slotReal.startsWith('/opt/dsh-slots/')) {
          components.set('/opt', '/opt');
          components.set('/opt/dsh-slots', '/opt/dsh-slots');
          components.set('/opt/dsh-slots/current', { link: slotReal });
        }
        components.set(slotReal, slotReal);
        const nmDir = `${slotReal}/node_modules`;
        components.set(nmDir, nmDir);

        if (snapManifestsObj) {
          const entries = snapManifestsObj instanceof Map
            ? snapManifestsObj.entries()
            : Object.entries(snapManifestsObj);
          for (const [k, v] of entries) {
            if (typeof k === 'string' && k.startsWith(slotReal) && (typeof v === 'string' || Buffer.isBuffer(v))) {
              manifests.set(k, v);
              components.set(k, k);
              const dir = pathDirname(k);
              if (dir.startsWith(slotReal)) components.set(dir, dir);
            }
          }
          snapManifestsObj = null;
        }

        if (origExists.call(fs, nmDir)) {
          const topEntries = origReaddir.call(fs, nmDir, { withFileTypes: true });
          dirCache.set(`dirent\0${nmDir}`, topEntries);
          const topSet = new Set(topEntries.map((e) => e.name));
          for (const entry of topEntries) {
            const name = entry.name;
            if (name.startsWith('.') || entry.isSymbolicLink()) continue;
            const full = `${nmDir}/${name}`;
            components.set(full, full);
            // Only eagerly scan `@deepseek-ai` (core DSH plugins); other `@scope` dirs populate lazily.
            if (name === '@deepseek-ai') {
              try {
                const subEntries = origReaddir.call(fs, full, { withFileTypes: true });
                dirCache.set(`dirent\0${full}`, subEntries);
                const subSet = new Set(subEntries.map((s) => s.name));
                components.set(`${full}/__indexed__`, { indexedTop: subSet });
                for (const sub of subEntries) {
                  if (!sub.isSymbolicLink()) {
                    components.set(`${full}/${sub.name}`, `${full}/${sub.name}`);
                  }
                }
              } catch {}
            }
          }
          components.set(`${nmDir}/__indexed__`, { indexedTop: topSet });
        }
      }
    } catch {
      // Fall back seamlessly to lazy lstat caching.
    }

    const toPathStr = (p) => {
      if (typeof p === 'string') return p;
      if (p instanceof URL && p.protocol === 'file:') {
        try { return fileURLToPath(p); } catch { return null; }
      }
      return null;
    };

    const inRoots = (p) => ROOTS.some((r) => (p + '/').startsWith(r));
    const cacheable = (p) => inRoots(p) || ROOTS.some((r) => r.startsWith(p + '/'));
    const eligible = (p) =>
      typeof p === 'string' &&
      p.startsWith('/') &&
      !p.endsWith('/') &&
      !/(?:^|\/)\.{1,2}(?:\/|$)/u.test(p) &&
      inRoots(p);
    const isUtf8 = (o) =>
      o === 'utf8' ||
      o === 'utf-8' ||
      (o !== null && typeof o === 'object' && /^utf-?8$/i.test(o.encoding ?? '') && o.flag === undefined);
    const isStringRes = (o) =>
      o === undefined ||
      o === 'utf8' ||
      o === 'utf-8' ||
      (o !== null && typeof o === 'object' && (o.encoding === undefined || /^utf-?8$/i.test(o.encoding)));

    const makeMissing = (code, syscall, path) => {
      const msg = code === 'ENOTDIR' ? 'not a directory' : 'no such file or directory';
      return Object.assign(new Error(`${code}: ${msg}, ${syscall} '${path}'`), {
        errno: code === 'ENOTDIR' ? -20 : -2,
        code,
        syscall,
        path,
      });
    };

    function resolveCached(p) {
      if (!eligible(p)) return PASS;
      const direct = components.get(p);
      if (typeof direct === 'string') return direct;
      if (direct && typeof direct === 'object' && direct.code !== undefined) return direct;
      const parts = pathResolve(p).split('/');
      let cur = '';
      for (let i = 1; i < parts.length; i++) {
        const key = cur + '/' + parts[i];
        let hit = components.get(key);
        if (hit === undefined) {
          // Fast-path negative hit if parent is an indexed `node_modules` directory!
          const idxMeta = components.get(`${cur}/__indexed__`);
          if (idxMeta?.indexedTop && !idxMeta.indexedTop.has(parts[i])) {
            hit = { code: 'ENOENT', at: key };
            components.set(key, hit);
            return hit;
          }
          let st;
          try {
            st = origLstat.call(fs, key);
          } catch (err) {
            if (err?.code !== 'ENOENT' && err?.code !== 'ENOTDIR') return PASS;
            hit = { code: err.code, at: key };
            if (cacheable(cur)) components.set(key, hit);
            return hit;
          }
          if (st.isSymbolicLink()) {
            try {
              const target = origRealpathNative.call(fs.realpathSync, key);
              if (!inRoots(target)) return PASS;
              hit = { link: target };
            } catch {
              return PASS;
            }
          } else {
            hit = key;
            statsCache.set(key, st);
          }
          if (cacheable(key)) components.set(key, hit);
        }
        if (typeof hit === 'object') {
          if (hit.code !== undefined) return hit;
          cur = hit.link;
          continue;
        }
        cur = hit;
      }
      return cur || '/';
    }

    let active = true;
    let timer;

    function uninstallBootCache() {
      if (!active) return;
      active = false;
      // Flush Unified Binary Boot Snapshot (resolves + modules + manifests) off the critical path & free all RAM!
      finalizeBootSnapshot(manifests);
      components.clear();
      statsCache.clear();
      manifests.clear();
      dirCache.clear();
      if (timer) clearTimeout(timer);
      if (fs.realpathSync === cachedRealpathSync) fs.realpathSync = origRealpath;
      if (fs.existsSync === cachedExistsSync) fs.existsSync = origExists;
      if (fs.statSync === cachedStatSync) fs.statSync = origStat;
      if (fs.lstatSync === cachedLstatSync) fs.lstatSync = origLstat;
      if (fs.readFileSync === cachedReadFileSync) fs.readFileSync = origReadFile;
      if (fs.readdirSync === cachedReaddirSync) fs.readdirSync = origReaddir;
      if (process.stdout.write === watchStdout) process.stdout.write = origStdoutWrite;
      if (process.stderr.write === watchStderr) process.stderr.write = origStderrWrite;
      try { syncBuiltinESMExports(); } catch {}
    }

    function cachedRealpathSync(p, options) {
      if (active && isStringRes(options)) {
        const ps = toPathStr(p);
        if (ps) {
          const hit = resolveCached(ps);
          if (typeof hit === 'string') return hit;
          if (hit !== PASS) throw makeMissing(hit.code, 'lstat', hit.at);
        }
      }
      return Reflect.apply(origRealpath, this, arguments);
    }
    cachedRealpathSync.native = function cachedRealpathNative(p, options) {
      if (active && isStringRes(options)) {
        const ps = toPathStr(p);
        if (ps) {
          const hit = resolveCached(ps);
          if (typeof hit === 'string') return hit;
          if (hit !== PASS) throw makeMissing(hit.code, 'realpath', ps);
        }
      }
      return Reflect.apply(origRealpathNative, this, arguments);
    };

    function cachedExistsSync(p) {
      if (active) {
        const ps = toPathStr(p);
        if (ps) {
          const hit = resolveCached(ps);
          if (hit !== PASS) return typeof hit === 'string';
        }
      }
      return Reflect.apply(origExists, this, arguments);
    }

    function cachedStatSync(p, options) {
      if (active && (!options || (!options.bigint))) {
        const ps = toPathStr(p);
        if (ps && eligible(ps)) {
          const hit = resolveCached(ps);
          if (hit !== PASS) {
            if (typeof hit === 'object' && hit.code !== undefined) {
              if (options && options.throwIfNoEntry === false) return undefined;
              throw makeMissing(hit.code, 'stat', ps);
            }
            if (typeof hit === 'string') {
              const cached = statsCache.get(hit);
              if (cached) return cached;
              const st = Reflect.apply(origStat, this, arguments);
              if (st) statsCache.set(hit, st);
              return st;
            }
          }
        }
      }
      return Reflect.apply(origStat, this, arguments);
    }

    function cachedLstatSync(p, options) {
      if (active && (!options || (!options.bigint))) {
        const ps = toPathStr(p);
        if (ps && eligible(ps)) {
          const hit = resolveCached(ps);
          if (hit !== PASS) {
            if (typeof hit === 'object' && hit.code !== undefined) {
              if (options && options.throwIfNoEntry === false) return undefined;
              throw makeMissing(hit.code, 'lstat', ps);
            }
            // Serve positive lstat hits directly from statsCache when path had no symlink indirection
            if (typeof hit === 'string' && hit === ps) {
              const cached = statsCache.get(hit);
              if (cached) return cached;
            }
          }
        }
      }
      return Reflect.apply(origLstat, this, arguments);
    }

    const isImmutableMetadataFile = (ps) =>
      ps.endsWith('.json') || ps.endsWith('.yml') || ps.endsWith('.yaml');

    function cachedReadFileSync(p, options) {
      if (active && isUtf8(options)) {
        const ps = toPathStr(p);
        if (ps && eligible(ps) && isImmutableMetadataFile(ps)) {
          let text = manifests.get(ps);
          if (text === undefined) {
            const hit = resolveCached(ps);
            if (typeof hit === 'string') {
              text = manifests.get(hit);
              if (text !== undefined) {
                if (Buffer.isBuffer(text)) {
                  text = text.toString('utf8');
                  manifests.set(hit, text);
                }
                manifests.set(ps, text);
                return text;
              }
              text = Reflect.apply(origReadFile, this, arguments);
              manifests.set(hit, text);
              manifests.set(ps, text);
              return text;
            }
            if (hit !== PASS && typeof hit === 'object' && hit.code !== undefined) {
              throw makeMissing(hit.code, 'open', ps);
            }
          } else {
            if (Buffer.isBuffer(text)) {
              text = text.toString('utf8');
              manifests.set(ps, text);
            }
            return text;
          }
        }
      }
      return Reflect.apply(origReadFile, this, arguments);
    }

    function cachedReaddirSync(p, options) {
      if (active) {
        const simpleStr = options === undefined || options === 'utf8' || options === 'utf-8';
        const simpleObj =
          options !== null &&
          typeof options === 'object' &&
          !options.recursive &&
          (options.encoding === undefined || /^utf-?8$/i.test(options.encoding));
        if (simpleStr || simpleObj) {
          const ps = toPathStr(p);
          if (ps && eligible(ps)) {
            const hit = resolveCached(ps);
            if (typeof hit === 'string') {
              const mode = simpleObj && options.withFileTypes ? 'dirent' : 'names';
              const key = `${mode}\0${hit}`;
              let cached = dirCache.get(key);
              if (cached !== undefined) return cached.slice();
              if (mode === 'names') {
                const dirents = dirCache.get(`dirent\0${hit}`);
                if (dirents !== undefined) {
                  cached = dirents.map((d) => d.name);
                  dirCache.set(key, cached);
                  return cached.slice();
                }
              }
              const list = Reflect.apply(origReaddir, this, arguments);
              if (Array.isArray(list)) {
                dirCache.set(key, list);
                return list.slice();
              }
              return list;
            }
            if (hit !== PASS && typeof hit === 'object' && hit.code !== undefined) {
              throw makeMissing(hit.code, 'scandir', ps);
            }
          }
        }
      }
      return Reflect.apply(origReaddir, this, arguments);
    }

    const rawGraceMs = Number(process.env.GBRIDGE_BOOT_CACHE_GRACE_MS);
    const bootCacheGraceMs = Number.isFinite(rawGraceMs) && rawGraceMs > 0 ? Math.min(rawGraceMs, 3000) : 0;
    let graceTimer = null;
    const finishBootCacheAndScheduleCompileFlush = () => {
      if (graceTimer) {
        clearTimeout(graceTimer);
        graceTimer = null;
      }
      uninstallBootCache();
      // When compile cache is empty (Boot #1), flush earlier at [3.5s, 15s] so quick app exits
      // still persist the V8 bytecode cache; on warm boots, keep a gentle [12s, 30s] cadence.
      const delays = process.env.GBRIDGE_COMPILE_CACHE_EMPTY === '1' ? [3500, 15000] : [12000, 30000];
      scheduleCompileCacheFlush(delays);
    };
    const inspectBootOutput = (chunk) => {
      if (!active) return;
      const text =
        typeof chunk === 'string'
          ? chunk
          : ArrayBuffer.isView(chunk)
            ? Buffer.from(chunk.buffer, chunk.byteOffset, chunk.byteLength).toString()
            : String(chunk);
      if (text.includes('[gbridge] UDS endpoints ready')) {
        finishBootCacheAndScheduleCompileFlush();
        return;
      }
      if (text.includes('?token=') || text.includes('dsh web:')) {
        if (bootCacheGraceMs <= 0) {
          finishBootCacheAndScheduleCompileFlush();
        } else if (!graceTimer) {
          // Keep GBSNAP01 active briefly while late plugins (`session-controller`, `llm-*`) finish mounting!
          graceTimer = setTimeout(finishBootCacheAndScheduleCompileFlush, bootCacheGraceMs);
          graceTimer.unref?.();
        }
      }
    };

    function watchStdout(chunk, ...rest) {
      const res = Reflect.apply(origStdoutWrite, this, [chunk, ...rest]);
      inspectBootOutput(chunk);
      return res;
    }

    function watchStderr(chunk, ...rest) {
      const res = Reflect.apply(origStderrWrite, this, [chunk, ...rest]);
      inspectBootOutput(chunk);
      return res;
    }

    fs.realpathSync = cachedRealpathSync;
    fs.existsSync = cachedExistsSync;
    fs.statSync = cachedStatSync;
    fs.lstatSync = cachedLstatSync;
    fs.readFileSync = cachedReadFileSync;
    fs.readdirSync = cachedReaddirSync;
    process.stdout.write = watchStdout;
    process.stderr.write = watchStderr;
    const rawCacheTtl = Number(process.env.GBRIDGE_BOOT_CACHE_TIMEOUT_MS);
    const bootCacheTtlMs =
      Number.isFinite(rawCacheTtl) && rawCacheTtl >= 15_000
        ? Math.min(rawCacheTtl, 180_000)
        : 90_000;
    timer = setTimeout(() => {
      uninstallBootCache();
      scheduleCompileCacheFlush([1000]);
    }, bootCacheTtlMs);
    timer.unref?.();
  } catch {
    // Boot cache is purely opportunistic; never impede launch.
  }
} else if (isDshBoot) {
  scheduleCompileCacheFlush([8000, 20000]);
}

try {
  syncBuiltinESMExports();
} catch {
  // Best-effort sync for ESM named imports.
}

export { makeExdevTempSibling, writeAllBuffersAsync, writeAllBuffersSync };
