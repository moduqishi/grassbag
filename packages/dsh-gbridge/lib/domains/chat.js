import { createHash, randomUUID } from 'node:crypto';
import {
  lstatSync,
  readdirSync,
  readlinkSync,
  renameSync,
  statSync,
  symlinkSync,
  unlinkSync,
} from 'node:fs';
import {
  lstat,
  readdir,
  readlink,
  rename,
  stat,
  symlink,
  unlink,
} from 'node:fs/promises';
import { homedir } from 'node:os';
import { dirname, join, relative, resolve, sep } from 'node:path';
import {
  DEFAULT_MAX_UPLOAD_BYTES,
  GbridgeError,
  readJsonBody,
  readRawBody,
  sendBinary,
  sendJson,
} from '../http-util.js';
import { ensureExplicitWorkspaceForPath, listContainedScratchFiles, readWorkspaceRegistrySnapshot } from './workspace.js';
import { inspectEndpointParamMeta, isOwnerPeer } from '../gateway.js';
import { modelCatalogEndpoint } from '../model-catalog.js';
import {
  InboxSpliceTracker,
  extractQueueFromInboxProjection,
  readLiveSessionQueue,
  movePendingTurnFirst,
  supportsQueueNext,
} from '../inbox-queue.js';
import { isEphemeralScratchPath } from '../ephemeral-sessions.js';
import { logSuppressed } from '../diagnostics.js';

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

function isAttachmentWriteFailedError(err) {
  if (!err || typeof err !== 'object') return false;
  const details = err.details && typeof err.details === 'object' ? err.details : null;
  const upDetails = details?.upstreamDetails && typeof details.upstreamDetails === 'object'
    ? details.upstreamDetails
    : null;
  if (upDetails?.reason === 'ATTACHMENT_WRITE_FAILED' || details?.reason === 'ATTACHMENT_WRITE_FAILED') {
    return true;
  }
  return /Unable to persist attachment/i.test(String(err.message || ''));
}

function repairSingleAttachmentSymlink(entryPath, dshHome, attRootResolved, logger = null) {
  let lst;
  try {
    lst = lstatSync(entryPath);
  } catch {
    return false;
  }
  if (!lst.isSymbolicLink()) return false;
  let rawTarget;
  try {
    rawTarget = readlinkSync(entryPath);
  } catch {
    return false;
  }
  let targetBroken = false;
  try {
    statSync(entryPath);
  } catch {
    targetBroken = true;
  }
  const isLegacyGuestRootLink = rawTarget.startsWith('/root/.dsh/attachments/v1/');
  if (!targetBroken && !isLegacyGuestRootLink) return false;

  if (isLegacyGuestRootLink) {
    const suffix = rawTarget.slice('/root/.dsh/'.length);
    const mapped = resolve(dshHome, suffix);
    const insideAttRoot = mapped === attRootResolved || mapped.startsWith(`${attRootResolved}${sep}`);
    if (insideAttRoot) {
      let targetIsFile = false;
      try {
        targetIsFile = lstatSync(mapped).isFile();
      } catch (err) {
        logSuppressed(logger, 'attachment-repair', err, { level: 'debug', detail: `stat mapped target ${mapped}` });
      }
      if (targetIsFile) {
        const relTarget = relative(dirname(entryPath), mapped);
        if (relTarget && !relTarget.startsWith(sep)) {
          const tmpPath = join(dirname(entryPath), `.repair-${process.pid}-${Date.now()}-${Math.random().toString(16).slice(2)}`);
          try {
            symlinkSync(relTarget, tmpPath);
            renameSync(tmpPath, entryPath);
            return true;
          } catch (renameErr) {
            logSuppressed(logger, 'attachment-repair', renameErr, { level: 'debug', detail: 'atomic symlink rename failed, trying unlink+symlink' });
            try {
              unlinkSync(tmpPath);
            } catch (cleanupErr) {
              logSuppressed(logger, 'attachment-repair', cleanupErr, { level: 'debug', detail: 'cleanup temp symlink failed' });
            }
            try {
              unlinkSync(entryPath);
              symlinkSync(relTarget, entryPath);
              return true;
            } catch (fallbackErr) {
              logSuppressed(logger, 'attachment-repair', fallbackErr, { level: 'debug', detail: 'fallback symlink rewrite failed' });
            }
          }
        }
      }
    }
  }

  if (targetBroken) {
    try {
      unlinkSync(entryPath);
      return true;
    } catch (unlinkErr) {
      logSuppressed(logger, 'attachment-repair', unlinkErr, { level: 'debug', detail: `unlink dangling attachment symlink ${entryPath}` });
    }
  }
  return false;
}

export function repairBrokenAttachmentSymlinksForDigest(dshHome, sha256, logger = null) {
  if (!dshHome || typeof sha256 !== 'string' || !/^[a-f0-9]{64}$/i.test(sha256)) return 0;
  const hex = sha256.toLowerCase();
  const attRoot = resolve(dshHome, 'attachments', 'v1');
  let repaired = 0;

  const objPath = join(attRoot, 'file-objects', hex.slice(0, 2), hex);
  if (repairSingleAttachmentSymlink(objPath, dshHome, attRoot, logger)) repaired++;

  const filesDir = join(attRoot, 'files', hex.slice(0, 2), hex);
  let names = [];
  try {
    names = readdirSync(filesDir);
  } catch (err) {
    logSuppressed(logger, 'attachment-repair', err, { level: 'debug', detail: `readdir ${filesDir}` });
  }
  for (const name of names) {
    if (repairSingleAttachmentSymlink(join(filesDir, name), dshHome, attRoot, logger)) repaired++;
  }
  return repaired;
}

export function repairAllBrokenAttachmentSymlinks(dshHome, logger = null) {
  if (!dshHome) return 0;
  const attRoot = resolve(dshHome, 'attachments', 'v1');
  let repaired = 0;
  const stack = [];
  for (const sub of ['file-objects', 'files']) {
    const dir = join(attRoot, sub);
    try {
      if (lstatSync(dir).isDirectory()) stack.push({ dir, depth: 0 });
    } catch (err) {
      logSuppressed(logger, 'attachment-repair', err, { level: 'debug', detail: `lstat ${dir}` });
    }
  }
  while (stack.length > 0) {
    const { dir, depth } = stack.pop();
    let entries;
    try {
      entries = readdirSync(dir);
    } catch {
      continue;
    }
    for (const name of entries) {
      const full = join(dir, name);
      let st;
      try {
        st = lstatSync(full);
      } catch {
        continue;
      }
      if (st.isDirectory()) {
        if (depth < 4) stack.push({ dir: full, depth: depth + 1 });
        continue;
      }
      if (st.isSymbolicLink() && repairSingleAttachmentSymlink(full, dshHome, attRoot, logger)) {
        repaired++;
      }
    }
  }
  return repaired;
}

async function repairSingleAttachmentSymlinkAsync(entryPath, dshHome, attRootResolved, logger = null) {
  let lst;
  try {
    lst = await lstat(entryPath);
  } catch {
    return false;
  }
  if (!lst.isSymbolicLink()) return false;
  let rawTarget;
  try {
    rawTarget = await readlink(entryPath);
  } catch {
    return false;
  }
  let targetBroken = false;
  try {
    await stat(entryPath);
  } catch {
    targetBroken = true;
  }
  const isLegacyGuestRootLink = rawTarget.startsWith('/root/.dsh/attachments/v1/');
  if (!targetBroken && !isLegacyGuestRootLink) return false;

  if (isLegacyGuestRootLink) {
    const suffix = rawTarget.slice('/root/.dsh/'.length);
    const mapped = resolve(dshHome, suffix);
    const insideAttRoot = mapped === attRootResolved || mapped.startsWith(`${attRootResolved}${sep}`);
    if (insideAttRoot) {
      let targetIsFile = false;
      try {
        targetIsFile = (await lstat(mapped)).isFile();
      } catch (err) {
        logSuppressed(logger, 'attachment-repair', err, { level: 'debug', detail: `stat mapped target ${mapped}` });
      }
      if (targetIsFile) {
        const relTarget = relative(dirname(entryPath), mapped);
        if (relTarget && !relTarget.startsWith(sep)) {
          const tmpPath = join(dirname(entryPath), `.repair-${process.pid}-${Date.now()}-${Math.random().toString(16).slice(2)}`);
          try {
            await symlink(relTarget, tmpPath);
            await rename(tmpPath, entryPath);
            return true;
          } catch (renameErr) {
            logSuppressed(logger, 'attachment-repair', renameErr, { level: 'debug', detail: 'atomic symlink rename failed, trying unlink+symlink' });
            await unlink(tmpPath).catch(() => {});
            try {
              await unlink(entryPath);
              await symlink(relTarget, entryPath);
              return true;
            } catch (fallbackErr) {
              logSuppressed(logger, 'attachment-repair', fallbackErr, { level: 'debug', detail: 'fallback symlink rewrite failed' });
            }
          }
        }
      }
    }
  }

  if (targetBroken) {
    try {
      await unlink(entryPath);
      return true;
    } catch (unlinkErr) {
      logSuppressed(logger, 'attachment-repair', unlinkErr, { level: 'debug', detail: `unlink dangling attachment symlink ${entryPath}` });
    }
  }
  return false;
}

export async function repairBrokenAttachmentSymlinksForDigestAsync(dshHome, sha256, logger = null) {
  if (!dshHome || typeof sha256 !== 'string' || !/^[a-f0-9]{64}$/i.test(sha256)) return 0;
  const hex = sha256.toLowerCase();
  const attRoot = resolve(dshHome, 'attachments', 'v1');
  let repaired = 0;

  const objPath = join(attRoot, 'file-objects', hex.slice(0, 2), hex);
  if (await repairSingleAttachmentSymlinkAsync(objPath, dshHome, attRoot, logger)) repaired++;

  const filesDir = join(attRoot, 'files', hex.slice(0, 2), hex);
  let names = [];
  try {
    names = await readdir(filesDir);
  } catch (err) {
    logSuppressed(logger, 'attachment-repair', err, { level: 'debug', detail: `readdir ${filesDir}` });
  }
  for (const name of names) {
    if (await repairSingleAttachmentSymlinkAsync(join(filesDir, name), dshHome, attRoot, logger)) repaired++;
  }
  return repaired;
}

export async function repairAllBrokenAttachmentSymlinksAsync(dshHome, logger = null) {
  if (!dshHome) return 0;
  const attRoot = resolve(dshHome, 'attachments', 'v1');
  let repaired = 0;
  let inspected = 0;
  const stack = [];
  for (const sub of ['file-objects', 'files']) {
    const dir = join(attRoot, sub);
    try {
      if ((await lstat(dir)).isDirectory()) stack.push({ dir, depth: 0 });
    } catch (err) {
      logSuppressed(logger, 'attachment-repair', err, { level: 'debug', detail: `lstat ${dir}` });
    }
  }
  while (stack.length > 0) {
    const { dir, depth } = stack.pop();
    let entries;
    try {
      entries = await readdir(dir, { withFileTypes: true });
    } catch {
      continue;
    }
    for (const ent of entries) {
      inspected++;
      if ((inspected & 63) === 0) {
        await new Promise((r) => setImmediate(r));
      }
      const full = join(dir, ent.name);
      if (ent.isDirectory()) {
        if (depth < 4) stack.push({ dir: full, depth: depth + 1 });
        continue;
      }
      if (ent.isSymbolicLink() && await repairSingleAttachmentSymlinkAsync(full, dshHome, attRoot, logger)) {
        repaired++;
      }
    }
  }
  return repaired;
}

async function callFileUploadWithRepair(gateway, { agentId, request, rawBytes, peer, logger }) {
  try {
    return await gateway.call('fileUploads/upload', { agentId, request }, { peer });
  } catch (err) {
    if (!isAttachmentWriteFailedError(err)) throw err;
    const buf = Buffer.isBuffer(rawBytes)
      ? rawBytes
      : (typeof request?.data === 'string' && request.data.length > 0
        ? Buffer.from(request.data, 'base64')
        : null);
    if (!buf) throw err;
    const sha256 = createHash('sha256').update(buf).digest('hex');
    const dshHome = process.env.DSH_HOME || join(homedir(), '.dsh');
    const repaired = await repairBrokenAttachmentSymlinksForDigestAsync(dshHome, sha256, logger);
    if (repaired <= 0) throw err;
    logger?.warn?.(`[gbridge] repaired ${repaired} broken attachment symlink(s) for ${sha256.slice(0, 12)}, retrying upload`);
    return await gateway.call('fileUploads/upload', { agentId, request }, { peer });
  }
}

function usesAddressEnvelope(gateway, endpoint) {
  const meta = inspectEndpointParamMeta(gateway, endpoint, 0);
  return Boolean(meta?.codecMeta?.fields?.address);
}

function sessionPageRequiresThroughSeq(gateway) {
  const meta = inspectEndpointParamMeta(gateway, 'session/page', 0);
  const tsField = meta?.codecMeta?.fields?.throughSeq;
  return Boolean(tsField && tsField.optional === false);
}

async function resolveSessionPageArgs(ctx, gateway, sessionId, maxMessages, { beforeSeq = null, projections = null, peer } = {}) {
  if (!usesAddressEnvelope(gateway, 'session/page')) {
    return {
      sessionId,
      limit: maxMessages,
      ...(beforeSeq !== null && Number.isFinite(beforeSeq) && beforeSeq > 0
        ? { before: String(Math.trunc(beforeSeq)) }
        : {}),
    };
  }
  const out = {
    address: { kind: 'session', sessionId },
    maxMessages,
    ...(beforeSeq !== null && Number.isFinite(beforeSeq) && beforeSeq > 0
      ? { beforeSeq: Math.trunc(beforeSeq) }
      : {}),
  };
  if (sessionPageRequiresThroughSeq(gateway)) {
    let throughSeq = null;
    try {
      const liveSession = (typeof ctx?.get === 'function' ? ctx.get('sessions') : ctx?.sessions)?.get?.(sessionId);
      if (typeof liveSession?.seq === 'number' && Number.isFinite(liveSession.seq)) {
        throughSeq = Math.max(-1, Math.trunc(liveSession.seq) - 1);
      }
    } catch {
      // Ignore in-memory lookup failure and try projections below.
    }
    if (throughSeq === null && projections && typeof projections.asOfSeq === 'number' && Number.isFinite(projections.asOfSeq)) {
      throughSeq = Math.max(-1, Math.trunc(projections.asOfSeq));
    }
    if (throughSeq === null && gateway.has('session/projections')) {
      const fetchedProj = await gateway.call('session/projections', { sessionId }, { peer }).catch(() => null);
      if (typeof fetchedProj?.asOfSeq === 'number' && Number.isFinite(fetchedProj.asOfSeq)) {
        throughSeq = Math.max(-1, Math.trunc(fetchedProj.asOfSeq));
      }
    }
    out.throughSeq = throughSeq ?? -1;
  }
  return out;
}

function usesContentPromptEnvelope(gateway) {
  const meta = inspectEndpointParamMeta(gateway, 'session/prompt', 0);
  const fields = meta?.codecMeta?.fields;
  return Boolean(fields?.requestId && fields?.content);
}

function isFilesystemPath(value) {
  if (typeof value !== 'string') return false;
  const trimmed = value.trim();
  return /^(\/|~|[a-zA-Z]:[\\/]|\\\\)/.test(trimmed);
}

function basenameFromCwd(cwd) {
  if (typeof cwd !== 'string') return null;
  const trimmed = cwd.trim().replace(/[\\/]+$/, '');
  if (!trimmed || trimmed === '/' || /^[a-zA-Z]:$/.test(trimmed)) return null;
  const parts = trimmed.split(/[\\/]+/).filter(Boolean);
  return parts.length ? parts[parts.length - 1] : null;
}

function sanitizeSessionTitle(rawTitle, cwd) {
  let str = '';
  let hadCorruptObject = false;
  if (typeof rawTitle === 'string') {
    str = rawTitle;
  } else if (Array.isArray(rawTitle)) {
    str = rawTitle
      .map((part) => (typeof part === 'string' ? part : (part && typeof part.text === 'string' ? part.text : '')))
      .join(' ')
      .trim();
  } else if (rawTitle && typeof rawTitle === 'object') {
    hadCorruptObject = true;
    if (typeof rawTitle.text === 'string') str = rawTitle.text;
  }
  if (/\[object Object\]/i.test(str)) {
    hadCorruptObject = true;
    str = str.replace(/\[object Object\]/gi, ' ').replace(/^[\s,，:：\-·]+/, '');
  }
  str = str.replace(/\s+/g, ' ').trim();
  if (!str) {
    if (hadCorruptObject) return basenameFromCwd(cwd) || '历史对话';
    return null;
  }
  if (/^We need answer\b/i.test(str)) {
    const quoted = str.match(/"([^"]{2,48})"/);
    if (quoted && quoted[1]) return quoted[1].trim();
    return basenameFromCwd(cwd) || '历史对话';
  }
  // Shorten verbose absolute home-dir paths like "在 /Users/cake/toys/playground/foo ..."
  str = str.replace(/\/(?:Users|home)\/[^/\s]+\/(?:[^/\s]+\/)*([^/\s]+)/g, '$1');
  return str.length > 72 ? `${str.slice(0, 71)}…` : str;
}

export function buildSessionsListData({ rawSessions = [], wsSnap = null, workspaceId = null, includeArchived = false, ephemeralSessions = null } = {}) {
  const safeSnap = wsSnap ?? { workspaces: [], archivedSessionIds: [], pinnedSessionIds: [] };
  const visibleRaw = (ephemeralSessions ? ephemeralSessions.filterRawSessions(rawSessions) : rawSessions)
    .filter((s) => !isEphemeralScratchPath(s?.cwd ?? s?.projections?.values?.workingDirectory ?? s?.projections?.workingDirectory ?? ''));
  const sessionToWs = new Map();
  for (const w of safeSnap.workspaces ?? []) {
    if (!w.workspaceId) continue;
    for (const sid of w.sessionIds ?? []) {
      sessionToWs.set(String(sid), { workspaceId: w.workspaceId, workspaceName: w.name });
    }
  }
  const archivedSet = new Set(safeSnap.archivedSessionIds ?? []);
  const pinnedSet = new Set(safeSnap.pinnedSessionIds ?? []);

  let sessions = visibleRaw.map((s) => {
    if (!s || typeof s !== 'object') return s;
    const sid = String(s.sessionId ?? s.id ?? '');
    const membership = sessionToWs.get(sid);
    const rawProjTitle = s.projections?.values?.title ?? s.projections?.title ?? s.title ?? s.name;
    const rawCwd = s.cwd ?? s.projections?.values?.workingDirectory ?? s.projections?.workingDirectory;
    const cleanTitle = sanitizeSessionTitle(rawProjTitle, rawCwd);
    return {
      ...s,
      ...(cleanTitle ? { title: cleanTitle } : {}),
      ...(membership ? { workspaceId: membership.workspaceId, workspaceName: membership.workspaceName } : {}),
      archived: Boolean(s.archived || archivedSet.has(sid)),
      pinned: Boolean(s.pinned || pinnedSet.has(sid)),
    };
  });
  if (workspaceId) {
    sessions = sessions.filter((s) => s && (s.workspaceId === workspaceId || s.cwd === workspaceId));
  }
  if (!includeArchived) {
    sessions = sessions.filter((s) => !s?.archived);
  }
  return sessions;
}

async function resolveAuthoritativeQueue(ctx, gateway, sessionId, peer, fallbackProjections = null) {
  const fast = readLiveSessionQueue(ctx, sessionId, fallbackProjections);
  if (fast !== null) return fast;
  if (gateway?.has?.('session/projections')) {
    const proj = await gateway.call('session/projections', { sessionId }, { peer }).catch(() => null);
    const extracted = extractQueueFromInboxProjection(proj?.values?.inbox ?? proj?.inbox ?? null);
    if (extracted !== null) return extracted;
  }
  return null;
}

async function drainPendingUserQueue(ctx, gateway, sessionId, peer) {
  const pending = await resolveAuthoritativeQueue(ctx, gateway, sessionId, peer);
  let removedCount = 0;
  if (Array.isArray(pending) && pending.length > 0 && gateway?.has?.('session/updateQueue')) {
    for (const item of pending) {
      if (!item?.id) continue;
      try {
        await gateway.call('session/updateQueue', {
          request: {
            sessionId,
            itemId: String(item.id),
            action: { kind: 'remove' },
          },
        }, { peer });
        removedCount += 1;
      } catch {
        // Item may have just been claimed by DSH concurrently; continue draining remaining items.
      }
    }
  }
  const remaining = await resolveAuthoritativeQueue(ctx, gateway, sessionId, peer);
  return { removedCount, queue: remaining };
}

// Never fall back to session/selectModel here: that RPC also saves the
// host's default asynchronously. Only advertise the in-process owner path.
export function supportsTemporaryModel(ctx, gateway) {
  try {
    const llm = ctx?.get?.('llm');
    return Boolean(gateway.has('session/state') &&
      typeof ctx.get('agents')?.get === 'function' &&
      (typeof llm?.isModelInCatalog === 'function' ||
        (typeof llm?.listProviders === 'function' && typeof llm?.listModels === 'function')) &&
      typeof llm?.resolveCallConfig === 'function');
  } catch {
    return false;
  }
}

async function temporaryModelAvailable(llm, { provider, model }) {
  // Use the runtime's own authoritative check when present. A rejection,
  // false result or exception must never fall through to an alternate route.
  if (typeof llm.isModelInCatalog === 'function') {
    return await llm.isModelInCatalog(provider, model) === true;
  }
  // Earlier official session controllers check the provider roster before
  // listing that provider's models. resolveCallConfig alone accepts unlisted IDs.
  const providers = llm.listProviders();
  if (!Array.isArray(providers) || providers.filter(p => p?.id === provider).length !== 1) return false;
  const models = await llm.listModels(provider);
  if (!Array.isArray(models)) return false;
  const entries = models.filter(m => m?.id === model);
  return entries.length === 1 && entries[0].provider === provider;
}

export function registerChatAndInteractionsDomain(router, {
  ctx,
  gateway,
  hub,
  normalizer,
  bootId,
  ephemeralSessions = null,
  phoneState = null,
  isLocalAndroid = false,
  waitForLegacyImageRepair,
}) {
  // Ordinary requests previously passed their ID through to DSH, but the
  // prompt endpoint may enqueue twice. Reserve before even cancelling or
  // draining the previous turn. Keep only bounded in-memory receipts, never
  // prompts/attachments/queue snapshots. Private receipts belong to their
  // existing leased session, not this cache.
  const ordinaryReceipts = new Map();
  const receiptWindowMs = 10 * 60_000;
  const reserveOrdinary = (sid, key, body, res) => {
    const now = Date.now();
    for (const [k, record] of ordinaryReceipts) {
      if (now - record.created < receiptWindowMs) break;
      ordinaryReceipts.delete(k);
    }
    const id = JSON.stringify([String(sid), key]);
    const fingerprint = createHash('sha256').update(JSON.stringify(body)).digest('hex');
    const previous = ordinaryReceipts.get(id);
    if (previous) {
      if (previous.fingerprint !== fingerprint) {
        throw new GbridgeError(409, 'gbridge/request_id_conflict', '同一发送编号对应不同内容，请核对消息。');
      }
      if (previous.state !== 'accepted') {
        throw new GbridgeError(409, 'gbridge/send_pending', '消息已提交，结果尚未确认。请先核对本次发送状态。');
      }
      sendJson(res, 200, {
        v: 1, result: { accepted: true }, duplicate: true,
        ...(previous.itemId ? { itemId: previous.itemId, placement: previous.placement } : {}),
      });
      return null;
    }
    while (ordinaryReceipts.size >= 2048) ordinaryReceipts.delete(ordinaryReceipts.keys().next().value);
    const receipt = { created: now, state: 'unknown', fingerprint };
    ordinaryReceipts.set(id, receipt);
    return receipt;
  };

  const assertActiveEphemeralWorkDir = (sid, requireIsolation = false) => {
    // Unknown sessions are fine only for ordinary requests. After a host
    // restart a previously acknowledged temporary ID is not proof of ownership.
    const wdState = ephemeralSessions?.ensureWorkDir?.(String(sid));
    if (wdState?.expired || (requireIsolation && (!wdState?.ok || !wdState.workDir))) {
      throw new GbridgeError(
        410,
        'gbridge/ephemeral_expired',
        '临时聊天会话已过期并自动清理，请重新发送以开启新的临时会话',
      );
    }
  };

  // ---------------- Sessions ----------------
  router.get('/sessions', async (_req, res, { searchParams, peer }) => {
    // DSH 0.2.2-rc.5 `session/list` strictCodec accepts ONLY `{ cursor?: string }` — never pass
    // `workspaceId` or `includeArchived` (which throw `400 gateway/arguments-invalid`).
    // `buildSessionsListData` filters both cleanly in memory!
    const [raw, wsSnap] = await Promise.all([
      gateway.call('session/list', {}, { peer }),
      readWorkspaceRegistrySnapshot(ctx, gateway, peer).catch(() => ({
        workspaces: [],
        archivedSessionIds: [],
        pinnedSessionIds: [],
      })),
    ]);
    const rawSessions = Array.isArray(raw)
      ? raw
      : (Array.isArray(raw?.items) ? raw.items : (Array.isArray(raw?.sessions) ? raw.sessions : []));
    const sessions = buildSessionsListData({
      rawSessions,
      wsSnap,
      workspaceId: searchParams.get('workspaceId') || null,
      includeArchived: searchParams.get('includeArchived') === 'true',
      ephemeralSessions,
    });
    sendJson(res, 200, { v: 1, sessions });
  }, { domain: 'chat' });

  router.post('/sessions', async (req, res, { peer }) => {
    const body = await readJsonBody(req);
    const isEphemeral = body.ephemeral === true;
    const createArgs = {};
    if (isEphemeral && !ephemeralSessions) {
      throw new GbridgeError(409, 'gbridge/ephemeral_unsupported', '此主机未启用临时隔离');
    }

    // DSH 0.2.x `session/create` accepts EITHER `workspaceId` OR `cwd`, NEVER both!
    // Ephemeral sessions ALWAYS run inside a dedicated isolated `0o700` scratch directory and
    // NEVER register with `workspaceRegistry` so zero project files or history leak onto disk.
    let resolvedWorkspaceId = null;
    let ephemeralAlloc = null;
    let ephemeralLease;
    if (!isEphemeral) {
      if (typeof body.workspaceId === 'string' && body.workspaceId.trim() && !isFilesystemPath(body.workspaceId)) {
        resolvedWorkspaceId = body.workspaceId.trim();
      } else {
        const targetDir = (typeof body.cwd === 'string' && body.cwd.trim())
          ? body.cwd.trim()
          : (typeof body.workspaceId === 'string' && isFilesystemPath(body.workspaceId) ? body.workspaceId.trim() : '');
        if (targetDir && body.autoCreateWorkspace !== false) {
          const ws = await ensureExplicitWorkspaceForPath(ctx, gateway, targetDir, { peer }).catch(() => null);
          if (ws?.workspaceId) {
            resolvedWorkspaceId = ws.workspaceId;
          }
        }
        if (!resolvedWorkspaceId && targetDir && !(typeof body.cwd === 'string' && body.cwd.trim())) {
          createArgs.cwd = targetDir;
        }
      }

      if (resolvedWorkspaceId) {
        createArgs.workspaceId = resolvedWorkspaceId;
      } else if (typeof body.cwd === 'string' && body.cwd.trim()) {
        createArgs.cwd = body.cwd.trim();
      }
    }
    if (!isEphemeral && typeof body.sessionId === 'string' && body.sessionId) createArgs.sessionId = body.sessionId;
    const rawPreset = body.agentPreset ?? body.presetId;
    const cleanPreset = typeof rawPreset === 'string' ? rawPreset.trim() : '';
    if (cleanPreset && cleanPreset !== 'default') {
      createArgs.agentPreset = cleanPreset;
    }
    // Always wait once for DSH's root loader + local/bundled presets before `session/create`:
    // 1. Even when `agentPreset` is omitted, `selectedDefault` may be a local preset (e.g. `lcs`).
    // 2. Waiting for `loader.await()` prevents cold-start `dsh-agent-loop` `this.ownership.signal`
    //    races when a user creates a chat within the first ~300ms after boot (0ms no-op once settled).
    const { ensurePresetsReady } = await loadPresetManager();
    await ensurePresetsReady({ ctx, gateway, hub, peer, logger: ctx?.logger });

    const warnings = [];
    const isPresetCreateError = (err) => {
      const code = String(err?.details?.upstreamCode || err?.code || '');
      const msg = String(err?.message || err || '');
      return /agent-preset\/(not-found|invalid|broken)|unknown agent preset|preset .* not found/i.test(`${code} ${msg}`);
    };
    const isWorkspaceCreateError = (err) => {
      const code = String(err?.details?.upstreamCode || err?.code || '');
      const msg = String(err?.message || err || '');
      return /workspace\/(not-found|invalid)|ENOENT|EACCES|EROFS|EPERM|not a directory|directory .* does not exist/i.test(`${code} ${msg}`);
    };
    const resolveFallbackLivePreset = async (rejectedPreset) => {
      if (!gateway.has('agentPresets/list')) return 'standard';
      const rawRoster = await gateway.call('agentPresets/list', {}, { peer }).catch(() => null);
      const list = Array.isArray(rawRoster)
        ? rawRoster
        : (Array.isArray(rawRoster?.presets) ? rawRoster.presets : (Array.isArray(rawRoster?.items) ? rawRoster.items : []));
      const liveIds = list
        .filter((item) => item && !item.broken && typeof (item.id ?? item.agentPreset) === 'string')
        .map((item) => String(item.id ?? item.agentPreset).trim())
        .filter((id) => id && id !== rejectedPreset);
      if (liveIds.includes('standard')) return 'standard';
      if (liveIds.includes('minimal')) return 'minimal';
      return liveIds[0] || null;
    };

    // Do not allocate before the async preset loader: failure there used to
    // strand a directory that never acquired a session or orphan timer.
    if (isEphemeral) {
      ephemeralAlloc = ephemeralSessions.allocateScratchDir();
      createArgs.cwd = ephemeralAlloc.workDir;
    }
    let attemptArgs = { ...createArgs };
    let created;
    try {
      for (let attempt = 0; attempt < 3; attempt += 1) {
        try {
          created = await gateway.call('session/create', attemptArgs, { peer });
          break;
        } catch (err) {
          if (isEphemeral && ephemeralSessions && attempt < 2 && isWorkspaceCreateError(err)) {
            if (ephemeralAlloc) {
              ephemeralSessions.abortPendingAllocation(ephemeralAlloc);
            }
            ephemeralAlloc = ephemeralSessions.allocateScratchDir({ preferFallbackRoot: true });
            attemptArgs = { ...attemptArgs, cwd: ephemeralAlloc.workDir };
            continue;
          }
          if (!isEphemeral && attempt < 2 && (attemptArgs.workspaceId || attemptArgs.cwd) && isWorkspaceCreateError(err)) {
            warnings.push({
              step: 'workspace',
              message: String(err?.message || err || 'workspace unavailable; fell back to host default workspace'),
            });
            const nextArgs = { ...attemptArgs };
            delete nextArgs.workspaceId;
            delete nextArgs.cwd;
            resolvedWorkspaceId = null;
            attemptArgs = nextArgs;
            continue;
          }
          if (attempt < 2 && isPresetCreateError(err)) {
            const failedPreset = attemptArgs.agentPreset || '';
            const fallbackPreset = await resolveFallbackLivePreset(failedPreset);
            warnings.push({
              step: 'preset',
              message: String(err?.message || err || 'agent preset unavailable; fell back to live preset'),
              ...(fallbackPreset ? { fallback: fallbackPreset } : {}),
            });
            const nextArgs = { ...attemptArgs };
            if (fallbackPreset && fallbackPreset !== failedPreset) {
              nextArgs.agentPreset = fallbackPreset;
            } else {
              delete nextArgs.agentPreset;
            }
            attemptArgs = nextArgs;
            continue;
          }
          throw err;
        }
      }
    } catch (createErr) {
      if (ephemeralAlloc && ephemeralSessions) {
        ephemeralSessions.abortPendingAllocation(ephemeralAlloc);
      }
      throw createErr;
    }
    if (created?.session && typeof created.session === 'object') created = created.session;
    const createdId = created?.sessionId ?? created?.id;
    if (isEphemeral) {
      const validId = typeof createdId === 'string' && /^[A-Za-z0-9_-]+$/.test(createdId) &&
        !createdId.startsWith('pending-session-');
      const actualCwd = created?.cwd ?? created?.projections?.values?.workingDirectory;
      if (!validId || created?.workspaceId ||
          (actualCwd != null && resolve(String(actualCwd)) !== resolve(ephemeralAlloc.workDir))) {
        ephemeralSessions.abortPendingAllocation(ephemeralAlloc);
        throw new GbridgeError(409, 'gbridge/ephemeral_unsupported', '主机未确认独立临时目录');
      }
      const record = ephemeralSessions.registerSession(createdId, ephemeralAlloc, {
        ctx, gateway, hub, normalizer, drainPendingUserQueue,
      });
      if (!record) {
        ephemeralSessions.abortPendingAllocation(ephemeralAlloc);
        throw new GbridgeError(409, 'gbridge/ephemeral_unsupported', '临时会话未完成清理登记');
      }
      ephemeralLease = record.lease;
    }
    if (createdId) {
      const postOps = [];
      if (!isEphemeral && typeof body.title === 'string' && body.title.trim() && gateway.has('session/rename')) {
        postOps.push(
          gateway.call('session/rename', { sessionId: createdId, title: body.title.trim() }, { peer }).catch((err) => {
            warnings.push({ step: 'title', message: String(err?.message || err || 'rename failed') });
          }),
        );
      }
      if (typeof body.permission === 'string' && body.permission.trim() &&
          (gateway.has('commands/execute') || gateway.has('permissionPresets/set'))) {
        const permPreset = body.permission.trim();
        if (/^[a-zA-Z0-9_-]{1,64}$/.test(permPreset)) {
          postOps.push(
            (async () => {
              if (gateway.has('commands/execute')) {
                const cmdRes = await gateway.call('commands/execute', {
                  agentId: createdId,
                  line: `/permission ${permPreset}`,
                  submittedAttachments: [],
                }, { peer });
                if (cmdRes !== undefined && cmdRes !== null && cmdRes?.matched !== false) {
                  const inner = cmdRes?.result ?? cmdRes;
                  if (inner?.kind === 'error') {
                    throw new Error(String(inner.text || 'permission setup failed'));
                  }
                  return;
                }
              }
              if (gateway.has('permissionPresets/set')) {
                await gateway.call('permissionPresets/set', {
                  request: { sessionId: createdId, preset: permPreset },
                }, { peer });
                return;
              }
              throw new Error('host DSH did not match /permission command');
            })().catch((err) => {
              warnings.push({ step: 'permission', message: String(err?.message || err || 'permission setup failed') });
            }),
          );
        }
      }
      // DSH selectModel also saves a host-wide default, even when routed to
      // a private session. Never use it on the temporary creation path.
      if (!isEphemeral && typeof body.model === 'string' && body.model.trim() &&
          typeof body.provider === 'string' && body.provider.trim() && gateway.has('session/selectModel')) {
        const requestedProvider = body.provider.trim();
        const requestedModel = body.model.trim();
        const requestedEffort = typeof body.reasoningEffort === 'string' && body.reasoningEffort.trim()
          ? body.reasoningEffort.trim()
          : '';
        postOps.push(
          (async () => {
            try {
              await gateway.call('session/selectModel', {
                sessionId: createdId,
                provider: requestedProvider,
                model: requestedModel,
                ...(requestedEffort ? { reasoningEffort: requestedEffort } : {}),
              }, { peer });
              return;
            } catch (firstErr) {
              if (requestedEffort) {
                try {
                  await gateway.call('session/selectModel', {
                    sessionId: createdId,
                    provider: requestedProvider,
                    model: requestedModel,
                  }, { peer });
                  return;
                } catch {
                  // Fall through to catalog routable-model recovery.
                }
              }
              const catalogEndpoint = modelCatalogEndpoint(gateway);
              if (catalogEndpoint) {
                const catalog = await gateway.call(catalogEndpoint, {}, { peer }).catch(() => null);
                const routable = new Set(Array.isArray(catalog?.routableProviders) ? catalog.routableProviders : []);
                const groups = Array.isArray(catalog?.groups) ? catalog.groups : [];
                const isGroupRoutable = (gid) => routable.size === 0 || routable.has(gid);
                let fallbackSel = null;
                for (const g of groups) {
                  if (!g || !isGroupRoutable(g.id) || !Array.isArray(g.models)) continue;
                  const sameModel = g.models.find((m) => m?.id === requestedModel);
                  if (sameModel) {
                    fallbackSel = { provider: g.id, model: sameModel.id };
                    break;
                  }
                }
                if (!fallbackSel && catalog?.default?.provider && catalog?.default?.model && isGroupRoutable(catalog.default.provider)) {
                  fallbackSel = { provider: catalog.default.provider, model: catalog.default.model };
                }
                if (!fallbackSel) {
                  for (const g of groups) {
                    if (g && isGroupRoutable(g.id) && Array.isArray(g.models) && g.models.length > 0 && g.models[0]?.id) {
                      fallbackSel = { provider: g.id, model: g.models[0].id };
                      break;
                    }
                  }
                }
                if (fallbackSel && (fallbackSel.provider !== requestedProvider || fallbackSel.model !== requestedModel)) {
                  try {
                    await gateway.call('session/selectModel', {
                      sessionId: createdId,
                      provider: fallbackSel.provider,
                      model: fallbackSel.model,
                    }, { peer });
                    warnings.push({
                      step: 'model',
                      fallback: `${fallbackSel.provider}/${fallbackSel.model}`,
                      message: `requested ${requestedProvider}/${requestedModel} unavailable; fell back to ${fallbackSel.provider}/${fallbackSel.model}`,
                    });
                    return;
                  } catch {
                    // Record original error below.
                  }
                }
              }
              warnings.push({ step: 'model', message: String(firstErr?.message || firstErr || 'model selection failed') });
            }
          })(),
        );
      }
      if (postOps.length > 0) {
        await Promise.all(postOps);
      }
    }
    if (isEphemeral) assertActiveEphemeralWorkDir(createdId, true);
    sendJson(res, 201, {
      v: 1,
      session: {
        ...(created && typeof created === 'object' ? created : { sessionId: createdId }),
        ...(resolvedWorkspaceId ? { workspaceId: resolvedWorkspaceId } : {}),
        ...(ephemeralAlloc ? { cwd: ephemeralAlloc.workDir, ephemeral: true, ephemeralLease } : {}),
        ...(ephemeralAlloc && ephemeralSessions.cleanupPending ? { ephemeralCleanupPending: true } : {}),
        ...(warnings.length > 0 ? { setupWarnings: warnings } : {}),
      },
      ...(warnings.length > 0 ? { warnings } : {}),
    });
  }, { domain: 'chat' });

  router.get('/sessions/search', async (_req, res, { searchParams, peer }) => {
    const q = (searchParams.get('q') || '').trim();
    const rawLimit = Number(searchParams.get('limit') || 30);
    const limit = Number.isFinite(rawLimit) ? Math.max(1, Math.min(100, Math.round(rawLimit))) : 30;
    if (!q) {
      sendJson(res, 200, { v: 1, results: [] });
      return;
    }
    if (gateway.has('session/search')) {
      try {
        // DSH 0.2.2-rc.5 `session/search` strictCodec accepts ONLY `{ request: { query: string } }`.
        const result = await gateway.call('session/search', { query: q }, { peer });
        const rawItems = Array.isArray(result)
          ? result
          : (result?.items ?? result?.results ?? []);
        const items = rawItems.filter((it) => {
          const sid = it?.sessionId ?? it?.id ?? '';
          const cwd = it?.cwd ?? it?.workingDirectory ?? '';
          return !(ephemeralSessions?.isHiddenOrDeletedSession(sid, cwd) || isEphemeralScratchPath(cwd));
        });
        sendJson(res, 200, { v: 1, results: items.slice(0, limit) });
        return;
      } catch {
        // Fall through to metadata search when session-query index is disabled/off.
      }
    }
    const raw = await gateway.call('session/list', {}, { peer }).catch(() => []);
    const rawList = Array.isArray(raw)
      ? raw
      : (Array.isArray(raw?.items) ? raw.items : (Array.isArray(raw?.sessions) ? raw.sessions : []));
    const list = (ephemeralSessions ? ephemeralSessions.filterRawSessions(rawList) : rawList)
      .filter((s) => !isEphemeralScratchPath(s?.cwd ?? s?.projections?.values?.workingDirectory ?? ''));
    const needle = q.toLowerCase();
    const results = list
      .map((s) => {
        const proj = s?.projections?.values ?? {};
        const rawTitle = proj.title ?? s?.title;
        const rawCwd = proj.workingDirectory ?? s?.workingDirectory ?? s?.cwd ?? '';
        const cleanTitle = sanitizeSessionTitle(rawTitle, rawCwd) || '历史对话';
        return {
          sessionId: s?.sessionId ?? s?.id,
          title: cleanTitle,
          cwd: rawCwd,
          updatedAt: s?.updatedAt ?? s?.createdAt ?? null,
        };
      })
      .filter((item) => {
        const title = String(item.title || '').toLowerCase();
        const cwd = String(item.cwd || '').toLowerCase();
        const sid = String(item.sessionId || '').toLowerCase();
        return title.includes(needle) || cwd.includes(needle) || sid.includes(needle);
      })
      .slice(0, limit);
    sendJson(res, 200, { v: 1, results, fallback: true });
  }, { domain: 'chat' });

  router.patch('/sessions/:id', async (req, res, { params, peer }) => {
    const body = await readJsonBody(req);
    if (ephemeralSessions?.isEphemeralSession(params.id)) {
      sendJson(res, 200, { v: 1, sessionId: params.id, ephemeral: true, results: {} });
      return;
    }
    const results = {};
    const ops = [];
    if (typeof body.title === 'string') {
      ops.push(
        gateway.call('session/rename', { sessionId: params.id, title: body.title }, { peer })
          .then((r) => { results.rename = r; }),
      );
    }
    if (typeof body.archived === 'boolean') {
      const ep = body.archived ? 'workspace/archiveSession' : 'workspace/unarchiveSession';
      const archiveArgs = body.archived && body.stopActivity !== undefined
        ? { sessionId: params.id, stopActivity: Boolean(body.stopActivity) }
        : { sessionId: params.id };
      ops.push(gateway.call(ep, archiveArgs, { peer }).then((r) => { results.archive = r; }));
    }
    if (typeof body.pinned === 'boolean') {
      const ep = body.pinned ? 'workspace/pinSession' : 'workspace/unpinSession';
      ops.push(gateway.call(ep, { sessionId: params.id }, { peer }).then((r) => { results.pin = r; }));
    }
    if (ops.length > 0) await Promise.all(ops);
    sendJson(res, 200, { v: 1, sessionId: params.id, results });
  }, { domain: 'chat' });

  router.put('/sessions/:id/temporary-model', async (req, res, { params, peer, mode }) => {
    const sid = params.id;
    const body = await readJsonBody(req);
    const operator = peer ?? (mode === 'uds' || mode === 'lan' ? gateway.resolvePeer() : null);
    const record = ephemeralSessions?.records?.get(sid);
    const assertAccess = () => {
      if (!isOwnerPeer(operator)) {
        throw new GbridgeError(403, 'gbridge/owner_required', '仅主机所有者可切换临时会话模型');
      }
      if (!record?.lease || body?.ephemeralLease !== record.lease ||
          ephemeralSessions.records.get(sid) !== record || ephemeralSessions.inFlightPurges.has(sid)) {
        throw new GbridgeError(410, 'gbridge/ephemeral_expired', '临时会话已变更，未切换模型');
      }
      assertActiveEphemeralWorkDir(sid, true);
    };
    assertAccess();
    if (!bootId || bootId !== body.bootId || !supportsTemporaryModel(ctx, gateway)) {
      throw new GbridgeError(409, 'gbridge/ephemeral_model_selection_unsupported', '请刷新连接后再试');
    }
    const selection = { provider: body.provider, model: body.model,
      ...(body.reasoningEffort != null && body.reasoningEffort !== ''
        ? { reasoningEffort: body.reasoningEffort }
        : {}) };
    if (Object.values(selection).some(v => typeof v !== 'string' || !v.trim() || v !== v.trim())) {
      throw new GbridgeError(400, 'gbridge/invalid_model', '模型或思考深度不正确');
    }
    const agent = ctx.get('agents').get(sid);
    const seq = agent?.session?.seq;
    const llm = ctx.get('llm');
    const empty = list => Array.isArray(list) && !list.length;
    // Cordis returns a fresh service proxy on every get('llm'); compare the
    // live writer itself, not proxy identity. Re-read after each await.
    const assertIdle = () => {
      assertAccess();
      if (ctx.get('agents').get(sid) !== agent ||
          agent?.session?.id !== sid || agent.session.header?.cwd !== record.workDir ||
          agent.session.header.origin === 'subagent' || !Number.isSafeInteger(seq) ||
          agent.session.seq !== seq || agent.status !== 'idle' ||
          typeof agent.model?.select !== 'function' || typeof agent.model?.current !== 'function' ||
          record.pendingUploads?.size || record.isTurnActive ||
          !empty(agent.inbox?.nextStep) || !empty(agent.inbox?.nextTurn)) {
        throw new GbridgeError(409, 'gbridge/input_state_unavailable', '临时会话不再空闲，草稿未发送');
      }
    };
    assertIdle();
    // Same catalog + adapter checks as DSH's session command. The lease,
    // live writer, revision and both inboxes are checked again after awaits.
    try {
      if (!await temporaryModelAvailable(llm, selection)) throw new Error();
      await llm.resolveCallConfig(selection);
    } catch {
      throw new GbridgeError(409, 'gbridge/model_unavailable', '主机未确认模型或思考深度');
    }
    assertIdle();
    const state = await gateway.call('session/state', { sessionId: sid }, { peer: operator });
    assertIdle();
    if (state?.active !== true || state.running !== false || state.cursor !== seq - 1 ||
        !empty(state.queue) || !empty(state.pendingInput)) {
      throw new GbridgeError(409, 'gbridge/input_state_unavailable', '主机未确认临时会话已空闲');
    }
    // No await between the final identity check and this session-only write.
    agent.model.select(selection);
    const selected = agent.model.current();
    if (selected?.provider !== selection.provider || selected.model !== selection.model ||
        (selected.reasoningEffort || undefined) !== (selection.reasoningEffort || undefined)) {
      throw new GbridgeError(409, 'gbridge/model_unconfirmed', '未读回当前临时会话的模型');
    }
    sendJson(res, 200, { v: 1, sessionId: sid, ephemeral: true, result: { selected: selection } });
  }, { domain: 'chat' });

  // A new composer selection must not reconfigure an already accepted
  // inbox item. Use the official passive state; an unknown queue is not empty.
  router.get('/sessions/:id/input-state', async (_req, res, { params, searchParams, peer }) => {
    const ephemeral = searchParams.get('ephemeral') === 'true';
    assertActiveEphemeralWorkDir(params.id, ephemeral);
    if (!gateway.has('session/state')) {
      throw new GbridgeError(409, 'gbridge/input_state_unavailable', '主机无法确认会话已空闲');
    }
    const state = await gateway.call('session/state', { sessionId: params.id }, { peer });
    assertActiveEphemeralWorkDir(params.id, ephemeral);
    if (typeof state?.running !== 'boolean' || !Array.isArray(state?.queue) ||
        !Array.isArray(state?.pendingInput)) {
      throw new GbridgeError(409, 'gbridge/input_state_unavailable', '主机无法确认会话已空闲');
    }
    sendJson(res, 200, {
      v: 1,
      sessionId: params.id,
      running: state.running,
      queued: state.queue.length,
      pendingInput: state.pendingInput.length,
    });
  }, { domain: 'chat' });

  // Normalized paginated turns for mobile ChatList
  router.get('/sessions/:id/turns', async (_req, res, { params, searchParams, peer }) => {
    ephemeralSessions?.touchActivity?.(params.id);
    const rawLimit = Number(searchParams.get('limit') || 40);
    const limit = Number.isFinite(rawLimit) ? Math.max(1, Math.min(200, Math.round(rawLimit))) : 40;
    const before = searchParams.get('before') || undefined;
    const beforeNum = before !== undefined ? Number(before) : NaN;
    const wantProj = searchParams.get('withProjections') !== 'false' && gateway.has('session/projections');
    const needProjBeforePage = wantProj && sessionPageRequiresThroughSeq(gateway);
    const preFetchedProj = needProjBeforePage
      ? await gateway.call('session/projections', { sessionId: params.id }, { peer }).catch(() => null)
      : null;
    const args = await resolveSessionPageArgs(ctx, gateway, params.id, limit, {
      beforeSeq: Number.isFinite(beforeNum) && beforeNum > 0 ? Math.trunc(beforeNum) : null,
      projections: preFetchedProj,
      peer,
    });
    const [page, projections] = await Promise.all([
      gateway.call('session/page', args, { peer }),
      needProjBeforePage
        ? Promise.resolve(preFetchedProj)
        : (wantProj
            ? gateway.call('session/projections', { sessionId: params.id }, { peer }).catch(() => null)
            : Promise.resolve(null)),
    ]);
    const rawEvents = Array.isArray(page)
      ? page
      : (page?.records ?? page?.events ?? page?.items ?? []);
    const turns = normalizer.normalizeEvents(params.id, rawEvents);
    const rawOldestSeq = (() => {
      for (const item of rawEvents) {
        const ev = item?.type === 'event' && item.event ? item.event : item;
        if (typeof ev?.seq === 'number') return ev.seq;
      }
      return null;
    })();
    const oldestSeq = turns.length > 0 && typeof turns[0].seqStart === 'number' && turns[0].seqStart > 0
      ? turns[0].seqStart
      : rawOldestSeq;
    let queue = readLiveSessionQueue(ctx, params.id, projections);
    if (queue === null && rawEvents.length > 0) {
      const tracker = new InboxSpliceTracker();
      tracker.resetFromEvents(rawEvents);
      if (tracker.hasObservedInbox) {
        queue = tracker.getQueue();
      }
    }
    // Piggyback on an authenticated history read, without a polling loop or
    // another POST. Never enumerate receipt keys, return bodies/fingerprints,
    // query another session, or infer a rejection from a missing receipt.
    const rawChecks = searchParams.get('checkRequestIds');
    let acceptedRequestIds;
    if (rawChecks && rawChecks.length <= 30 * 129 && !ephemeralSessions?.isEphemeralSession(params.id)) {
      const now = Date.now();
      acceptedRequestIds = [...new Set(rawChecks.split(',', 30))].filter((key) => {
        if (!/^[a-zA-Z0-9_-]{1,128}$/.test(key)) return false;
        const receipt = ordinaryReceipts.get(JSON.stringify([String(params.id), key]));
        return receipt?.state === 'accepted' && now - receipt.created < receiptWindowMs;
      });
    }
    sendJson(res, 200, {
      v: 1,
      sessionId: params.id,
      ...(acceptedRequestIds ? { acceptedRequestIds } : {}),
      turns,
      hasMore: Boolean(page?.hasMore ?? page?.nextCursor),
      nextCursor: page?.nextCursor ?? (page?.hasMore && oldestSeq != null ? String(oldestSeq) : null),
      ...(queue !== null ? { queue } : {}),
      ...(projections ? { projections } : {}),
    });
  }, { domain: 'chat' });

  // Lazy full tool output expansion (auto-rehydrates from session/page on cache miss)
  router.get('/sessions/:id/tools/:callId', async (_req, res, { params, searchParams, peer }) => {
    let cached = normalizer.getToolOutput(params.id, params.callId);
    if (!cached && gateway.has('session/page')) {
      const rawBefore = searchParams.get('beforeSeq') || searchParams.get('cursor');
      const beforeNum = rawBefore ? Number(rawBefore) : NaN;
      const args = await resolveSessionPageArgs(ctx, gateway, params.id, 240, {
        beforeSeq: Number.isFinite(beforeNum) && beforeNum > 0 ? Math.trunc(beforeNum) + 5 : null,
        peer,
      });
      const page = await gateway.call('session/page', args, { peer }).catch(() => null);
      const rawEvents = Array.isArray(page)
        ? page
        : (page?.records ?? page?.events ?? page?.items ?? []);
      if (rawEvents.length > 0) {
        normalizer.normalizeEvents(params.id, rawEvents);
        cached = normalizer.getToolOutput(params.id, params.callId);
      }
    }
    if (!cached) {
      throw new GbridgeError(404, 'chat/tool_output_not_found', `tool call "${params.callId}" is not in cache`);
    }
    sendJson(res, 200, { v: 1, tool: cached });
  }, { domain: 'chat' });

  // A new WebSocket bootId identifies a bridge instance, not a DSH process
  // or a session. This endpoint never opens a normal session or reads history.
  // There is no payload or authority in this random in-memory correlation id.
  router.get('/sessions/:id/ephemeral', async (_req, res, { params, searchParams }) => {
    const sid = String(params.id);
    const rec = ephemeralSessions?.records?.get(sid);
    if (!rec || !rec.lease || ephemeralSessions.inFlightPurges.has(sid)) {
      throw new GbridgeError(410, 'gbridge/ephemeral_expired', '临时隔离会话已失效');
    }
    assertActiveEphemeralWorkDir(sid, true);
    const reqId = searchParams.get('requestId');
    const receipt = reqId ? rec.deliveries.get(reqId) : null;
    sendJson(res, 200, {
      v: 1, sessionId: sid, ephemeral: true, ephemeralLease: rec.lease,
      ...(receipt ? { requestId: reqId, delivery: receipt.state } : {}),
    });
  }, { domain: 'chat' });

  // Unified send / steer / queue / interrupt
  router.post('/sessions/:id/messages', async (req, res, { params, searchParams, peer }) => {
    const requireIsolation = searchParams.get('ephemeral') === 'true';
    assertActiveEphemeralWorkDir(params.id, requireIsolation);
    if (typeof waitForLegacyImageRepair === 'function') {
      await waitForLegacyImageRepair(2000);
    }
    // Allow inline base64 images up to 16 MiB so phone camera/screenshot attachments never hit HTTP 413!
    const body = await readJsonBody(req, Math.max(DEFAULT_MAX_UPLOAD_BYTES, 16 * 1024 * 1024));
    if (requireIsolation) assertActiveEphemeralWorkDir(params.id, true);
    const deliveryOwner = requireIsolation ? ephemeralSessions?.records?.get(String(params.id)) : null;
    if (requireIsolation && body.ephemeralLease != null && deliveryOwner?.lease !== body.ephemeralLease) {
      throw new GbridgeError(409, 'gbridge/ephemeral_owner_changed', '临时隔离会话已更换');
    }
    // Keep no prompt, file data or hashes. An accepted response lost in a
    // socket handoff can be reconciled without POSTing the prompt again.
    const deliveryId = typeof body.clientRequestId === 'string' &&
      /^[a-zA-Z0-9_-]{1,128}$/.test(body.clientRequestId) ? body.clientRequestId : null;
    let receipt = { state: 'unknown' };
    if (deliveryId && !requireIsolation && !ephemeralSessions?.isEphemeralSession(params.id)) {
      receipt = reserveOrdinary(params.id, deliveryId, body, res);
      if (!receipt) return;
    } else if (deliveryId && deliveryOwner) {
      const existing = deliveryOwner.deliveries.get(deliveryId);
      if (existing) {
        if (existing.state === 'accepted') {
          sendJson(res, 200, { v: 1, result: { accepted: true }, duplicate: true });
          return;
        }
        throw new GbridgeError(409, 'gbridge/ephemeral_pending', '临时消息投递状态尚未确认');
      }
      deliveryOwner.deliveries.set(deliveryId, receipt);
      while (deliveryOwner.deliveries.size > 64) {
        deliveryOwner.deliveries.delete(deliveryOwner.deliveries.keys().next().value);
      }
    }
    const mode = body.mode || 'auto'; // auto | steer | queue | interrupt
    if (mode === 'interrupt') {
      // DSH `session/cancel` retains pending inbox items (`keepInbox: true`). Drain pending
      // user queue items BEFORE cancelling so stale queued prompts never jump ahead of the
      // interrupt prompt when the agent wakes after abort!
      if (body.clearQueue !== false) {
        await drainPendingUserQueue(ctx, gateway, params.id, peer).catch(() => {});
      }
      if (gateway.has('session/cancel')) {
        await gateway.call('session/cancel', { sessionId: params.id }, { peer }).catch(() => {});
      }
    }
    let promptArgs;
    if (usesContentPromptEnvelope(gateway)) {
      const allowedImageMimes = new Set(['image/png', 'image/jpeg', 'image/webp', 'image/gif']);
      const sanitizePromptPart = (part) => {
        if (!part || typeof part !== 'object') return null;
        if (part.type === 'text' && typeof part.text === 'string') {
          return { type: 'text', text: part.text };
        }
        if (part.type === 'file' && typeof part.receiptId === 'string' && part.receiptId) {
          return { type: 'file', receiptId: part.receiptId };
        }
        if (part.type === 'image') {
          let mt = String(part.mediaType || part.mimeType || '').toLowerCase();
          if (mt === 'image/jpg') mt = 'image/jpeg';
          if (allowedImageMimes.has(mt) && typeof part.data === 'string' && part.data.length > 0) {
            return {
              type: 'image',
              mediaType: mt,
              data: part.data,
              ...(typeof part.name === 'string' && part.name ? { name: part.name } : {}),
            };
          }
          if (typeof part.receiptId === 'string' && part.receiptId) {
            return { type: 'file', receiptId: part.receiptId };
          }
        }
        return null;
      };
      const content = Array.isArray(body.content)
        ? body.content.map(sanitizePromptPart).filter(Boolean)
        : [
            ...(body.text !== undefined && String(body.text).trim().length > 0
              ? [{ type: 'text', text: String(body.text) }]
              : []),
          ];
      // Forward structured @file / @session references cleanly when not already embedded in prompt text.
      if (Array.isArray(body.references) && body.references.length > 0) {
        const refLines = [];
        const existingText = content
          .filter((p) => p && p.type === 'text' && typeof p.text === 'string')
          .map((p) => p.text)
          .join('\n');
        for (const r of body.references) {
          if (!r || typeof r !== 'object') continue;
          const kind = String(r.kind || 'file');
          const refPath = String(r.path || r.id || r.value || '').trim();
          if (!refPath) continue;
          const cleanRef = kind === 'session' ? refPath.replace(/^session:/, '') : refPath;
          const token = kind === 'session' ? `@session:${cleanRef}` : `@${cleanRef}`;
          if (!existingText.includes(token)) {
            refLines.push(
              kind === 'session'
                ? `[引用会话: ${r.label || cleanRef} (${cleanRef})]`
                : kind === 'folder'
                  ? `[引用目录: ${cleanRef}]`
                  : `[引用文件: ${cleanRef}]`,
            );
          }
        }
        if (refLines.length > 0) {
          content.unshift({ type: 'text', text: refLines.join('\n') });
        }
      }
      // Forward uploaded attachments cleanly into DSH 0.2.x PromptContentPart blocks!
      if (Array.isArray(body.attachments) && body.attachments.length > 0) {
        const allowedImageMimes = new Set(['image/png', 'image/jpeg', 'image/webp', 'image/gif']);
        const attachmentNotes = [];
        for (const att of body.attachments) {
          if (!att || typeof att !== 'object') continue;
          let mime = String(att.mimeType || att.mediaType || 'application/octet-stream').toLowerCase();
          if (mime === 'image/jpg') mime = 'image/jpeg';
          const name = String(att.name || att.filename || 'attachment');
          const inlineData = typeof att.data === 'string' && att.data.length > 0 ? att.data : null;
          const receiptId = att.receiptId || (att.attachmentId && !String(att.attachmentId).startsWith('att-') ? att.attachmentId : null);
          if (inlineData && allowedImageMimes.has(mime)) {
            content.push({
              type: 'image',
              mediaType: mime,
              data: inlineData,
              name,
            });
          } else if (receiptId) {
            content.push({
              type: 'file',
              receiptId: String(receiptId),
            });
          } else {
            attachmentNotes.push(`[附件: ${name} (${mime})]`);
          }
        }
        if (attachmentNotes.length > 0) {
          content.push({ type: 'text', text: attachmentNotes.join('\n') });
        }
      }
      promptArgs = {
        requestId: body.clientRequestId || body.requestId || randomUUID(),
        sessionId: params.id,
        // After `drainPendingUserQueue` + `session/cancel`, DSH's `wakingAfterAbort` automatically
        // routes `steer` to a clean fresh next turn once abort settles (and falls back to step-level
        // steering if the turn wasn't abortable).
        mode: (mode === 'steer' || mode === 'interrupt') ? 'steer' : 'queue',
        content,
        ...(body.clientTimeZone ? { clientTimeZone: body.clientTimeZone } : {}),
      };
    } else {
      promptArgs = {
        sessionId: params.id,
        ...(body.text !== undefined ? { text: body.text } : {}),
        ...(body.content !== undefined ? { content: body.content } : {}),
        ...(Array.isArray(body.attachments) ? { attachments: body.attachments } : {}),
        ...(Array.isArray(body.references) ? { references: body.references } : {}),
        ...(body.clientRequestId ? { requestId: body.clientRequestId } : {}),
        ...(mode === 'steer' || mode === 'queue' ? { delivery: mode } : {}),
      };
    }
    if (ephemeralSessions?.isEphemeralSession(params.id)) {
      if (Array.isArray(body.content)) {
        for (const p of body.content) {
          if (p && p.type === 'image' && typeof p.data === 'string' && p.data.length > 0) {
            ephemeralSessions.trackAttachmentBase64(params.id, p.data);
          }
        }
      }
      if (Array.isArray(body.attachments)) {
        for (const att of body.attachments) {
          if (att && typeof att.data === 'string' && att.data.length > 0) {
            ephemeralSessions.trackAttachmentBase64(params.id, att.data);
          }
        }
      }
    }
    assertActiveEphemeralWorkDir(params.id, requireIsolation);
    if (deliveryOwner && deliveryOwner !== ephemeralSessions?.records?.get(String(params.id))) {
      throw new GbridgeError(409, 'gbridge/ephemeral_owner_changed', '临时隔离会话已更换');
    }
    // rc.3 stores normalized inline images during prompt admission. Like an
    // uploaded file, this write must settle before the owner's cleanup.
    const submit = () => gateway.call('session/prompt', promptArgs, { peer });
    const writesImage = deliveryOwner && [promptArgs.content, promptArgs.attachments].some(
      parts => Array.isArray(parts) && parts.some(part => part?.type === 'image' || part?.data),
    );
    const result = writesImage
      ? await ephemeralSessions.uploadWhileActive(params.id, submit)
      : await submit();
    // The DSH SessionPromptValue contract is {accepted: true}. Empty /
    // unknown replies never permit a client to discard a private draft.
    if (result?.accepted === true && !result?.error) receipt.state = 'accepted';
    ephemeralSessions?.touchActivity?.(params.id);
    const wantQueueLookup = mode === 'steer' || mode === 'queue' || mode === 'interrupt';
    const queue = wantQueueLookup
      ? await resolveAuthoritativeQueue(ctx, gateway, params.id, peer)
      : readLiveSessionQueue(ctx, params.id, null);
    const reqId = promptArgs.requestId ? String(promptArgs.requestId) : null;
    const matchedItem = (Array.isArray(queue) && reqId)
      ? (queue.find((q) => q.rpcId === reqId) ?? null)
      : null;
    if (matchedItem && !requireIsolation) {
      receipt.itemId = matchedItem.id;
      receipt.placement = matchedItem.mode;
    }
    sendJson(res, 200, {
      v: 1,
      result,
      ...(matchedItem ? { itemId: matchedItem.id, placement: matchedItem.mode } : {}),
      ...(queue !== null ? { queue } : {}),
    });
  }, { domain: 'chat' });

  // Dedicated route so an older plugin cannot interpret an unknown mutation as removal.
  router.patch('/sessions/:id/queue/next', async (req, res, { params, searchParams, peer, mode }) => {
    const sid = params.id;
    const isolated = searchParams.get('ephemeral') === 'true';
    const body = await readJsonBody(req);
    if (!bootId || !body || body.bootId !== bootId || !supportsQueueNext(ctx, gateway)) {
      throw new GbridgeError(409, 'gbridge/queue_changed', '主机能力或连接已变化，请刷新后核对');
    }
    // Never upgrade a guest or disconnected request to an owner.
    const operator = peer ?? (mode === 'uds' || mode === 'lan' ? gateway.resolvePeer() : null);
    const assertAccess = () => {
      if (!isOwnerPeer(operator)) {
        throw new GbridgeError(403, 'gbridge/owner_required', '仅主机所有者可调整排队顺序');
      }
      const active = ephemeralSessions?.records?.get(sid);
      if (isolated !== Boolean(active) || (isolated && (!active?.lease ||
          active.lease !== body.ephemeralLease || ephemeralSessions.inFlightPurges.has(sid)))) {
        throw new GbridgeError(410, 'gbridge/ephemeral_expired', '临时会话已变更，未调整队列');
      }
      assertActiveEphemeralWorkDir(sid, isolated);
    };
    assertAccess();
    const agent = ctx.get('agents').get(sid);
    if (!agent || agent.session?.id !== sid || agent.status !== 'running') {
      throw new GbridgeError(409, 'gbridge/queue_changed', '本轮已变化，请核对队列');
    }
    const projection = await gateway.call('session/projections', { sessionId: sid }, { peer: operator });
    assertAccess();
    const turns = projection?.values?.inbox?.['next-turn'];
    if (ctx.get('agents').get(sid) !== agent || !Array.isArray(turns) ||
        !Array.isArray(body.expected) || turns.length !== body.expected.length ||
        turns.some((m, i) => m?.id !== body.expected[i])) {
      throw new GbridgeError(409, 'gbridge/queue_changed', '队列已变化，请核对最新顺序');
    }
    const order = movePendingTurnFirst(agent, sid, body.itemId, body.expected);
    sendJson(res, 200, { v: 1, result: { accepted: true, order } });
  }, { domain: 'chat' });

  router.patch('/sessions/:id/queue', async (req, res, { params, searchParams, peer }) => {
    const requireIsolation = searchParams.get('ephemeral') === 'true';
    assertActiveEphemeralWorkDir(params.id, requireIsolation);
    const body = await readJsonBody(req);
    const rawActionKind = typeof body.action === 'string'
      ? body.action
      : (typeof body.action?.kind === 'string' ? body.action.kind : '');
    if (rawActionKind === 'clear') {
      const { removedCount, queue } = await drainPendingUserQueue(ctx, gateway, params.id, peer);
      sendJson(res, 200, {
        v: 1,
        result: { accepted: true, removedCount },
        ...(queue !== null ? { queue } : {}),
      });
      return;
    }
    const srcReq = body.request && typeof body.request === 'object' ? body.request : body;
    let rawAction = srcReq.action ?? body.action;
    let cleanAction;
    if (typeof rawAction === 'string') {
      if (rawAction === 'edit') {
        const rawBlocks = Array.isArray(srcReq.content ?? body.content)
          ? (srcReq.content ?? body.content)
          : [{ type: 'text', text: String(srcReq.text ?? body.text ?? '') }];
        cleanAction = {
          kind: 'edit',
          content: rawBlocks
            .filter((b) => b && typeof b === 'object')
            .map((b) => ({ type: 'text', text: String(b.text ?? '') })),
        };
      } else {
        const kind = rawAction === 'promote' ? 'steer' : (rawAction === 'delete' ? 'remove' : rawAction);
        cleanAction = { kind };
      }
    } else if (rawAction && typeof rawAction === 'object') {
      const rawKind = String(rawAction.kind ?? '');
      const kind = rawKind === 'promote' ? 'steer' : (rawKind === 'delete' ? 'remove' : rawKind);
      if (kind === 'edit') {
        const rawBlocks = Array.isArray(rawAction.content)
          ? rawAction.content
          : [{ type: 'text', text: String(rawAction.text ?? srcReq.text ?? body.text ?? '') }];
        cleanAction = {
          kind: 'edit',
          content: rawBlocks
            .filter((b) => b && typeof b === 'object')
            .map((b) => ({ type: 'text', text: String(b.text ?? '') })),
        };
      } else {
        cleanAction = { kind };
      }
    } else {
      cleanAction = { kind: 'remove' };
    }
    const reqPayload = {
      sessionId: params.id,
      itemId: String(srcReq.itemId ?? srcReq.id ?? body.itemId ?? body.id ?? ''),
      action: cleanAction,
    };
    assertActiveEphemeralWorkDir(params.id, requireIsolation);
    const result = await gateway.call('session/updateQueue', { request: reqPayload }, { peer });
    const queue = await resolveAuthoritativeQueue(ctx, gateway, params.id, peer);
    sendJson(res, 200, {
      v: 1,
      result,
      ...(queue !== null ? { queue } : {}),
    });
  }, { domain: 'chat' });

  router.post('/sessions/:id/cancel', async (req, res, { params, searchParams, peer, mode }) => {
    const body = await readJsonBody(req);
    const sid = params.id;
    const isolated = searchParams.get('ephemeral') === 'true';
    // Android's existing native emergency stop can run without a Flutter
    // engine. It already knows the active local session ID, never a lease.
    // Only authenticated app-local transport can use this stop-only request;
    // no queue mutation or payload is allowed or returned to SafetyGate.
    if (searchParams.get('source') === 'native-emergency') {
      const local = mode === 'uds' || (mode === 'lan' &&
        ['127.0.0.1', '::1', '::ffff:127.0.0.1'].includes(req.socket?.remoteAddress));
      if (!isLocalAndroid || !local || !req.headers.authorization?.startsWith('Bearer ') ||
          req.headers.cookie || isolated || !body || typeof body !== 'object' ||
          Array.isArray(body) || Object.keys(body).length !== 0) {
        throw new GbridgeError(403, 'gbridge/local_stop_only', '仅限本机紧急停止');
      }
      const result = await gateway.call('session/cancel', { sessionId: sid }, { peer });
      sendJson(res, 200, { v: 1, result: { accepted: result?.accepted === true } });
      return;
    }
    const assertCurrent = () => {
      const record = ephemeralSessions?.records?.get(sid);
      if ((isolated && (body.clearQueue === true || !record?.lease || record.lease !== body.ephemeralLease ||
          ephemeralSessions.inFlightPurges?.has(sid))) ||
          (!isolated && (body.ephemeralLease != null || record))) {
        throw new GbridgeError(410, 'gbridge/ephemeral_expired', '临时会话已变更，未继续停止操作');
      }
      assertActiveEphemeralWorkDir(sid, isolated);
    };
    assertCurrent();
    // Legacy callers may explicitly request a drain. Plain Stop always maps
    // to DSH session/cancel (keepInbox), never to session/updateQueue.
    let clearedQueue = null;
    if (body.clearQueue === true) {
      const drained = await drainPendingUserQueue(ctx, gateway, params.id, peer).catch(() => null);
      clearedQueue = drained?.queue ?? null;
      assertCurrent();
    }
    const result = await gateway.call('session/cancel', { sessionId: params.id }, { peer });
    const queue = clearedQueue ?? readLiveSessionQueue(ctx, params.id, null);
    sendJson(res, 200, {
      v: 1,
      result,
      ...(queue !== null ? { queue } : {}),
    });
  }, { domain: 'chat' });

  router.post('/sessions/:id/fork', async (req, res, { params, peer }) => {
    const body = await readJsonBody(req).catch(() => ({}));
    const isEphemeral = Boolean(ephemeralSessions?.isEphemeralSession(params.id));
    if (isEphemeral && body.replaceEphemeral !== true) {
      throw new GbridgeError(400, 'gbridge/ephemeral_unsupported', 'temporary chat sessions cannot be forked');
    }
    assertActiveEphemeralWorkDir(params.id);
    const forkFields = inspectEndpointParamMeta(gateway, 'session/fork', 0)?.codecMeta?.fields;
    const supportsAllowMigration = Boolean(forkFields && Object.hasOwn(forkFields, 'allowMigration'));
    const forkArgs = {
      sessionId: params.id,
      ...(typeof body.atSeq === 'number' && Number.isFinite(body.atSeq) ? { atSeq: body.atSeq } : {}),
      ...(supportsAllowMigration && body.allowMigration !== undefined ? { allowMigration: Boolean(body.allowMigration) } : {}),
    };
    const result = await gateway.call('session/fork', forkArgs, { peer });
    const forkedId = result?.sessionId ?? result?.id;
    if (isEphemeral && forkedId && ephemeralSessions) {
      await ephemeralSessions.replaceSessionOnFork(params.id, String(forkedId), {
        ctx,
        gateway,
        hub,
        normalizer,
        peer,
        drainPendingUserQueue,
      });
    } else if (forkedId && typeof body.title === 'string' && body.title.trim() && gateway.has('session/rename')) {
      await gateway.call('session/rename', { sessionId: String(forkedId), title: body.title.trim() }, { peer }).catch(() => {});
    }
    sendJson(res, 200, { v: 1, result });
  }, { domain: 'chat' });

  router.post('/sessions/:id/commands', async (req, res, { params, searchParams, peer }) => {
    const requireIsolation = searchParams.get('ephemeral') === 'true';
    assertActiveEphemeralWorkDir(params.id, requireIsolation);
    const body = await readJsonBody(req, Math.max(DEFAULT_MAX_UPLOAD_BYTES, 16 * 1024 * 1024));
    const rawLine = String(body.line ?? body.command ?? '').trim();
    const normalizedLine = rawLine && !rawLine.startsWith('/') ? `/${rawLine}` : rawLine;
    if (ephemeralSessions?.isEphemeralSession(params.id) && /^\/model(?:\s|$)/i.test(normalizedLine)) {
      throw new GbridgeError(409, 'gbridge/ephemeral_model_command', '请通过临时会话的模型选择器切换，避免改变默认配置');
    }
    const allowedImageMimes = new Set(['image/png', 'image/jpeg', 'image/webp', 'image/gif']);
    const rawAtts = Array.isArray(body.submittedAttachments)
      ? body.submittedAttachments
      : (Array.isArray(body.attachments) ? body.attachments : []);
    const submittedAttachments = [];
    for (const att of rawAtts) {
      if (!att || typeof att !== 'object') continue;
      let mt = String(att.mediaType || att.mimeType || '').toLowerCase();
      if (mt === 'image/jpg') mt = 'image/jpeg';
      const inlineData = typeof att.data === 'string' && att.data.length > 0 ? att.data : null;
      const receiptId = att.receiptId || (att.attachmentId && !String(att.attachmentId).startsWith('att-') ? att.attachmentId : null);
      if (inlineData && allowedImageMimes.has(mt)) {
        if (ephemeralSessions?.isEphemeralSession(params.id)) {
          ephemeralSessions.trackAttachmentBase64(params.id, inlineData);
        }
        const name = typeof (att.name ?? att.filename) === 'string' && String(att.name ?? att.filename).trim()
          ? String(att.name ?? att.filename).trim()
          : undefined;
        submittedAttachments.push({
          type: 'image',
          mediaType: mt,
          data: inlineData,
          ...(name ? { name } : {}),
        });
      } else if (receiptId) {
        submittedAttachments.push({
          type: 'file',
          receiptId: String(receiptId),
        });
      }
    }
    assertActiveEphemeralWorkDir(params.id, requireIsolation);
    const execute = () => gateway.call('commands/execute', {
      agentId: params.id,
      line: normalizedLine,
      submittedAttachments,
    }, { peer });
    const result = requireIsolation && submittedAttachments.some(item => item.type === 'image')
      ? await ephemeralSessions.uploadWhileActive(params.id, execute)
      : await execute();
    if (result === undefined || result === null || result?.matched === false) {
      const cmdToken = normalizedLine.split(/\s+/)[0] || normalizedLine;
      const msg = /^\/plan(?:\s|$)/i.test(normalizedLine)
        ? '当前角色预设未启用计划模式（/plan）组件，请切换到标准或编程预设后再开启'
        : `当前角色预设或主机不支持命令 ${cmdToken}`;
      sendJson(res, 200, {
        v: 1,
        ok: false,
        kind: 'error',
        unmatched: true,
        text: msg,
        message: msg,
        result: null,
      });
      return;
    }
    const inner = result?.result ?? result;
    const isErr = inner?.kind === 'error';
    const text = typeof inner?.text === 'string'
      ? inner.text
      : (typeof result?.text === 'string' ? result.text : '');
    sendJson(res, 200, {
      v: 1,
      ok: !isErr,
      kind: inner?.kind ?? 'success',
      text,
      result,
    });
  }, { domain: 'chat' });

  router.post('/sessions/:id/team', async (req, res, { params, peer }) => {
    const body = await readJsonBody(req);
    const result = await gateway.call('agentTeams/setEnabled', {
      agentId: params.id,
      enabled: Boolean(body.enabled),
    }, { peer });
    sendJson(res, 200, { v: 1, result });
  }, { domain: 'chat' });

  router.get('/sessions/:id/export', async (_req, res, { params, searchParams, peer }) => {
    const wantMarkdown = String(searchParams.get('format') || '').toLowerCase() === 'markdown';
    const exportEp = !wantMarkdown
      ? (gateway.has('session.export')
        ? 'session.export'
        : (gateway.has('session/export') ? 'session/export' : null))
      : null;
    if (exportEp) {
      const result = await gateway.call(exportEp, {
        sessionId: params.id,
        includeDescendants: searchParams.get('includeDescendants') !== 'false',
      }, { peer });
      if (Buffer.isBuffer(result) || result instanceof Uint8Array) {
        const safeId = String(params.id || 'session').replace(/[^a-zA-Z0-9._-]/g, '_').slice(0, 80);
        sendBinary(res, 200, result, 'application/zip', {
          'content-disposition': `attachment; filename="dsh-session-${safeId}.zip"`,
        });
        return;
      }
      sendJson(res, 200, { v: 1, result });
      return;
    }
    // Clean Markdown transcript export built from session/page when host doesn't mount session.export
    const pageArgs = await resolveSessionPageArgs(ctx, gateway, params.id, 200, { peer });
    const page = await gateway.call('session/page', pageArgs, { peer });
    const rawEvents = Array.isArray(page)
      ? page
      : (page?.records ?? page?.events ?? page?.items ?? []);
    const turns = normalizer.normalizeEvents(params.id, rawEvents);
    const mdParts = [`# Session Export (${params.id})\n`];
    for (const t of turns) {
      const uText = t.userMessage?.text ?? t.user?.text ?? '';
      if (uText) {
        mdParts.push(`## User\n\n${uText}\n`);
      }
      const asstBlocks = [];
      for (const step of t.steps ?? []) {
        if ((step.kind === 'reasoning' || step.kind === 'thinking') && step.text) {
          if (step.role === 'prose' || (typeof step.id === 'string' && step.id.startsWith('narration-'))) {
            asstBlocks.push(step.text);
          } else {
            asstBlocks.push(`<details><summary>Thinking</summary>\n\n${step.text}\n</details>`);
          }
        } else if (step.kind === 'tool') {
          asstBlocks.push(`> Tool: \`${step.name || step.title || 'tool'}\` (${step.status || 'done'})${step.summary ? ` — ${step.summary}` : ''}`);
        } else if (step.kind === 'notice' && step.text) {
          asstBlocks.push(`> ${step.text}`);
        }
      }
      if (t.assistantText) {
        asstBlocks.push(t.assistantText);
      }
      if (asstBlocks.length > 0) {
        mdParts.push(`## Assistant\n\n${asstBlocks.join('\n\n')}\n`);
      }
    }
    const markdown = mdParts.join('\n');
    sendJson(res, 200, {
      v: 1,
      format: 'markdown',
      sessionId: params.id,
      turnCount: turns.length,
      markdown,
    });
  }, { domain: 'chat' });

  router.put('/sessions/:id/permission', async (req, res, { params, peer }) => {
    assertActiveEphemeralWorkDir(params.id);
    const body = await readJsonBody(req);
    const preset = String(body.preset ?? body.permission ?? body.id ?? '').trim();
    if (!preset || !/^[a-zA-Z0-9_-]{1,64}$/.test(preset)) {
      throw new GbridgeError(400, 'gbridge/validation_error', 'permission preset must be alphanumeric/hyphen/underscore');
    }
    if (gateway.has('commands/execute')) {
      const result = await gateway.call('commands/execute', {
        agentId: params.id,
        line: `/permission ${preset}`,
        submittedAttachments: [],
      }, { peer });
      if (result !== undefined && result !== null && result?.matched !== false) {
        const inner = result?.result ?? result;
        if (inner?.kind === 'error') {
          throw new GbridgeError(400, 'gbridge/permission_error', String(inner.text || 'failed to set permission preset'));
        }
        sendJson(res, 200, { v: 1, ok: true, kind: 'success', sessionId: params.id, preset, result });
        return;
      }
      if (!gateway.has('permissionPresets/set')) {
        throw new GbridgeError(400, 'gbridge/permission_error', 'host DSH did not match /permission command');
      }
    }
    if (gateway.has('permissionPresets/set')) {
      const result = await gateway.call('permissionPresets/set', {
        request: { sessionId: params.id, preset },
      }, { peer });
      const applied = typeof result?.currentValue === 'string' ? result.currentValue : preset;
      sendJson(res, 200, { v: 1, ok: true, kind: 'success', sessionId: params.id, preset: applied, result });
      return;
    }
    throw new GbridgeError(501, 'gbridge/endpoint_unsupported', 'host DSH does not support per-session permission updates');
  }, { domain: 'chat' });

  router.get('/sessions/:id/feedback', async (_req, res, { params, peer }) => {
    if (ephemeralSessions?.isEphemeralSession(params.id)) {
      const items = ephemeralSessions.listEphemeralFeedback?.(params.id) ?? [];
      sendJson(res, 200, { v: 1, items, ephemeral: true });
      return;
    }
    if (!gateway.has('messageFeedback/list')) {
      sendJson(res, 200, { v: 1, items: [] });
      return;
    }
    const list = await gateway.call('messageFeedback/list', { sessionId: params.id }, { peer }).catch(() => null);
    const items = Array.isArray(list) ? list : (list?.items ?? list?.records ?? []);
    sendJson(res, 200, { v: 1, items });
  }, { domain: 'chat' });

  router.put('/sessions/:id/feedback', async (req, res, { params, peer }) => {
    const body = await readJsonBody(req);
    const messageId = String(body.messageId ?? body.turnId ?? '').trim();
    if (!messageId) {
      throw new GbridgeError(400, 'gbridge/validation_error', 'messageId is required for feedback');
    }
    const rawRating = String(body.rating ?? '').trim().toLowerCase();
    let rating;
    if (rawRating === 'up' || rawRating === 'positive') {
      rating = 'positive';
    } else if (rawRating === 'down' || rawRating === 'negative') {
      rating = 'negative';
    } else {
      throw new GbridgeError(400, 'gbridge/validation_error', 'rating must be positive or negative');
    }
    const note = typeof body.note === 'string'
      ? body.note
      : (typeof body.comment === 'string' ? body.comment : undefined);
    if (ephemeralSessions?.isEphemeralSession(params.id)) {
      const result = ephemeralSessions.putEphemeralFeedback?.(params.id, {
        messageId,
        rating,
        ...(note ? { note } : {}),
        ...(typeof body.category === 'string' && body.category ? { category: body.category } : {}),
      }) ?? { ok: true, ephemeral: true };
      sendJson(res, 200, { v: 1, ephemeral: true, result });
      return;
    }
    let ifVersion = body.ifVersion !== undefined ? body.ifVersion : null;
    if (body.ifVersion === undefined && gateway.has('messageFeedback/list')) {
      const list = await gateway.call('messageFeedback/list', { sessionId: params.id }, { peer }).catch(() => null);
      const items = Array.isArray(list) ? list : (list?.items ?? list?.records ?? []);
      const existing = items.find((it) => String(it?.messageId ?? '') === messageId);
      if (existing && existing.version !== undefined) {
        ifVersion = existing.version;
      }
    }
    const result = await gateway.call('messageFeedback/put', {
      request: {
        sessionId: params.id,
        messageId,
        rating,
        ifVersion,
        ...(note ? { note } : {}),
        ...(typeof body.category === 'string' && body.category ? { category: body.category } : {}),
      },
    }, { peer });
    if (result && result.ok === false) {
      throw new GbridgeError(400, 'gbridge/feedback_error', String(result.error?.message || result.error || 'failed to save feedback'));
    }
    sendJson(res, 200, { v: 1, result });
  }, { domain: 'chat' });

  router.delete('/sessions/:id/feedback', async (req, res, { params, peer }) => {
    if (ephemeralSessions?.isEphemeralSession(params.id)) {
      const body = await readJsonBody(req).catch(() => ({}));
      const messageId = String(body.messageId ?? body.turnId ?? '').trim();
      const deleted = messageId
        ? Boolean(ephemeralSessions.deleteEphemeralFeedback?.(params.id, messageId))
        : false;
      sendJson(res, 200, { v: 1, absent: !deleted, ephemeral: true });
      return;
    }
    const body = await readJsonBody(req);
    const messageId = String(body.messageId ?? body.turnId ?? '').trim();
    if (!messageId) {
      throw new GbridgeError(400, 'gbridge/validation_error', 'messageId is required to delete feedback');
    }
    let ifVersion = body.ifVersion;
    if ((ifVersion === undefined || ifVersion === null || ifVersion === '') && gateway.has('messageFeedback/list')) {
      const list = await gateway.call('messageFeedback/list', { sessionId: params.id }, { peer });
      const items = Array.isArray(list) ? list : (list?.items ?? list?.records ?? []);
      const existing = items.find((it) => String(it?.messageId ?? '') === messageId);
      if (existing && existing.version !== undefined) {
        ifVersion = existing.version;
      } else {
        sendJson(res, 200, { v: 1, absent: true });
        return;
      }
    }
    const result = await gateway.call('messageFeedback/delete', {
      request: {
        sessionId: params.id,
        messageId,
        ifVersion: String(ifVersion ?? ''),
      },
    }, { peer });
    if (result && result.ok === false) {
      throw new GbridgeError(400, 'gbridge/feedback_error', String(result.error?.message || result.error || 'failed to delete feedback'));
    }
    sendJson(res, 200, { v: 1, result });
  }, { domain: 'chat' });

  // ---------------- Composer helpers ----------------
  router.get('/sessions/:id/references', async (_req, res, { params, searchParams, peer }) => {
    const query = searchParams.get('q') || '';
    const isEphem = Boolean(ephemeralSessions?.isEphemeralSession(params.id));
    const ephemRec = isEphem ? ephemeralSessions?.resolveActiveSessionRecord?.(params.id) : null;
    if (ephemRec) {
      ephemeralSessions?.ensureWorkDir?.(ephemRec.sessionId);
    }
    const [files, sessions] = await Promise.allSettled([
      gateway.has('fileReferences/list') ? gateway.call('fileReferences/list', { agentId: params.id, sessionId: params.id, query }, { peer }) : [],
      (!isEphem && gateway.has('sessionReferenceResolver/candidates'))
        ? gateway.call('sessionReferenceResolver/candidates', { agentId: params.id, sessionId: params.id, query }, { peer })
        : [],
    ]);
    const rawSessions = !isEphem && sessions.status === 'fulfilled' ? sessions.value : [];
    const filteredSessions = Array.isArray(rawSessions)
      ? rawSessions.filter((it) => {
          const sid = it?.sessionId ?? it?.id ?? '';
          const cwd = it?.cwd ?? it?.workingDirectory ?? '';
          return !ephemeralSessions?.isHiddenOrDeletedSession?.(sid, cwd);
        })
      : rawSessions;
    let resolvedFiles = files.status === 'fulfilled' && Array.isArray(files.value) ? files.value : [];
    if (isEphem && resolvedFiles.length === 0 && ephemRec?.workDir) {
      resolvedFiles = await listContainedScratchFiles(ephemRec.workDir, { query, limit: 50 });
    }
    sendJson(res, 200, {
      v: 1,
      files: resolvedFiles,
      sessions: filteredSessions,
    });
  }, { domain: 'chat' });

  router.delete('/sessions/:id', async (_req, res, { params, searchParams, peer }) => {
    const closingPrivate = searchParams.get('ephemeral') === 'true';
    const body = closingPrivate ? await readJsonBody(_req, 1024) : {};
    const knownTemporary = ephemeralSessions?.isEphemeralSession(params.id);
    if (closingPrivate && (!knownTemporary || ephemeralSessions.wasPurged(params.id) ||
        (body.ephemeralLease != null && body.ephemeralLease !== ephemeralSessions.records.get(params.id)?.lease))) {
      // A delayed close after restart MUST NOT delete an ordinary session,
      // even if a stale client accidentally supplies that session's ID.
      sendJson(res, 200, { v: 1, deleted: false, ephemeral: true, absent: true });
      return;
    }
    if (knownTemporary) {
      const purged = await ephemeralSessions.purgeSession(params.id, {
        ctx,
        gateway,
        hub,
        normalizer,
        peer,
        drainPendingUserQueue,
      });
      phoneState?.notifyTurnEnd?.(params.id, 'stopped');
      if (purged.cleanupPending) {
        throw new GbridgeError(409, 'gbridge/ephemeral_cleanup_pending', 'temporary cleanup ownership could not be verified');
      }
      sendJson(res, 200, { v: 1, deleted: true, ephemeral: true, purged });
      return;
    }
    if (!gateway.has('session/delete') && !gateway.has('workspace/archiveSession')) {
      throw new GbridgeError(501, 'gbridge/endpoint_unsupported', 'host DSH does not expose session/delete or workspace/archiveSession');
    }
    if (ephemeralSessions) {
      const purged = await ephemeralSessions.purgePersistentSession(params.id, {
        ctx,
        gateway,
        hub,
        normalizer,
        peer,
        drainPendingUserQueue,
      });
      phoneState?.notifyTurnEnd?.(params.id, 'stopped');
      sendJson(res, 200, {
        v: 1,
        deleted: true,
        ...(purged.archived ? { archived: true } : {}),
        purged: {
          sessionIds: purged.sessionIds,
          deletedSessionDirs: purged.deletedSessionDirs,
          deletedSessionFiles: purged.deletedSessionFiles,
          deletedAttachments: purged.deletedAttachments,
        },
        result: purged.result,
      });
      return;
    }
    if (gateway.has('session/delete')) {
      const result = await gateway.call('session/delete', { sessionId: params.id }, { peer });
      hub?.purgeSession?.(params.id);
      normalizer?.purgeSession?.(params.id);
      phoneState?.notifyTurnEnd?.(params.id, 'stopped');
      sendJson(res, 200, { v: 1, deleted: true, result });
      return;
    }
    const result = await gateway.call('workspace/archiveSession', {
      sessionId: params.id,
      stopActivity: true,
    }, { peer });
    if (gateway.has('workspace/unpinSession')) {
      await gateway.call('workspace/unpinSession', { sessionId: params.id }, { peer }).catch(() => {});
    }
    hub?.purgeSession?.(params.id);
    normalizer?.purgeSession?.(params.id);
    phoneState?.notifyTurnEnd?.(params.id, 'stopped');
    sendJson(res, 200, { v: 1, deleted: true, archived: true, result });
  }, { domain: 'chat' });

  router.get('/commands', async (_req, res, { searchParams, peer }) => {
    let sid = searchParams.get('sessionId') || searchParams.get('agentId');
    if (!sid && gateway.has('session/list')) {
      const list = await gateway.call('session/list', {}, { peer }).catch(() => []);
      const rawItems = Array.isArray(list) ? list : (list?.items ?? list?.sessions ?? []);
      const items = ephemeralSessions ? ephemeralSessions.filterRawSessions(rawItems) : rawItems;
      sid = items[0]?.sessionId ?? items[0]?.id ?? null;
    }
    if (!sid) {
      sendJson(res, 200, { v: 1, commands: [] });
      return;
    }
    const args = { agentId: sid, sessionId: sid };
    const ep = gateway.has('commands/catalog') ? 'commands/catalog' : 'commands/list';
    try {
      const commands = await gateway.call(ep, args, { peer });
      sendJson(res, 200, { v: 1, commands });
    } catch (err) {
      const msg = String(err?.message || '');
      if (msg.includes('Unknown agent preset') || msg.includes('resume failed')) {
        sendJson(res, 200, { v: 1, commands: [], unavailablePreset: true });
        return;
      }
      throw err;
    }
  }, { domain: 'chat' });

  router.get('/skills', async (_req, res, { searchParams, peer }) => {
    let sid = searchParams.get('sessionId');
    if (!sid && gateway.has('session/list')) {
      const list = await gateway.call('session/list', {}, { peer }).catch(() => []);
      const rawItems = Array.isArray(list) ? list : (list?.items ?? list?.sessions ?? []);
      const items = ephemeralSessions ? ephemeralSessions.filterRawSessions(rawItems) : rawItems;
      sid = items[0]?.sessionId ?? items[0]?.id ?? null;
    }
    if (!sid) {
      sendJson(res, 200, { v: 1, skills: [] });
      return;
    }
    const skills = await gateway.call('skills/list', { sessionId: sid }, { peer });
    sendJson(res, 200, { v: 1, skills });
  }, { domain: 'chat' });

  const upload = (sid, args) => {
    const temporary = ephemeralSessions?.isEphemeralSession(sid);
    const write = () => callFileUploadWithRepair(gateway, {
      ...args,
      agentId: String(sid),
      logger: temporary ? null : ctx?.logger,
    });
    return temporary ? ephemeralSessions.uploadWhileActive(String(sid), write) : write();
  };

  router.post('/uploads', async (req, res, { searchParams, peer }) => {
    const requireIsolation = searchParams.get('ephemeral') === 'true';
    if (requireIsolation && searchParams.has('sessionId')) {
      assertActiveEphemeralWorkDir(searchParams.get('sessionId'), true);
    }
    const contentType = String(req.headers['content-type'] || 'application/octet-stream');
    // Treat requests carrying ?filename= as raw binary uploads even if the uploaded file is .json (application/json)!
    const isBinaryUpload = searchParams.has('filename') || !contentType.includes('application/json');
    if (!isBinaryUpload) {
      const body = await readJsonBody(req, DEFAULT_MAX_UPLOAD_BYTES);
      const agentId = body.agentId ?? body.sessionId ?? searchParams.get('sessionId');
      if (!agentId) {
        throw new GbridgeError(400, 'gbridge/validation_error', 'sessionId is required for file upload');
      }
      assertActiveEphemeralWorkDir(String(agentId), requireIsolation);
      if (body.ephemeralLease != null) {
        const owner = ephemeralSessions?.records?.get(String(agentId));
        if (!requireIsolation || !owner?.lease || owner.lease !== body.ephemeralLease ||
            searchParams.get('sessionId') !== String(agentId)) {
          throw new GbridgeError(409, 'gbridge/ephemeral_owner_changed', '临时附件所属的会话已更换');
        }
      }
      const uploadReq = body.request && typeof body.request === 'object'
        ? body.request
        : {
            data: String(body.data ?? ''),
            ...(body.filename || body.name ? { name: String(body.filename ?? body.name) } : {}),
          };
      if (ephemeralSessions?.isEphemeralSession(agentId) && typeof uploadReq?.data === 'string') {
        ephemeralSessions.trackAttachmentBase64(String(agentId), uploadReq.data);
      }
      const result = await upload(agentId, { request: uploadReq, peer });
      sendJson(res, 200, {
        v: 1,
        upload: result,
        receiptId: result?.receiptId ?? null,
      });
      return;
    }
    const raw = await readRawBody(req, DEFAULT_MAX_UPLOAD_BYTES);
    const filename = searchParams.get('filename') || 'upload.bin';
    const sessionId = searchParams.get('sessionId') || searchParams.get('agentId') || undefined;
    if (!sessionId) {
      throw new GbridgeError(400, 'gbridge/validation_error', 'query param sessionId is required for binary upload');
    }
    assertActiveEphemeralWorkDir(String(sessionId), requireIsolation);
    if (ephemeralSessions?.isEphemeralSession(sessionId)) {
      ephemeralSessions.trackAttachmentBuffer(String(sessionId), raw);
    }
    const result = await upload(sessionId, {
      request: { data: raw.toString('base64'), name: filename },
      rawBytes: raw,
      peer,
    });
    sendJson(res, 200, {
      v: 1,
      upload: result,
      receiptId: result?.receiptId ?? null,
    });
  }, { domain: 'files' });

  router.get('/attachments/:id', async (_req, res, { params, searchParams, peer }) => {
    const sessionId = searchParams.get('sessionId') || '';
    const rawMediaType = (searchParams.get('mediaType') || '').split(';')[0].trim().toLowerCase();
    const mediaType = /^[a-z0-9!#$&^_.+-]+\/[a-z0-9!#$&^_.+-]+$/i.test(rawMediaType)
      ? rawMediaType
      : 'application/octet-stream';
    const bytes = Number(searchParams.get('bytes') || 0);
    const width = Number(searchParams.get('width') || 0);
    const height = Number(searchParams.get('height') || 0);
    const attParamMeta = inspectEndpointParamMeta(gateway, 'session/attachment', 0);
    const attFields = attParamMeta?.codecMeta?.fields ?? null;
    const usesAttachmentIdReq = Boolean(attFields && Object.hasOwn(attFields, 'attachmentId') && !Object.hasOwn(attFields, 'attachment'));
    const usesReqEnvelope = Boolean(
      attParamMeta?.name === 'request' ||
      attParamMeta?.wire === 'request' ||
      attFields?.attachment ||
      attFields?.request ||
      usesAttachmentIdReq,
    );
    const allowedImageMimes = new Set(['image/png', 'image/jpeg', 'image/webp', 'image/gif']);
    let normMedia = mediaType === 'image/jpg' ? 'image/jpeg' : mediaType;
    const sanitizeImageAttachmentRef = (src) => {
      let mt = String(src?.mediaType || normMedia || '').toLowerCase();
      if (mt === 'image/jpg') mt = 'image/jpeg';
      if (!allowedImageMimes.has(mt)) mt = 'image/png';
      const out = {
        attachmentId: String(src?.attachmentId || params.id),
        mediaType: mt,
        bytes: Number(src?.bytes ?? bytes) > 0 ? Math.trunc(Number(src?.bytes ?? bytes)) : 1,
        width: Number(src?.width ?? width) > 0 ? Math.trunc(Number(src?.width ?? width)) : 1,
        height: Number(src?.height ?? height) > 0 ? Math.trunc(Number(src?.height ?? height)) : 1,
      };
      if (typeof src?.name === 'string' && src.name) out.name = src.name;
      return out;
    };
    let attachmentObj = {
      attachmentId: params.id,
      mediaType: normMedia,
      ...(bytes > 0 ? { bytes } : {}),
      ...(width > 0 ? { width } : {}),
      ...(height > 0 ? { height } : {}),
    };
    let verifiedSessionFileRef = null;
    let sessionRefLookedUp = false;
    let cachedSessionRefResult = null;
    const lookupSessionRef = async () => {
      if (sessionRefLookedUp) return cachedSessionRefResult;
      sessionRefLookedUp = true;
      if (!sessionId || !gateway.has('session/page')) return null;
      try {
        const pageArgs = await resolveSessionPageArgs(ctx, gateway, sessionId, 240, { peer });
        const page = await gateway.call('session/page', pageArgs, { peer });
        const events = Array.isArray(page) ? page : (page?.records ?? page?.events ?? page?.items ?? []);
        for (const rawEv of events) {
          const ev = rawEv?.type === 'event' && rawEv.event ? rawEv.event : rawEv;
          const candidateLists = [
            ev?.data?.content,
            ev?.data?.message?.content,
            ev?.content,
            ev?.data?.output,
            ev?.data?.result?.content,
            ev?.data?.result,
          ];
          for (const parts of candidateLists) {
            if (!Array.isArray(parts)) continue;
            for (const p of parts) {
              const att = p?.attachment ?? (p?.attachmentId ? p : null);
              if (att && String(att.attachmentId) === params.id) {
                attachmentObj = { ...attachmentObj, ...att };
                if (p?.type === 'file' || !String(att.mediaType || normMedia).startsWith('image/')) {
                  verifiedSessionFileRef = att;
                }
                cachedSessionRefResult = { partType: p?.type || '', ref: att };
                return cachedSessionRefResult;
              }
            }
          }
        }
      } catch (err) {
        logSuppressed(ctx?.logger, 'chat', err, { level: 'debug', detail: `attachment metadata lookup failed for ${params.id}` });
      }
      return null;
    };
    const needsRefLookup =
      bytes <= 0 ||
      width <= 0 ||
      height <= 0 ||
      !allowedImageMimes.has(normMedia);
    if (usesReqEnvelope && sessionId && needsRefLookup) {
      await lookupSessionRef();
    }
    const readNonImageFromAttachmentsStore = async (ref) => {
      const attSvc = typeof ctx?.get === 'function' ? ctx.get('attachments') : ctx?.attachments;
      if (!attSvc || typeof attSvc.readFileStream !== 'function' || !ref) return null;
      const MAX_PREVIEW_BYTES = 16 * 1024 * 1024;
      const chunks = [];
      let total = 0;
      for await (const chunk of attSvc.readFileStream(ref)) {
        const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
        total += buf.length;
        if (total > MAX_PREVIEW_BYTES) {
          throw new GbridgeError(413, 'gbridge/file_too_large', 'attachment exceeds 16MB preview cap');
        }
        chunks.push(buf);
      }
      return Buffer.concat(chunks, total);
    };
    if (verifiedSessionFileRef) {
      const fileBuf = await readNonImageFromAttachmentsStore(verifiedSessionFileRef).catch((err) => {
        if (err instanceof GbridgeError && err.status === 413) throw err;
        return null;
      });
      if (fileBuf) {
        sendBinary(res, 200, fileBuf, verifiedSessionFileRef.mediaType || attachmentObj.mediaType || mediaType);
        return;
      }
    }
    const effectiveSid = sessionId || 'session-00000000-0000-4000-8000-000000000000';
    const callArgs = usesReqEnvelope
      ? (usesAttachmentIdReq
          ? { request: { sessionId: effectiveSid, attachmentId: params.id } }
          : { request: { sessionId: effectiveSid, attachment: sanitizeImageAttachmentRef(attachmentObj) } })
      : { attachmentId: params.id, ...(sessionId ? { sessionId } : {}) };
    let result;
    try {
      result = await gateway.call('session/attachment', callArgs, { peer });
    } catch (err) {
      // DSH `session/attachment` only serves images (`referencedImage`). For authorized non-image
      // file attachments (`.zip`, `.html`, `.md`, `.txt`, `.pdf`, `.docx`, etc.), verify session
      // ownership via `session/page` and stream verbatim bytes from `ctx.attachments.readFileStream`.
      if (sessionId) {
        const looked = verifiedSessionFileRef ? { ref: verifiedSessionFileRef } : await lookupSessionRef();
        const ref = verifiedSessionFileRef ?? looked?.ref ?? null;
        if (ref) {
          const fileBuf = await readNonImageFromAttachmentsStore(ref);
          if (fileBuf) {
            sendBinary(res, 200, fileBuf, ref.mediaType || attachmentObj.mediaType || mediaType);
            return;
          }
        }
      }
      throw err;
    }
    let rawBuf = null;
    if (Buffer.isBuffer(result)) {
      rawBuf = result;
    } else if (result instanceof Uint8Array) {
      rawBuf = Buffer.from(result.buffer, result.byteOffset, result.byteLength);
    } else if (Buffer.isBuffer(result?.data)) {
      rawBuf = result.data;
    } else if (result?.data instanceof Uint8Array) {
      rawBuf = Buffer.from(result.data.buffer, result.data.byteOffset, result.data.byteLength);
    } else if (typeof result?.data === 'string' && result.data.length > 0) {
      rawBuf = Buffer.from(result.data, 'base64');
    }
    if (rawBuf) {
      sendBinary(res, 200, rawBuf, result?.attachment?.mediaType || attachmentObj.mediaType || mediaType);
      return;
    }
    sendJson(res, 200, { v: 1, attachment: result });
  }, { domain: 'chat' });

  // ---------------- Interactions (Approvals, Questions, Cordis Run) & Goals ----------------
  router.get('/interactions/pending', async (_req, res) => {
    sendJson(res, 200, { v: 1, items: hub.listPendingInteractions() });
  }, { domain: 'chat' });

  router.post('/interactions/:id/respond', async (req, res, { params, peer }) => {
    const body = await readJsonBody(req);
    const settled = await hub.respondInteraction(params.id, body);
    if (!settled) {
      // Fallback for timed-out (`state: 'continued'`) `ask_user_question` prompts via `userQuestions/answer`.
      if (body?.sessionId && gateway.has('userQuestions/answer')) {
        const callId = String(body.callId || params.id);
        const rawAns = body.answers ?? body.answer;
        if (rawAns !== undefined) {
          const answerPayload = Array.isArray(rawAns)
            ? { answers: rawAns }
            : (rawAns && typeof rawAns === 'object' && Array.isArray(rawAns.answers)
                ? rawAns
                : { answers: [] });
          const result = await gateway.call('userQuestions/answer', {
            agentId: String(body.sessionId),
            callId,
            answer: answerPayload,
          }, { peer });
          // An RPC can succeed while the question is no longer answerable.
          // Only an explicit true acknowledges the late reply; never retry it.
          if (result === false) {
            throw new GbridgeError(404, 'interactions/not_found', 'Question is no longer pending');
          }
          if (result !== true) {
            throw new GbridgeError(502, 'interactions/unconfirmed', 'Question answer was not confirmed');
          }
          sendJson(res, 200, { v: 1, id: params.id, settled: true, continuedAnswer: true, result });
          return;
        }
      }
      throw new GbridgeError(404, 'interactions/not_found', `pending interaction "${params.id}" not found or already settled`);
    }
    sendJson(res, 200, { v: 1, ...settled });
  }, { domain: 'chat' });

  router.get('/permissions/catalog', async (_req, res, { peer }) => {
    const call = () => gateway.call('permissionPresets/catalog', {}, { peer });
    const catalog = typeof gateway.callCoalesced === 'function'
      ? await gateway.callCoalesced('permissionPresets/catalog', call)
      : await call();
    sendJson(res, 200, { v: 1, catalog });
  }, { domain: 'chat' });

  router.get('/sessions/:id/goals', async (_req, res, { params, peer }) => {
    try {
      const goal = await gateway.call('goals/get', { agentId: params.id }, { peer });
      sendJson(res, 200, { v: 1, goal: goal ?? null });
    } catch (err) {
      const msg = String(err?.message || '');
      const code = String(err?.details?.upstreamCode || err?.code || '');
      if (msg.includes('Unknown agent preset') || msg.includes('resume failed')) {
        sendJson(res, 200, { v: 1, goal: null, unavailablePreset: true });
        return;
      }
      if (
        code === 'GOAL_AGENT_NOT_LIVE' ||
        msg.includes('GOAL_AGENT_NOT_LIVE') ||
        msg.includes('not live') ||
        msg.includes('not active')
      ) {
        // Cold/historical sessions store durable goal snapshots in `session/projections` under `values.goal`.
        let projGoal = null;
        if (gateway.has('session/projections')) {
          const proj = await gateway
            .call('session/projections', { request: { sessionId: params.id } }, { peer })
            .catch(() => gateway.call('session/projections', { sessionId: params.id }, { peer }).catch(() => null));
          projGoal = proj?.values?.goal ?? proj?.goal ?? null;
        }
        sendJson(res, 200, { v: 1, goal: projGoal });
        return;
      }
      throw err;
    }
  }, { domain: 'chat' });

  router.post('/sessions/:id/goals', async (req, res, { params, peer }) => {
    const body = await readJsonBody(req);
    const action = body.action || 'create'; // create | edit | pause | resume | complete | clear
    const allowed = new Set(['create', 'edit', 'pause', 'resume', 'complete', 'clear']);
    if (!allowed.has(action)) {
      throw new GbridgeError(400, 'gbridge/validation_error', `invalid goal action "${action}"`);
    }
    if (action === 'create') {
      const rawObj = String(body.request?.objective ?? body.objective ?? body.title ?? '').trim();
      const rawCriteria = String(body.criteria ?? '').trim();
      const objective = rawCriteria && !rawObj.includes(rawCriteria)
        ? `${rawObj}\n验收标准：${rawCriteria}`
        : rawObj;
      if (!objective) {
        throw new GbridgeError(400, 'gbridge/validation_error', 'goal objective is required');
      }
      const maxRoundsRaw = body.request?.maxGoalRounds ?? body.maxGoalRounds;
      const maxGoalRounds = Number.isFinite(Number(maxRoundsRaw)) && Number(maxRoundsRaw) > 0
        ? Math.floor(Number(maxRoundsRaw))
        : undefined;
      const result = await gateway.call('goals/create', {
        agentId: params.id,
        request: {
          objective,
          ...(maxGoalRounds !== undefined ? { maxGoalRounds } : {}),
        },
      }, { peer });
      sendJson(res, 200, { v: 1, result });
      return;
    }

    // A user action refers to the exact Goal shown at selection time. Never
    // resolve a missing or stale ref from a different Goal that replaced it.
    const candidate = body.ref;
    if (!candidate || typeof candidate !== 'object' ||
        typeof candidate.id !== 'string' || !candidate.id.trim() ||
        !Number.isSafeInteger(candidate.revision) || candidate.revision < 1 ||
        (body.goalId !== undefined && body.goalId !== candidate.id)) {
      throw new GbridgeError(409, 'gbridge/goal_ref_required', '目标状态已变化或未取得版本，请刷新后再操作。');
    }
    const ref = { id: candidate.id, revision: candidate.revision };

    if (action === 'edit') {
      const requestObj = {};
      const nextObj = String(body.request?.objective ?? body.objective ?? body.title ?? '').trim();
      if (nextObj) requestObj.objective = nextObj;
      const maxRoundsRaw = body.request?.maxGoalRounds ?? body.maxGoalRounds;
      if (Number.isFinite(Number(maxRoundsRaw)) && Number(maxRoundsRaw) > 0) {
        requestObj.maxGoalRounds = Math.floor(Number(maxRoundsRaw));
      }
      const result = await gateway.call('goals/edit', {
        agentId: params.id,
        ref,
        request: requestObj,
      }, { peer });
      sendJson(res, 200, { v: 1, result });
      return;
    }

    const result = await gateway.call(`goals/${action}`, {
      agentId: params.id,
      ref,
    }, { peer });
    sendJson(res, 200, { v: 1, result });
  }, { domain: 'chat' });
}
