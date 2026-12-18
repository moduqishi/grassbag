import { MINIAPP_PROTOCOL_V3, miniAppRoute } from './miniapp-protocol.js';
import { randomUUID } from 'node:crypto';
import { isDeepStrictEqual } from 'node:util';
import { isPlainObject } from './http-util.js';
import { inspectEndpointParamMeta } from './gateway.js';
import { extractFailureInfo } from './normalizer.js';
import { InboxSpliceTracker, extractQueueFromInboxProjection, readLiveAgentInbox } from './inbox-queue.js';
import { ignoreCleanupError, logSuppressed } from './diagnostics.js';

const DEFAULT_REPLAY_CAPACITY = 2000;
const DEFAULT_REPLAY_MAX_BYTES = 4 * 1024 * 1024;
const DEFAULT_DURABLE_REPLAY_MAX_BYTES = 2 * 1024 * 1024;
const DEFAULT_COALESCE_MS = 16;
const DEFAULT_TOOL_OUTPUT_COALESCE_MS = 100;
const MAX_TOOL_OUTPUT_COALESCE_MS = 500;
const DELTA_FLUSH_MAX_BYTES = 512 * 1024;
const HEARTBEAT_MS = 20000;
const MAX_CHANNELS_PER_CLIENT = 64;
const MAX_WS_CLIENTS = 64;
const HELLO_TIMEOUT_MS = 15_000;
const MAX_RESUME_TEXT = 128 * 1024;
const DEFAULT_UPLINK_MAX_ITEMS = 512;
const DEFAULT_UPLINK_MAX_BYTES = 1 * 1024 * 1024;
export const DEFAULT_WS_BACKPRESSURE_SOFT_BYTES = 2 * 1024 * 1024; // 2 MiB
export const DEFAULT_WS_BACKPRESSURE_HARD_BYTES = 8 * 1024 * 1024; // 8 MiB
export const DEFAULT_WS_BACKPRESSURE_UDS_SOFT_BYTES = 16 * 1024 * 1024; // 16 MiB
export const DEFAULT_WS_BACKPRESSURE_UDS_HARD_BYTES = 32 * 1024 * 1024; // 32 MiB
export const DEFAULT_WS_BACKPRESSURE_GRACE_MS = 5_000;
export const DEFAULT_WS_BACKPRESSURE_UDS_GRACE_MS = 8_000;
export const DEFAULT_WS_BACKPRESSURE_STALL_MS = 10_000;
const BACKPRESSURE_NOTICE_COOLDOWN_MS = 1_000;

const BULK_DELTA_TYPES = new Set(['job.output', 'tool.output', 'tool.delta', 'term.data']);
const BULK_CHUNK_TYPES = new Set([
  'tool-output',
  'tool.output',
  'tool_output',
  'tool-output-delta',
  'tool.delta',
  'tool-delta',
  'tool-output-chunks',
]);
const TERMINAL_EVENT_TYPES = new Set([
  'turn.done',
  'turn.completed',
  'turn.cancelled',
  'turn.error',
  'job.done',
  'job.completed',
  'job.error',
  'term.exit',
]);

function isBulkDeltaFrame(frame) {
  if (!frame || typeof frame !== 'object') return false;
  if (BULK_DELTA_TYPES.has(frame.type)) return true;
  if (frame.type === 'turn.delta') {
    const ch = frame.data?.chunk;
    if (ch && typeof ch === 'object') {
      const chType = String(ch.type ?? ch.kind ?? '').toLowerCase();
      if (BULK_CHUNK_TYPES.has(chType)) return true;
    }
  }
  return false;
}

function isTerminalEventType(type) {
  if (typeof type !== 'string' || !type) return false;
  if (TERMINAL_EVENT_TYPES.has(type)) return true;
  return type.endsWith('.stream_end') || type.endsWith('.stream_error') || type.endsWith('.unavailable');
}

function estimateDeltaBytes(data) {
  if (!data || typeof data !== 'object') return 128;
  let n = 128;
  const ch = data.chunk;
  if (typeof ch === 'string') {
    n += Buffer.byteLength(ch, 'utf8');
  } else if (ch && typeof ch === 'object') {
    if (typeof ch.text === 'string') n += Buffer.byteLength(ch.text, 'utf8');
    else if (typeof ch.delta === 'string') n += Buffer.byteLength(ch.delta, 'utf8');
    else if (typeof ch.output === 'string') n += Buffer.byteLength(ch.output, 'utf8');
    else if (typeof ch.argsDelta === 'string') n += Buffer.byteLength(ch.argsDelta, 'utf8');
    else if (typeof ch.arguments === 'string') n += Buffer.byteLength(ch.arguments, 'utf8');
    else if (Array.isArray(ch.texts)) {
      for (const s of ch.texts) if (typeof s === 'string') n += Buffer.byteLength(s, 'utf8');
    } else {
      n += 256;
    }
  } else {
    if (typeof data.delta === 'string') n += Buffer.byteLength(data.delta, 'utf8');
    if (typeof data.output === 'string') n += Buffer.byteLength(data.output, 'utf8');
    if (typeof data.text === 'string') n += Buffer.byteLength(data.text, 'utf8');
  }
  return n;
}

function normalizeTurnEndReasonTag(rawReason, hasFailure = false) {
  if (hasFailure) return 'error';
  let tag = '';
  if (typeof rawReason === 'string') {
    tag = rawReason.trim().toLowerCase();
  } else if (rawReason && typeof rawReason === 'object') {
    tag = String(rawReason.kind ?? rawReason.status ?? rawReason.type ?? rawReason.reason ?? '').trim().toLowerCase();
  }
  if (!tag || tag === 'completed' || tag === 'ok' || tag === 'done' || tag === 'success' || tag === 'end_turn' || tag === 'stop') {
    return 'completed';
  }
  if (tag.includes('emergency')) return 'emergency_stop';
  if (tag.includes('abort') || tag.includes('cancel') || tag === 'stopped' || tag === 'interrupted') {
    return 'stopped';
  }
  if (tag.includes('err') || tag.includes('fail') || tag.includes('timeout')) {
    return 'error';
  }
  return tag;
}

/**
 * Plane A Multiplexed Stream Hub (`/gbridge/v1/stream`):
 * - Global monotonic `seq` + bounded ring buffer for `resumeFromSeq` reconnect replay
 * - Ref-counted upstream DSH streams (`session/follow`, `terminal/follow`, `job/follow`)
 * - Single shared `$events` pump tracking live pending interactions (approvals / questions / cordis)
 * - Per-client 35ms delta coalescing for smooth 120Hz mobile streaming
 */
function estimateUplinkItemBytes(value) {
  if (value == null) return 0;
  if (typeof value === 'string') return Buffer.byteLength(value, 'utf8');
  if (Buffer.isBuffer(value) || value instanceof Uint8Array) return value.byteLength;
  if (typeof value === 'object') {
    if (typeof value.data === 'string') return Buffer.byteLength(value.data, 'utf8') + 64;
    if (Buffer.isBuffer(value.data) || value.data instanceof Uint8Array) return value.data.byteLength + 64;
    try {
      return Buffer.byteLength(JSON.stringify(value), 'utf8');
    } catch {
      return 64;
    }
  }
  return 64;
}

export function createAsyncQueue(
  signal,
  { maxItems = DEFAULT_UPLINK_MAX_ITEMS, maxBytes = DEFAULT_UPLINK_MAX_BYTES } = {},
) {
  const safeMaxItems = Number.isInteger(maxItems) && maxItems > 0 ? maxItems : DEFAULT_UPLINK_MAX_ITEMS;
  const safeMaxBytes = Number.isInteger(maxBytes) && maxBytes > 0 ? maxBytes : DEFAULT_UPLINK_MAX_BYTES;
  const items = [];
  const waiters = [];
  let queuedBytes = 0;
  let closed = false;
  const close = () => {
    if (closed) return;
    closed = true;
    items.length = 0;
    queuedBytes = 0;
    while (waiters.length > 0) waiters.shift()({ value: undefined, done: true });
  };
  signal?.addEventListener?.('abort', close, { once: true });
  return {
    get size() { return items.length; },
    get bytes() { return queuedBytes; },
    get closed() { return closed; },
    push(value) {
      if (closed) return { ok: false, reason: 'closed' };
      const itemBytes = estimateUplinkItemBytes(value);
      if (itemBytes > safeMaxBytes) {
        return { ok: false, reason: 'backpressure' };
      }
      if (waiters.length > 0) {
        waiters.shift()({ value, done: false });
        return { ok: true };
      }
      if (items.length >= safeMaxItems || (queuedBytes + itemBytes) > safeMaxBytes) {
        return { ok: false, reason: 'backpressure' };
      }
      items.push({ value, bytes: itemBytes });
      queuedBytes += itemBytes;
      return { ok: true };
    },
    close,
    [Symbol.asyncIterator]() {
      return {
        next() {
          if (items.length > 0) {
            const slot = items.shift();
            queuedBytes = Math.max(0, queuedBytes - slot.bytes);
            return Promise.resolve({ value: slot.value, done: false });
          }
          if (closed) return Promise.resolve({ value: undefined, done: true });
          return new Promise((resolve) => waiters.push(resolve));
        },
        return() {
          close();
          return Promise.resolve({ value: undefined, done: true });
        },
      };
    },
  };
}

function sessionFollowUsesAddress(gateway) {
  const meta = inspectEndpointParamMeta(gateway, 'session/follow', 0);
  return Boolean(meta?.codecMeta?.fields?.address);
}

// Only these records can occur in the open part of a generation step
// without settling or replacing the assistant attempt.
const OPEN_STEP_RECORD = new Set([
  'system/message', 'user/message', 'request/header', 'request/context', 'session/title',
]);

// Fold only durable boundaries, never prior tool outputs or raw history. A
// later step must follow a matching step/end; the open cut is not limited by
// how many tool records the earlier steps produced.
function advanceResumeScope(scope, ev) {
  if (!Number.isSafeInteger(ev?.seq) || (ev.surfaceOp != null && ev.surfaceOp !== 'append')) return null;
  if (ev.type === 'turn/start') {
    if (!Number.isSafeInteger(ev.data?.turn)) return null;
    return {turn: ev.data.turn, cursor: ev.seq, step: null, open: false, eligible: false};
  }
  if (!scope || ev.seq !== scope.cursor + 1 || ev.type === 'turn/end') return null;
  scope.cursor = ev.seq;
  if (ev.type === 'step/start') {
    const step = ev.data?.step;
    if (scope.open || ev.data?.turn !== scope.turn || !Number.isSafeInteger(step) || step < 0 ||
        (scope.step !== null && step !== scope.step + 1)) return null;
    scope.step = step;
    scope.start = ev.seq;
    scope.open = true;
    scope.eligible = true;
  } else if (ev.type === 'step/end') {
    if (!scope.open || ev.data?.turn !== scope.turn || ev.data?.step !== scope.step) return null;
    scope.open = false;
    scope.eligible = false;
  } else if (!scope.open) {
    if (ev.type !== 'agent/inbox/spliced' && ev.type !== 'session/title') return null;
  } else if (!OPEN_STEP_RECORD.has(ev.type)) {
    // A durable message, attempt or tool result invalidates this prefix,
    // but the next clean step boundary can establish a new one.
    scope.eligible = false;
  }
  return scope;
}

function readOpeningScope(records, cursor) {
  if (!Number.isSafeInteger(cursor) || !Array.isArray(records)) return null;
  const unwrap = record => record?.type === 'event' ? record.event : record;
  const boundary = records.findLastIndex(record => unwrap(record)?.type === 'turn/start');
  if (boundary < 0) return null;
  let scope = null;
  for (let i = boundary; i < records.length; i++) {
    scope = advanceResumeScope(scope, unwrap(records[i]));
    if (!scope) return null;
  }
  return scope?.cursor === cursor ? scope : null;
}

function provesOpenStep(scope, attempt) {
  return Boolean(scope?.eligible && scope.turn === attempt?.turn && scope.step === attempt.step &&
    Number.isSafeInteger(attempt.startedAfterSeq) &&
    scope.start <= attempt.startedAfterSeq && attempt.startedAfterSeq <= scope.cursor);
}

// RC3 packs runs of text, reasoning and tool arguments. Every member
// consumes an index, but only text belongs in the private assistant body.
function readAttemptText(attempt) {
  if (!Array.isArray(attempt.stream) || !Number.isSafeInteger(attempt.nextIndex)) return null;
  let count = 0;
  let text = '';
  for (const record of attempt.stream) {
    if (record?.type === 'chunk') {
      count++;
      if (record.chunk?.type !== 'text-delta') continue;
      if (typeof record.chunk.text !== 'string') return null;
      text += record.chunk.text;
    } else {
      const members = record?.type === 'tool-call-chunks' ? record.args :
        (record?.type === 'text-chunks' || record?.type === 'reasoning-chunks') ? record.texts : null;
      if (!Array.isArray(members) || !members.length) return null;
      count += members.length;
      if (record.type !== 'text-chunks') continue;
      for (const fragment of members) {
        if (typeof fragment !== 'string' || text.length + fragment.length > MAX_RESUME_TEXT) return null;
        text += fragment;
      }
    }
    if (text.length > MAX_RESUME_TEXT) return null;
  }
  return count === attempt.nextIndex ? text : null;
}

export class StreamHub {
  constructor({
    bootId,
    gateway,
    normalizer,
    ephemeralSessions = null,
    logger,
    ctx,
    replayCapacity = DEFAULT_REPLAY_CAPACITY,
    replayMaxBytes = DEFAULT_REPLAY_MAX_BYTES,
    durableReplayMaxBytes = DEFAULT_DURABLE_REPLAY_MAX_BYTES,
    uplinkMaxItems = DEFAULT_UPLINK_MAX_ITEMS,
    uplinkMaxBytes = DEFAULT_UPLINK_MAX_BYTES,
    wsBackpressureSoftBytes = null,
    wsBackpressureHardBytes = null,
    wsBackpressureGraceMs = null,
    wsBackpressureStallMs = null,
  } = {}) {
    this.bootId = bootId || randomUUID();
    this.gateway = gateway;
    this.normalizer = normalizer;
    this.ephemeralSessions = ephemeralSessions ?? null;
    this.logger = logger;
    this.ctx = ctx ?? null;
    this.replayCapacity = replayCapacity;
    this.replayMaxBytes = replayMaxBytes;
    this.durableReplayMaxBytes = durableReplayMaxBytes;
    this.uplinkMaxItems = uplinkMaxItems;
    this.uplinkMaxBytes = uplinkMaxBytes;
    this.wsBackpressureSoftBytes = typeof wsBackpressureSoftBytes === 'number' && wsBackpressureSoftBytes > 0
      ? wsBackpressureSoftBytes
      : null;
    this.wsBackpressureHardBytes = typeof wsBackpressureHardBytes === 'number' && wsBackpressureHardBytes > 0
      ? wsBackpressureHardBytes
      : null;
    this.wsBackpressureGraceMs = typeof wsBackpressureGraceMs === 'number' && wsBackpressureGraceMs > 0
      ? wsBackpressureGraceMs
      : null;
    this.wsBackpressureStallMs = typeof wsBackpressureStallMs === 'number' && wsBackpressureStallMs > 0
      ? wsBackpressureStallMs
      : null;

    this.seq = 0;
    this.ring = []; // { seq, bytes, frame }
    this.ringHead = 0;
    this.ringEvictedSeq = 0;
    this.evictedSeqByChannel = new Map(); // channel -> max evicted seq from `this.ring`
    this.durableRing = []; // { seq, bytes, frame } (bounded non-delta events protected from high-rate delta eviction)
    this.durableRingHead = 0;
    this.durableEvictedSeqByChannel = new Map(); // channel -> max evicted seq from `this.durableRing`
    this.latestSnapshots = new Map(); // channel -> latest snapshot frame for late-joining subscribers
    this.ringBytes = 0;
    this.durableRingBytes = 0;

    this.clients = new Map(); // clientId -> ClientState
    this.upstreamStreams = new Map(); // channel -> { subscribers: Set<clientId>, abort: AbortController }
    this.activeTurns = new Map(); // sessionId -> active server turnId (e.g. 'turn-1' or 'steer-<msgId>')
    this.activeUserIds = new Map(); // at most 64 confirmed IDs per active turn; no message bodies
    this.activeTurnHasInput = new Set(); // sessionId whose active turn already has a prompt/steps/text
    this.sessionInboxTrackers = new Map(); // sessionId -> InboxSpliceTracker
    this.pendingTurnEndTimers = new Map(); // sessionId -> fallback timer handle
    this.tornDownChannels = new Set(); // channels whose upstream closed after idle grace (must force client resync)
    this.channelGapSeq = new Map(); // channel -> seq watermark when upstream closed/dropped
    this.channelGapSeqFloor = 0;
    this.evictedSeqFloor = 0;
    this.durableEvictedSeqFloor = 0;
    this.pendingInteractions = new Map(); // interactionId -> { id, kind, event, eventId, gatewayClientId, sessionId, payload, createdAt }
    this.sessionAlwaysAllowed = new Map(); // sessionId -> Set<toolKey> (honors 'always' approval within the session)

    this._eventsAbort = null;
    this._eventsClientId = null;
    this._eventsPeer = null;
    this._eventsReconnectTimer = null;
    this._onTurnStarted = null;
    this._onTurnCompleted = null;
    this._onJobStateChanged = null;
    this._clientDetachedListeners = new Set();
    this._disposed = false;
    this._heartbeatTimer = setInterval(() => this._sendHeartbeats(), HEARTBEAT_MS);
    this._heartbeatTimer.unref?.();
  }

  /** Register an observer invoked whenever a WebSocket client detaches/disconnects. */
  onClientDetached(fn) {
    if (typeof fn !== 'function') return () => {};
    this._clientDetachedListeners.add(fn);
    return () => {
      this._clientDetachedListeners.delete(fn);
    };
  }

  /** Register an internal observer notified whenever a session begins a turn/run. */
  setOnTurnStarted(fn) {
    this._onTurnStarted = typeof fn === 'function' ? fn : null;
  }

  /** Register an internal observer notified whenever a session finishes a turn/run. */
  setOnTurnCompleted(fn) {
    this._onTurnCompleted = typeof fn === 'function' ? fn : null;
  }

  /** Register an internal observer notified whenever a background job reports running/terminal state. */
  setOnJobStateChanged(fn) {
    this._onJobStateChanged = typeof fn === 'function' ? fn : null;
  }

  _scheduleHostEventReconnect(delayMs) {
    if (this._disposed) return;
    if (this._eventsReconnectTimer) {
      clearTimeout(this._eventsReconnectTimer);
      this._eventsReconnectTimer = null;
    }
    this._eventsReconnectTimer = setTimeout(() => {
      this._eventsReconnectTimer = null;
      this.startHostEventPump();
    }, delayMs);
    this._eventsReconnectTimer.unref?.();
  }

  /** Force-restart the `$events` pump when `typertGateway` or `connection` reloads in Cordis. */
  restartHostEventPump() {
    if (this._disposed) return;
    if (this._eventsReconnectTimer) {
      clearTimeout(this._eventsReconnectTimer);
      this._eventsReconnectTimer = null;
    }
    if (this._eventsHealthyTimer) {
      clearTimeout(this._eventsHealthyTimer);
      this._eventsHealthyTimer = null;
    }
    if (this._eventsAbort) {
      try { this._eventsAbort.abort(); } catch (err) { ignoreCleanupError(err); }
      this._eventsAbort = null;
      this._eventsPeer = null;
      this._eventsClientId = null;
    }
    this._eventsRetryAttempt = 0;
    this.startHostEventPump();
  }

  /** Start background pump consuming DSH's official `$events` stream. */
  startHostEventPump() {
    if (this._disposed || this._eventsAbort) return;
    const nextHostEventRetryDelay = () => {
      const steps = [80, 200, 500, 1500, 4000, 10000];
      const idx = Math.min(this._eventsRetryAttempt || 0, steps.length - 1);
      this._eventsRetryAttempt = (this._eventsRetryAttempt || 0) + 1;
      const base = steps[idx];
      const jitter = Math.round(base * (Math.random() * 0.25 - 0.1));
      return Math.max(50, base + jitter);
    };
    if (!this.gateway?.ready) {
      this._scheduleHostEventReconnect(nextHostEventRetryDelay());
      return;
    }
    const peer = this.gateway.resolvePeer();
    if (!peer) {
      this._scheduleHostEventReconnect(nextHostEventRetryDelay());
      return;
    }
    this._eventsPeer = peer;
    const abort = new AbortController();
    this._eventsAbort = abort;
    let stream = null;
    try {
      stream = this.gateway.openRemoteEvents(abort.signal, peer);
    } catch (err) {
      this.logger?.warn?.('[gbridge] openRemoteEvents failed:', err?.message || err);
      this._eventsAbort = null;
      this._eventsPeer = null;
      this._scheduleHostEventReconnect(nextHostEventRetryDelay());
      return;
    }
    if (!stream) {
      this._eventsAbort = null;
      this._eventsPeer = null;
      this._scheduleHostEventReconnect(nextHostEventRetryDelay());
      return;
    }
    const signal = abort.signal;
    (async () => {
      try {
        for await (const frame of stream) {
          if (signal.aborted || this._disposed) break;
          this._handleHostEventFrame(frame);
        }
      } catch (err) {
        if (!signal.aborted && !this._disposed) {
          this.logger?.warn?.('[gbridge] host $events pump ended:', err?.message || err);
        }
      } finally {
        // A retired iterator can finish after its replacement is already live.
        // Only the current pump owns the shared peer, health timer and retry.
        const wasCurrent = this._eventsAbort === abort;
        if (wasCurrent) {
          if (this._eventsHealthyTimer) {
            clearTimeout(this._eventsHealthyTimer);
            this._eventsHealthyTimer = null;
          }
          this._eventsClientId = null;
          this._eventsAbort = null;
          this._eventsPeer = null;
        }
        for (const [id, item] of [...this.pendingInteractions.entries()]) {
          // Client IDs can change or be reused; the request belongs to the
          // exact pump that delivered it, even if that pump is now retired.
          if (item._pumpAbort === abort) {
            this.pendingInteractions.delete(id);
            this.publish('host', 'interaction.resolved', { id, kind: item.kind, reason: 'host_disconnected' });
          }
        }
        if (wasCurrent && !signal.aborted && !this._disposed) {
          this._scheduleHostEventReconnect(nextHostEventRetryDelay());
        }
      }
    })();
  }

  _handleHostEventFrame(frame) {
    if (!frame || typeof frame !== 'object') return;
    if (frame.type === 'ready') {
      if (this._eventsHealthyTimer) clearTimeout(this._eventsHealthyTimer);
      // Only reset retry backoff after `$events` stays connected for >= 5s (prevents 80ms spin-loops).
      this._eventsHealthyTimer = setTimeout(() => {
        this._eventsHealthyTimer = null;
        this._eventsRetryAttempt = 0;
      }, 5000);
      this._eventsHealthyTimer.unref?.();
      this._eventsClientId = frame.clientId || null;
      this.publish('host', 'host.ready', { home: frame.host?.home ?? null });
      return;
    }
    if (frame.type === 'emit') {
      const ev = String(frame.event || '');
      const args = Array.isArray(frame.args) ? frame.args : [];
      if (ev === 'cordis/request-run') {
        const req = args[0] ?? {};
        const id = String(req.id || req.requestId || randomUUID());
        const item = {
          id,
          kind: 'cordis_run',
          event: ev,
          sessionId: req.agentId ?? req.sessionId ?? null,
          gatewayClientId: this._eventsClientId,
          gatewayPeer: this._eventsPeer,
          _pumpAbort: this._eventsAbort,
          payload: req,
          createdAt: Date.now(),
        };
        this.pendingInteractions.set(id, item);
        this.publish('host', 'interaction.requested', sanitizeInteraction(item));
        return;
      }
      if (ev === 'cordis/request-run-resolved') {
        const req = args[0] ?? {};
        const id = String(req.id || req.requestId || '');
        if (id && this.pendingInteractions.delete(id)) {
          this.publish('host', 'interaction.resolved', { id, kind: 'cordis_run', resolution: req });
        }
        return;
      }
      if (ev === 'api-session/removed' || ev === 'api-session/archived') {
        const sid = args[0]?.sessionId ?? args[0]?.id ?? (typeof args[0] === 'string' ? args[0] : null);
        if (sid) {
          if (ev === 'api-session/removed') {
            this.purgeSession(String(sid));
          } else {
            this.sessionAlwaysAllowed.delete(String(sid));
          }
        }
      }
      const mapped = mapHostEmitEvent(ev, args);
      if (typeof this.gateway?.invalidateCache === 'function') {
        if (mapped.type === 'settings.updated' || mapped.type === 'models.updated' || mapped.type === 'credentials.updated') {
          this.gateway.invalidateCache('settings/describe', 'session/modelCatalog', 'agentPresets/list', 'permissionPresets/catalog');
        } else if (mapped.type.startsWith('plugins.')) {
          this.gateway.invalidateCache('pluginManager/listBundles', 'agentPresets/list', 'settings/describe', 'session/modelCatalog');
        } else if (mapped.type === 'presets.changed') {
          this.gateway.invalidateCache('agentPresets/list', 'permissionPresets/catalog');
        }
      }
      if (mapped.type === 'session.status' && Array.isArray(args) && args.length >= 2) {
        const statusSid = args[0] != null ? String(args[0]) : null;
        if (statusSid && args[1] === true) {
          this._clearPendingTurnEndTimer(statusSid);
          this.ephemeralSessions?.ensureWorkDir?.(statusSid);
          this.ephemeralSessions?.noteSubscriberChange?.(statusSid, { isTurnActive: true });
          try {
            this._onTurnStarted?.({ sessionId: statusSid, turnId: this.activeTurns.get(statusSid) ?? null });
          } catch (err) {
            logSuppressed(this.logger, 'stream-hub', err, { detail: `onTurnStarted failed for ${statusSid}` });
          }
        } else if (statusSid && args[1] === false) {
          this._clearPendingTurnEndTimer(statusSid);
          this.ephemeralSessions?.noteSubscriberChange?.(statusSid, { isTurnActive: false });
          // Defer fallback turn-end notification briefly so the authoritative `turn/end` event
          // (carrying error/abort/completed reason) wins first and is never overwritten as 'completed'.
          const fallbackTimer = setTimeout(() => {
            this.pendingTurnEndTimers.delete(statusSid);
            if (this._disposed) return;
            try {
              this._onTurnCompleted?.({ sessionId: statusSid, reason: 'completed' });
            } catch (err) {
              logSuppressed(this.logger, 'stream-hub', err, { detail: `fallback onTurnCompleted failed for ${statusSid}` });
            }
          }, 250);
          fallbackTimer.unref?.();
          this.pendingTurnEndTimers.set(statusSid, fallbackTimer);
        }
      }
      if (ev === 'api-session/error' && Array.isArray(args) && args.length >= 1) {
        const errSid = args[0] != null ? String(args[0]) : null;
        const errMsg = args[1] != null ? String(args[1]) : 'DSH 会话运行出错';
        if (errSid) {
          this._clearPendingTurnEndTimer(errSid);
          this.ephemeralSessions?.noteSubscriberChange?.(errSid, { isTurnActive: false });
          this.publish(`session:${errSid}`, 'turn.error', {
            sessionId: errSid,
            message: errMsg,
            error: errMsg,
          });
        }
      }
      if (ev.startsWith('api-session/') && this.ephemeralSessions) {
        const firstArg = args[0];
        const eventSid = firstArg?.sessionId ?? firstArg?.id ?? (typeof firstArg === 'string' ? firstArg : null);
        const eventCwd = firstArg?.cwd ?? firstArg?.projections?.values?.workingDirectory ?? '';
        if (eventSid && this.ephemeralSessions.isDeletedSession(String(eventSid))) {
          return;
        }
        if (eventSid && this.ephemeralSessions.isEphemeralSession(String(eventSid), eventCwd)) {
          // Never broadcast ephemeral session IDs on the shared `host` list channel,
          // but DO deliver `session.status` to the active ephemeral `session:<id>` channel!
          if (ev === 'api-session/status' && args.length >= 2) {
            this.publish(`session:${String(eventSid)}`, 'session.status', {
              sessionId: String(eventSid),
              running: Boolean(args[1]),
            });
          }
          return;
        }
      }
      this.publish(mapped.channel, mapped.type, mapped.data);
      return;
    }
    if (frame.type === 'waterfall' || frame.type === 'request') {
      const ev = String(frame.event || '');
      const eventId = String(frame.eventId || randomUUID());
      const kind = ev === 'approval/request'
        ? 'approval'
        : (ev === 'user-questions/request' || ev === 'ui/ask-user-questions')
          ? 'user_questions'
          : 'request';
      if (kind === 'request' && frame.type === 'waterfall' && this._eventsClientId && frame.eventId) {
        // Pass unrecognized third-party DSH waterfall hooks cleanly along the chain instead of
        // misrendering them as tool approvals or answering with invalid `'allowed-once'` strings!
        this.gateway.respondRemoteEvent(
          this._eventsClientId,
          String(frame.eventId),
          { kind: 'next' },
          undefined,
          this._eventsPeer,
        ).catch(() => {});
        return;
      }
      const item = {
        id: eventId,
        kind,
        event: ev,
        eventId,
        gatewayClientId: this._eventsClientId,
        gatewayPeer: this._eventsPeer,
        _pumpAbort: this._eventsAbort,
        sessionId: frame.agentId ?? frame.request?.sessionId ?? null,
        payload: frame.request ?? frame.payload ?? frame,
        createdAt: Date.now(),
      };
      if (typeof frame.eventId === 'string' && frame.eventId.trim() &&
          isRepeatedPhoneApproval(this.pendingInteractions.get(eventId), item)) {
        // Reuse the pending card, its timestamp and any explicit decision in
        // progress. This is presentation dedup, not an approval or a response.
        return;
      }
      // Honor prior session-wide "本次均允许" (`always`) for the exact same session & concrete tool!
      // NEVER record/match wildcard '*' or auto-approve `phone_*` tools across turns.
      if (kind === 'approval' && item.sessionId && item.gatewayClientId) {
        const sidKey = String(item.sessionId);
        const toolKey = String(
          item.payload?.toolName ?? item.payload?.tool ?? item.payload?.name ?? item.payload?.kind ?? '',
        ).trim().toLowerCase();
        const allowedTools = this.sessionAlwaysAllowed.get(sidKey);
        if (toolKey && toolKey !== '*' && !toolKey.startsWith('phone_') && allowedTools && allowedTools.has(toolKey)) {
          this.gateway.respondRemoteEvent(
            item.gatewayClientId,
            item.eventId,
            { kind: 'result', value: 'allowed-once' },
            undefined,
            item.gatewayPeer,
          ).catch(() => {
            if (!this._disposed && this._eventsClientId === item.gatewayClientId && !this.pendingInteractions.has(eventId)) {
              this.pendingInteractions.set(eventId, item);
              this.publish('host', 'interaction.requested', sanitizeInteraction(item));
            }
          });
          return;
        }
      }
      // Relay the typed question, but leave the deadline with DSH. attachWait
      // suspends its timer; neither the hub nor a v1 subscription is a foreground
      // UI that can honor remainingMs. DSH cancels the waterfall on timeout.
      this.pendingInteractions.set(eventId, item);
      this.publish('host', 'interaction.requested', sanitizeInteraction(item));
      return;
    }
    if (frame.type === 'cancel' || frame.type === 'resolved') {
      const eventId = String(frame.eventId || '');
      const removed = eventId ? this.pendingInteractions.get(eventId) : null;
      if (removed) {
        this.pendingInteractions.delete(eventId);
        this.publish('host', 'interaction.resolved', { id: eventId, reason: frame.reason || 'settled_elsewhere' });
      }
    }
  }

  listPendingInteractions() {
    return [...this.pendingInteractions.values()].map(sanitizeInteraction);
  }

  async respondInteraction(id, { decision, answers, outcome } = {}, signal) {
    const item = this.pendingInteractions.get(id);
    if (!item || item._settling) return null;
    item._settling = true;
    try {
      if (item.kind === 'cordis_run') {
        const isAllow = decision === 'allow' || decision === 'approve' || decision === 'allowed-once' || decision === 'always';
        if (this.gateway?.has('dynamicCordisRunner/resolveRequestRun')) {
          let resolution;
          if (isAllow) {
            let pluginRunId = null;
            let hostHalfErrMsg = null;
            if (this.gateway?.has('dynamicCordisRunner/runHostHalf') && item.payload?.pluginId && item.payload?.packageId) {
              const rawMode = item.payload.mode;
              const safeMode = rawMode === 'update' ? 'update' : 'run';
              const isEphemSession = Boolean(
                item.sessionId && this.ephemeralSessions?.isEphemeralSession?.(String(item.sessionId)),
              );
              const runRes = await this.gateway.call('dynamicCordisRunner/runHostHalf', {
                agentId: String(item.sessionId ?? item.payload.agentId ?? ''),
                pluginId: String(item.payload.pluginId),
                packageId: String(item.payload.packageId),
                mode: safeMode,
                requestId: id,
                approveFutureVersions: decision === 'always' && !isEphemSession,
              }, { signal, peer: item.gatewayPeer });
              pluginRunId = runRes?.pluginRunId ?? runRes?.id ?? null;
              if (!pluginRunId && runRes?.message) {
                hostHalfErrMsg = String(runRes.message);
              }
            }
            resolution = pluginRunId
              ? { ok: true, pluginRunId: String(pluginRunId) }
              : {
                  ok: false,
                  reason: 'host-half-failed',
                  ...(hostHalfErrMsg ? { message: hostHalfErrMsg } : {}),
                };
          } else {
            resolution = { ok: false, reason: 'rejected' };
          }
          await this.gateway.call('dynamicCordisRunner/resolveRequestRun', {
            requestId: id,
            resolution,
          }, { signal, peer: item.gatewayPeer });
        } else if (isAllow) {
          throw new Error('host DSH does not expose dynamicCordisRunner/resolveRequestRun');
        }
      } else if (item.gatewayClientId && item.eventId) {
        let wireOutcome = outcome;
        let pendingAlwaysAllow = null;
        if (!wireOutcome) {
          if (decision === 'pass') {
            wireOutcome = { kind: 'next' };
          } else if (item.kind === 'approval') {
            const d = String(decision || '').toLowerCase();
            if (d === 'always' && item.sessionId) {
              const sidKey = String(item.sessionId);
              const toolKey = String(
                item.payload?.toolName ?? item.payload?.tool ?? item.payload?.name ?? item.payload?.kind ?? '',
              ).trim().toLowerCase();
              if (toolKey && toolKey !== '*' && !toolKey.startsWith('phone_')) {
                pendingAlwaysAllow = { sidKey, toolKey };
              }
            }
            const normalized = (d === 'allow' || d === 'approve' || d === 'allowed-once' || d === 'always')
              ? 'allowed-once'
              : (d === 'cancel' || d === 'cancelled')
                ? 'cancelled'
                : 'rejected';
            wireOutcome = { kind: 'result', value: normalized };
          } else if (item.kind === 'user_questions') {
            const qs = Array.isArray(item.payload?.questions) ? item.payload.questions : [];
            const resolveQId = (q, idx) => String(q?.id ?? q?.questionId ?? `q-${idx}`);
            const dLow = typeof decision === 'string' ? decision.trim().toLowerCase() : '';
            if (answers === undefined && (dLow === 'cancel' || dLow === 'cancelled' || dLow === 'dismiss')) {
              wireOutcome = { kind: 'next' };
            } else if (answers === undefined && dLow === 'skip') {
              // Settle explicit user "Skip" across all connected DSH peers (e.g. `dsh tui` / `dsh web`)
              // instead of handing off `{ kind: 'next' }` and leaving the turn hung!
              wireOutcome = {
                kind: 'result',
                value: {
                  answers: qs.length > 0
                    ? qs.map((q, idx) => ({ id: resolveQId(q, idx), selected: [] }))
                    : [],
                },
              };
            } else {
              const rawAns = answers !== undefined ? answers : decision;
              let answerList = [];
              if (Array.isArray(rawAns)) {
                const alreadyStructured = rawAns.every((a) => a && typeof a === 'object' && typeof a.id === 'string');
                answerList = alreadyStructured
                  ? rawAns
                  : [{ id: resolveQId(qs[0], 0), selected: rawAns.map(String) }];
              } else if (typeof rawAns === 'string') {
                const firstQ = qs[0];
                const rawOpts = Array.isArray(firstQ?.options)
                  ? firstQ.options
                  : (Array.isArray(firstQ?.choices) ? firstQ.choices : []);
                const optLabels = new Set(
                  rawOpts.map((o) => (typeof o === 'string' ? o : String(o?.label ?? o?.value ?? o?.title ?? ''))).filter(Boolean),
                );
                const isKnownOpt = optLabels.has(rawAns);
                answerList = [
                  {
                    id: resolveQId(firstQ, 0),
                    selected: isKnownOpt ? [rawAns] : [],
                    ...(isKnownOpt ? {} : { custom: rawAns }),
                  },
                ];
              } else if (rawAns && typeof rawAns === 'object' && Array.isArray(rawAns.answers)) {
                answerList = rawAns.answers;
              } else if (rawAns && typeof rawAns === 'object') {
                answerList = Object.entries(rawAns).map(([qid, val]) => ({
                  id: qid,
                  selected: Array.isArray(val) ? val.map(String) : [String(val)],
                }));
              }
              if (qs.length > 1) {
                const byId = new Map(answerList.map((a) => [String(a.id), a]));
                for (let idx = 0; idx < qs.length; idx++) {
                  const qid = resolveQId(qs[idx], idx);
                  if (!byId.has(qid)) {
                    answerList.push({ id: qid, selected: [] });
                  }
                }
              }
              wireOutcome = { kind: 'result', value: { answers: answerList } };
            }
          } else {
            wireOutcome = { kind: 'result', value: answers !== undefined ? answers : decision };
          }
        }
        await this.gateway.respondRemoteEvent(
          item.gatewayClientId,
          item.eventId,
          wireOutcome,
          signal,
          item.gatewayPeer,
        );
        // Commit session-scoped persistent allow rule ONLY AFTER upstream DSH confirms the approval!
        if (pendingAlwaysAllow) {
          const { sidKey, toolKey } = pendingAlwaysAllow;
          let set = this.sessionAlwaysAllowed.get(sidKey);
          if (!set) {
            if (this.sessionAlwaysAllowed.size >= 256) {
              const oldestKey = this.sessionAlwaysAllowed.keys().next().value;
              if (oldestKey !== undefined) this.sessionAlwaysAllowed.delete(oldestKey);
            }
            set = new Set();
            this.sessionAlwaysAllowed.set(sidKey, set);
          }
          set.add(toolKey);
        }
      }
      this.pendingInteractions.delete(id);
      this.publish('host', 'interaction.resolved', { id, kind: item.kind, settledBy: 'gbridge' });
      return { id, settled: true };
    } catch (err) {
      item._settling = false;
      throw err;
    }
  }

  _clearPendingTurnEndTimer(sessionId) {
    if (!sessionId) return;
    const t = this.pendingTurnEndTimers.get(sessionId);
    if (t) {
      clearTimeout(t);
      this.pendingTurnEndTimers.delete(sessionId);
    }
  }

  /** Publish a durable event into the ring buffer and deliver to subscribed clients. */
  publish(channel, type, data, { isDelta = false } = {}) {
    const seq = ++this.seq;
    const frame = {
      op: isDelta ? 'delta' : 'event',
      seq,
      channel,
      type,
      ts: Date.now(),
      data,
    };
    // A Mini-App request can change device state. It is a one-shot command,
    // never a broadcast, replayable event, or durable snapshot.
    if (channel === 'host' && type === 'miniapp.rpc') {
      const requiredProtocol = data?.requiredProtocol ?? (data?.op === 'preview_push' ? MINIAPP_PROTOCOL_V3 : null);
      const { client, error } = miniAppRoute(this, { requiredProtocol });
      if (!client || this._disposed) throw new Error(error ?? 'Stream closed');
      this._flushClientDeltas(client);
      client.ws.sendText(JSON.stringify(frame));
      return frame;
    }
    // Avoid wasted JSON.stringify on coalesced high-rate deltas; serialize lazily only when sent directly.
    let serialized = null;
    const getSerialized = () => {
      if (serialized === null) {
        try {
          serialized = JSON.stringify(frame);
        } catch (err) {
          logSuppressed(this.logger, 'stream-hub', err, { detail: `dropped non-serializable frame ${channel}/${type}` });
          serialized = JSON.stringify({
            op: frame.op,
            seq: frame.seq,
            channel: frame.channel,
            type: frame.type,
            ts: frame.ts,
            data: { serializationError: true },
          });
        }
      }
      return serialized;
    };
    const bytes = isDelta ? estimateDeltaBytes(data) : Buffer.byteLength(getSerialized());
    this.ring.push({ seq, bytes, frame, serialized: isDelta ? null : serialized });
    this.ringBytes += bytes;
    while (
      (this.ring.length - this.ringHead) > this.replayCapacity ||
      (this.ringBytes > this.replayMaxBytes && (this.ring.length - this.ringHead) > 1)
    ) {
      const dropped = this.ring[this.ringHead];
      this.ring[this.ringHead] = undefined;
      this.ringHead += 1;
      if (!dropped) continue;
      this.ringBytes = Math.max(0, this.ringBytes - (dropped.bytes || 0));
      if (typeof dropped.seq === 'number') {
        if (dropped.seq > this.ringEvictedSeq) {
          this.ringEvictedSeq = dropped.seq;
        }
        const droppedCh = dropped.frame?.channel;
        if (typeof droppedCh === 'string' && droppedCh) {
          const prevChSeq = this.evictedSeqByChannel.get(droppedCh) ?? 0;
          if (dropped.seq > prevChSeq) {
            this.evictedSeqByChannel.delete(droppedCh);
            this.evictedSeqByChannel.set(droppedCh, dropped.seq);
            if (this.evictedSeqByChannel.size > 512) {
              const oldestKey = this.evictedSeqByChannel.keys().next().value;
              if (oldestKey !== undefined) {
                const evictedVal = this.evictedSeqByChannel.get(oldestKey) ?? 0;
                if (evictedVal > this.evictedSeqFloor) this.evictedSeqFloor = evictedVal;
                this.evictedSeqByChannel.delete(oldestKey);
              }
            }
          }
        }
      }
    }
    while (this.ringHead < this.ring.length && !this.ring[this.ringHead]) {
      this.ringHead += 1;
    }
    if (this.ringHead >= 256 && this.ringHead * 2 >= this.ring.length) {
      this.ring = this.ring.slice(this.ringHead);
      this.ringHead = 0;
    }
    if (!isDelta) {
      if (type === 'turn.snapshot' || type === 'term.snapshot') {
        this.latestSnapshots.set(channel, frame);
        if (this.latestSnapshots.size > 64) {
          const oldestCh = this.latestSnapshots.keys().next().value;
          if (oldestCh !== undefined) this.latestSnapshots.delete(oldestCh);
        }
      } else {
        this.durableRing.push({ seq, bytes, frame, serialized });
        this.durableRingBytes += bytes;
        while (
          (this.durableRing.length - this.durableRingHead) > 250 ||
          (this.durableRingBytes > this.durableReplayMaxBytes &&
            (this.durableRing.length - this.durableRingHead) > 1)
        ) {
          const dropped = this.durableRing[this.durableRingHead];
          this.durableRing[this.durableRingHead] = undefined;
          this.durableRingHead += 1;
          if (!dropped) continue;
          this.durableRingBytes = Math.max(0, this.durableRingBytes - (dropped.bytes || 0));
          const droppedCh = dropped.frame?.channel;
          if (typeof droppedCh === 'string' && droppedCh && typeof dropped.seq === 'number') {
            const prevChSeq = this.durableEvictedSeqByChannel.get(droppedCh) ?? 0;
            if (dropped.seq > prevChSeq) {
              this.durableEvictedSeqByChannel.delete(droppedCh);
              this.durableEvictedSeqByChannel.set(droppedCh, dropped.seq);
              if (this.durableEvictedSeqByChannel.size > 512) {
                const oldestKey = this.durableEvictedSeqByChannel.keys().next().value;
                if (oldestKey !== undefined) {
                  const evictedVal = this.durableEvictedSeqByChannel.get(oldestKey) ?? 0;
                  if (evictedVal > this.durableEvictedSeqFloor) this.durableEvictedSeqFloor = evictedVal;
                  this.durableEvictedSeqByChannel.delete(oldestKey);
                }
              }
            }
          }
        }
        while (this.durableRingHead < this.durableRing.length && !this.durableRing[this.durableRingHead]) {
          this.durableRingHead += 1;
        }
        if (this.durableRingHead >= 64 && this.durableRingHead * 2 >= this.durableRing.length) {
          this.durableRing = this.durableRing.slice(this.durableRingHead);
          this.durableRingHead = 0;
        }
        if (
          channel.startsWith('session:') &&
          (type === 'turn.start' ||
            type === 'turn.completed' ||
            type === 'turn.cancelled' ||
            type === 'turn.error' ||
            type === 'session.event' ||
            type === 'queue.updated' ||
            type === 'projection.updated')
        ) {
          this.latestSnapshots.delete(channel);
        }
      }
    }

    const nowMs = frame.ts;
    const isBulk = isBulkDeltaFrame(frame);
    const isTerminal = isTerminalEventType(type);
    for (const client of [...this.clients.values()]) {
      if (!client.welcomed || !client.channels.has(channel)) continue;
      const bp = this._evaluateClientBackpressure(client, nowMs);
      if (bp.state === 'closed') {
        continue;
      }
      if (bp.state === 'soft' && isDelta && isBulk && !isTerminal) {
        this._shedClientBulkDelta(client, frame, bp, nowMs);
        continue;
      }
      const effectiveDelayMs = isBulk
        ? (typeof client.toolOutputCoalesceMs === 'number' ? client.toolOutputCoalesceMs : client.coalesceMs)
        : client.coalesceMs;
      if (isDelta && !isTerminal && effectiveDelayMs > 0) {
        this._enqueueDelta(client, frame, bytes, { isBulk, delayMs: effectiveDelayMs });
      } else {
        this._flushClientDeltas(client, { dropBulk: bp.state === 'soft', nowMs });
        if (!this.clients.has(client.id) || client.ws.closed) continue;
        client.ws.sendText(getSerialized());
        if (seq > client.lastDeliveredSeq) client.lastDeliveredSeq = seq;
      }
    }
    return frame;
  }

  _getClientBufferedAmount(client) {
    const ws = client?.ws;
    if (!ws) return 0;
    if (typeof ws.bufferedAmount === 'number' && Number.isFinite(ws.bufferedAmount)) {
      return Math.max(0, ws.bufferedAmount);
    }
    const len = ws.socket?.writableLength;
    return typeof len === 'number' && Number.isFinite(len) && len > 0 ? len : 0;
  }

  _getClientBackpressureLimits(client) {
    const isUds = client?.mode === 'uds';
    const softLimit = this.wsBackpressureSoftBytes ?? (
      isUds ? DEFAULT_WS_BACKPRESSURE_UDS_SOFT_BYTES : DEFAULT_WS_BACKPRESSURE_SOFT_BYTES
    );
    const hardLimit = this.wsBackpressureHardBytes ?? (
      isUds ? DEFAULT_WS_BACKPRESSURE_UDS_HARD_BYTES : DEFAULT_WS_BACKPRESSURE_HARD_BYTES
    );
    const graceMs = this.wsBackpressureGraceMs ?? (
      isUds ? DEFAULT_WS_BACKPRESSURE_UDS_GRACE_MS : DEFAULT_WS_BACKPRESSURE_GRACE_MS
    );
    const stallMs = this.wsBackpressureStallMs ?? (
      isUds ? DEFAULT_WS_BACKPRESSURE_STALL_MS * 2 : DEFAULT_WS_BACKPRESSURE_STALL_MS
    );
    return { softLimit, hardLimit: Math.max(softLimit, hardLimit), graceMs, stallMs };
  }

  _closeSlowConsumer(client, reason = 'slow consumer backpressure') {
    if (!client) return;
    try { client.ws.close(1013, reason); } catch (err) { ignoreCleanupError(err); }
    this._detachClient(client);
  }

  _evaluateClientBackpressure(client, nowMs = Date.now()) {
    const buffered = this._getClientBufferedAmount(client);
    const { softLimit, hardLimit, graceMs, stallMs } = this._getClientBackpressureLimits(client);
    const stallDurationMs = typeof client.ws?.backpressureDurationMs === 'number' &&
      Number.isFinite(client.ws.backpressureDurationMs)
      ? client.ws.backpressureDurationMs
      : 0;
    if (buffered >= hardLimit) {
      this._closeSlowConsumer(client, 'slow consumer backpressure');
      return { state: 'closed', buffered, softLimit, hardLimit };
    }
    if (buffered > 0 && stallDurationMs >= stallMs) {
      this._closeSlowConsumer(client, 'slow consumer send stalled');
      return { state: 'closed', buffered, softLimit, hardLimit };
    }
    if (buffered >= softLimit) {
      if (!client.congestedSince) {
        client.congestedSince = nowMs;
      } else if (nowMs - client.congestedSince >= graceMs) {
        this._closeSlowConsumer(client, 'slow consumer backpressure');
        return { state: 'closed', buffered, softLimit, hardLimit };
      }
      return { state: 'soft', buffered, softLimit, hardLimit };
    }
    if (client.congestedSince) {
      client.congestedSince = 0;
    }
    if (client.backpressureNeedsResync) {
      client.backpressureNeedsResync = false;
    }
    return { state: 'ok', buffered, softLimit, hardLimit };
  }

  _dropPendingBulkDeltas(client) {
    let droppedCount = 0;
    if (client.bulkCoalesceTimer) {
      clearTimeout(client.bulkCoalesceTimer);
      client.bulkCoalesceTimer = null;
    }
    if (client.pendingBulkDeltas && client.pendingBulkDeltas.size > 0) {
      for (const item of client.pendingBulkDeltas.values()) {
        droppedCount += Array.isArray(item?.batch) ? item.batch.length : 1;
        if (typeof item?.seq === 'number' && item.seq > client.backpressureLastDroppedSeq) {
          client.backpressureLastDroppedSeq = item.seq;
        }
      }
      client.pendingBulkDeltas.clear();
    }
    client.pendingBulkDeltaBytes = 0;
    return droppedCount;
  }

  _shedClientBulkDelta(client, frame, bp, nowMs = Date.now()) {
    const droppedQueued = this._dropPendingBulkDeltas(client);
    client.backpressureDroppedBulkCount += 1 + droppedQueued;
    client.backpressureNeedsResync = true;
    if (typeof frame?.seq === 'number' && frame.seq > client.backpressureLastDroppedSeq) {
      client.backpressureLastDroppedSeq = frame.seq;
    }
    if (!client.backpressureNoticeSentAt || nowMs - client.backpressureNoticeSentAt >= BACKPRESSURE_NOTICE_COOLDOWN_MS) {
      client.backpressureNoticeSentAt = nowMs;
      client.ws.sendJson({
        op: 'event',
        seq: frame.seq,
        channel: frame.channel,
        type: 'stream.backpressure',
        ts: nowMs,
        data: {
          level: 'soft',
          action: 'bulk_shed',
          resyncRequired: true,
          bufferedBytes: bp.buffered,
          softLimitBytes: bp.softLimit,
          hardLimitBytes: bp.hardLimit,
          droppedBulkCount: client.backpressureDroppedBulkCount,
          resumeFromSeq: client.lastDeliveredSeq || 0,
          droppedThroughSeq: client.backpressureLastDroppedSeq || frame.seq,
        },
      });
    }
  }

  /** Attach an upgraded WebSocket connection to the hub. */
  attachClient(ws, { peer, mode = 'webServer' } = {}) {
    if (this._disposed) {
      try { ws.close(1001, 'gbridge reloading'); } catch (err) { ignoreCleanupError(err); }
      return null;
    }
    if (this.clients.size >= MAX_WS_CLIENTS) {
      // Evict oldest un-welcomed connection if at capacity; otherwise reject cleanly with 1013.
      let evicted = false;
      for (const existing of [...this.clients.values()]) {
        if (!existing.welcomed) {
          try { existing.ws.close(1008, 'handshake timeout'); } catch (err) { ignoreCleanupError(err); }
          this._detachClient(existing);
          evicted = true;
          break;
        }
      }
      if (!evicted && this.clients.size >= MAX_WS_CLIENTS) {
        try { ws.close(1013, 'too many clients'); } catch (err) { ignoreCleanupError(err); }
        return null;
      }
    }
    const connId = randomUUID();
    const state = {
      id: connId,
      clientId: null,
      mode,
      ws,
      peer,
      welcomed: false,
      coalesceMs: DEFAULT_COALESCE_MS,
      toolOutputCoalesceMs: DEFAULT_TOOL_OUTPUT_COALESCE_MS,
      channels: new Set(['host']),
      pendingDeltas: new Map(), // fast track: `${channel}:${type}` -> merged frame
      pendingDeltaBytes: 0,
      coalesceTimer: null,
      pendingBulkDeltas: new Map(), // bulk track: `${channel}:${type}[:${callId}]` -> merged frame
      pendingBulkDeltaBytes: 0,
      bulkCoalesceTimer: null,
      helloTimer: null,
      congestedSince: 0,
      lastAckSeq: 0,
      lastDeliveredSeq: 0,
      backpressureDroppedBulkCount: 0,
      backpressureNeedsResync: false,
      backpressureLastDroppedSeq: 0,
      backpressureNoticeSentAt: 0,
      missedPongs: 0,
    };
    this.clients.set(connId, state);
    if (mode === 'webServer' && peer?.signal instanceof AbortSignal) {
      state.onRevoked = () => {
        this._detachClient(state);
        try { ws.close(1008, 'host identity expired'); } catch (err) { ignoreCleanupError(err); }
      };
      if (peer.signal.aborted) {
        state.onRevoked();
        return null;
      }
      peer.signal.addEventListener('abort', state.onRevoked, { once: true });
    }

    state.helloTimer = setTimeout(() => {
      state.helloTimer = null;
      if (!state.welcomed && this.clients.has(connId)) {
        try { ws.close(1008, 'hello timeout'); } catch (err) { ignoreCleanupError(err); }
        this._detachClient(state);
      }
    }, HELLO_TIMEOUT_MS);
    state.helloTimer.unref?.();

    ws.on('pong', () => {
      state.missedPongs = 0;
    });
    ws.on('ping', () => {
      state.missedPongs = 0;
    });

    ws.on('message', (raw, isBinary) => {
      if (!this.clients.has(connId)) return;
      state.missedPongs = 0;
      if (isBinary) return;
      let msg;
      try {
        msg = JSON.parse(raw);
      } catch {
        ws.sendJson({ op: 'error', code: 'gbridge/invalid_frame', message: 'frame must be valid JSON' });
        return;
      }
      if (!isPlainObject(msg) || typeof msg.op !== 'string') {
        ws.sendJson({ op: 'error', code: 'gbridge/invalid_frame', message: 'frame requires string op' });
        return;
      }
      try {
        this._onClientMessage(state, msg);
      } catch (err) {
        logSuppressed(this.logger, 'stream-hub', err, { detail: `unhandled error in client op "${msg.op}"` });
        try {
          ws.sendJson({ op: 'error', code: 'gbridge/internal_error', message: err?.message || 'internal frame error' });
        } catch (sendErr) {
          ignoreCleanupError(sendErr);
        }
      }
    });

    ws.on('close', () => this._detachClient(state));
    ws.on('error', () => this._detachClient(state));
    return connId;
  }

  /** Immediately disconnect active WebSocket clients attached via a specific listener mode (e.g. 'lan' on token rotation). */
  disconnectByMode(mode, code = 4001, reason = 'authorization revoked') {
    let closedCount = 0;
    for (const client of [...this.clients.values()]) {
      if (client.mode !== mode) continue;
      closedCount++;
      this._detachClient(client);
      try { client.ws.close(code, reason); } catch (err) { ignoreCleanupError(err); }
    }
    return closedCount;
  }

  _onClientMessage(client, msg) {
    if (msg.op !== 'hello' && msg.op !== 'ping' && !client.welcomed) {
      client.ws.sendJson({ op: 'error', code: 'gbridge/handshake_required', message: 'send hello before other frames' });
      return;
    }
    switch (msg.op) {
      case 'hello': {
        if (client.welcomed) {
          client.ws.sendJson({
            op: 'error',
            code: 'gbridge/already_welcomed',
            message: 'duplicate hello on already welcomed connection',
          });
          break;
        }
        client.clientId = typeof msg.clientId === 'string' ? msg.clientId.slice(0, 128) : client.id;
        const hasExplicitCoalesce = typeof msg.coalesceMs === 'number' && Number.isFinite(msg.coalesceMs);
        if (hasExplicitCoalesce) {
          client.coalesceMs = Math.max(0, Math.min(250, Math.round(msg.coalesceMs)));
        }
        if (typeof msg.toolOutputCoalesceMs === 'number' && Number.isFinite(msg.toolOutputCoalesceMs)) {
          const rawBulk = Math.round(msg.toolOutputCoalesceMs);
          if (rawBulk <= 0) {
            client.toolOutputCoalesceMs = 0;
          } else if (rawBulk <= DEFAULT_COALESCE_MS || rawBulk === client.coalesceMs) {
            client.toolOutputCoalesceMs = Math.min(rawBulk, client.coalesceMs);
          } else {
            client.toolOutputCoalesceMs = Math.max(
              client.coalesceMs,
              Math.min(MAX_TOOL_OUTPUT_COALESCE_MS, rawBulk),
            );
          }
        } else if (hasExplicitCoalesce) {
          // Strict backward compatibility: legacy clients specifying coalesceMs without
          // toolOutputCoalesceMs preserve single-window behavior.
          client.toolOutputCoalesceMs = client.coalesceMs;
        } else {
          client.toolOutputCoalesceMs = DEFAULT_TOOL_OUTPUT_COALESCE_MS;
        }
        const requestedChannels = [];
        if (Array.isArray(msg.channels)) {
          for (const ch of msg.channels) {
            if (requestedChannels.length >= MAX_CHANNELS_PER_CLIENT) break;
            if (typeof ch === 'string' && ch.length > 0 && ch.length <= 160) {
              requestedChannels.push(ch);
            }
          }
        }
        if (client.helloTimer) {
          clearTimeout(client.helloTimer);
          client.helloTimer = null;
        }
        const replayChannelSet = new Set([...client.channels, ...requestedChannels]);
        client.pairCode = typeof msg.pairCode === 'string' && msg.pairCode.trim()
          ? msg.pairCode.trim().slice(0, 64)
          : null;
        if (typeof this.onClientWelcomed === 'function') {
          try {
            this.onClientWelcomed(client, msg);
          } catch (err) {
            logSuppressed(this.logger, 'stream-hub', err, { level: 'debug', detail: 'onClientWelcomed callback failed' });
          }
        }

        let requiresContiguousRing = false;
        let hasTornDownChannel = false;
        let maxChannelGapSeq = 0;
        for (const ch of replayChannelSet) {
          if (this.tornDownChannels.has(ch)) {
            hasTornDownChannel = true;
          }
          const gapSeq = this.channelGapSeq.get(ch) ?? this.channelGapSeqFloor;
          if (gapSeq > maxChannelGapSeq) maxChannelGapSeq = gapSeq;
          if (ch.startsWith('session:')) {
            const sid = ch.slice('session:'.length);
            if (this.activeTurns.has(sid)) {
              requiresContiguousRing = true;
            }
          } else if (ch.startsWith('terminal:') || ch.startsWith('job:')) {
            requiresContiguousRing = true;
          }
        }
        let channelRingEvictedSeq = 0;
        let channelDurableEvictedSeq = 0;
        for (const ch of replayChannelSet) {
          const rEv = this.evictedSeqByChannel.get(ch) ?? this.evictedSeqFloor;
          if (rEv > channelRingEvictedSeq) channelRingEvictedSeq = rEv;
          const dEv = this.durableEvictedSeqByChannel.get(ch) ?? this.durableEvictedSeqFloor;
          if (dEv > channelDurableEvictedSeq) channelDurableEvictedSeq = dEv;
        }
        // Idle `session:*` channels without an active streaming turn can safely resume from `durableRing`
        // even if noisy deltas evicted `this.ring`, whereas active streaming turns / terminals / jobs require `ring`.
        const minResumeSeq = Math.max(
          maxChannelGapSeq,
          requiresContiguousRing
            ? channelRingEvictedSeq
            : Math.min(channelRingEvictedSeq, channelDurableEvictedSeq),
        );
        const canResume = !hasTornDownChannel &&
          msg.lastBootId === this.bootId &&
          typeof msg.resumeFromSeq === 'number' &&
          Number.isInteger(msg.resumeFromSeq) &&
          msg.resumeFromSeq >= 0 &&
          (maxChannelGapSeq === 0 || msg.resumeFromSeq > maxChannelGapSeq) &&
          msg.resumeFromSeq >= minResumeSeq &&
          msg.resumeFromSeq <= this.seq;

        let replayFrames = [];
        if (canResume) {
          const bySeq = new Map();
          for (let i = this.durableRingHead; i < this.durableRing.length; i++) {
            const entry = this.durableRing[i];
            if (entry && entry.seq > msg.resumeFromSeq && replayChannelSet.has(entry.frame.channel)) {
              bySeq.set(entry.seq, entry);
            }
          }
          for (let i = this.ringHead; i < this.ring.length; i++) {
            const entry = this.ring[i];
            if (entry && entry.seq > msg.resumeFromSeq && replayChannelSet.has(entry.frame.channel)) {
              bySeq.set(entry.seq, entry);
            }
          }
          replayFrames = [...bySeq.values()].sort((a, b) => a.seq - b.seq);
        }

        client.ws.sendJson({
          op: 'welcome',
          v: 1,
          bootId: this.bootId,
          currentSeq: this.seq,
          resumed: canResume,
          replayedCount: replayFrames.length,
          heartbeatMs: HEARTBEAT_MS,
          pendingInteractions: this.listPendingInteractions(),
        });
        let lastDeliveredSeq = canResume ? msg.resumeFromSeq : 0;
        const { hardLimit: replayHardLimit } = this._getClientBackpressureLimits(client);
        for (const entry of replayFrames) {
          if (this._getClientBufferedAmount(client) >= replayHardLimit) {
            this._closeSlowConsumer(client, 'slow consumer backpressure');
            return;
          }
          if (typeof entry.serialized === 'string') {
            client.ws.sendText(entry.serialized);
          } else {
            client.ws.sendJson(entry.frame);
          }
          if (typeof entry.seq === 'number' && entry.seq > lastDeliveredSeq) {
            lastDeliveredSeq = entry.seq;
          }
        }
        if (lastDeliveredSeq > client.lastDeliveredSeq) {
          client.lastDeliveredSeq = lastDeliveredSeq;
        }
        // Mark client welcomed strictly AFTER `welcome` and replay frames are queued so live
        // broadcasts can never interleave ahead of the handshake!
        client.welcomed = true;
        // Start upstream channel pumps AFTER `welcome` is sent so any synchronous `.unavailable`
        // error frame reaches the welcomed client and never skews `welcome.currentSeq`!
        // Pass `minSnapshotSeq` on resumed reconnects so cached snapshots older than already-replayed
        // frames NEVER rewind client state!
        for (const ch of requestedChannels) {
          this._subscribeChannel(client, ch, { minSnapshotSeq: canResume ? lastDeliveredSeq : 0 });
        }
        break;
      }
      case 'sub': {
        const list = Array.isArray(msg.channels) ? msg.channels : (typeof msg.channel === 'string' ? [msg.channel] : []);
        for (const ch of list) {
          if (typeof ch === 'string' && ch.length > 0 && ch.length <= 160) {
            this._subscribeChannel(client, ch);
          }
        }
        break;
      }
      case 'unsub': {
        const list = Array.isArray(msg.channels) ? msg.channels : (typeof msg.channel === 'string' ? [msg.channel] : []);
        for (const ch of list) {
          if (typeof ch === 'string' && ch !== 'host') {
            this._unsubscribeChannel(client, ch);
          }
        }
        break;
      }
      case 'ack': {
        if (typeof msg.seq === 'number') client.lastAckSeq = Math.max(client.lastAckSeq, msg.seq);
        break;
      }
      case 'ping': {
        client.ws.sendJson({ op: 'pong', ts: Date.now(), ...(msg.id !== undefined ? { id: msg.id } : {}) });
        break;
      }
      case 'term.input': {
        if (typeof msg.terminalId === 'string' && typeof msg.data === 'string') {
          const sub = this._findSubscribedTerminalChannel(client, msg.terminalId);
          if (!sub) {
            client.ws.sendJson({
              op: 'error',
              code: 'terminal/not_subscribed',
              message: `client is not subscribed to terminal "${msg.terminalId}"`,
            });
            break;
          }
          const entry = sub.entry;
          if (entry?.uplink) {
            const nextSeq = (entry.uplinkSeq || 0) + 1;
            const pushed = entry.uplink.push({ type: 'write', sequence: nextSeq, data: msg.data, typed: true });
            if (!pushed?.ok) {
              client.ws.sendJson({
                op: 'error',
                code: pushed?.reason === 'backpressure' ? 'terminal/backpressure' : 'terminal/write_failed',
                message: pushed?.reason === 'backpressure'
                  ? 'terminal uplink backpressure limit exceeded'
                  : 'terminal uplink is closed',
              });
              break;
            }
            entry.uplinkSeq = nextSeq;
          } else if (this.gateway?.has('terminal/write')) {
            this.gateway.call('terminal/write', {
              terminalId: msg.terminalId,
              data: msg.data,
            }, { peer: client.peer }).catch((err) => {
              client.ws.sendJson({ op: 'error', code: 'terminal/write_failed', message: err?.message || 'write failed' });
            });
          }
        }
        break;
      }
      case 'term.resize': {
        if (
          typeof msg.terminalId === 'string' &&
          typeof msg.cols === 'number' &&
          typeof msg.rows === 'number' &&
          Number.isFinite(msg.cols) &&
          Number.isFinite(msg.rows)
        ) {
          const sub = this._findSubscribedTerminalChannel(client, msg.terminalId);
          if (!sub) {
            client.ws.sendJson({
              op: 'error',
              code: 'terminal/not_subscribed',
              message: `client is not subscribed to terminal "${msg.terminalId}"`,
            });
            break;
          }
          const cols = Math.max(1, Math.min(500, Math.round(msg.cols)));
          const rows = Math.max(1, Math.min(200, Math.round(msg.rows)));
          const entry = sub.entry;
          if (entry?.uplink) {
            const nextSeq = (entry.uplinkSeq || 0) + 1;
            const pushed = entry.uplink.push({ type: 'resize', sequence: nextSeq, cols, rows });
            if (!pushed?.ok) {
              if (pushed?.reason === 'backpressure') {
                client.ws.sendJson({
                  op: 'error',
                  code: 'terminal/backpressure',
                  message: 'terminal uplink backpressure limit exceeded',
                });
              }
              break;
            }
            entry.uplinkSeq = nextSeq;
          } else if (this.gateway?.has('terminal/resize')) {
            this.gateway.call('terminal/resize', {
              terminalId: msg.terminalId,
              cols,
              rows,
            }, { peer: client.peer }).catch(() => {});
          }
        }
        break;
      }
      default:
        client.ws.sendJson({ op: 'error', code: 'gbridge/unknown_op', message: `unknown op ${msg.op}` });
    }
  }

  _subscribeChannel(client, channel, opts = {}) {
    const isUpstream = channel.startsWith('session:') || channel.startsWith('terminal:') || channel.startsWith('job:');
    if (client.channels.has(channel)) {
      // If a previously subscribed upstream stream terminated on error/end, re-subscribing must restart it!
      if (!isUpstream || this.upstreamStreams.has(channel)) return;
    } else {
      if (client.channels.size >= MAX_CHANNELS_PER_CLIENT) {
        client.ws.sendJson({ op: 'error', code: 'gbridge/channel_limit', message: `maximum ${MAX_CHANNELS_PER_CLIENT} subscribed channels reached` });
        return;
      }
      client.channels.add(channel);
    }
    if (isUpstream) {
      this._retainUpstreamStream(channel, client.id, client.peer, opts);
    }
  }

  _unsubscribeChannel(client, channel) {
    if (!client.channels.has(channel)) return;
    // Flush any buffered deltas (especially Bulk track tool/job/terminal output) before dropping the channel.
    this._flushClientDeltas(client);
    client.channels.delete(channel);
    this._releaseUpstreamStream(channel, client.id);
  }

  _findSubscribedTerminalChannel(client, terminalId) {
    if (!client?.channels || !terminalId) return null;
    const directCh = `terminal:${terminalId}`;
    if (client.channels.has(directCh)) {
      const entry = this.upstreamStreams.get(directCh) ?? null;
      if (!entry || entry.subscribers.has(client.id)) {
        return { channel: directCh, entry };
      }
    }
    const suffix = `:${terminalId}`;
    for (const ch of client.channels) {
      if (!ch.startsWith('terminal:')) continue;
      const entry = this.upstreamStreams.get(ch) ?? null;
      if (ch.endsWith(suffix) || entry?.terminalId === terminalId) {
        if (!entry || entry.subscribers.has(client.id)) {
          return { channel: ch, entry };
        }
      }
    }
    return null;
  }

  _findTerminalUpstream(terminalId) {
    const direct = this.upstreamStreams.get(`terminal:${terminalId}`);
    if (direct) return direct;
    for (const [ch, entry] of this.upstreamStreams.entries()) {
      if (ch.startsWith('terminal:') && (ch.endsWith(`:${terminalId}`) || entry.terminalId === terminalId)) {
        return entry;
      }
    }
    return null;
  }

  _recordChannelGap(channel) {
    this.tornDownChannels.add(channel);
    if (this.tornDownChannels.size > 512) {
      const oldest = this.tornDownChannels.values().next().value;
      if (oldest !== undefined) this.tornDownChannels.delete(oldest);
    }
    this.channelGapSeq.delete(channel);
    this.channelGapSeq.set(channel, this.seq);
    if (this.channelGapSeq.size > 512) {
      const oldestKey = this.channelGapSeq.keys().next().value;
      if (oldestKey !== undefined) {
        const gapVal = this.channelGapSeq.get(oldestKey) ?? 0;
        if (gapVal > this.channelGapSeqFloor) this.channelGapSeqFloor = gapVal;
        this.channelGapSeq.delete(oldestKey);
      }
    }
  }

  _extractChannelSessionId(channel) {
    if (typeof channel !== 'string' || !channel) return '';
    if (channel.startsWith('session:')) {
      return channel.slice(8);
    }
    if (channel.startsWith('terminal:')) {
      const rest = channel.slice(9);
      const sep = rest.indexOf(':');
      return sep > 0 ? rest.slice(0, sep) : '';
    }
    if (channel.startsWith('job:')) {
      const rest = channel.slice(4);
      const sep = rest.indexOf(':');
      return sep > 0 ? rest.slice(0, sep) : '';
    }
    return '';
  }

  _retainUpstreamStream(channel, clientId, peer, { minSnapshotSeq = 0 } = {}) {
    this.tornDownChannels.delete(channel);
    const channelSid = this._extractChannelSessionId(channel);
    if (channelSid) {
      this.ephemeralSessions?.ensureWorkDir?.(channelSid);
      if (typeof this.ephemeralSessions?.noteChannelSubscribed === 'function') {
        this.ephemeralSessions.noteChannelSubscribed(channelSid, channel);
      } else {
        this.ephemeralSessions?.noteSubscriberChange?.(channelSid, { hasSubscribers: true });
      }
    }
    let entry = this.upstreamStreams.get(channel);
    if (entry) {
      if (entry.releaseTimer) {
        clearTimeout(entry.releaseTimer);
        entry.releaseTimer = null;
      }
      if (entry.pumpRunning === false && !entry.reconnectTimer) {
        if (
          typeof entry.startPump === 'function' &&
          !entry.uplink &&
          !this._disposed &&
          this.gateway?.has(entry.endpoint)
        ) {
          entry.subscribers.add(clientId);
          this.latestSnapshots.delete(channel);
          entry.resumeText = null;
          entry.retryAttempt = 0;
          entry.abort = new AbortController();
          const freshPeer = peer ?? this.gateway?.resolvePeer?.() ?? entry.lastPeer;
          entry.startPump(freshPeer);
          return;
        }
        // Stale non-restartable entry (e.g. closed uplink): tear down and create a fresh stream below.
        entry.uplink?.close?.();
        entry.abort?.abort?.();
        this.upstreamStreams.delete(channel);
        this.latestSnapshots.delete(channel);
        entry = null;
      }
    }
    if (entry) {
      entry.subscribers.add(clientId);
      const live = entry.resumeText;
      const cached = this.latestSnapshots.get(channel);
      const liveFrame = live?.turn ? {
        op: 'event', seq: live.seq, channel, type: 'session.event', ts: Date.now(),
        data: {sessionId: channelSid, normalizedTurn: {...live.turn, assistantText: live.text}},
      } : null;
      const cachedSnap = cached && (!liveFrame || cached.seq >= liveFrame.seq) ? cached : liveFrame;
      const joining = this.clients.get(clientId);
      if (cachedSnap && joining?.welcomed && !(minSnapshotSeq > 0 && (cachedSnap.seq ?? 0) <= minSnapshotSeq)) {
        joining.ws.sendJson(cachedSnap);
      }
      return;
    }
    const abort = new AbortController();
    const [prefix, targetId] = [channel.slice(0, channel.indexOf(':')), channel.slice(channel.indexOf(':') + 1)];

    let endpoint;
    let args;
    let uplink;
    let effectiveTermId = targetId;

    if (prefix === 'session') {
      endpoint = 'session/follow';
      args = sessionFollowUsesAddress(this.gateway)
        ? { address: { kind: 'session', sessionId: targetId }, assistantStream: true }
        : { sessionId: targetId };
    } else if (prefix === 'terminal') {
      if (this.gateway?.has('terminal/attach')) {
        endpoint = 'terminal/attach';
        const sep = targetId.indexOf(':');
        const agentId = sep > 0 ? targetId.slice(0, sep) : targetId;
        effectiveTermId = sep > 0 ? targetId.slice(sep + 1) : targetId;
        args = { agentId, id: effectiveTermId };
        uplink = createAsyncQueue(abort.signal, {
          maxItems: this.uplinkMaxItems,
          maxBytes: this.uplinkMaxBytes,
        });
      } else {
        endpoint = 'terminal/follow';
        args = { terminalId: targetId };
      }
    } else {
      endpoint = 'job/follow';
      const sep = targetId.indexOf(':');
      if (sep > 0) {
        const sid = targetId.slice(0, sep);
        effectiveTermId = targetId.slice(sep + 1);
        args = { request: { sessionId: sid, jobId: effectiveTermId } };
      } else {
        args = { request: { jobId: targetId } };
      }
    }

    if (!this.gateway?.has(endpoint)) {
      this.publish(channel, `${prefix}.unavailable`, { id: targetId, endpoint });
      return;
    }

    this.latestSnapshots.delete(channel);
    entry = {
      subscribers: new Set([clientId]),
      abort,
      uplink,
      uplinkSeq: 0,
      terminalId: effectiveTermId,
      endpoint,
      lastPeer: peer,
      pumpRunning: false,
      pumpGen: 0,
      startPump: null,
      reconnectTimer: null,
      retryAttempt: 0,
    };
    this.upstreamStreams.set(channel, entry);

    const destroyEntry = (recordGap) => {
      if (this.upstreamStreams.get(channel) !== entry) return;
      entry.pumpRunning = false;
      if (entry.releaseTimer) {
        clearTimeout(entry.releaseTimer);
        entry.releaseTimer = null;
      }
      if (entry.reconnectTimer) {
        clearTimeout(entry.reconnectTimer);
        entry.reconnectTimer = null;
      }
      entry.uplink?.close?.();
      this.upstreamStreams.delete(channel);
      this.latestSnapshots.delete(channel);
      if (recordGap) {
        this._recordChannelGap(channel);
      }
      if (channel.startsWith('session:')) {
        const sid = channel.slice(8);
        this.activeTurns.delete(sid);
        this.activeTurnHasInput.delete(sid);
        this.activeUserIds.delete(sid);
        this.sessionInboxTrackers.delete(sid);
        this.normalizer?.clearSessionStat(sid);
      }
    };

    const runPump = (pumpPeer) => {
      if (entry.pumpRunning || this._disposed || this.upstreamStreams.get(channel) !== entry) return;
      const myGen = (entry.pumpGen = (entry.pumpGen || 0) + 1);
      entry.pumpRunning = true;
      entry.lastPeer = pumpPeer;
      let endedUnexpectedly = false;
      (async () => {
        try {
          const iterable = await this.gateway.openStream(endpoint, args, {
            signal: entry.abort.signal,
            peer: pumpPeer,
            ...(entry.uplink ? { uplink: entry.uplink } : {}),
          });
          if (entry.abort.signal.aborted || this._disposed || entry.pumpGen !== myGen) {
            try { await iterable?.[Symbol.asyncIterator]?.()?.return?.(); } catch (err) { ignoreCleanupError(err); }
            return;
          }
          let receivedAny = false;
          for await (const item of iterable) {
            if (entry.abort.signal.aborted || this._disposed || entry.pumpGen !== myGen) break;
            if (!receivedAny) {
              receivedAny = true;
              entry.retryAttempt = 0;
            }
            this._forwardUpstreamStreamItem(prefix, effectiveTermId, channel, item);
          }
          if (!entry.abort.signal.aborted && !this._disposed && entry.pumpGen === myGen) {
            endedUnexpectedly = true;
            this.publish(channel, `${prefix}.stream_end`, { id: effectiveTermId });
          }
        } catch (err) {
          if (!entry.abort.signal.aborted && !this._disposed && entry.pumpGen === myGen) {
            endedUnexpectedly = true;
            this.publish(channel, `${prefix}.stream_error`, { id: effectiveTermId, message: err?.message || String(err) });
          }
        } finally {
          if (entry.pumpGen === myGen) {
            entry.pumpRunning = false;
          }
          if (this.upstreamStreams.get(channel) !== entry || entry.pumpGen !== myGen) return;
          // If an upstream stream dropped unexpectedly while subscribers are still attached
          // (e.g. Cordis service reload or peer abort), mark tornDown and auto-reconnect cleanly
          // with a fresh peer instead of leaving clients silently deaf!
          if (
            endedUnexpectedly &&
            !this._disposed &&
            entry.subscribers.size > 0 &&
            prefix === 'session' &&
            entry.retryAttempt < 5 &&
            this.gateway?.has(endpoint)
          ) {
            this._recordChannelGap(channel);
            const backoffSteps = [200, 500, 1500, 3000, 5000];
            const delayMs = backoffSteps[Math.min(entry.retryAttempt, backoffSteps.length - 1)];
            entry.retryAttempt += 1;
            entry.reconnectTimer = setTimeout(() => {
              entry.reconnectTimer = null;
              if (this._disposed || this.upstreamStreams.get(channel) !== entry) {
                return;
              }
              if (entry.subscribers.size === 0) {
                entry.pumpRunning = false;
                this.latestSnapshots.delete(channel);
                entry.resumeText = null;
                if (!entry.releaseTimer) {
                  destroyEntry(false);
                }
                return;
              }
              entry.abort = new AbortController();
              const freshPeer = this.gateway?.resolvePeer?.() ?? entry.lastPeer ?? pumpPeer;
              runPump(freshPeer);
            }, delayMs);
            entry.reconnectTimer.unref?.();
            return;
          }
          destroyEntry(endedUnexpectedly);
        }
      })();
    };
    entry.startPump = runPump;
    runPump(peer);
  }

  _getInboxTracker(sessionId) {
    let tracker = this.sessionInboxTrackers.get(sessionId);
    if (!tracker) {
      tracker = new InboxSpliceTracker();
      this.sessionInboxTrackers.set(sessionId, tracker);
    }
    return tracker;
  }

  _resolveSessionQueue(sessionId, fallbackProjections = null) {
    const tracker = this._getInboxTracker(sessionId);
    const liveInbox = readLiveAgentInbox(this.ctx, sessionId);
    if (liveInbox) {
      tracker.resetFromProjection(liveInbox);
      return tracker.getQueue();
    }
    const projInbox = fallbackProjections?.values?.inbox ?? fallbackProjections?.inbox ?? null;
    if (projInbox) {
      tracker.resetFromProjection(projInbox);
      return tracker.getQueue();
    }
    return tracker.hasObservedInbox ? tracker.getQueue() : null;
  }

  _forwardUpstreamStreamItem(prefix, targetId, channel, item) {
    if (prefix === 'terminal') {
      if (item?.type === 'snapshot' && typeof item.screen === 'string') {
        this.publish(channel, 'term.snapshot', { terminalId: targetId, screen: item.screen });
        return;
      }
      if (item?.type === 'output' && typeof item.data === 'string') {
        this.publish(channel, 'term.data', { terminalId: targetId, chunk: item.data }, { isDelta: true });
        return;
      }
      if (item?.type === 'state' && item.info?.state === 'exited') {
        this.publish(channel, 'term.exit', { terminalId: targetId, code: item.info.exitCode ?? null });
        return;
      }
      const data = typeof item === 'string' ? item : (item?.data ?? item?.chunk ?? '');
      if (data) {
        this.publish(channel, 'term.data', { terminalId: targetId, chunk: String(data) }, { isDelta: true });
      } else if (item?.type === 'exit') {
        this.publish(channel, 'term.exit', { terminalId: targetId, code: item.code ?? null });
      }
      return;
    }
    if (prefix === 'job') {
      let chunk = '';
      if (item?.type === 'output' && Array.isArray(item.chunks)) {
        chunk = item.chunks.map((c) => String(c?.text ?? '')).join('');
      } else {
        chunk = typeof item === 'string' ? item : String(item?.chunk ?? item?.data ?? '');
      }
      const extractedStatus = extractJobStatusFromItem(item);
      const extractedExitCode = item?.exitCode ?? item?.job?.exitCode ?? item?.info?.exitCode ?? null;
      if (chunk) {
        try {
          this._onJobStateChanged?.({ jobId: targetId, status: extractedStatus || 'running' });
        } catch (err) {
          logSuppressed(this.logger, 'stream-hub', err, { detail: `onJobStateChanged failed for ${targetId}` });
        }
        this.publish(channel, 'job.output', { jobId: targetId, chunk }, { isDelta: true });
      } else {
        if (extractedStatus) {
          try {
            this._onJobStateChanged?.({ jobId: targetId, status: extractedStatus });
          } catch (err) {
            logSuppressed(this.logger, 'stream-hub', err, { detail: `onJobStateChanged failed for ${targetId}` });
          }
        }
        this.publish(channel, 'job.event', {
          jobId: targetId,
          ...(extractedStatus ? { status: extractedStatus } : {}),
          ...(extractedExitCode !== null && extractedExitCode !== undefined ? { exitCode: extractedExitCode } : {}),
          raw: item,
        });
      }
      return;
    }
    // session/follow
    const kind = item?.type || '';
    if (kind === 'assistant-stream') {
      const frame = item.frame ?? item;
      const activeTid = this.activeTurns.get(targetId);
      const entry = this.upstreamStreams.get(channel);
      if (frame?.type === 'chunk' && frame.chunk) {
        const live = entry?.resumeText;
        if (live && live.id === frame.attemptId && live.turnId === activeTid && !Number.isSafeInteger(frame.index)) {
          entry.resumeText = null;
          this.latestSnapshots.delete(channel);
        } else if (live && live.id === frame.attemptId && live.turnId === activeTid) {
          if (frame.index < live.nextIndex) return;
          if (frame.index === live.nextIndex) {
            live.nextIndex++;
            if (frame.chunk.type === 'text-delta' && typeof frame.chunk.text === 'string') {
              if (live.text.length + frame.chunk.text.length <= MAX_RESUME_TEXT) {
                live.text += frame.chunk.text;
                live.seq = this.seq + 1;
                const snap = this.latestSnapshots.get(channel);
                if (snap?.data?.turns?.at(-1)?.turnId === activeTid) {
                  const turns = snap.data.turns.slice();
                  turns[turns.length - 1] = {...turns.at(-1), assistantText: live.text};
                  this.latestSnapshots.set(channel, {...snap, seq: this.seq + 1, data: {...snap.data, turns}});
                }
              } else {
                entry.resumeText = null;
                this.latestSnapshots.delete(channel);
              }
            }
          } else {
            entry.resumeText = null;
            this.latestSnapshots.delete(channel);
          }
        }
        const inner = frame.chunk;
        if (activeTid) this.activeTurnHasInput.add(targetId);
        const activity = this.normalizer?.observeStreamChunk(targetId, inner);
        this.publish(channel, 'turn.delta', {
          sessionId: targetId,
          ...(activeTid ? { turnId: activeTid } : {}),
          chunk: inner,
          ...(activity ? { activity } : {}),
        }, { isDelta: true });
      } else if (frame?.type === 'start') {
        // Never overwrite an active turnId (especially a mid-turn `steer-*` turnId) with `turn-N`.
        const tid = activeTid || (frame.turn !== undefined ? `turn-${frame.turn}` : undefined);
        if (tid) this.activeTurns.set(targetId, tid);
        const opening = entry?.resumeTurn;
        if (entry && opening && opening.turnId === tid &&
            tid === `turn-${frame.turn}` && typeof frame.attemptId === 'string' && frame.attemptId &&
            provesOpenStep(entry.resumeScope, frame)) {
          const prev = entry.resumeText;
          if (!prev || prev.id !== frame.attemptId || prev.turnId !== tid || prev.after !== frame.startedAfterSeq || prev.step !== frame.step) {
            if (prev) this.latestSnapshots.delete(channel);
            entry.resumeText = {id: frame.attemptId, turnId: tid, after: frame.startedAfterSeq,
              step: frame.step, nextIndex: 0, text: '', turn: opening, seq: this.seq + 1};
          }
        } else if (entry) {
          if (entry.resumeText) this.latestSnapshots.delete(channel);
          entry.resumeText = null;
        }
        this.normalizer?.observeStreamChunk(targetId, { type: 'step/start' });
        this.publish(channel, 'turn.delta', {
          sessionId: targetId,
          ...(tid ? { turnId: tid } : {}),
          chunk: { type: 'turn/start', turn: frame.turn, step: frame.step },
        });
      } else if (frame?.type === 'end') {
        if (entry?.resumeText && entry.resumeText.id === frame.attemptId) {
          entry.resumeText = null;
          this.latestSnapshots.delete(channel);
        }
        if (frame?.outcome?.kind !== 'abandoned' && frame?.outcome?.kind !== 'error') return;
        this.publish(channel, 'turn.delta', {
          sessionId: targetId,
          ...(activeTid ? { turnId: activeTid } : {}),
          chunk: {
            type: frame.outcome.kind === 'error' ? 'assistant-stream/error' : 'assistant-stream/abandoned',
            turn: frame.turn,
            step: frame.step,
            ...(frame.outcome?.message ? { message: String(frame.outcome.message) } : {}),
          },
        });
      }
      return;
    }
    if (kind === 'text-chunks' || kind === 'reasoning-chunks' || kind === 'tool-call-chunks' || kind === 'chunk') {
      const activeTid = this.activeTurns.get(targetId);
      if (activeTid) this.activeTurnHasInput.add(targetId);
      const activity = this.normalizer?.observeStreamChunk(targetId, item);
      this.publish(channel, 'turn.delta', {
        sessionId: targetId,
        ...(activeTid ? { turnId: activeTid } : {}),
        chunk: item,
        ...(activity ? { activity } : {}),
      }, { isDelta: true });
      return;
    }
    if (kind === 'snapshot') {
      const rawRecords = item.records ?? item.events ?? item.history ?? [];
      const tracker = this._getInboxTracker(targetId);
      tracker.resetFromEvents(rawRecords);
      let openingTurnId;
      const turns = this.normalizer?.normalizeEvents(targetId, rawRecords, {
        onOpeningTurn: id => { openingTurnId = id; },
      }) ?? [];
      const last = turns.length > 0 ? turns[turns.length - 1] : null;
      if (openingTurnId) {
        this.activeTurns.set(targetId, openingTurnId);
        this.activeTurnHasInput.delete(targetId);
        this.activeUserIds.delete(targetId);
      } else if (last && last.status === 'streaming' && last.turnId) {
        this.activeTurns.set(targetId, last.turnId);
        this.activeUserIds.set(targetId, new Set(turns.slice(-64).map(t => t.userMessage?.id).filter(Boolean)));
        if (last.userMessage || (last.steps && last.steps.length > 0) || last.assistantText) {
          this.activeTurnHasInput.add(targetId);
        } else {
          this.activeTurnHasInput.delete(targetId);
          this.activeUserIds.delete(targetId);
        }
      } else {
        this.activeTurns.delete(targetId);
        this.activeTurnHasInput.delete(targetId);
        this.activeUserIds.delete(targetId);
      }
      // Restore the open step as a replacement, not a delta. Retain only
      // the identity of the prompt for future private joins, never a stale
      // copy of a previous step's assistant message, tool output or usage.
      const attempt = item.assistantStream?.activeAttempt;
      const entry = this.upstreamStreams.get(channel);
      const scope = item.header?.id === targetId ? readOpeningScope(rawRecords, item.cursor) : null;
      const turnId = scope && `turn-${scope.turn}`;
      const visible = scope && last?.turnId === turnId && last.status === 'streaming' &&
        last.userMessage && !last.isSteer;
      const opening = visible ? {
        turnId, seqStart: last.seqStart, seqEnd: last.seqEnd, status: 'streaming',
        userMessage: last.userMessage, steps: [], assistantText: '', deliverables: [],
      } : null;
      if (entry) {
        entry.resumeScope = visible || openingTurnId === turnId ? scope : null;
        entry.resumeTurn = opening;
      }
      if (opening && !last.assistantText && provesOpenStep(scope, attempt) &&
          typeof attempt.attemptId === 'string' && attempt.attemptId.length > 0) {
        const prev = entry?.resumeText;
        const same = prev?.id === attempt.attemptId && prev.turnId === last.turnId && prev.after === attempt.startedAfterSeq && prev.step === attempt.step;
        const text = readAttemptText(attempt);
        const next = same && text !== null && prev.nextIndex >= attempt.nextIndex
          ? prev : {id: attempt.attemptId, turnId: last.turnId, after: attempt.startedAfterSeq, step: attempt.step, nextIndex: attempt.nextIndex, text};
        if (next.text !== null) {
          last.assistantText = next.text;
          if (entry) entry.resumeText = {...next, turn: opening, seq: this.seq + 1};
        } else if (entry) {
          entry.resumeText = null;
        }
      } else if (entry) {
        entry.resumeText = null;
      }
      const queue = this._resolveSessionQueue(targetId, item.projections ?? null);
      this.publish(channel, 'turn.snapshot', {
        sessionId: targetId,
        turns,
        ...(openingTurnId ? { openingTurnId } : {}),
        projections: item.projections ?? {},
        ...(queue !== null ? { queue } : {}),
        rawRevision: item.revision ?? item.cursor ?? null,
      });
      return;
    }
    if (kind === 'event' && item.event) {
      const ev = item.event;
      const entry = this.upstreamStreams.get(channel);
      if (entry) {
        entry.resumeScope = advanceResumeScope(entry.resumeScope, ev);
        if (!entry.resumeScope || ev.type === 'turn/start') entry.resumeTurn = null;
        if (!entry.resumeScope?.eligible || ev.type === 'step/start') entry.resumeText = null;
      }
      const eventSeq = typeof ev.seq === 'number' ? ev.seq : undefined;
      if (ev.type === 'agent/inbox/spliced') {
        const tracker = this._getInboxTracker(targetId);
        tracker.applyEvent(ev);
        const liveInbox = readLiveAgentInbox(this.ctx, targetId);
        if (liveInbox) tracker.resetFromProjection(liveInbox);
        this.publish(channel, 'queue.updated', {
          sessionId: targetId,
          queue: tracker.getQueue(),
          ...(eventSeq !== undefined ? { eventSeq } : {}),
        });
        return;
      }
      if (ev.type === 'turn/start' || ev.type === 'turn_start') {
        this._clearPendingTurnEndTimer(targetId);
        const turnId = ev.data?.turnId ||
          (ev.data?.turn !== undefined ? `turn-${ev.data.turn}` : (ev.id || `turn-${ev.seq ?? Date.now()}`));
        this.activeTurns.set(targetId, turnId);
        this.activeTurnHasInput.delete(targetId);
        this.activeUserIds.delete(targetId);
        try {
          this._onTurnStarted?.({ sessionId: targetId, turnId });
        } catch (err) {
          logSuppressed(this.logger, 'stream-hub', err, { detail: `onTurnStarted failed for ${targetId}` });
        }
        this.publish(channel, 'turn.start', {
          sessionId: targetId,
          turnId,
          ...(eventSeq !== undefined ? { eventSeq } : {}),
          raw: ev,
        });
        return;
      }
      if (ev.type === 'turn/end' || ev.type === 'turn_end') {
        this._clearPendingTurnEndTimer(targetId);
        const currentActive = this.activeTurns.get(targetId);
        const turnId = (currentActive && currentActive.startsWith('steer-'))
          ? currentActive
          : (ev.data?.turnId || (ev.data?.turn !== undefined ? `turn-${ev.data.turn}` : currentActive));
        this.activeTurns.delete(targetId);
        this.activeTurnHasInput.delete(targetId);
        this.activeUserIds.delete(targetId);
        const failCtx = this.normalizer?.getSessionFailureContext?.(targetId) ?? null;
        this.normalizer?.clearSessionStat(targetId);
        const fail = extractFailureInfo(ev.data?.reason, ev.data ?? ev, failCtx);
        try {
          this._onTurnCompleted?.({
            sessionId: targetId,
            turnId,
            reason: normalizeTurnEndReasonTag(ev.data?.reason, Boolean(fail)),
          });
        } catch (err) {
          logSuppressed(this.logger, 'stream-hub', err, { detail: `onTurnCompleted failed for ${targetId}` });
        }
        this.publish(channel, 'turn.completed', {
          sessionId: targetId,
          ...(turnId ? { turnId } : {}),
          ...(eventSeq !== undefined ? { eventSeq } : {}),
          raw: ev,
          ...(fail ? { errorMessage: fail.message, ...(fail.code ? { errorCode: fail.code } : {}) } : {}),
        });
        return;
      }
      const activeTurnId = this.activeTurns.get(targetId) ?? null;
      const isUserEvent = ev.type === 'user/message' ||
        ev.type === 'user_message' ||
        (ev.type === 'message' && ev.data?.role === 'user');
      let effectiveTurnId = activeTurnId;
      let isMidTurnSteer = false;
      if (isUserEvent) {
        const msg = ev.data?.message && typeof ev.data.message === 'object' ? ev.data.message : ev.data;
        const msgId = String(msg?.id || ev.id || '');
        // A resumed stream may replay the opening user/message after the
        // initial snapshot. Only a new message ID can start a steer segment.
        if (activeTurnId && msgId && this.activeUserIds.get(targetId)?.has(msgId)) return;
        if (activeTurnId && this.activeTurnHasInput.has(targetId)) {
          isMidTurnSteer = true;
          effectiveTurnId = ev.turnId || (msgId ? `steer-${msgId}` : `steer-${eventSeq ?? Date.now()}`);
        }
      }
      const deltaTurns = this.normalizer?.normalizeEvents(targetId, [ev], {
        incremental: true,
        activeTurnId: effectiveTurnId,
        isSteer: isMidTurnSteer,
      }) ?? [];
      if (isUserEvent && deltaTurns.length > 0 && deltaTurns[0]?.userMessage) {
        if (entry && isMidTurnSteer) {
          entry.resumeTurn = null;
          entry.resumeText = null;
        }
        if (entry?.resumeScope && !isMidTurnSteer && !entry.resumeTurn &&
            deltaTurns[0].turnId === activeTurnId) entry.resumeTurn = deltaTurns[0];
        const msgId = deltaTurns[0].userMessage.id;
        if (activeTurnId && msgId) {
          const ids = this.activeUserIds.get(targetId) ?? new Set();
          ids.add(msgId);
          if (ids.size > 64) ids.delete(ids.values().next().value);
          this.activeUserIds.set(targetId, ids);
        }
        this._getInboxTracker(targetId).consumeClaimedNextStep(msgId);
        if (isMidTurnSteer && deltaTurns[0].turnId) {
          this.activeTurns.set(targetId, deltaTurns[0].turnId);
        }
        this.activeTurnHasInput.add(targetId);
      } else if (deltaTurns.length > 0 && ((deltaTurns[0].steps?.length ?? 0) > 0 || deltaTurns[0].assistantText)) {
        if (activeTurnId) this.activeTurnHasInput.add(targetId);
      }
      // When normalizedTurn is produced, avoid duplicating massive raw tool outputs/base64 payloads over WS;
      // retain full `raw: ev` for non-normalized events (e.g. `todo/write`, `goal/*`).
      const wireRaw = deltaTurns.length > 0
        ? { type: ev.type, ...(eventSeq !== undefined ? { seq: eventSeq } : {}) }
        : ev;
      this.publish(channel, 'session.event', {
        sessionId: targetId,
        ...(eventSeq !== undefined ? { eventSeq } : {}),
        raw: wireRaw,
        ...(deltaTurns.length > 0 ? { normalizedTurn: deltaTurns[0] } : {}),
      });
      return;
    }
    if (kind === 'projections' || kind === 'projection') {
      const proj = item.projections ?? item.data ?? item;
      const projInbox = proj?.values?.inbox ?? proj?.inbox ?? null;
      const queue = projInbox ? extractQueueFromInboxProjection(projInbox) : null;
      if (projInbox) {
        this._getInboxTracker(targetId).resetFromProjection(projInbox);
      }
      this.publish(channel, 'projection.updated', {
        sessionId: targetId,
        projections: proj,
        ...(queue !== null ? { queue } : {}),
      });
      return;
    }
    if (kind === 'turn/end' || kind === 'turn_end' || item?.event?.type === 'turn/end' || item?.event?.type === 'turn_end') {
      this._clearPendingTurnEndTimer(targetId);
      const evData = item?.event?.data ?? item?.data ?? item;
      const currentActive = this.activeTurns.get(targetId);
      const turnId = (currentActive && currentActive.startsWith('steer-'))
        ? currentActive
        : (evData?.turnId || (evData?.turn !== undefined ? `turn-${evData.turn}` : currentActive));
      this.activeTurns.delete(targetId);
      this.activeTurnHasInput.delete(targetId);
      this.activeUserIds.delete(targetId);
      this.ephemeralSessions?.noteSubscriberChange?.(targetId, { isTurnActive: false });
      const failCtx = this.normalizer?.getSessionFailureContext?.(targetId) ?? null;
      this.normalizer?.clearSessionStat(targetId);
      const fail = extractFailureInfo(evData?.reason, evData, failCtx);
      try {
        this._onTurnCompleted?.({
          sessionId: targetId,
          turnId,
          reason: normalizeTurnEndReasonTag(evData?.reason, Boolean(fail)),
        });
      } catch (err) {
        logSuppressed(this.logger, 'stream-hub', err, { detail: `onTurnCompleted failed for ${targetId}` });
      }
      this.publish(channel, 'turn.completed', {
        sessionId: targetId,
        ...(turnId ? { turnId } : {}),
        raw: item,
        ...(fail ? { errorMessage: fail.message, ...(fail.code ? { errorCode: fail.code } : {}) } : {}),
      });
      return;
    }
    this.publish(channel, 'session.event', { sessionId: targetId, raw: item });
  }

  _releaseUpstreamStream(channel, clientId) {
    const entry = this.upstreamStreams.get(channel);
    if (!entry) return;
    entry.subscribers.delete(clientId);
    if (entry.subscribers.size === 0) {
      const channelSid = this._extractChannelSessionId(channel);
      if (channelSid) {
        if (typeof this.ephemeralSessions?.noteChannelUnsubscribed === 'function') {
          this.ephemeralSessions.noteChannelUnsubscribed(channelSid, channel);
        } else {
          this.ephemeralSessions?.noteSubscriberChange?.(channelSid, { hasSubscribers: false });
        }
      }
      const teardown = () => {
        if (this.upstreamStreams.get(channel) !== entry || entry.subscribers.size > 0) return;
        entry.pumpRunning = false;
        if (entry.reconnectTimer) {
          clearTimeout(entry.reconnectTimer);
          entry.reconnectTimer = null;
        }
        this.upstreamStreams.delete(channel);
        this.latestSnapshots.delete(channel);
        this._recordChannelGap(channel);
        if (channel.startsWith('session:')) {
          const sid = channel.slice(8);
          this.activeTurns.delete(sid);
          this.activeTurnHasInput.delete(sid);
          this.activeUserIds.delete(sid);
          this.sessionInboxTrackers.delete(sid);
          this.normalizer?.clearSessionStat(sid);
        }
        entry.uplink?.close?.();
        entry.abort.abort();
      };
      // Keep upstream `session:` and `terminal:` streams alive across mobile screen locks,
      // background app switches, and Wi-Fi/5G handoffs (10 min during an active turn, 3 min idle)
      // so `resumeFromSeq` replays with zero missed deltas!
      if (!this._disposed && (channel.startsWith('session:') || channel.startsWith('terminal:'))) {
        if (entry.releaseTimer) clearTimeout(entry.releaseTimer);
        const isActiveSessionTurn = channel.startsWith('session:') && this.activeTurns.has(channel.slice(8));
        const graceMs = isActiveSessionTurn ? 600_000 : 180_000;
        entry.releaseTimer = setTimeout(teardown, graceMs);
        entry.releaseTimer.unref?.();
      } else {
        teardown();
      }
    }
  }

  _enqueueDelta(client, frame, precomputedBytes = undefined, { isBulk = false, delayMs = undefined } = {}) {
    const callSuffix =
      (frame.type === 'tool.output' || frame.type === 'tool.delta') && frame.data?.callId != null
        ? `:${String(frame.data.callId)}`
        : '';
    const key = `${frame.channel}:${frame.type}${callSuffix}`;
    const chunkBytes = precomputedBytes !== undefined ? precomputedBytes : estimateDeltaBytes(frame.data);
    const effectiveDelay = typeof delayMs === 'number' ? delayMs : client.coalesceMs;
    const useBulkTrack = Boolean(
      isBulk && effectiveDelay > client.coalesceMs && effectiveDelay > DEFAULT_COALESCE_MS,
    );
    if (!client.pendingBulkDeltas) {
      client.pendingBulkDeltas = new Map();
    }

    if (useBulkTrack) {
      // Flush any earlier fast-track deltas or different-key bulk deltas first to keep global seq strictly monotonic.
      if (client.pendingDeltas.size > 0) {
        this._flushClientFastDeltas(client);
      }
      if (client.pendingBulkDeltas.size > 0 && !client.pendingBulkDeltas.has(key)) {
        this._flushClientBulkDeltas(client);
      }
      const existing = client.pendingBulkDeltas.get(key);
      if (!existing) {
        client.pendingBulkDeltas.set(key, { ...frame, batch: [frame.data] });
      } else {
        existing.seq = frame.seq;
        existing.ts = frame.ts;
        existing.batch.push(frame.data);
        existing.data = frame.data;
      }
      client.pendingBulkDeltaBytes = (client.pendingBulkDeltaBytes || 0) + chunkBytes;
      if (client.pendingBulkDeltaBytes >= DELTA_FLUSH_MAX_BYTES) {
        this._flushClientBulkDeltas(client);
        return;
      }
      if (!client.bulkCoalesceTimer) {
        client.bulkCoalesceTimer = setTimeout(() => this._flushClientBulkDeltas(client), effectiveDelay);
        client.bulkCoalesceTimer.unref?.();
      }
      return;
    }

    // Fast track: flush any earlier bulk-track deltas or different-key fast deltas first to preserve seq order.
    if (client.pendingBulkDeltas.size > 0) {
      this._flushClientBulkDeltas(client);
    }
    if (client.pendingDeltas.size > 0 && !client.pendingDeltas.has(key)) {
      this._flushClientFastDeltas(client);
    }
    const existing = client.pendingDeltas.get(key);
    if (!existing) {
      client.pendingDeltas.set(key, { ...frame, batch: [frame.data] });
    } else {
      existing.seq = frame.seq;
      existing.ts = frame.ts;
      existing.batch.push(frame.data);
      existing.data = frame.data;
    }
    client.pendingDeltaBytes = (client.pendingDeltaBytes || 0) + chunkBytes;
    if (client.pendingDeltaBytes >= DELTA_FLUSH_MAX_BYTES) {
      this._flushClientFastDeltas(client);
      return;
    }
    if (!client.coalesceTimer) {
      client.coalesceTimer = setTimeout(() => this._flushClientFastDeltas(client), effectiveDelay);
      client.coalesceTimer.unref?.();
    }
  }

  _sendMergedDelta(client, merged) {
    if (typeof merged?.seq === 'number' && merged.seq > client.lastDeliveredSeq) {
      client.lastDeliveredSeq = merged.seq;
    }
    if (merged.batch.length === 1) {
      client.ws.sendJson({
        op: 'delta',
        seq: merged.seq,
        channel: merged.channel,
        type: merged.type,
        ts: merged.ts,
        data: merged.batch[0],
      });
      return;
    }
    if (merged.type === 'term.data' || merged.type === 'job.output') {
      const joined = merged.batch.map((b) => b?.chunk || '').join('');
      client.ws.sendJson({
        op: 'delta',
        seq: merged.seq,
        channel: merged.channel,
        type: merged.type,
        ts: merged.ts,
        data: { ...merged.batch[merged.batch.length - 1], chunk: joined },
      });
      return;
    }
    if (merged.type === 'tool.output' || merged.type === 'tool.delta') {
      const last = merged.batch[merged.batch.length - 1];
      if (merged.batch.every((b) => typeof b?.chunk === 'string')) {
        client.ws.sendJson({
          op: 'delta',
          seq: merged.seq,
          channel: merged.channel,
          type: merged.type,
          ts: merged.ts,
          data: { ...last, chunk: merged.batch.map((b) => b.chunk).join('') },
        });
        return;
      }
      if (merged.batch.every((b) => typeof b?.delta === 'string')) {
        client.ws.sendJson({
          op: 'delta',
          seq: merged.seq,
          channel: merged.channel,
          type: merged.type,
          ts: merged.ts,
          data: { ...last, delta: merged.batch.map((b) => b.delta).join('') },
        });
        return;
      }
      if (merged.batch.every((b) => typeof b?.output === 'string')) {
        client.ws.sendJson({
          op: 'delta',
          seq: merged.seq,
          channel: merged.channel,
          type: merged.type,
          ts: merged.ts,
          data: { ...last, output: merged.batch.map((b) => b.output).join('') },
        });
        return;
      }
      if (merged.batch.every((b) => typeof b?.text === 'string')) {
        client.ws.sendJson({
          op: 'delta',
          seq: merged.seq,
          channel: merged.channel,
          type: merged.type,
          ts: merged.ts,
          data: { ...last, text: merged.batch.map((b) => b.text).join('') },
        });
        return;
      }
    }
    const { chunk: _omittedChunk, ...rest } = merged.batch[merged.batch.length - 1];
    client.ws.sendJson({
      op: 'delta',
      seq: merged.seq,
      channel: merged.channel,
      type: merged.type,
      ts: merged.ts,
      data: {
        ...rest,
        chunks: merged.batch.map((b) => b.chunk ?? b),
      },
    });
  }

  _flushClientFastDeltas(client) {
    if (client.coalesceTimer) {
      clearTimeout(client.coalesceTimer);
      client.coalesceTimer = null;
    }
    client.pendingDeltaBytes = 0;
    if (!client.pendingDeltas || client.pendingDeltas.size === 0) return;
    if (!this.clients.has(client.id) || client.ws.closed) {
      client.pendingDeltas.clear();
      return;
    }
    const bp = this._evaluateClientBackpressure(client, Date.now());
    if (bp.state === 'closed') {
      client.pendingDeltas.clear();
      return;
    }
    const ordered = client.pendingDeltas.size > 1
      ? [...client.pendingDeltas.values()].sort((a, b) => a.seq - b.seq)
      : [...client.pendingDeltas.values()];
    client.pendingDeltas.clear();
    for (const merged of ordered) {
      if (bp.state === 'soft' && isBulkDeltaFrame(merged)) {
        this._shedClientBulkDelta(client, merged, bp, Date.now());
        continue;
      }
      this._sendMergedDelta(client, merged);
    }
  }

  _flushClientBulkDeltas(client) {
    if (client.bulkCoalesceTimer) {
      clearTimeout(client.bulkCoalesceTimer);
      client.bulkCoalesceTimer = null;
    }
    client.pendingBulkDeltaBytes = 0;
    if (!client.pendingBulkDeltas || client.pendingBulkDeltas.size === 0) return;
    if (!this.clients.has(client.id) || client.ws.closed) {
      client.pendingBulkDeltas.clear();
      return;
    }
    const nowMs = Date.now();
    const bp = this._evaluateClientBackpressure(client, nowMs);
    if (bp.state === 'closed') {
      client.pendingBulkDeltas.clear();
      return;
    }
    const ordered = client.pendingBulkDeltas.size > 1
      ? [...client.pendingBulkDeltas.values()].sort((a, b) => a.seq - b.seq)
      : [...client.pendingBulkDeltas.values()];
    client.pendingBulkDeltas.clear();
    if (bp.state === 'soft') {
      const last = ordered[ordered.length - 1];
      let droppedExtra = 0;
      for (const item of ordered) {
        droppedExtra += Array.isArray(item?.batch) ? item.batch.length : 1;
      }
      // _shedClientBulkDelta adds 1; add remaining count first so total matches dropped items.
      if (droppedExtra > 1) client.backpressureDroppedBulkCount += droppedExtra - 1;
      this._shedClientBulkDelta(client, last, bp, nowMs);
      return;
    }
    for (const merged of ordered) {
      this._sendMergedDelta(client, merged);
    }
  }

  _flushClientDeltas(client, { dropBulk = false, nowMs = Date.now() } = {}) {
    if (client.coalesceTimer) {
      clearTimeout(client.coalesceTimer);
      client.coalesceTimer = null;
    }
    if (client.bulkCoalesceTimer) {
      clearTimeout(client.bulkCoalesceTimer);
      client.bulkCoalesceTimer = null;
    }
    client.pendingDeltaBytes = 0;
    client.pendingBulkDeltaBytes = 0;
    const hasFast = Boolean(client.pendingDeltas && client.pendingDeltas.size > 0);
    const hasBulk = Boolean(client.pendingBulkDeltas && client.pendingBulkDeltas.size > 0);
    if (!hasFast && !hasBulk) return;
    if (!this.clients.has(client.id) || client.ws.closed) {
      client.pendingDeltas?.clear?.();
      client.pendingBulkDeltas?.clear?.();
      return;
    }
    const bp = this._evaluateClientBackpressure(client, nowMs);
    if (bp.state === 'closed') {
      client.pendingDeltas?.clear?.();
      client.pendingBulkDeltas?.clear?.();
      return;
    }
    const shouldDropBulk = dropBulk || bp.state === 'soft';
    const all = [];
    if (hasFast) {
      for (const item of client.pendingDeltas.values()) {
        if (shouldDropBulk && isBulkDeltaFrame(item)) {
          this._shedClientBulkDelta(client, item, bp, nowMs);
        } else {
          all.push(item);
        }
      }
      client.pendingDeltas.clear();
    }
    if (hasBulk) {
      if (shouldDropBulk) {
        const items = [...client.pendingBulkDeltas.values()].sort((a, b) => a.seq - b.seq);
        client.pendingBulkDeltas.clear();
        if (items.length > 0) {
          let droppedExtra = 0;
          for (const item of items) {
            droppedExtra += Array.isArray(item?.batch) ? item.batch.length : 1;
          }
          if (droppedExtra > 1) client.backpressureDroppedBulkCount += droppedExtra - 1;
          this._shedClientBulkDelta(client, items[items.length - 1], bp, nowMs);
        }
      } else {
        for (const item of client.pendingBulkDeltas.values()) all.push(item);
        client.pendingBulkDeltas.clear();
      }
    }
    if (all.length > 1) {
      all.sort((a, b) => a.seq - b.seq);
    }
    for (const merged of all) {
      this._sendMergedDelta(client, merged);
    }
  }

  _detachClient(client) {
    if (!this.clients.delete(client.id)) return;
    if (client.onRevoked) client.peer.signal.removeEventListener('abort', client.onRevoked);
    if (client.coalesceTimer) {
      clearTimeout(client.coalesceTimer);
      client.coalesceTimer = null;
    }
    if (client.bulkCoalesceTimer) {
      clearTimeout(client.bulkCoalesceTimer);
      client.bulkCoalesceTimer = null;
    }
    if (client.helloTimer) clearTimeout(client.helloTimer);
    client.pendingDeltas?.clear?.();
    client.pendingBulkDeltas?.clear?.();
    for (const ch of client.channels) {
      this._releaseUpstreamStream(ch, client.id);
    }
    client.channels.clear();
    for (const listener of [...this._clientDetachedListeners]) {
      try {
        listener(client);
      } catch (err) {
        logSuppressed(this.logger, 'stream-hub', err, { level: 'debug', detail: 'onClientDetached listener failed' });
      }
    }
  }

  _sendHeartbeats() {
    const nowMs = Date.now();
    for (const client of [...this.clients.values()]) {
      if (client.ws.closed) {
        this._detachClient(client);
        continue;
      }
      if (this._evaluateClientBackpressure(client, nowMs).state === 'closed') {
        continue;
      }
      // Allow up to 4 missed pings (80s) so backgrounded mobile clients waiting on phone-control
      // confirmation cards or brief OEM timer coalescing are never dropped mid-turn.
      if (client.missedPongs >= 4) {
        client.ws.terminate();
        this._detachClient(client);
        continue;
      }
      client.missedPongs += 1;
      client.ws.ping();
    }
  }

  sendTerminalResize(terminalId, cols, rows) {
    if (!terminalId) return false;
    const entry = this._findTerminalUpstream(String(terminalId));
    if (!entry?.uplink) return false;
    const nextSeq = (entry.uplinkSeq || 0) + 1;
    const pushed = entry.uplink.push({
      type: 'resize',
      sequence: nextSeq,
      cols: Math.max(1, Math.min(500, Math.round(cols))),
      rows: Math.max(1, Math.min(200, Math.round(rows))),
    });
    if (!pushed?.ok) return false;
    entry.uplinkSeq = nextSeq;
    return true;
  }

  purgeSession(sessionId) {
    if (!sessionId) return;
    const sid = String(sessionId);
    const channel = `session:${sid}`;
    this.sessionAlwaysAllowed.delete(sid);
    this.activeTurns.delete(sid);
    this.activeTurnHasInput.delete(sid);
    this.activeUserIds.delete(sid);
    this.sessionInboxTrackers.delete(sid);
    this._clearPendingTurnEndTimer(sid);
    this.normalizer?.purgeSession?.(sid);
    const up = this.upstreamStreams.get(channel);
    if (up) {
      if (up.releaseTimer) clearTimeout(up.releaseTimer);
      if (up.reconnectTimer) clearTimeout(up.reconnectTimer);
      up.uplink?.close?.();
      up.abort.abort();
      this.upstreamStreams.delete(channel);
    }
    this.latestSnapshots.delete(channel);
    this.evictedSeqByChannel.delete(channel);
    this.durableEvictedSeqByChannel.delete(channel);
    this.tornDownChannels.delete(channel);
    this.channelGapSeq.delete(channel);
    for (let i = this.ringHead; i < this.ring.length; i++) {
      const slot = this.ring[i];
      if (slot && slot.frame?.channel === channel) {
        this.ringBytes = Math.max(0, this.ringBytes - (slot.bytes || 0));
        this.ring[i] = null;
      }
    }
    while (this.ringHead < this.ring.length && !this.ring[this.ringHead]) {
      this.ringHead += 1;
    }
    for (let i = this.durableRingHead; i < this.durableRing.length; i++) {
      const slot = this.durableRing[i];
      if (slot && slot.frame?.channel === channel) {
        this.durableRingBytes = Math.max(0, this.durableRingBytes - (slot.bytes || 0));
        this.durableRing[i] = null;
      }
    }
    while (this.durableRingHead < this.durableRing.length && !this.durableRing[this.durableRingHead]) {
      this.durableRingHead += 1;
    }
    for (const client of this.clients.values()) {
      client.channels.delete(channel);
      for (const [deltaKey, merged] of [...client.pendingDeltas.entries()]) {
        if (merged?.channel === channel || deltaKey.startsWith(`${channel}:`)) {
          client.pendingDeltas.delete(deltaKey);
        }
      }
      if (client.pendingDeltas.size === 0) {
        client.pendingDeltaBytes = 0;
        if (client.coalesceTimer) {
          clearTimeout(client.coalesceTimer);
          client.coalesceTimer = null;
        }
      }
      if (client.pendingBulkDeltas) {
        for (const [deltaKey, merged] of [...client.pendingBulkDeltas.entries()]) {
          if (merged?.channel === channel || deltaKey.startsWith(`${channel}:`)) {
            client.pendingBulkDeltas.delete(deltaKey);
          }
        }
        if (client.pendingBulkDeltas.size === 0) {
          client.pendingBulkDeltaBytes = 0;
          if (client.bulkCoalesceTimer) {
            clearTimeout(client.bulkCoalesceTimer);
            client.bulkCoalesceTimer = null;
          }
        }
      }
    }
    for (const [intId, item] of [...this.pendingInteractions.entries()]) {
      if (item && String(item.sessionId || '') === sid) {
        this.pendingInteractions.delete(intId);
        this.publish('host', 'interaction.resolved', { id: intId, reason: 'session_removed' });
      }
    }
  }

  dispose() {
    this._disposed = true;
    clearInterval(this._heartbeatTimer);
    if (this._eventsReconnectTimer) {
      clearTimeout(this._eventsReconnectTimer);
      this._eventsReconnectTimer = null;
    }
    if (this._eventsHealthyTimer) {
      clearTimeout(this._eventsHealthyTimer);
      this._eventsHealthyTimer = null;
    }
    if (this._eventsAbort) this._eventsAbort.abort();
    for (const entry of this.upstreamStreams.values()) {
      entry.pumpRunning = false;
      if (entry.releaseTimer) clearTimeout(entry.releaseTimer);
      if (entry.reconnectTimer) clearTimeout(entry.reconnectTimer);
      entry.uplink?.close?.();
      entry.abort.abort();
    }
    for (const t of this.pendingTurnEndTimers.values()) clearTimeout(t);
    this.pendingTurnEndTimers.clear();
    this.upstreamStreams.clear();
    this.pendingInteractions.clear();
    this.sessionAlwaysAllowed.clear();
    this.activeTurns.clear();
    this.activeTurnHasInput.clear();
    this.activeUserIds.clear();
    this.sessionInboxTrackers.clear();
    this.tornDownChannels.clear();
    this.channelGapSeq.clear();
    this.channelGapSeqFloor = 0;
    this.evictedSeqFloor = 0;
    this.durableEvictedSeqFloor = 0;
    this.ring.length = 0;
    this.ringHead = 0;
    this.evictedSeqByChannel.clear();
    this.durableRing.length = 0;
    this.durableRingHead = 0;
    this.durableEvictedSeqByChannel.clear();
    this.latestSnapshots.clear();
    this.ringBytes = 0;
    this.durableRingBytes = 0;
    for (const client of [...this.clients.values()]) {
      this._detachClient(client);
      client.ws.close(1001, 'gbridge shutting down');
    }
    this._clientDetachedListeners.clear();
    this.clients.clear();
  }
}

function extractJobStatusFromItem(item) {
  if (!item || typeof item !== 'object') return null;
  const raw = item.status ??
    item.state ??
    item.job?.status ??
    item.job?.state ??
    item.info?.status ??
    item.info?.state ??
    item.data?.status ??
    item.data?.state ??
    item.data?.job?.status ??
    item.data?.job?.state ??
    null;
  if (typeof raw !== 'string') return null;
  const trimmed = raw.trim();
  return trimmed || null;
}

function isRepeatedPhoneApproval(previous, next) {
  if (!previous || previous.kind !== 'approval' || next.kind !== 'approval' ||
      previous.event !== next.event || previous.eventId !== next.eventId ||
      !next._pumpAbort || previous._pumpAbort !== next._pumpAbort ||
      !next.gatewayClientId || previous.gatewayClientId !== next.gatewayClientId ||
      !next.gatewayPeer || previous.gatewayPeer !== next.gatewayPeer ||
      typeof next.sessionId !== 'string' || !next.sessionId.trim() ||
      previous.sessionId !== next.sessionId || !isPlainObject(next.payload) ||
      (next.payload.sessionId != null && next.payload.sessionId !== next.sessionId)) {
    return false;
  }
  const tool = next.payload.toolName ?? next.payload.tool ?? next.payload.name;
  if (typeof tool !== 'string' || !/^phone_[a-z0-9_]+$/.test(tool.trim().toLowerCase())) return false;
  // Compare the full host payload, including target, arguments and scope.
  // If an unexpected payload can't be compared, show the request as before.
  try {
    return isDeepStrictEqual(previous.payload, next.payload);
  } catch {
    return false;
  }
}

function sanitizeInteraction(item) {
  return {
    id: item.id,
    kind: item.kind,
    event: item.event,
    sessionId: item.sessionId,
    payload: item.payload,
    createdAt: item.createdAt,
  };
}

function mapHostEmitEvent(event, args) {
  if (event.startsWith('api-session/')) {
    return { channel: 'host', type: `session.${event.slice('api-session/'.length)}`, data: { args } };
  }
  if (event.startsWith('plugin-manager/')) {
    const suffix = event.slice('plugin-manager/'.length);
    const reqId = args[0]?.requestId;
    if (reqId && (suffix === 'install-log' || suffix === 'install-state' || suffix === 'update-state')) {
      const normalizedType = suffix === 'update-state'
        ? 'install.state'
        : `install.${suffix.replace('install-', '')}`;
      return { channel: `install:${reqId}`, type: normalizedType, data: args[0] };
    }
    return { channel: 'host', type: `plugins.${suffix}`, data: { args } };
  }
  if (event === 'plugin-market/changed') {
    return { channel: 'host', type: 'plugins.market_changed', data: { args } };
  }
  if (event.startsWith('deepseek-account/')) {
    return { channel: 'host', type: 'auth.notice', data: { event, args } };
  }
  if (event === 'schedule/changed') return { channel: 'host', type: 'schedule.changed', data: { args } };
  if (event === 'settings/document-updated' || event === 'web/providers-changed') {
    return { channel: 'host', type: 'settings.updated', data: { event, args } };
  }
  if (event === 'commands/change') return { channel: 'host', type: 'commands.changed', data: { args } };
  if (event === 'llm/adapters-updated' || event === 'llm/models-updated') {
    return { channel: 'host', type: 'models.updated', data: { event, args } };
  }
  if (event === 'credentials/reference-updated' || event === 'credentials/record-updated') {
    return { channel: 'host', type: 'credentials.updated', data: { event, args } };
  }
  if (event === 'goal/activation-changed') return { channel: 'host', type: 'goal.changed', data: { args } };
  if (event === 'agent-preset/selected' || event === 'permission-presets/catalog-changed') {
    return { channel: 'host', type: 'presets.changed', data: { event, args } };
  }
  return { channel: 'host', type: 'host.event', data: { event, args } };
}
