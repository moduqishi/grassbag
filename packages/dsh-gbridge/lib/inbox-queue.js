import { GbridgeError } from './http-util.js';

/**
 * Canonical DSH 0.2.x Inbox / Queue extraction and durable `agent/inbox/spliced` reducer.
 *
 * DSH `0.2.2-rc.5` (`@deepseek-ai/dsh-agent-loop`) stores live pending prompts in:
 *   - `inbox['next-step']` -> steering messages injected at the next step boundary (`mode: 'steer'`)
 *   - `inbox['next-turn']` -> queued follow-ups run after the current turn (`mode: 'queue'`)
 *
 * Non-user injections (background jobs, skills, model-switch notices, subagents) also traverse
 * `next-step`; we strictly filter to user-authored messages (`source.kind === 'user'`) so internal
 * runtime notices never pollute the mobile composer queue tray.
 */

export function isUserAuthoredInboxMessage(msg, outerSource = undefined) {
  if (!msg || typeof msg !== 'object') return false;
  const src = msg.source ?? outerSource;
  if (src == null) return true;
  if (typeof src === 'string') {
    const clean = src.trim().toLowerCase();
    return clean === '' || clean === 'user';
  }
  if (typeof src !== 'object') return true;
  if (src.kind === undefined || src.kind === null || src.kind === '') return true;
  return String(src.kind).toLowerCase() === 'user';
}

export function extractInboxMessageTextAndAttachments(rawItem) {
  const msg = rawItem?.message && typeof rawItem.message === 'object' ? rawItem.message : rawItem;
  if (!msg || typeof msg !== 'object') {
    return { text: '', attachmentCount: 0, hasText: false, hasAttachments: false };
  }
  const textParts = [];
  let attachmentCount = 0;

  if (Array.isArray(msg.content)) {
    for (const part of msg.content) {
      if (!part || typeof part !== 'object') continue;
      if (part.type === 'text' && typeof part.text === 'string') {
        if (part.text.trim().length > 0) textParts.push(part.text);
      } else if (part.type === 'image' || part.type === 'file') {
        attachmentCount += 1;
      }
    }
  } else if (typeof msg.content === 'string' && msg.content.trim().length > 0) {
    textParts.push(msg.content);
  }

  if (textParts.length === 0) {
    const directText = typeof msg.text === 'string'
      ? msg.text
      : (typeof rawItem?.text === 'string' ? rawItem.text : '');
    if (directText.trim().length > 0) textParts.push(directText);
  }

  if (attachmentCount === 0) {
    const atts = Array.isArray(msg.attachments)
      ? msg.attachments
      : (Array.isArray(rawItem?.attachments) ? rawItem.attachments : null);
    if (atts) attachmentCount = atts.length;
  }

  const trimmedText = textParts.join('\n').trim();
  const hasText = trimmedText.length > 0;
  const hasAttachments = attachmentCount > 0;
  const displayText = hasText
    ? trimmedText
    : (attachmentCount === 1
        ? '[附带 1 个附件]'
        : (attachmentCount > 1 ? `[附带 ${attachmentCount} 个附件]` : ''));

  return {
    text: displayText,
    attachmentCount,
    hasText,
    hasAttachments,
  };
}

export function normalizeInboxMessage(rawItem, mode) {
  if (!rawItem || typeof rawItem !== 'object') return null;
  const msg = rawItem.message && typeof rawItem.message === 'object' ? rawItem.message : rawItem;
  if (!isUserAuthoredInboxMessage(msg, rawItem.source)) return null;
  const id = String(rawItem.id ?? msg.id ?? rawItem.itemId ?? '').trim();
  if (!id) return null;

  const { text, attachmentCount, hasText, hasAttachments } = extractInboxMessageTextAndAttachments(rawItem);
  if (!text && !hasAttachments) return null;

  const rawRpcId = msg?.source && typeof msg.source === 'object' && typeof msg.source.rpcId === 'string'
    ? msg.source.rpcId.trim()
    : (typeof rawItem.rpcId === 'string' ? rawItem.rpcId.trim() : '');
  const createdAt = typeof msg.createdAt === 'number'
    ? msg.createdAt
    : (typeof rawItem.createdAt === 'number' ? rawItem.createdAt : null);

  return {
    id,
    mode: mode === 'steer' ? 'steer' : 'queue',
    text,
    hasText,
    hasAttachments,
    attachmentCount,
    ...(rawRpcId ? { rpcId: rawRpcId } : {}),
    ...(createdAt != null ? { createdAt } : {}),
  };
}

/**
 * Extract canonical user queue items from DSH's `inbox` projection (`next-step` / `next-turn`)
 * or legacy camelCase (`nextStep` / `nextTurn`).
 */
export function extractQueueFromInboxProjection(rawInbox) {
  if (!rawInbox || typeof rawInbox !== 'object') return null;
  const rawSteer = rawInbox['next-step'] ?? rawInbox.nextStep ?? rawInbox.steering;
  const rawQueue = rawInbox['next-turn'] ?? rawInbox.nextTurn ?? rawInbox.queued;
  if (!Array.isArray(rawSteer) && !Array.isArray(rawQueue)) return null;

  const out = [];
  const seen = new Set();
  const collect = (list, mode) => {
    if (!Array.isArray(list)) return;
    for (const item of list) {
      const normalized = normalizeInboxMessage(item, mode);
      if (!normalized || seen.has(normalized.id)) continue;
      seen.add(normalized.id);
      out.push(normalized);
    }
  };
  collect(rawSteer, 'steer');
  collect(rawQueue, 'queue');
  return out;
}

// This is a plugin capability, NOT a stock session/updateQueue action.
// Do not offer it on direct web, or if a live in-process registry isn't mounted.
export function supportsQueueNext(ctx, gateway) {
  try {
    return Boolean(gateway.has('session/updateQueue') && gateway.has('session/projections') &&
      typeof ctx?.get?.('agents')?.get === 'function');
  } catch {
    return false;
  }
}

function rejectMove() {
  throw new GbridgeError(409, 'gbridge/queue_changed', '队列已变化或当前主机不支持调整，请核对最新顺序');
}

// Only the expected prefix changes; no user content, attachments or source
// identities come from HTTP. DSH splice is ONE durable projection update.
// DSH fires lifecycle callbacks for the replacement, so never span non-user
// entries (questions, jobs, goals, retries, system/context or subagents).
export function movePendingTurnFirst(agent, sessionId, itemId, expected) {
  if (agent?.session?.id !== sessionId || agent.session.header?.version !== 4 ||
      agent.session.header.origin === 'subagent' || agent.status !== 'running' ||
      typeof agent.inbox?.splice !== 'function') rejectMove();
  const inbox = agent.inbox;
  const pending = inbox.nextTurn;
  if (!Array.isArray(pending) || !Array.isArray(expected) ||
      expected.length < 2 || expected.length > 96 || pending.length !== expected.length ||
      expected.some((id, i) => typeof id !== 'string' || !id || id !== pending[i]?.id) ||
      new Set(expected).size !== expected.length) rejectMove();
  const i = expected.indexOf(itemId);
  if (i < 1) rejectMove();
  const before = pending.slice(0, i + 1);
  if (before.some(m => m.role !== 'user' || m.source?.kind !== 'user' ||
    (m.source.principal != null && m.source.principal.kind !== 'owner') ||
    typeof m.source.rpcId !== 'string' || !m.source.rpcId ||
    !Array.isArray(m.content) || m.content.some(c => !['text', 'image', 'file'].includes(c?.type)))) {
    rejectMove();
  }
  // Refuse unexpectedly large events. Never detach or copy an attachment payload.
  if (Buffer.byteLength(JSON.stringify(before)) > 256 * 1024) rejectMove();
  const ordered = [before[i], ...before.slice(0, i)];
  const ids = [...ordered.map(m => m.id), ...expected.slice(i + 1)];
  // Keep compare + mutation synchronous. Never send remove, cancel, prompt,
  // re-upload attachments or attempt a second write on an ambiguous result.
  inbox.splice('next-turn', 0, before.length, ordered);
  const current = inbox.nextTurn;
  if (current.length !== ids.length || ids.some((id, index) => id !== current[index]?.id)) rejectMove();
  return ids;
}

/**
 * Fast O(1) read of live in-process DSH Agent inbox when `ctx.agents` is mounted.
 */
export function readLiveAgentInbox(ctx, sessionId) {
  if (!ctx || !sessionId) return null;
  try {
    const agents = typeof ctx?.get === 'function' ? ctx.get('agents') : ctx?.agents;
    const agent = agents && typeof agents.get === 'function' ? agents.get(sessionId) : null;
    const inbox = agent?.inbox;
    if (!inbox) return null;
    const nextStep = Array.isArray(inbox.nextStep)
      ? inbox.nextStep
      : (Array.isArray(inbox['next-step']) ? inbox['next-step'] : []);
    const nextTurn = Array.isArray(inbox.nextTurn)
      ? inbox.nextTurn
      : (Array.isArray(inbox['next-turn']) ? inbox['next-turn'] : []);
    return {
      'next-step': [...nextStep],
      'next-turn': [...nextTurn],
    };
  } catch {
    return null;
  }
}

export function readLiveSessionQueue(ctx, sessionId, fallbackProjections = null) {
  const liveInbox = readLiveAgentInbox(ctx, sessionId);
  if (liveInbox) {
    return extractQueueFromInboxProjection(liveInbox) ?? [];
  }
  const projInbox = fallbackProjections?.values?.inbox ?? fallbackProjections?.inbox ?? null;
  if (projInbox) {
    return extractQueueFromInboxProjection(projInbox);
  }
  return null;
}

/**
 * Pure per-session `agent/inbox/spliced` state tracker mirroring `@deepseek-ai/dsh-agent-loop`
 * and `@deepseek-ai/dsh-client-ui-chat` splice semantics:
 *   - Reconstructs live `next-step` & `next-turn` lists from durable events
 *   - Tracks `claimedNextStepIds` so subsequent `user/message` events emitted inside a running
 *     turn are reliably classified as mid-turn steering (`isSteer: true`)
 */
export class InboxSpliceTracker {
  constructor() {
    this.state = { 'next-step': [], 'next-turn': [] };
    this.claimedNextStepIds = new Set();
    this.hasObservedInbox = false;
  }

  resetFromProjection(rawInbox) {
    if (!rawInbox || typeof rawInbox !== 'object') return;
    const rawSteer = rawInbox['next-step'] ?? rawInbox.nextStep ?? rawInbox.steering;
    const rawQueue = rawInbox['next-turn'] ?? rawInbox.nextTurn ?? rawInbox.queued;
    if (!Array.isArray(rawSteer) && !Array.isArray(rawQueue)) return;
    this.state = {
      'next-step': Array.isArray(rawSteer) ? [...rawSteer] : [],
      'next-turn': Array.isArray(rawQueue) ? [...rawQueue] : [],
    };
    this.hasObservedInbox = true;
  }

  resetFromEvents(rawEvents) {
    this.state = { 'next-step': [], 'next-turn': [] };
    this.claimedNextStepIds.clear();
    this.hasObservedInbox = false;
    if (!Array.isArray(rawEvents)) return;
    for (const rawEntry of rawEvents) {
      if (!rawEntry || typeof rawEntry !== 'object') continue;
      const ev = rawEntry.type === 'event' && rawEntry.event && typeof rawEntry.event === 'object'
        ? rawEntry.event
        : rawEntry;
      if (ev?.type === 'agent/inbox/spliced') {
        this.applyEvent(ev);
      }
    }
  }

  applyEvent(ev) {
    if (!ev || ev.type !== 'agent/inbox/spliced') return { changed: false, queue: null };
    const splice = ev.data && typeof ev.data === 'object' ? ev.data : null;
    if (!splice) return { changed: false, queue: null };
    const target = splice.target === 'next-step' || splice.target === 'next-turn' ? splice.target : null;
    if (!target) return { changed: false, queue: null };

    const list = this.state[target];
    const inserted = Array.isArray(splice.inserted) ? splice.inserted : [];
    const rawStart = Number.isInteger(splice.start) ? splice.start : list.length;
    const start = Math.max(0, Math.min(list.length, rawStart));
    const rawRemoved = Number.isInteger(splice.removedCount) ? splice.removedCount : 0;
    const removedCount = Math.max(0, Math.min(list.length - start, rawRemoved));

    const next = [...list];
    const removed = next.splice(start, removedCount, ...inserted);
    this.state[target] = next;
    this.hasObservedInbox = true;

    if (target === 'next-step') {
      if (removedCount > 0 && splice.outcome !== 'canceled') {
        // Keep previously claimed user steer IDs intact when internal runtime/system notices
        // traverse `next-step` before `user/message` consumes the claimed user steer ID!
        for (const item of removed) {
          const innerMsg = item?.message && typeof item.message === 'object' ? item.message : item;
          const id = item?.id ?? innerMsg?.id;
          if (id != null && isUserAuthoredInboxMessage(innerMsg, item?.source)) {
            this.claimedNextStepIds.add(String(id));
            if (this.claimedNextStepIds.size > 64) {
              const oldest = this.claimedNextStepIds.values().next().value;
              if (oldest !== undefined) this.claimedNextStepIds.delete(oldest);
            }
          }
        }
      } else if (inserted.length > 0) {
        for (const item of inserted) {
          const id = item?.id ?? item?.message?.id;
          if (id != null) {
            this.claimedNextStepIds.delete(String(id));
          }
        }
      }
    }

    return {
      changed: true,
      target,
      queue: this.getQueue(),
    };
  }

  isClaimedNextStep(msgId) {
    if (!msgId) return false;
    return this.claimedNextStepIds.has(String(msgId));
  }

  consumeClaimedNextStep(msgId) {
    if (!msgId) return false;
    const key = String(msgId);
    if (!this.claimedNextStepIds.has(key)) return false;
    this.claimedNextStepIds.delete(key);
    return true;
  }

  getQueue() {
    return extractQueueFromInboxProjection(this.state) ?? [];
  }
}
