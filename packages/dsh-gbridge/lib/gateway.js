import { GbridgeError, isPlainObject } from './http-util.js';
import { ignoreCleanupError, logSuppressed } from './diagnostics.js';

/**
 * Thin, resilient zero-patch adapter around DSH's official Cordis services
 * (`ctx.typertGateway`, `ctx.typert`, `ctx.connection`).
 */
const CODEC_META_CACHE = new WeakMap();
const DESCRIPTOR_PLAN_CACHE = new WeakMap();

/**
 * Introspects either a JSON-Schema-annotated parameter codec (`codec.jsonSchema`) or a
 * real `@deepseek-ai/dsh-typert-generator` strict Zod codec (`codec.create()`) once and
 * caches the structural metadata (`{ isObject, fields: { [key]: { optional } } }`).
 */
export function inspectCodecObjectMeta(codec) {
  if (!codec || typeof codec !== 'object') return null;
  if (CODEC_META_CACHE.has(codec)) {
    return CODEC_META_CACHE.get(codec);
  }
  let meta = null;
  const js = codec.jsonSchema;
  if (js && typeof js === 'object') {
    const props = js.properties && typeof js.properties === 'object' ? js.properties : null;
    const reqSet = new Set(Array.isArray(js.required) ? js.required : []);
    const schemaType = js.type;
    const isObj =
      schemaType === 'object' ||
      (Array.isArray(schemaType) && schemaType.includes('object')) ||
      Boolean(props) ||
      Boolean(js.anyOf) ||
      Boolean(js.oneOf);
    if (isObj) {
      const fields = {};
      if (props) {
        for (const k of Object.keys(props)) {
          fields[k] = { optional: reqSet.size > 0 ? !reqSet.has(k) : true };
        }
      }
      meta = { isObject: true, fields };
    }
  } else if (typeof codec.create === 'function') {
    try {
      const zSchema = codec.create();
      const rawShape =
        typeof zSchema?.shape === 'function'
          ? zSchema.shape()
          : (zSchema?.shape ??
              (typeof zSchema?._def?.shape === 'function'
                ? zSchema._def.shape()
                : zSchema?._def?.shape));
      if (rawShape && typeof rawShape === 'object') {
        const fields = {};
        for (const [k, fieldSchema] of Object.entries(rawShape)) {
          const optional =
            typeof fieldSchema?.isOptional === 'function'
              ? Boolean(fieldSchema.isOptional())
              : fieldSchema?._def?.typeName === 'ZodOptional' ||
                fieldSchema?._def?.type === 'optional';
          fields[k] = { optional };
        }
        meta = { isObject: true, fields };
      } else {
        const defType = String(zSchema?._def?.typeName ?? zSchema?._def?.type ?? '');
        if (/object|union|intersection|record/i.test(defType)) {
          meta = { isObject: true, fields: {} };
        }
      }
    } catch {
      meta = null;
    }
  }
  CODEC_META_CACHE.set(codec, meta);
  return meta;
}

export function inspectEndpointParamMeta(gateway, endpoint, paramIndex = 0) {
  try {
    const desc = gateway?.typert?.local?.get?.(endpoint);
    const param = desc?.parameters?.[paramIndex];
    if (!param) return null;
    return {
      name: param.name,
      wire: param.wire ?? param.name,
      acceptsUndefined: Boolean(param.acceptsUndefined),
      codecMeta: inspectCodecObjectMeta(param.codec),
    };
  } catch {
    return null;
  }
}

export class GatewayAdapter {
  constructor(ctx) {
    this.ctx = ctx;
    this._ownerPeerScope = null;
    this._ownerPeerConnection = null;
    this._lastGateway = null;
    this._disposed = false;
    this._rpcCache = new Map(); // key -> { ts, value, promise }
    this._invalidateListeners = new Set();
    this._peerReadyPromise = null;
    this._peerReadyCancel = null;
  }

  /**
   * Shared short-TTL in-flight coalescing cache for read-only DSH catalog RPCs
   * (`settings/describe`, `pluginManager/listBundles`, `agentPresets/list`, `permissionPresets/catalog`).
   */
  callCoalesced(key, fn, ttlMs = 10_000) {
    const gw = this.gateway;
    if (gw !== this._lastGateway) {
      this._rpcCache.clear();
      this._lastGateway = gw;
    }
    const now = Date.now();
    const cur = this._rpcCache.get(key);
    if (cur) {
      if (cur.promise) return cur.promise;
      if (now - cur.ts < ttlMs) return Promise.resolve(cur.value);
    }
    const entry = { ts: now, value: undefined, promise: null };
    const p = Promise.resolve()
      .then(fn)
      .then((val) => {
        if (!this._disposed && this._rpcCache.get(key) === entry) {
          this._rpcCache.set(key, { ts: Date.now(), value: val, promise: null });
        }
        return val;
      })
      .catch((err) => {
        if (this._rpcCache.get(key) === entry) {
          this._rpcCache.delete(key);
        }
        throw err;
      });
    entry.promise = p;
    this._rpcCache.set(key, entry);
    return p;
  }

  onInvalidateCache(fn) {
    if (typeof fn !== 'function') return () => {};
    this._invalidateListeners.add(fn);
    return () => this._invalidateListeners.delete(fn);
  }

  invalidateCache(...keys) {
    if (keys.length === 0) {
      this._rpcCache.clear();
    } else {
      for (const k of keys) this._rpcCache.delete(k);
    }
    for (const listener of this._invalidateListeners) {
      try { listener(keys); } catch (err) { ignoreCleanupError(err); }
    }
  }

  resolvePeer(peer) {
    // Requests may outlive the authenticated host callback (e.g. while reading
    // a body). Never replace a revoked identity with a local operator.
    if (peer?.signal?.aborted) {
      throw new GbridgeError(403, 'gbridge/forbidden', 'host identity expired');
    }
    if (peer) return peer;
    const gw = this.gateway;
    if (typeof gw?.operatorPeer === 'function') {
      try {
        const p = gw.operatorPeer();
        if (p && !p.signal?.aborted) return p;
      } catch (err) {
        logSuppressed(this.ctx?.logger, 'gateway', err, { level: 'debug', detail: 'operatorPeer() threw during reload' });
      }
    }
    const connection = this.ctx.get?.('connection');
    if (connection?.browserPeer && !connection.browserPeer.signal?.aborted) {
      return connection.browserPeer;
    }
    if (connection?.operator && !connection.operator.signal?.aborted) {
      return connection.operator;
    }
    if (typeof connection?.createPeer === 'function') {
      const currentOwnerPeer = this._ownerPeerScope?.peer ?? this._ownerPeerScope;
      const scopeStale = !this._ownerPeerScope ||
        this._ownerPeerConnection !== connection ||
        Boolean(currentOwnerPeer?.signal?.aborted);
      if (scopeStale) {
        try { this._ownerPeerScope?.dispose?.(); } catch (err) { ignoreCleanupError(err); }
        this._ownerPeerScope = null;
        this._ownerPeerConnection = null;
        try {
          this._ownerPeerScope = connection.createPeer({ principal: { kind: 'owner' } });
          this._ownerPeerConnection = connection;
        } catch (err) {
          logSuppressed(this.ctx?.logger, 'gateway', err, { level: 'debug', detail: 'connection.createPeer() threw during reload' });
          return undefined;
        }
      }
      return this._ownerPeerScope?.peer ?? this._ownerPeerScope;
    }
    return undefined;
  }

  /**
   * Wait briefly for DSH's `connection` service (async `BrowserAuth.create()`) to provide an owner
   * Peer on cold boot so early UDS calls never pass `peer = undefined` into DSH 0.2.x's
   * `assertPeerLive(peer)` (which reads `peer.signal.aborted`).
   * Synchronous 0ms fast-path once `connection` is mounted; no-op in plain mock tests without `ctx.inject`.
   */
  async ensurePeer(peer, { signal, timeoutMs = 3000 } = {}) {
    const immediate = this.resolvePeer(peer);
    if (immediate) return immediate;
    if (this._disposed || typeof this.ctx?.inject !== 'function') return undefined;
    if (signal?.aborted) return undefined;
    if (!this._peerReadyPromise) {
      let timer = null;
      let settled = false;
      let disposeInject = null;
      this._peerReadyPromise = new Promise((resolve) => {
        const finish = () => {
          if (settled) return;
          settled = true;
          if (timer) clearTimeout(timer);
          this._peerReadyCancel = null;
          try { disposeInject?.(); } catch (err) { ignoreCleanupError(err); }
          this._peerReadyPromise = null;
          resolve(this.resolvePeer());
        };
        this._peerReadyCancel = finish;
        try {
          const handle = this.ctx.inject(['connection'], () => finish());
          if (typeof handle === 'function') disposeInject = handle;
          else if (typeof handle?.dispose === 'function') disposeInject = () => handle.dispose();
        } catch (err) {
          logSuppressed(this.ctx?.logger, 'gateway', err, { level: 'debug', detail: 'ensurePeer ctx.inject failed' });
        }
        if (this.resolvePeer()) {
          finish();
          return;
        }
        timer = setTimeout(finish, timeoutMs);
        timer.unref?.();
      });
    }
    const waiter = this._peerReadyPromise;
    if (!signal) {
      await waiter;
      return this.resolvePeer(peer);
    }
    await new Promise((resolve) => {
      if (signal.aborted) {
        resolve();
        return;
      }
      const onAbort = () => resolve();
      signal.addEventListener('abort', onAbort, { once: true });
      const done = () => {
        signal.removeEventListener('abort', onAbort);
        resolve();
      };
      waiter.then(done, done);
    });
    return this.resolvePeer(peer);
  }

  _requiresLivePeer() {
    if (typeof this.ctx?.inject !== 'function') return false;
    const conn = this.ctx.get?.('connection');
    if (!conn) return true;
    return Boolean(conn.browserPeer || conn.operator || typeof conn.createPeer === 'function');
  }

  get peerReady() {
    if (!this._requiresLivePeer()) return true;
    return Boolean(this.resolvePeer());
  }

  dispose() {
    this._disposed = true;
    try { this._peerReadyCancel?.(); } catch (err) { ignoreCleanupError(err); }
    this._peerReadyCancel = null;
    this._peerReadyPromise = null;
    this._rpcCache.clear();
    this._invalidateListeners.clear();
    try { this._ownerPeerScope?.dispose?.(); } catch (err) { ignoreCleanupError(err); }
    this._ownerPeerScope = null;
    this._ownerPeerConnection = null;
  }

  get gateway() {
    return this.ctx.get?.('typertGateway');
  }

  get typert() {
    return this.ctx.get?.('typert');
  }

  get ready() {
    return this.gateway !== undefined;
  }

  has(endpoint) {
    const gw = this.gateway;
    if (!gw || typeof gw.claimsEndpoint !== 'function') return false;
    try {
      return Boolean(gw.claimsEndpoint(endpoint));
    } catch {
      return false;
    }
  }

  hasAny(endpoints) {
    return endpoints.some((ep) => this.has(ep));
  }

  countEndpoints() {
    const set = new Set();
    try {
      const localList = this.typert?.local?.list?.();
      if (Array.isArray(localList)) {
        for (const item of localList) {
          if (item?.namespace && item?.method) set.add(`${item.namespace}/${item.method}`);
        }
      }
    } catch (err) {
      logSuppressed(this.ctx?.logger, 'gateway', err, { level: 'debug', detail: 'typert.local.list() failed' });
    }
    try {
      const gw = this.gateway;
      if (gw && typeof gw.collectSrcClaims === 'function') {
        for (const ep of gw.collectSrcClaims()) set.add(ep);
      }
    } catch (err) {
      logSuppressed(this.ctx?.logger, 'gateway', err, { level: 'debug', detail: 'gateway.collectSrcClaims() failed' });
    }
    return set.size;
  }

  listEndpoints() {
    const set = new Set();
    try {
      const localList = this.typert?.local?.list?.();
      if (Array.isArray(localList)) {
        for (const item of localList) {
          if (item?.namespace && item?.method) set.add(`${item.namespace}/${item.method}`);
        }
      }
    } catch (err) {
      logSuppressed(this.ctx?.logger, 'gateway', err, { level: 'debug', detail: 'typert.local.list() failed' });
    }
    try {
      const gw = this.gateway;
      if (gw && typeof gw.collectSrcClaims === 'function') {
        for (const ep of gw.collectSrcClaims()) set.add(ep);
      }
    } catch (err) {
      logSuppressed(this.ctx?.logger, 'gateway', err, { level: 'debug', detail: 'gateway.collectSrcClaims() failed' });
    }
    return [...set].sort();
  }

  /**
   * Automatically align flat caller args with the live Typert descriptor's
   * exact parameter wire names (e.g., wrapping `{ _request: args }` or
   * `{ request: args }` when the endpoint takes a single JSON request object).
   */
  adaptArgs(endpoint, args = {}) {
    const clean = isPlainObject(args) ? args : {};
    let descriptor;
    try {
      descriptor = this.typert?.local?.get?.(endpoint);
    } catch (err) {
      logSuppressed(this.ctx?.logger, 'gateway', err, { level: 'debug', detail: `descriptor lookup failed for ${endpoint}` });
    }
    if (!descriptor || !Array.isArray(descriptor.parameters)) {
      return clean;
    }
    let plan = DESCRIPTOR_PLAN_CACHE.get(descriptor);
    if (!plan) {
      const params = descriptor.parameters.map((p) => ({
        wire: p.wire ?? p.name,
        schema: p.codec?.jsonSchema,
        meta: inspectCodecObjectMeta(p.codec),
      }));
      plan = {
        params,
        wireSet: new Set(params.map((p) => p.wire)),
      };
      DESCRIPTOR_PLAN_CACHE.set(descriptor, plan);
    }
    const { params, wireSet } = plan;
    if (params.length === 0) return {};
    if (params.length === 1) {
      const only = params[0];
      if (Object.hasOwn(clean, only.wire)) return { [only.wire]: clean[only.wire] };
      const schemaType = only.schema?.type;
      const isObj = Boolean(only.meta?.isObject) ||
        schemaType === 'object' ||
        (Array.isArray(schemaType) && schemaType.includes('object')) ||
        Boolean(only.schema?.properties) ||
        Boolean(only.schema?.anyOf) ||
        Boolean(only.schema?.oneOf);
      if (isObj || only.wire === 'request' || only.wire === '_request' || only.wire === 'input' || only.wire === 'patch' || only.wire === 'client') {
        return { [only.wire]: clean };
      }
      const keys = Object.keys(clean);
      if (keys.length === 1) return { [only.wire]: clean[keys[0]] };
      return clean;
    }
    // Multiple parameters: keep explicitly matching wire keys; if one missing param is an object wrapper, pack remaining keys.
    const out = {};
    const extras = {};
    for (const [k, v] of Object.entries(clean)) {
      if (wireSet.has(k)) out[k] = v;
      else extras[k] = v;
    }
    const missing = params.filter((p) => !Object.hasOwn(out, p.wire));
    if (missing.length === 1 && Object.keys(extras).length > 0) {
      const m = missing[0];
      if (m.meta?.isObject || m.schema?.type === 'object' || m.wire === 'options' || m.wire === 'request' || m.wire === '_request' || m.wire === 'client') {
        out[m.wire] = extras;
      }
    }
    return out;
  }

  /**
   * Call a unary Typert RPC endpoint in-process (zero network overhead).
   */
  async call(endpoint, args = {}, { signal, peer } = {}) {
    const gw = this.gateway;
    if (!gw) {
      throw new GbridgeError(503, 'gbridge/gateway_unavailable', 'DSH typertGateway is not ready', { retryable: true });
    }
    if (!this.has(endpoint)) {
      throw new GbridgeError(501, 'gbridge/endpoint_unsupported', `host DSH does not expose ${endpoint}`, {
        details: { endpoint },
      });
    }
    const cleanArgs = this.adaptArgs(endpoint, args);
    let effectivePeer = this.resolvePeer(peer);
    if (!effectivePeer && this._requiresLivePeer()) {
      effectivePeer = await this.ensurePeer(peer, { signal });
      if (!effectivePeer && this._requiresLivePeer()) {
        throw new GbridgeError(503, 'gbridge/gateway_unavailable', 'DSH connection peer is not ready', {
          retryable: true,
          details: { endpoint },
        });
      }
    }

    if (typeof gw.dispatchRpc === 'function') {
      let res;
      try {
        res = await gw.dispatchRpc(endpoint, { args: cleanArgs }, signal, effectivePeer);
      } catch (err) {
        if (err instanceof GbridgeError) throw err;
        const msg = err?.message || `DSH call ${endpoint} interrupted`;
        const isTransient = err?.name === 'AbortError' || /abort|dispos|unavail|closed|reload/i.test(msg);
        throw new GbridgeError(isTransient ? 503 : 500, isTransient ? 'gbridge/gateway_unavailable' : 'gbridge/upstream_error', msg, {
          retryable: isTransient,
          details: { endpoint },
        });
      }
      if (res && res.ok === true) return rehydrateAttachments(res.value, res.attachments);
      const errObj = res?.error;
      const upstreamCode = typeof errObj?.code === 'string' ? errObj.code : 'unknown';
      const message = typeof errObj?.message === 'string' ? errObj.message : `DSH call ${endpoint} failed`;
      throw upstreamRpcError(endpoint, upstreamCode, message, errObj?.details, args);
    }

    if (typeof gw.invoke === 'function') {
      const [namespace, method] = endpoint.split('/');
      try {
        return await gw.invoke({ namespace, method, args: cleanArgs, signal, peer: effectivePeer });
      } catch (err) {
        const upstreamCode = typeof err?.code === 'string' ? err.code : 'unknown';
        throw upstreamRpcError(endpoint, upstreamCode, err?.message || `DSH call ${endpoint} failed`, err?.details, args);
      }
    }

    throw new GbridgeError(503, 'gbridge/gateway_incompatible', 'typertGateway exposes neither dispatchRpc nor invoke');
  }

  /**
   * Open an in-process AsyncIterable stream for streaming endpoints (session/follow, terminal/follow, job/follow).
   */
  async openStream(endpoint, args = {}, { signal, peer, uplink } = {}) {
    const gw = this.gateway;
    if (!gw || typeof gw.stream !== 'function') {
      throw new GbridgeError(503, 'gbridge/gateway_unavailable', 'DSH stream gateway is not ready', { retryable: true });
    }
    if (!this.has(endpoint)) {
      throw new GbridgeError(501, 'gbridge/endpoint_unsupported', `host DSH does not expose stream ${endpoint}`, {
        details: { endpoint },
      });
    }
    const [namespace, method] = endpoint.split('/');
    let effectivePeer = this.resolvePeer(peer);
    if (!effectivePeer && this._requiresLivePeer()) {
      effectivePeer = await this.ensurePeer(peer, { signal });
      if (!effectivePeer && this._requiresLivePeer()) {
        throw new GbridgeError(503, 'gbridge/gateway_unavailable', 'DSH connection peer is not ready', {
          retryable: true,
          details: { endpoint },
        });
      }
    }
    try {
      return await gw.stream({
        namespace,
        method,
        args: this.adaptArgs(endpoint, args),
        signal,
        peer: effectivePeer,
        ...(uplink !== undefined ? { uplink } : {}),
      });
    } catch (err) {
      if (err instanceof GbridgeError) throw err;
      const msg = err?.message || `DSH stream ${endpoint} failed`;
      const isTransient = err?.name === 'AbortError' || /abort|dispos|unavail|closed|reload/i.test(msg);
      throw new GbridgeError(isTransient ? 503 : 500, isTransient ? 'gbridge/gateway_unavailable' : 'gbridge/upstream_error', msg, {
        retryable: isTransient,
        details: { endpoint },
      });
    }
  }

  /**
   * Open DSH's official forwarded `$events` stream (emit + waterfall requests).
   */
  openRemoteEvents(signal, peer) {
    const gw = this.gateway;
    if (!gw || typeof gw.openRemoteEvents !== 'function') return null;
    const effectivePeer = this.resolvePeer(peer);
    if (!effectivePeer) return null;
    return gw.openRemoteEvents({ args: {} }, signal, effectivePeer);
  }

  /**
   * Settle a pending waterfall interaction (approval/request, user-questions/request).
   */
  async respondRemoteEvent(clientId, eventId, outcome, signal, peer) {
    const gw = this.gateway;
    if (!gw || typeof gw.dispatchRpc !== 'function') {
      throw new GbridgeError(503, 'gbridge/gateway_unavailable', 'DSH gateway unavailable for event response', { retryable: true });
    }
    let effectivePeer = this.resolvePeer(peer);
    if (!effectivePeer && this._requiresLivePeer()) {
      effectivePeer = await this.ensurePeer(peer, { signal });
    }
    let res;
    try {
      res = await gw.dispatchRpc('$events/result', {
        args: { clientId, eventId, outcome },
      }, signal, effectivePeer);
    } catch (err) {
      if (err instanceof GbridgeError) throw err;
      throw new GbridgeError(503, 'gbridge/gateway_unavailable', err?.message || 'event response interrupted', { retryable: true });
    }
    if (res && res.ok === true) return true;
    throw new GbridgeError(409, 'gbridge/interaction_settlement_failed', res?.error?.message || 'failed to settle interaction', {
      details: { upstreamCode: res?.error?.code },
    });
  }
}

function rehydrateAttachments(value, attachments) {
  if (!Array.isArray(attachments) || attachments.length === 0) return value;
  let root = value;
  for (const att of attachments) {
    if (!att || !(att.bytes instanceof Uint8Array || Buffer.isBuffer(att.bytes))) continue;
    const path = Array.isArray(att.path) ? att.path : [];
    if (path.length === 0) {
      root = att.bytes;
      continue;
    }
    const isUnsafeSeg = (s) => s === '__proto__' || s === 'constructor' || s === 'prototype';
    if (path.some((seg) => isUnsafeSeg(String(seg)))) continue;
    if (!root || typeof root !== 'object') continue;
    let cur = root;
    for (let i = 0; i < path.length - 1; i++) {
      const seg = path[i];
      if (cur == null || typeof cur !== 'object' || !Object.prototype.hasOwnProperty.call(cur, seg)) {
        cur = null;
        break;
      }
      cur = cur[seg];
    }
    if (cur && typeof cur === 'object') {
      cur[path[path.length - 1]] = att.bytes;
    }
  }
  return root;
}

function upstreamRpcError(endpoint, upstreamCode, message, upstreamDetails, args) {
  // DSH's configuration editor refusal is final for this write; it is not a
  // model outage or a revision conflict that can be retried without its guard.
  const rejected = String(upstreamCode).toLowerCase() === 'settings/rejected';
  // RC3's public Goal handler can serialize its typed stale-reference error
  // as gateway/internal with no details. Recognize only the complete official
  // message on mutation endpoints; unrelated errors keep their existing status.
  const goalMutation = ['goals/edit', 'goals/pause', 'goals/resume', 'goals/complete', 'goals/clear'].includes(endpoint);
  const ref = args?.ref;
  if (goalMutation && upstreamCode === 'gateway/internal' &&
      message === 'no current goal' && typeof ref?.id === 'string' &&
      ref.id.trim() && Number.isSafeInteger(ref.revision) && ref.revision > 0) {
    // This is a conflict with the referenced state, not an unavailable endpoint.
    return new GbridgeError(409, 'gbridge/goal_no_current', '当前没有目标。', {
      retryable: false,
      details: { endpoint, upstreamCode },
    });
  }
  const opaqueGoalConflict = upstreamCode === 'gateway/internal' && goalMutation &&
    /^stale goal ref "goal-[A-Za-z0-9_-]+" revision [1-9]\d*; current is "goal-[A-Za-z0-9_-]+" revision [1-9]\d*$/.test(message);
  const staleGoal = (endpoint.startsWith('goals/') && upstreamCode === 'GOAL_STALE_REVISION') ||
    opaqueGoalConflict;
  const status = rejected ? 422 : staleGoal ? 409 : mapUpstreamStatus(upstreamCode);
  return new GbridgeError(status, rejected ? 'gbridge/settings_rejected'
    : staleGoal ? 'gbridge/goal_revision_conflict' : 'gbridge/upstream_error',
  staleGoal ? '目标已变化，请确认当前目标后再操作。' : message, {
    retryable: status >= 500,
    details: { endpoint, upstreamCode, ...(!opaqueGoalConflict && upstreamDetails ? { upstreamDetails } : {}) },
  });
}

function mapUpstreamStatus(code) {
  if (!code) return 502;
  const lower = String(code).toLowerCase();
  if (lower.includes('not-found') || lower.includes('not_found')) return 404;
  if (lower.includes('invalid') || lower.includes('arguments') || lower.includes('validation')) return 400;
  if (lower.includes('unauthorized') || lower.includes('auth')) return 401;
  if (lower.includes('forbidden') || lower.includes('denied')) return 403;
  if (lower.includes('conflict') || lower.includes('busy')) return 409;
  if (lower.includes('unavailable')) return 503;
  return 502;
}

/**
 * True when `peer` is an active owner Peer (including legacy DSH 0.2 opaque owner Peers
 * admitted by `connection.admit` / `operatorPeer` before `.principal` existed, while
 * strictly rejecting any Peer whose `principal.kind !== 'owner'` or whose signal aborted).
 */
export function isOwnerPeer(peer) {
  if (!peer || peer.signal?.aborted) return false;
  if (peer.principal) return peer.principal.kind === 'owner';
  return typeof peer.id === 'string' && peer.id.length > 0;
}

/**
 * Convert a shallow `{ [field]: value }` settings patch object into DSH `settings/mutate` path ops.
 */
export function patchToSettingsOps(patchObj) {
  if (!isPlainObject(patchObj)) return [];
  return Object.entries(patchObj).map(([k, v]) => (
    v === undefined
      ? { op: 'unset', path: [k] }
      : { op: 'set', path: [k], value: v }
  ));
}

/**
 * Write a partial settings patch via `settings/update` when exposed by the host,
 * seamlessly falling back to `settings/mutate` path operations otherwise.
 */
export async function writeSettingsPatch(gateway, ns, patchObj, { expectedRevision, peer } = {}) {
  const cleanPatch = isPlainObject(patchObj) ? patchObj : {};
  if (gateway?.has?.('settings/update')) {
    return gateway.call('settings/update', {
      ns,
      patch: cleanPatch,
      ...(expectedRevision !== undefined ? { expectedRevision } : {}),
    }, { peer });
  }
  if (gateway?.has?.('settings/mutate')) {
    return gateway.call('settings/mutate', {
      ns,
      ops: patchToSettingsOps(cleanPatch),
      ...(expectedRevision !== undefined ? { expectedRevision } : {}),
    }, { peer });
  }
  throw new GbridgeError(501, 'gbridge/endpoint_unsupported', 'host DSH does not expose settings/update or settings/mutate');
}
