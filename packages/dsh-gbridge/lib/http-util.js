import { createHash, createHmac, timingSafeEqual } from 'node:crypto';
import { ignoreCleanupError } from './diagnostics.js';

export const DEFAULT_MAX_BODY_BYTES = 1024 * 1024; // 1 MiB for JSON bodies
export const DEFAULT_MAX_UPLOAD_BYTES = 50 * 1024 * 1024; // 50 MiB for binary uploads

export class GbridgeError extends Error {
  constructor(status, code, message, { retryable = false, details } = {}) {
    super(message);
    this.name = 'GbridgeError';
    this.status = status;
    this.code = code;
    this.retryable = retryable;
    if (details !== undefined) this.details = details;
  }
}

export function isPlainObject(v) {
  return typeof v === 'object' && v !== null && !Array.isArray(v);
}

export function safeEqualString(a, b) {
  if (typeof a !== 'string' || typeof b !== 'string') return false;
  const hashA = createHash('sha256').update(a, 'utf8').digest();
  const hashB = createHash('sha256').update(b, 'utf8').digest();
  return timingSafeEqual(hashA, hashB) && a.length === b.length;
}

export function parseBearerToken(req) {
  const header = req.headers?.authorization;
  if (typeof header !== 'string') return undefined;
  const match = /^Bearer\s+(.+)$/i.exec(header.trim());
  return match ? match[1].trim() : undefined;
}

export function parseCookieValues(req, name) {
  const raw = req.headers?.cookie;
  if (typeof raw !== 'string' || !raw) return [];
  const matches = [];
  for (const part of raw.split(';')) {
    const eq = part.indexOf('=');
    if (eq <= 0) continue;
    const k = part.slice(0, eq).trim();
    if (k === name) matches.push(part.slice(eq + 1).trim());
  }
  return matches;
}

export function parseCookieValue(req, name) {
  const list = parseCookieValues(req, name);
  return list.length > 0 ? list[0] : undefined;
}

export function signLanCookieValue(secret, ttlSec = 30 * 24 * 3600) {
  const exp = Math.floor(Date.now() / 1000) + ttlSec;
  const payload = `v1.${exp}`;
  const sig = createHmac('sha256', secret).update(payload).digest('base64url');
  return `${payload}.${sig}`;
}

export function verifyLanCookieValue(value, secret) {
  if (typeof value !== 'string' || typeof secret !== 'string' || !secret) return false;
  const parts = value.split('.');
  if (parts.length !== 3 || parts[0] !== 'v1') return false;
  const exp = Number(parts[1]);
  if (!Number.isFinite(exp) || exp < Math.floor(Date.now() / 1000)) return false;
  const payload = `${parts[0]}.${parts[1]}`;
  const expected = createHmac('sha256', secret).update(payload).digest('base64url');
  return safeEqualString(parts[2], expected);
}

export function isLoopbackOrigin(origin) {
  if (typeof origin !== 'string' || !origin) return false;
  return /^https?:\/\/(127\.0\.0\.1|localhost|\[::1\])(:\d+)?$/i.test(origin.trim());
}

const ANY_CTRL_RE = /[\x00-\x1f\x7f]/;

function getExplicitAllowedOrigins() {
  const raw = process.env.GB_ALLOWED_ORIGINS || '';
  if (!raw.trim()) return [];
  return raw
    .split(',')
    .map((s) => s.trim().replace(/\/+$/, ''))
    .filter((s) => s.length > 0 && s !== '*' && /^https?:\/\//i.test(s));
}

function parseNormalizedHost(rawHost, protocol = 'http:') {
  if (typeof rawHost !== 'string') return null;
  const trimmed = rawHost.trim();
  if (!trimmed || ANY_CTRL_RE.test(trimmed) || /\s/.test(trimmed) || trimmed.includes('/') || trimmed.includes('@')) {
    return null;
  }
  try {
    const parsed = new URL(`${protocol}//${trimmed}`);
    if (parsed.username || parsed.password || parsed.pathname !== '/' || parsed.search || parsed.hash) {
      return null;
    }
    return parsed.host.toLowerCase();
  } catch {
    return null;
  }
}

function isExplicitlyAllowedOrigin(normalizedOrigin) {
  const target = normalizedOrigin.toLowerCase();
  for (const entry of getExplicitAllowedOrigins()) {
    if (ANY_CTRL_RE.test(entry)) continue;
    try {
      const parsed = new URL(entry);
      if (
        (parsed.protocol === 'http:' || parsed.protocol === 'https:') &&
        !parsed.username &&
        !parsed.password &&
        parsed.pathname === '/' &&
        !parsed.search &&
        !parsed.hash &&
        parsed.origin.toLowerCase() === target
      ) {
        return true;
      }
    } catch {
      // ignore malformed allowlist entry
    }
  }
  return false;
}

/**
 * Fail-closed Origin & Sec-Fetch-Site validation for cookie/ambient-auth HTTP & WebSocket requests.
 * - Requests without Origin or cross-site Sec-Fetch-Site headers (e.g. native Flutter/CLI clients) are allowed.
 * - Requests carrying Origin MUST also provide a valid non-empty Host header (fail-closed 403 otherwise),
 *   reject control chars and non-http(s) schemes (e.g. `Origin: null`), and match either Host or `GB_ALLOWED_ORIGINS`.
 * - Rejects `Sec-Fetch-Site: cross-site` and cross-port `same-site` (except optional safe top-level navigation
 *   or explicitly allowlisted `GB_ALLOWED_ORIGINS` origins).
 */
export function validateSameOriginRequest(req, { allowSafeTopNav = false } = {}) {
  const rawOrigin = req?.headers?.origin;
  let explicitlyAllowed = false;

  if (rawOrigin !== undefined) {
    if (typeof rawOrigin !== 'string' || !rawOrigin.trim() || ANY_CTRL_RE.test(rawOrigin)) {
      return {
        ok: false,
        status: 403,
        code: 'gbridge/origin_rejected',
        message: 'malformed origin header',
      };
    }
    let parsedOrigin;
    try {
      parsedOrigin = new URL(rawOrigin.trim());
    } catch {
      return {
        ok: false,
        status: 403,
        code: 'gbridge/origin_rejected',
        message: 'malformed origin header',
      };
    }
    if (
      (parsedOrigin.protocol !== 'http:' && parsedOrigin.protocol !== 'https:') ||
      parsedOrigin.username ||
      parsedOrigin.password ||
      parsedOrigin.pathname !== '/' ||
      parsedOrigin.search ||
      parsedOrigin.hash
    ) {
      return {
        ok: false,
        status: 403,
        code: 'gbridge/origin_rejected',
        message: 'malformed origin header',
      };
    }
    const expectedHost = parseNormalizedHost(req?.headers?.host, parsedOrigin.protocol);
    if (!expectedHost) {
      return {
        ok: false,
        status: 403,
        code: 'gbridge/origin_rejected',
        message: 'missing or invalid host header',
      };
    }
    const sameHost = parsedOrigin.host.toLowerCase() === expectedHost;
    explicitlyAllowed = isExplicitlyAllowedOrigin(parsedOrigin.origin);
    if (!sameHost && !explicitlyAllowed) {
      return {
        ok: false,
        status: 403,
        code: 'gbridge/origin_rejected',
        message: 'cross-origin request rejected',
      };
    }
  }

  if (!explicitlyAllowed) {
    const rawFetchSite = req?.headers?.['sec-fetch-site'];
    const secFetchSite = typeof rawFetchSite === 'string'
      ? rawFetchSite.trim().toLowerCase()
      : (Array.isArray(rawFetchSite) ? rawFetchSite.join(',').trim().toLowerCase() : '');
    const rawFetchMode = req?.headers?.['sec-fetch-mode'];
    const secFetchMode = typeof rawFetchMode === 'string' ? rawFetchMode.trim().toLowerCase() : '';
    const methodUpper = String(req?.method || 'GET').toUpperCase();
    const isSafeTopNav = allowSafeTopNav && (methodUpper === 'GET' || methodUpper === 'HEAD') && secFetchMode === 'navigate';
    if (
      secFetchSite === 'cross-site' ||
      (secFetchSite === 'same-site' && !isSafeTopNav)
    ) {
      return {
        ok: false,
        status: 403,
        code: 'gbridge/cross_site_rejected',
        message: 'cross-origin request rejected',
      };
    }
  }

  return { ok: true };
}

export function isAllowedCorsOrigin(origin) {
  if (typeof origin !== 'string' || !origin) return false;
  const cleaned = origin.trim().replace(/\/+$/, '');
  if (isLoopbackOrigin(cleaned)) return true;
  const allowlist = getExplicitAllowedOrigins();
  return allowlist.some((allowed) => allowed.toLowerCase() === cleaned.toLowerCase());
}

export function applyLoopbackCors(req, res) {
  const origin = req.headers?.origin;
  if (!isAllowedCorsOrigin(origin)) return false;
  const cleanedOrigin = origin.trim().replace(/\/+$/, '');
  res.setHeader('access-control-allow-origin', cleanedOrigin);
  res.setHeader('vary', 'Origin');
  // Only expose credentialed cookies to exact same-host requests (or explicitly configured
  // GB_ALLOWED_ORIGINS reverse-proxy origins); cross-port localhost frontends use Bearer auth.
  let sameHost = false;
  const hostHeader = String(req.headers?.host || '').trim().toLowerCase();
  if (hostHeader) {
    try {
      sameHost = new URL(cleanedOrigin).host.toLowerCase() === hostHeader;
    } catch (_invalidOrigin) {
      sameHost = false;
    }
  }
  const explicitlyAllowed = !isLoopbackOrigin(cleanedOrigin);
  if (sameHost || explicitlyAllowed) {
    res.setHeader('access-control-allow-credentials', 'true');
  }
  res.setHeader('access-control-allow-headers', 'Authorization, Content-Type');
  res.setHeader('access-control-allow-methods', 'GET, POST, PUT, PATCH, DELETE, OPTIONS');
  return true;
}

export function securityHeaders(extra = {}) {
  return {
    'cache-control': 'no-store',
    'x-content-type-options': 'nosniff',
    ...extra,
  };
}

export function sendJson(res, status, payload, extraHeaders = {}) {
  if (res.writableEnded || res.destroyed || res.headersSent) return;
  let body = '';
  if (payload !== undefined) {
    try {
      body = JSON.stringify(payload);
    } catch {
      body = JSON.stringify({
        error: { code: 'gbridge/serialization_error', message: 'failed to serialize JSON response', retryable: false },
      });
      status = status >= 400 ? status : 500;
    }
  }
  const headers = securityHeaders({
    'content-type': 'application/json; charset=utf-8',
    'content-length': Buffer.byteLength(body),
    ...extraHeaders,
  });
  try {
    res.writeHead(status, headers);
    res.end(body);
  } catch (err) {
    ignoreCleanupError(err);
  }
}

const SAFE_MIME_RE = /^[a-z0-9!#$&^_.+-]+\/[a-z0-9!#$&^_.+-]+$/i;
const ACTIVE_WEB_MIMES = new Set([
  'text/html',
  'application/xhtml+xml',
  'image/svg+xml',
  'text/javascript',
  'application/javascript',
  'application/x-javascript',
  'text/xml',
  'application/xml',
]);

export function sanitizeBinaryContentType(raw) {
  if (typeof raw !== 'string') return 'application/octet-stream';
  const base = raw.split(';')[0].trim().toLowerCase();
  if (!SAFE_MIME_RE.test(base) || ACTIVE_WEB_MIMES.has(base)) {
    return 'application/octet-stream';
  }
  return base;
}

export function sendBinary(res, status, buffer, contentType = 'application/octet-stream', extraHeaders = {}) {
  if (res.writableEnded || res.destroyed || res.headersSent) return;
  const data = Buffer.isBuffer(buffer) ? buffer : Buffer.from(buffer);
  const safeType = sanitizeBinaryContentType(contentType);
  try {
    res.writeHead(status, securityHeaders({
      'content-type': safeType,
      'content-length': data.length,
      'content-disposition': 'attachment',
      'content-security-policy': "default-src 'none'; sandbox",
      ...extraHeaders,
    }));
    res.end(data);
  } catch (err) {
    ignoreCleanupError(err);
  }
}

export function sendError(res, error) {
  if (res.writableEnded || res.destroyed || res.headersSent) return;
  if (error instanceof GbridgeError) {
    const body = {
      error: {
        code: error.code,
        message: error.message,
        retryable: Boolean(error.retryable),
        ...(error.details !== undefined ? { details: error.details } : {}),
      },
    };
    const extra = error.status === 413
      ? { connection: 'close' }
      : (error.status === 503 && error.code === 'gbridge/reloading' ? { 'retry-after': '1' } : {});
    sendJson(res, error.status, body, extra);
    return;
  }
  const status = typeof error?.status === 'number' && error.status >= 400 && error.status <= 599 ? error.status : 500;
  const code = typeof error?.code === 'string' && error.code.includes('/') ? error.code : 'gbridge/internal_error';
  const message = error instanceof Error ? error.message : String(error ?? 'internal error');
  sendJson(res, status, {
    error: { code, message, retryable: status >= 500 },
  });
}

export function readRawBody(req, maxBytes = DEFAULT_MAX_BODY_BYTES) {
  return new Promise((resolve, reject) => {
    if (req.aborted || req.destroyed) {
      reject(new GbridgeError(499, 'gbridge/request_aborted', 'request body interrupted', { retryable: true }));
      return;
    }
    const declaredLen = Number(req.headers?.['content-length']);
    if (Number.isFinite(declaredLen) && declaredLen > maxBytes) {
      reject(new GbridgeError(413, 'gbridge/payload_too_large', `request body exceeds ${maxBytes} bytes`));
      req.on?.('error', ignoreCleanupError);
      req.pause?.();
      return;
    }
    const chunks = [];
    let total = 0;
    let settled = false;
    const finishErr = (err) => {
      if (settled) return;
      settled = true;
      chunks.length = 0;
      reject(err);
    };
    req.on('data', (chunk) => {
      if (settled) return;
      total += chunk.length;
      if (total > maxBytes) {
        finishErr(new GbridgeError(413, 'gbridge/payload_too_large', `request body exceeds ${maxBytes} bytes`));
        req.pause?.();
        return;
      }
      chunks.push(chunk);
    });
    req.on('end', () => {
      if (settled) return;
      settled = true;
      if (chunks.length === 0) resolve(Buffer.alloc(0));
      else if (chunks.length === 1) resolve(chunks[0]);
      else resolve(Buffer.concat(chunks, total));
    });
    req.on('error', (err) => {
      finishErr(new GbridgeError(400, 'gbridge/body_read_error', err?.message || 'failed to read body'));
    });
    req.on('close', () => {
      if (!settled && !req.complete) {
        finishErr(new GbridgeError(499, 'gbridge/request_aborted', 'client closed connection before body completed', { retryable: true }));
      }
    });
  });
}

export async function readJsonBody(req, maxBytes = DEFAULT_MAX_BODY_BYTES) {
  const raw = await readRawBody(req, maxBytes);
  if (raw.length === 0) return {};
  try {
    const parsed = JSON.parse(raw.toString('utf8'));
    if (!isPlainObject(parsed)) {
      throw new GbridgeError(400, 'gbridge/validation_error', 'JSON body must be an object');
    }
    return parsed;
  } catch (err) {
    if (err instanceof GbridgeError) throw err;
    throw new GbridgeError(400, 'gbridge/invalid_json', 'invalid JSON request body');
  }
}

const EMPTY_SEARCH_PARAMS = new URLSearchParams();

export function parseUrl(req, prefix = '/gbridge/v1') {
  const raw = req.url || '/';
  // Fast-path parameterless requests without allocating `new URL(...)`
  if (raw.startsWith('/') && !raw.includes('?') && !raw.includes('#') && !raw.includes('%')) {
    let pathname = raw;
    if (pathname === prefix) {
      pathname = '/';
    } else if (pathname.startsWith(`${prefix}/`)) {
      pathname = pathname.slice(prefix.length);
    }
    if (pathname.length > 1 && pathname.endsWith('/')) {
      pathname = pathname.slice(0, -1);
    }
    return { pathname, searchParams: EMPTY_SEARCH_PARAMS, url: null };
  }
  const parsed = new URL(raw, 'http://gbridge.local');
  let pathname = parsed.pathname;
  if (pathname === prefix) {
    pathname = '/';
  } else if (pathname.startsWith(`${prefix}/`)) {
    pathname = pathname.slice(prefix.length);
  }
  if (pathname.length > 1 && pathname.endsWith('/')) {
    pathname = pathname.slice(0, -1);
  }
  return { pathname, searchParams: parsed.searchParams, url: parsed };
}

/**
 * Lightweight path router with `:param` extraction and 405 Method Not Allowed detection.
 */
export class Router {
  constructor() {
    this.routes = [];
    // O(1) dispatch table for parameterless routes (e.g. /bootstrap, /models, /sessions, /presets).
    this.staticRoutes = new Map(); // pathname -> Map<method, route>
    this.dynamicRoutes = [];
  }

  add(method, pattern, handler, { domain = 'core' } = {}) {
    const upper = method.toUpperCase();
    const parts = pattern.split('/').filter(Boolean);
    const paramNames = [];
    const wildcardParams = new Set();
    let hasTrailingOptionalWildcard = false;
    const regexParts = [];
    for (let idx = 0; idx < parts.length; idx++) {
      const seg = parts[idx];
      if (seg.startsWith(':') && seg.endsWith('*') && idx === parts.length - 1) {
        const name = seg.slice(1, -1);
        paramNames.push(name);
        wildcardParams.add(name);
        hasTrailingOptionalWildcard = true;
      } else if (seg.startsWith(':')) {
        paramNames.push(seg.slice(1));
        regexParts.push('([^/]+)');
      } else {
        regexParts.push(seg.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'));
      }
    }
    const prefixExpr = regexParts.length > 0 ? `/${regexParts.join('/')}` : '';
    const regex = hasTrailingOptionalWildcard
      ? new RegExp(`^${prefixExpr}(?:/(.*))?$`)
      : new RegExp(`^/${regexParts.join('/')}$`);
    const route = { method: upper, pattern, regex, paramNames, wildcardParams, handler, domain };
    this.routes.push(route);
    if (paramNames.length === 0) {
      const normPath = `/${parts.join('/')}`;
      let byMethod = this.staticRoutes.get(normPath);
      if (!byMethod) {
        byMethod = new Map();
        this.staticRoutes.set(normPath, byMethod);
      }
      if (!byMethod.has(upper)) byMethod.set(upper, route);
    } else {
      this.dynamicRoutes.push(route);
    }
    return this;
  }

  get(pattern, handler, opts) { return this.add('GET', pattern, handler, opts); }
  post(pattern, handler, opts) { return this.add('POST', pattern, handler, opts); }
  put(pattern, handler, opts) { return this.add('PUT', pattern, handler, opts); }
  patch(pattern, handler, opts) { return this.add('PATCH', pattern, handler, opts); }
  delete(pattern, handler, opts) { return this.add('DELETE', pattern, handler, opts); }

  match(method, pathname) {
    const upper = (method || 'GET').toUpperCase();
    const allowedMethods = new Set();
    const staticHit = this.staticRoutes.get(pathname);
    if (staticHit) {
      const exact = staticHit.get(upper) ?? (upper === 'HEAD' ? staticHit.get('GET') : undefined);
      if (exact) {
        return { kind: 'match', route: exact, params: {} };
      }
      for (const m of staticHit.keys()) allowedMethods.add(m);
    }
    for (const route of this.dynamicRoutes) {
      const m = route.regex.exec(pathname);
      if (!m) continue;
      allowedMethods.add(route.method);
      if (route.method === upper || (upper === 'HEAD' && route.method === 'GET')) {
        const params = {};
        for (let i = 0; i < route.paramNames.length; i++) {
          const name = route.paramNames[i];
          const rawVal = m[i + 1];
          try {
            if (route.wildcardParams?.has(name)) {
              params[name] = rawVal
                ? rawVal.split('/').map((part) => decodeURIComponent(part)).join('/')
                : '';
            } else {
              params[name] = decodeURIComponent(rawVal);
            }
          } catch {
            throw new GbridgeError(400, 'gbridge/invalid_url', 'malformed percent-encoding in route parameter');
          }
        }
        return { kind: 'match', route, params };
      }
    }
    if (allowedMethods.size > 0) {
      return { kind: 'method_not_allowed', allowed: [...allowedMethods].sort() };
    }
    return { kind: 'not_found' };
  }
}

/**
 * Enforce DSH Connection auth on webServer routes or Bearer token auth on UDS routes.
 * Fails closed (503) if webServer mode has no connection service yet.
 */
export function lanCookieNameForPort(port) {
  const n = Number(port);
  return Number.isInteger(n) && n > 0 ? `gbridge-lan-auth-${n}` : 'gbridge-lan-auth';
}

// DSH 0.3 evaluates WebAuthenticationRule and passes the admitted PeerScope as
// a trailing *callback* argument. DSH 0.2 does neither: retain its connection
// guard. Keep negotiation local to this webServer registration (including
// after reload); a missing peer must never downgrade a modern host to legacy.
export function createWebAdmission() {
  let hostAuthorizes = false;
  return {
    auth() {
      hostAuthorizes = true;
      return 'required';
    },
    options(scope) {
      if (scope.length) hostAuthorizes = true;
      return hostAuthorizes
        ? { mode: 'webServer', hostPeer: scope[0] ?? null }
        : { mode: 'webServer' };
    },
  };
}

export function admitRequest(req, { mode, ctx, bearerToken, lanPort, hostPeer } = {}) {
  const headerToken = parseBearerToken(req);
  let queryToken = null;
  if (!headerToken && typeof req.url === 'string' && req.url.includes('?')) {
    try {
      queryToken = new URL(req.url, 'http://gbridge.local').searchParams.get('token');
    } catch (_malformedUrl) {
      queryToken = null;
    }
  }
  const reqToken = headerToken ?? queryToken;

  // Never derive this identity from headers, URL, request body or client hello.
  // A host-provided scope takes precedence over any legacy bridge credential.
  if (mode === 'webServer' && hostPeer !== undefined) {
    if (typeof hostPeer?.id !== 'string' || !hostPeer.id ||
        hostPeer.principal?.kind !== 'owner' || !(hostPeer.signal instanceof AbortSignal) ||
        hostPeer.signal.aborted) {
      return { ok: false, status: 403, code: 'gbridge/forbidden', message: 'active host owner required' };
    }
    const configuredToken = bearerToken || process.env.GBRIDGE_TOKEN || undefined;
    const viaToken = Boolean(configuredToken && reqToken && safeEqualString(reqToken, configuredToken));
    return { ok: true, peer: hostPeer, authMethod: viaToken ? 'token' : 'host' };
  }

  const resolveConnPeer = (conn) => {
    if (conn?.browserPeer && !conn.browserPeer.signal?.aborted) return conn.browserPeer;
    if (conn?.operator && !conn.operator.signal?.aborted) return conn.operator;
    return undefined;
  };
  if (mode === 'uds' || mode === 'lan') {
    if (!bearerToken) {
      return {
        ok: false,
        status: 503,
        code: 'gbridge/auth_unconfigured',
        message: `${mode.toUpperCase()} auth token missing`,
      };
    }
    const tokenOk = Boolean(reqToken && safeEqualString(reqToken, bearerToken));
    const scopedCookieName = lanCookieNameForPort(lanPort);
    const cookieOk = mode === 'lan' && (
      parseCookieValues(req, scopedCookieName).some((v) => verifyLanCookieValue(v, bearerToken)) ||
      (scopedCookieName !== 'gbridge-lan-auth' &&
        parseCookieValues(req, 'gbridge-lan-auth').some((v) => verifyLanCookieValue(v, bearerToken)))
    );
    if (!tokenOk && !cookieOk) {
      return {
        ok: false,
        status: 401,
        code: 'gbridge/unauthorized',
        message: mode === 'lan' ? 'authentication required for LAN bridge' : 'invalid gbridge bearer token',
      };
    }
    if (mode === 'lan' && !tokenOk && cookieOk) {
      const originCheck = validateSameOriginRequest(req, { allowSafeTopNav: true });
      if (!originCheck.ok) {
        return originCheck;
      }
    }
    const connection = ctx?.get?.('connection');
    return { ok: true, peer: resolveConnPeer(connection), authMethod: tokenOk ? 'token' : 'cookie' };
  }
  const configuredToken = bearerToken || process.env.GBRIDGE_TOKEN || undefined;
  if (configuredToken && reqToken && safeEqualString(reqToken, configuredToken)) {
    const connection = ctx?.get?.('connection');
    return { ok: true, peer: resolveConnPeer(connection), authMethod: 'token' };
  }
  const connection = ctx?.get?.('connection');
  if (!connection) {
    return { ok: false, status: 503, code: 'gbridge/host_unavailable', message: 'DSH connection guard not ready' };
  }
  if (typeof connection.admit === 'function') {
    const res = connection.admit(req);
    if (res?.rejection !== undefined) {
      const status = typeof res.rejection === 'number' ? res.rejection : 403;
      return {
        ok: false,
        status,
        code: status === 401 ? 'gbridge/unauthorized' : 'gbridge/forbidden',
        message: status === 401 ? 'authentication required' : 'request rejected by host guard',
      };
    }
    // A failed legacy admission is not an invitation to substitute an
    // ambient operator. Older guards may return an opaque Peer without a
    // principal; always respect an explicit restriction or revocation.
    const peer = res?.peer;
    if (!peer?.id || peer.signal?.aborted || (peer.principal && peer.principal.kind !== 'owner')) {
      return { ok: false, status: 403, code: 'gbridge/forbidden', message: 'host guard did not admit an owner' };
    }
    return { ok: true, peer, authMethod: 'host' };
  }
  if (typeof connection.requestRejection === 'function') {
    const rejection = connection.requestRejection(req);
    if (rejection !== undefined) {
      const status = typeof rejection === 'number' ? rejection : 403;
      return {
        ok: false,
        status,
        code: status === 401 ? 'gbridge/unauthorized' : 'gbridge/forbidden',
        message: status === 401 ? 'authentication required' : 'request rejected by host guard',
      };
    }
    return { ok: true, peer: resolveConnPeer(connection), authMethod: 'host' };
  }
  return { ok: false, status: 503, code: 'gbridge/host_unavailable', message: 'DSH connection guard lacks admit/requestRejection' };
}
