import { createHash } from 'node:crypto';
import {
  lstatSync,
  readdirSync,
  realpathSync,
  rmdirSync,
  unlinkSync,
} from 'node:fs';
import { lstat, readdir, rmdir, unlink } from 'node:fs/promises';
import { join, resolve, sep } from 'node:path';
import { ignoreCleanupError } from './diagnostics.js';
import {
  isStrictlyWithinRoot,
  readRegularFileBoundedSync,
  writeFileAtomicSafeSync,
} from './safe-fs.js';
import {
  collectSurvivingSqliteAttachmentDigestsSync,
  listPersistedSqliteSessionIdsSync,
} from './ephemeral-sqlite-purge.js';

const HEX_64_RE = /^[a-f0-9]{64}$/i;
const HEX_2_RE = /^[a-f0-9]{2}$/;
const ATTACHMENT_ID_SCAN_RE = /"(?:attachmentId|sha256)"\s*:\s*"(?:sha256:)?([a-f0-9]{64})"/gi;
const ATTACHMENT_PATH_SCAN_RE = /attachments\/v1\/(?:objects|file-objects|files|blobs)\/[a-f0-9]{2}\/([a-f0-9]{64})/gi;
const MAX_PROJCACHE_FILE_BYTES = 16 * 1024 * 1024;
const MAX_UPLOAD_INDEX_BYTES = 16 * 1024 * 1024;
const MAX_TRANSCRIPT_SCAN_BYTES = 32 * 1024 * 1024;
const DEFAULT_ACTIVE_CACHE_GRACE_MS = 5 * 60 * 1000;
const STALE_TMP_FILE_AGE_MS = 5 * 60 * 1000;

function isSafeSegment(seg) {
  return (
    typeof seg === 'string' &&
    seg.length > 0 &&
    seg.length <= 200 &&
    seg !== '.' &&
    seg !== '..' &&
    !seg.includes('/') &&
    !seg.includes('\\') &&
    !seg.includes('\0')
  );
}

function encodeDshSessionDirSegment(raw) {
  const s = String(raw || '');
  let out = '';
  for (let i = 0; i < s.length; i++) {
    const code = s.charCodeAt(i);
    const ch = String.fromCharCode(code);
    if (ch !== '~' && /^[A-Za-z0-9._-]$/.test(ch)) out += ch;
    else out += `~${code.toString(16).toUpperCase().padStart(4, '0')}`;
  }
  return out;
}

function sha256Hex(text) {
  return createHash('sha256').update(String(text)).digest('hex');
}

function normalizeSha256Ref(raw) {
  if (typeof raw !== 'string') return '';
  const stripped = raw.trim().replace(/^sha256:/i, '').toLowerCase();
  return HEX_64_RE.test(stripped) ? stripped : '';
}

/**
 * Verifies every directory segment from `rootDir` through `...segments` using `lstatSync`
 * (never following symlinks). Returns `{ ok, exists, path }`.
 */
export function verifySafeDirChainSync(rootDir, ...segments) {
  if (typeof rootDir !== 'string' || !rootDir) {
    return { ok: false, exists: false, path: '' };
  }
  const base = resolve(rootDir);
  let cur = base;
  try {
    const rootSt = lstatSync(base, { throwIfNoEntry: false });
    if (!rootSt) {
      return { ok: true, exists: false, path: resolve(base, ...segments) };
    }
    if (rootSt.isSymbolicLink() || !rootSt.isDirectory()) {
      return { ok: false, exists: true, path: base };
    }
    for (const seg of segments) {
      if (!isSafeSegment(seg)) {
        return { ok: false, exists: false, path: '' };
      }
      cur = join(cur, seg);
      if (!isStrictlyWithinRoot(cur, base)) {
        return { ok: false, exists: false, path: '' };
      }
      const st = lstatSync(cur, { throwIfNoEntry: false });
      if (!st) {
        return { ok: true, exists: false, path: resolve(base, ...segments) };
      }
      if (st.isSymbolicLink() || !st.isDirectory()) {
        return { ok: false, exists: true, path: cur };
      }
    }
    return { ok: true, exists: true, path: cur };
  } catch {
    return { ok: false, exists: false, path: cur };
  }
}

/**
 * Unlinks a single regular file strictly contained inside `allowedRoot`, refusing
 * symlinks and directories via `lstatSync`. Never follows symlinks.
 */
export function safeUnlinkRegularFileSync(filePath, allowedRoot) {
  if (!filePath || !allowedRoot) return false;
  const resolvedRoot = resolve(allowedRoot);
  const resolvedTarget = resolve(filePath);
  if (!isStrictlyWithinRoot(resolvedTarget, resolvedRoot)) return false;
  try {
    const st = lstatSync(resolvedTarget, { throwIfNoEntry: false });
    if (!st || st.isSymbolicLink() || !st.isFile()) return false;
    unlinkSync(resolvedTarget);
    return true;
  } catch (err) {
    ignoreCleanupError(err);
    return false;
  }
}

export async function safeUnlinkRegularFileAsync(filePath, allowedRoot) {
  if (!filePath || !allowedRoot) return false;
  const resolvedRoot = resolve(allowedRoot);
  const resolvedTarget = resolve(filePath);
  if (!isStrictlyWithinRoot(resolvedTarget, resolvedRoot)) return false;
  try {
    const st = await lstat(resolvedTarget);
    if (st.isSymbolicLink() || !st.isFile()) return false;
    await unlink(resolvedTarget);
    return true;
  } catch (err) {
    ignoreCleanupError(err);
    return false;
  }
}

function tryRemoveEmptyBucketDirSync(bucketDir, parentRoot) {
  if (!bucketDir || !parentRoot) return false;
  const resolvedParent = resolve(parentRoot);
  const resolvedBucket = resolve(bucketDir);
  if (!isStrictlyWithinRoot(resolvedBucket, resolvedParent)) return false;
  try {
    const st = lstatSync(resolvedBucket, { throwIfNoEntry: false });
    if (!st || st.isSymbolicLink() || !st.isDirectory()) return false;
    rmdirSync(resolvedBucket);
    return true;
  } catch (err) {
    ignoreCleanupError(err);
    return false;
  }
}

async function tryRemoveEmptyBucketDirAsync(bucketDir, parentRoot) {
  if (!bucketDir || !parentRoot) return false;
  const resolvedParent = resolve(parentRoot);
  const resolvedBucket = resolve(bucketDir);
  if (!isStrictlyWithinRoot(resolvedBucket, resolvedParent)) return false;
  try {
    const st = await lstat(resolvedBucket);
    if (st.isSymbolicLink() || !st.isDirectory()) return false;
    await rmdir(resolvedBucket);
    return true;
  } catch (err) {
    ignoreCleanupError(err);
    return false;
  }
}

/**
 * Clears pending write-behind timers inside DSH's `SessionProjectionCache.dirty` Map
 * for target sessions so throttled interval flushes cannot fire after teardown.
 */
export function clearSessionProjectionCacheDirtyTimers(ctx, targetSids) {
  if (!ctx || typeof ctx.get !== 'function' || !targetSids || targetSids.size === 0) return;
  try {
    const projCache = ctx.get('sessionProjectionCache');
    const dirty = projCache?.dirty;
    if (!(dirty instanceof Map)) return;
    for (const [sess, state] of [...dirty.entries()]) {
      const sid = String(sess?.id ?? sess?.header?.id ?? '');
      if (!sid || !targetSids.has(sid)) continue;
      if (state && state.timer !== undefined) {
        clearTimeout(state.timer);
        state.timer = undefined;
      }
      dirty.delete(sess);
    }
  } catch (err) {
    ignoreCleanupError(err);
  }
}

/**
 * Extracts all `cwd` / `workingDirectory` strings from a `session_projcache` JSON document
 * (supporting both DSH's `{ version, record: { identity, rows } }` per-record envelope and
 * unwrapped or legacy shapes).
 */
export function extractProjcacheCwds(parsed) {
  const out = [];
  if (!parsed || typeof parsed !== 'object') return out;
  const push = (val) => {
    if (typeof val === 'string' && val.trim()) {
      out.push(val.trim());
    } else if (val && typeof val === 'object') {
      for (const k of ['cwd', 'path', 'value', 'workingDirectory']) {
        if (typeof val[k] === 'string' && val[k].trim()) {
          out.push(val[k].trim());
        }
      }
    }
  };
  const rec = parsed.record && typeof parsed.record === 'object' ? parsed.record : parsed;
  push(rec?.identity?.cwd);
  push(rec?.identity?.workingDirectory);
  push(rec?.rows?.workingDirectory?.val);
  push(rec?.rows?.cwd?.val);
  push(rec?.workingDirectory);
  push(rec?.cwd);
  push(rec?.projections?.values?.workingDirectory);
  push(rec?.projections?.workingDirectory);
  return out;
}

function matchesProjcacheSidecarForSid(fileName, sid) {
  if (!fileName || !sid) return false;
  if (fileName === `${sid}.json`) return true;
  if (fileName === `${sid}.json.deleting`) return true;
  if (fileName.startsWith(`${sid}.json.bak.`)) return true;
  if (fileName.startsWith(`${sid}.`) && fileName.endsWith('.tmp')) return true;
  if (fileName.startsWith(`.${sid}.`) && fileName.endsWith('.tmp')) return true;
  return false;
}

function isPathUnderWorkDir(rawCwd, workDir) {
  if (!rawCwd || !workDir) return false;
  const resolvedWork = resolve(workDir);
  const resolvedCwd = resolve(rawCwd);
  if (resolvedCwd === resolvedWork || resolvedCwd.startsWith(`${resolvedWork}${sep}`)) {
    return true;
  }
  try {
    const realWork = realpathSync(resolvedWork);
    const realCwd = realpathSync(resolvedCwd);
    return realCwd === realWork || realCwd.startsWith(`${realWork}${sep}`);
  } catch {
    return false;
  }
}

/**
 * Purges `storages/session_projcache/sessions/<sid>.json` (plus `.deleting`, `.bak.*`, `.tmp`
 * sidecars and any entries whose `workingDirectory`/`cwd` falls inside `workDir`) and evicts
 * them from the live `ctx.get('sessionProjectionCache').table` write chain.
 */
export async function purgeSessionProjectionCacheAsync({
  dshHome,
  ctx = null,
  targetSids = new Set(),
  workDir = '',
  otherLiveSids = new Set(),
} = {}) {
  let deletedFiles = 0;
  const sidSet = new Set([...(targetSids ?? [])].filter(isSafeSegment));
  clearSessionProjectionCacheDirtyTimers(ctx, sidSet);

  const projDirCheck = verifySafeDirChainSync(dshHome, 'storages', 'session_projcache', 'sessions');
  const discoveredSids = new Set(sidSet);

  // Fallback scan by `workDir` inside `storages/session_projcache/sessions` so any child/fork
  // projection file pointing to this ephemeral sandbox is also purged.
  if (workDir && projDirCheck.ok && projDirCheck.exists) {
    let entries = [];
    try {
      entries = await readdir(projDirCheck.path, { withFileTypes: true });
    } catch {
      entries = [];
    }
    for (const ent of entries) {
      if (ent.isSymbolicLink() || !ent.isFile() || !ent.name.endsWith('.json')) continue;
      const stem = ent.name.slice(0, -5);
      if (!isSafeSegment(stem) || discoveredSids.has(stem) || otherLiveSids.has(stem)) continue;
      const full = join(projDirCheck.path, ent.name);
      const rawBuf = readRegularFileBoundedSync(full, MAX_PROJCACHE_FILE_BYTES, { rejectEmpty: true });
      if (!rawBuf) continue;
      let parsed = null;
      try {
        parsed = JSON.parse(rawBuf.toString('utf8'));
      } catch {
        continue;
      }
      const cwds = extractProjcacheCwds(parsed);
      if (cwds.some((c) => isPathUnderWorkDir(c, workDir))) {
        discoveredSids.add(stem);
      }
    }
  }

  // Delete through DSH's `KvTable` write chain first so any already-queued `put()`
  // from `session/disposed` completes and is immediately superseded by our `delete()`.
  try {
    const table = ctx?.get?.('sessionProjectionCache')?.table;
    if (table && discoveredSids.size > 0) {
      const list = [...discoveredSids];
      if (typeof table.deleteMany === 'function') {
        await Promise.resolve(table.deleteMany(list)).catch(ignoreCleanupError);
      } else if (typeof table.delete === 'function') {
        for (const sid of list) {
          await Promise.resolve(table.delete(sid)).catch(ignoreCleanupError);
        }
      }
    }
  } catch (err) {
    ignoreCleanupError(err);
  }

  if (projDirCheck.ok && projDirCheck.exists && discoveredSids.size > 0) {
    let entries = [];
    try {
      entries = await readdir(projDirCheck.path, { withFileTypes: true });
    } catch {
      entries = [];
    }
    for (const ent of entries) {
      if (ent.isSymbolicLink() || !ent.isFile()) continue;
      let matched = false;
      for (const sid of discoveredSids) {
        if (matchesProjcacheSidecarForSid(ent.name, sid)) {
          matched = true;
          break;
        }
      }
      if (!matched) continue;
      if (await safeUnlinkRegularFileAsync(join(projDirCheck.path, ent.name), projDirCheck.path)) {
        deletedFiles += 1;
      }
    }
  }

  const feedbackDirCheck = verifySafeDirChainSync(dshHome, 'storages', 'message_feedback');
  if (feedbackDirCheck.ok && feedbackDirCheck.exists && discoveredSids.size > 0) {
    for (const sid of discoveredSids) {
      await safeUnlinkRegularFileAsync(join(feedbackDirCheck.path, `${sid}.json`), feedbackDirCheck.path);
    }
  }

  return { deletedFiles, purgedSids: discoveredSids };
}

export function purgeSessionProjectionCacheSync({
  dshHome,
  targetSids = new Set(),
  workDir = '',
  otherLiveSids = new Set(),
} = {}) {
  let deletedFiles = 0;
  const discoveredSids = new Set([...(targetSids ?? [])].filter(isSafeSegment));
  const projDirCheck = verifySafeDirChainSync(dshHome, 'storages', 'session_projcache', 'sessions');

  if (projDirCheck.ok && projDirCheck.exists) {
    let entries = [];
    try {
      entries = readdirSync(projDirCheck.path, { withFileTypes: true });
    } catch {
      entries = [];
    }
    if (workDir) {
      for (const ent of entries) {
        if (ent.isSymbolicLink() || !ent.isFile() || !ent.name.endsWith('.json')) continue;
        const stem = ent.name.slice(0, -5);
        if (!isSafeSegment(stem) || discoveredSids.has(stem) || otherLiveSids.has(stem)) continue;
        const rawBuf = readRegularFileBoundedSync(join(projDirCheck.path, ent.name), MAX_PROJCACHE_FILE_BYTES, {
          rejectEmpty: true,
        });
        if (!rawBuf) continue;
        try {
          const parsed = JSON.parse(rawBuf.toString('utf8'));
          if (extractProjcacheCwds(parsed).some((c) => isPathUnderWorkDir(c, workDir))) {
            discoveredSids.add(stem);
          }
        } catch {
          // Ignore malformed JSON.
        }
      }
    }
    if (discoveredSids.size > 0) {
      for (const ent of entries) {
        if (ent.isSymbolicLink() || !ent.isFile()) continue;
        let matched = false;
        for (const sid of discoveredSids) {
          if (matchesProjcacheSidecarForSid(ent.name, sid)) {
            matched = true;
            break;
          }
        }
        if (!matched) continue;
        if (safeUnlinkRegularFileSync(join(projDirCheck.path, ent.name), projDirCheck.path)) {
          deletedFiles += 1;
        }
      }
    }
  }

  const feedbackDirCheck = verifySafeDirChainSync(dshHome, 'storages', 'message_feedback');
  if (feedbackDirCheck.ok && feedbackDirCheck.exists && discoveredSids.size > 0) {
    for (const sid of discoveredSids) {
      safeUnlinkRegularFileSync(join(feedbackDirCheck.path, `${sid}.json`), feedbackDirCheck.path);
    }
  }

  return { deletedFiles, purgedSids: discoveredSids };
}

function collectPersistedSessionIdsSync(dshHome) {
  const persistedIds = new Set();
  const sessionsCheck = verifySafeDirChainSync(dshHome, 'sessions');
  if (!sessionsCheck.ok) {
    return { storeReadable: false, persistedIds, segmentsDir: '' };
  }
  const segmentsCheck = verifySafeDirChainSync(dshHome, 'sessions', '.segments');
  if (!segmentsCheck.ok) {
    return { storeReadable: false, persistedIds, segmentsDir: '' };
  }

  let dirWalkOk = true;
  if (sessionsCheck.exists) {
    try {
      for (const ent of readdirSync(sessionsCheck.path, { withFileTypes: true })) {
        if (ent.isSymbolicLink() || ent.name === '.segments') continue;
        if (ent.isFile()) {
          const stem = ent.name.replace(/\.jsonl(?:\.zstd)?$|\.meta\.json$|\.json$/i, '');
          if (stem) persistedIds.add(stem);
          continue;
        }
        if (!ent.isDirectory()) continue;
        persistedIds.add(ent.name);
        const slugPath = join(sessionsCheck.path, ent.name);
        try {
          for (const inner of readdirSync(slugPath, { withFileTypes: true })) {
            if (inner.isSymbolicLink()) continue;
            const stem = inner.name.replace(/\.jsonl(?:\.zstd)?$|\.meta\.json$|\.json$/i, '');
            if (stem) persistedIds.add(stem);
            if (inner.name) persistedIds.add(inner.name);
          }
        } catch {
          dirWalkOk = false;
        }
      }
    } catch {
      dirWalkOk = false;
    }
  }

  const sqliteRes = listPersistedSqliteSessionIdsSync({ dshHome });
  for (const sid of sqliteRes.sessionIds) persistedIds.add(sid);

  return {
    storeReadable: dirWalkOk && sqliteRes.readable,
    persistedIds,
    segmentsDir: segmentsCheck.exists ? segmentsCheck.path : '',
  };
}

function hasRegularSegmentRouteSync(segmentsDir, sid) {
  if (!segmentsDir || !sid) return false;
  const routePath = join(segmentsDir, `${sha256Hex(sid)}.json`);
  try {
    const st = lstatSync(routePath, { throwIfNoEntry: false });
    return Boolean(st && !st.isSymbolicLink() && st.isFile());
  } catch {
    return false;
  }
}

/**
 * Safely sweeps historical orphaned `storages/session_projcache/sessions/*` files on boot:
 *  1. `workingDirectory` / `cwd` points to an ephemeral scratch path (and session is not live)
 *  2. `sessionId` is in `deletedSessionIds` (e.g. `deleted-sessions.json` or purged ephemeral IDs)
 *  3. `sessionId` does not exist in `$DSH_HOME/sessions` or `sessions.sqlite` (only when the
 *     session store was cleanly readable!) and is not live.
 * Normal surviving persistent sessions' `session_projcache` files are 100% preserved.
 */
export function sweepOrphanedSessionProjcacheSync({
  dshHome,
  ctx = null,
  liveSessionIds = new Set(),
  deletedSessionIds = new Set(),
  isEphemeralPathFn = null,
} = {}) {
  const deletedSids = new Set();
  let deletedFiles = 0;
  const projDirCheck = verifySafeDirChainSync(dshHome, 'storages', 'session_projcache', 'sessions');
  if (!projDirCheck.ok || !projDirCheck.exists) {
    return { deletedFiles, deletedSids };
  }

  let entries = [];
  try {
    entries = readdirSync(projDirCheck.path, { withFileTypes: true });
  } catch {
    return { deletedFiles, deletedSids };
  }
  if (entries.length === 0) return { deletedFiles, deletedSids };

  const { storeReadable, persistedIds, segmentsDir } = collectPersistedSessionIdsSync(dshHome);
  const now = Date.now();

  for (const ent of entries) {
    if (ent.isSymbolicLink() || !ent.isFile()) continue;
    const full = join(projDirCheck.path, ent.name);

    // Stale orphaned `.tmp` atomic-write artifacts older than STALE_TMP_FILE_AGE_MS
    if (ent.name.startsWith('.') && ent.name.endsWith('.tmp')) {
      try {
        const st = lstatSync(full, { throwIfNoEntry: false });
        if (st && !st.isSymbolicLink() && st.isFile() && now - st.mtimeMs >= STALE_TMP_FILE_AGE_MS) {
          if (safeUnlinkRegularFileSync(full, projDirCheck.path)) deletedFiles += 1;
        }
      } catch (err) {
        ignoreCleanupError(err);
      }
      continue;
    }

    if (!ent.name.endsWith('.json')) continue;
    const sid = ent.name.slice(0, -5);
    if (!isSafeSegment(sid) || liveSessionIds.has(sid)) continue;

    let shouldDelete = false;
    if (deletedSessionIds.has(sid)) {
      shouldDelete = true;
    }
    if (!shouldDelete && typeof isEphemeralPathFn === 'function') {
      const rawBuf = readRegularFileBoundedSync(full, MAX_PROJCACHE_FILE_BYTES, { rejectEmpty: true });
      if (rawBuf) {
        try {
          const parsed = JSON.parse(rawBuf.toString('utf8'));
          if (extractProjcacheCwds(parsed).some((cwd) => isEphemeralPathFn(cwd))) {
            shouldDelete = true;
          }
        } catch {
          // Malformed JSON: fall through to store existence check.
        }
      }
    }
    if (!shouldDelete && storeReadable) {
      const existsInSessions =
        persistedIds.has(sid) ||
        persistedIds.has(encodeDshSessionDirSegment(sid)) ||
        hasRegularSegmentRouteSync(segmentsDir, sid);
      if (!existsInSessions) {
        shouldDelete = true;
      }
    }

    if (shouldDelete) {
      if (safeUnlinkRegularFileSync(full, projDirCheck.path)) {
        deletedFiles += 1;
        deletedSids.add(sid);
      }
    }
  }

  // Clean up `.deleting` / `.bak.*` sidecars belonging to deleted or orphaned sessions.
  for (const ent of entries) {
    if (ent.isSymbolicLink() || !ent.isFile()) continue;
    const match = ent.name.match(/^(.+)\.json\.(?:deleting|bak\.[0-9]+)$/);
    if (!match) continue;
    const sid = match[1];
    if (!isSafeSegment(sid) || liveSessionIds.has(sid)) continue;
    const orphanByStore =
      storeReadable &&
      !persistedIds.has(sid) &&
      !persistedIds.has(encodeDshSessionDirSegment(sid)) &&
      !hasRegularSegmentRouteSync(segmentsDir, sid);
    if (deletedSids.has(sid) || deletedSessionIds.has(sid) || orphanByStore) {
      if (safeUnlinkRegularFileSync(join(projDirCheck.path, ent.name), projDirCheck.path)) {
        deletedFiles += 1;
        deletedSids.add(sid);
      }
    }
  }

  if (deletedSids.size > 0) {
    try {
      const table = ctx?.get?.('sessionProjectionCache')?.table;
      if (table) {
        if (typeof table.deleteMany === 'function') {
          void Promise.resolve(table.deleteMany([...deletedSids])).catch(ignoreCleanupError);
        } else if (typeof table.delete === 'function') {
          for (const sid of deletedSids) {
            void Promise.resolve(table.delete(sid)).catch(ignoreCleanupError);
          }
        }
      }
    } catch (err) {
      ignoreCleanupError(err);
    }
  }

  return { deletedFiles, deletedSids };
}

/**
 * Takes a fast, symlink-safe snapshot of all 64-hex variant filenames currently present
 * in `<dshHome>/cache/attachments/request-images/<aa>/<hash>`.
 */
export function snapshotRequestImageHashesSync(dshHome) {
  const hashes = new Set();
  const rootCheck = verifySafeDirChainSync(dshHome, 'cache', 'attachments', 'request-images');
  if (!rootCheck.ok || !rootCheck.exists) return hashes;
  let buckets = [];
  try {
    buckets = readdirSync(rootCheck.path, { withFileTypes: true });
  } catch {
    return hashes;
  }
  for (const bucket of buckets) {
    if (bucket.isSymbolicLink() || !bucket.isDirectory() || !HEX_2_RE.test(bucket.name)) continue;
    const bucketPath = join(rootCheck.path, bucket.name);
    if (!isStrictlyWithinRoot(bucketPath, rootCheck.path)) continue;
    let files = [];
    try {
      files = readdirSync(bucketPath, { withFileTypes: true });
    } catch {
      continue;
    }
    for (const file of files) {
      if (file.isSymbolicLink() || !file.isFile()) continue;
      if (HEX_64_RE.test(file.name)) {
        hashes.add(file.name.toLowerCase());
      }
    }
  }
  return hashes;
}

/**
 * Safely reads `<dshHome>/llm-deepseek/files-v3.json` (DSH's attachmentId <-> variantId upload index).
 */
export function readDeepSeekUploadIndexSync(dshHome) {
  const variantToAttachment = new Map();
  const attachmentToVariants = new Map();
  const dirCheck = verifySafeDirChainSync(dshHome, 'llm-deepseek');
  if (!dirCheck.ok || !dirCheck.exists) {
    return { exists: false, filePath: '', parsed: null, variantToAttachment, attachmentToVariants };
  }
  const filePath = join(dirCheck.path, 'files-v3.json');
  const rawBuf = readRegularFileBoundedSync(filePath, MAX_UPLOAD_INDEX_BYTES, { rejectEmpty: true });
  if (!rawBuf) {
    return { exists: false, filePath, parsed: null, variantToAttachment, attachmentToVariants };
  }
  let parsed = null;
  try {
    parsed = JSON.parse(rawBuf.toString('utf8'));
  } catch {
    return { exists: true, filePath, parsed: null, variantToAttachment, attachmentToVariants };
  }
  if (!parsed || typeof parsed !== 'object' || !Array.isArray(parsed.records)) {
    return { exists: true, filePath, parsed: null, variantToAttachment, attachmentToVariants };
  }
  for (const rec of parsed.records) {
    if (!rec || typeof rec !== 'object') continue;
    const attHex = normalizeSha256Ref(rec.attachmentId);
    const varHex = normalizeSha256Ref(rec.variantId);
    if (!attHex || !varHex) continue;
    variantToAttachment.set(varHex, attHex);
    let set = attachmentToVariants.get(attHex);
    if (!set) {
      set = new Set();
      attachmentToVariants.set(attHex, set);
    }
    set.add(varHex);
  }
  return { exists: true, filePath, parsed, variantToAttachment, attachmentToVariants };
}

/**
 * Atomically removes records from `<dshHome>/llm-deepseek/files-v3.json` matching any
 * purged `attachmentId` or `variantId`. Refuses symlinked directories or target files.
 */
export function scrubDeepSeekUploadIndexSync(
  dshHome,
  { removeAttachmentDigests = new Set(), removeVariantDigests = new Set() } = {},
) {
  if (removeAttachmentDigests.size === 0 && removeVariantDigests.size === 0) return 0;
  const idx = readDeepSeekUploadIndexSync(dshHome);
  if (!idx.exists || !idx.parsed || !Array.isArray(idx.parsed.records)) return 0;
  const before = idx.parsed.records.length;
  const kept = idx.parsed.records.filter((rec) => {
    if (!rec || typeof rec !== 'object') return true;
    const attHex = normalizeSha256Ref(rec.attachmentId);
    const varHex = normalizeSha256Ref(rec.variantId);
    if (attHex && removeAttachmentDigests.has(attHex)) return false;
    if (varHex && removeVariantDigests.has(varHex)) return false;
    return true;
  });
  const removed = before - kept.length;
  if (removed > 0) {
    try {
      const nextPayload = `${JSON.stringify({ ...idx.parsed, records: kept }, null, 2)}\n`;
      writeFileAtomicSafeSync(idx.filePath, nextPayload, { encoding: 'utf8', ensureDir: false });
    } catch (err) {
      ignoreCleanupError(err);
    }
  }
  return removed;
}

/**
 * Collects all `cache/attachments/request-images` variant hashes that belong to a closing
 * ephemeral session (or deleted persistent session) while protecting any variant proven to
 * belong to a surviving persistent session or another active session.
 */
export function collectSessionRequestImageHashesToPurgeSync({
  dshHome,
  exclusiveDigests = new Set(),
  protectedAttachmentDigests = new Set(),
  baselineHashes = null,
  createdAtMs = 0,
  runtimeVariantToAttachment = null,
  runtimeAttachmentToVariants = null,
  includeSessionLifetimeDiff = false,
} = {}) {
  const toDelete = new Set();
  const rootCheck = verifySafeDirChainSync(dshHome, 'cache', 'attachments', 'request-images');
  const uploadIdx = readDeepSeekUploadIndexSync(dshHome);

  const isProtectedVariant = (varHex) => {
    if (protectedAttachmentDigests.has(varHex)) return true;
    const mappedRuntime = runtimeVariantToAttachment?.get?.(varHex);
    if (mappedRuntime && protectedAttachmentDigests.has(mappedRuntime)) return true;
    const mappedIdx = uploadIdx.variantToAttachment.get(varHex);
    if (mappedIdx && protectedAttachmentDigests.has(mappedIdx)) return true;
    return false;
  };

  // 1. Direct & mapped variants for `exclusiveDigests` (attachments already verified unreferenced by survivors).
  for (const rawHex of exclusiveDigests) {
    const attHex = normalizeSha256Ref(rawHex);
    if (!attHex) continue;
    if (!isProtectedVariant(attHex)) {
      toDelete.add(attHex);
    }
    const runtimeVariants = runtimeAttachmentToVariants?.get?.(attHex);
    if (runtimeVariants) {
      for (const vHex of runtimeVariants) {
        if (!isProtectedVariant(vHex)) toDelete.add(vHex);
      }
    }
    const idxVariants = uploadIdx.attachmentToVariants.get(attHex);
    if (idxVariants) {
      for (const vHex of idxVariants) {
        if (!isProtectedVariant(vHex)) toDelete.add(vHex);
      }
    }
  }

  // 2. For ephemeral sessions: diff `<dshHome>/cache/attachments/request-images/` against
  //    the session-start baseline (or creation timestamp on crash recovery) so derived request
  //    images from ANY provider (including non-DeepSeek or generated images) are purged immediately.
  if (includeSessionLifetimeDiff && rootCheck.ok && rootCheck.exists && (baselineHashes || createdAtMs > 0)) {
    let buckets = [];
    try {
      buckets = readdirSync(rootCheck.path, { withFileTypes: true });
    } catch {
      buckets = [];
    }
    for (const bucket of buckets) {
      if (bucket.isSymbolicLink() || !bucket.isDirectory() || !HEX_2_RE.test(bucket.name)) continue;
      const bucketPath = join(rootCheck.path, bucket.name);
      if (!isStrictlyWithinRoot(bucketPath, rootCheck.path)) continue;
      let files = [];
      try {
        files = readdirSync(bucketPath, { withFileTypes: true });
      } catch {
        continue;
      }
      for (const file of files) {
        if (file.isSymbolicLink() || !file.isFile()) continue;
        if (!HEX_64_RE.test(file.name)) continue;
        const hash = file.name.toLowerCase();
        if (toDelete.has(hash)) continue;
        if (baselineHashes) {
          if (baselineHashes.has(hash)) continue;
        } else if (createdAtMs > 0) {
          const st = lstatSync(join(bucketPath, file.name), { throwIfNoEntry: false });
          if (!st || st.isSymbolicLink() || !st.isFile() || st.mtimeMs < createdAtMs - 2000) continue;
        }
        if (isProtectedVariant(hash)) continue;
        toDelete.add(hash);
      }
    }
  }

  return toDelete;
}

/**
 * Safely deletes the specified variant hashes (plus matching `.tmp` sidecars) from
 * `<dshHome>/cache/attachments/request-images/<aa>/` and removes emptied 2-hex bucket dirs.
 * Strictly uses `lstat` + containment checks and never follows symlinks.
 */
export async function purgeRequestImageHashesAsync({ dshHome, variantHashes = new Set() } = {}) {
  if (!dshHome || !variantHashes || variantHashes.size === 0) return 0;
  const rootCheck = verifySafeDirChainSync(dshHome, 'cache', 'attachments', 'request-images');
  if (!rootCheck.ok || !rootCheck.exists) return 0;

  let deletedCount = 0;
  const touchedBuckets = new Set();

  for (const rawHex of variantHashes) {
    const hex = normalizeSha256Ref(rawHex);
    if (!hex) continue;
    const prefix = hex.slice(0, 2);
    const bucketCheck = verifySafeDirChainSync(rootCheck.path, prefix);
    if (!bucketCheck.ok || !bucketCheck.exists) continue;

    if (await safeUnlinkRegularFileAsync(join(bucketCheck.path, hex), bucketCheck.path)) {
      deletedCount += 1;
      touchedBuckets.add(bucketCheck.path);
    }

    // Remove any `<hex>.*.tmp` partial write files in the same bucket.
    let entries = [];
    try {
      entries = await readdir(bucketCheck.path, { withFileTypes: true });
    } catch {
      entries = [];
    }
    for (const ent of entries) {
      if (ent.isSymbolicLink() || !ent.isFile()) continue;
      if (ent.name.startsWith(`${hex}.`) && ent.name.endsWith('.tmp')) {
        if (await safeUnlinkRegularFileAsync(join(bucketCheck.path, ent.name), bucketCheck.path)) {
          touchedBuckets.add(bucketCheck.path);
        }
      }
    }
  }

  for (const bucketPath of touchedBuckets) {
    await tryRemoveEmptyBucketDirAsync(bucketPath, rootCheck.path);
  }
  return deletedCount;
}

export function purgeRequestImageHashesSync({ dshHome, variantHashes = new Set() } = {}) {
  if (!dshHome || !variantHashes || variantHashes.size === 0) return 0;
  const rootCheck = verifySafeDirChainSync(dshHome, 'cache', 'attachments', 'request-images');
  if (!rootCheck.ok || !rootCheck.exists) return 0;

  let deletedCount = 0;
  const touchedBuckets = new Set();

  for (const rawHex of variantHashes) {
    const hex = normalizeSha256Ref(rawHex);
    if (!hex) continue;
    const prefix = hex.slice(0, 2);
    const bucketCheck = verifySafeDirChainSync(rootCheck.path, prefix);
    if (!bucketCheck.ok || !bucketCheck.exists) continue;

    if (safeUnlinkRegularFileSync(join(bucketCheck.path, hex), bucketCheck.path)) {
      deletedCount += 1;
      touchedBuckets.add(bucketCheck.path);
    }

    let entries = [];
    try {
      entries = readdirSync(bucketCheck.path, { withFileTypes: true });
    } catch {
      entries = [];
    }
    for (const ent of entries) {
      if (ent.isSymbolicLink() || !ent.isFile()) continue;
      if (ent.name.startsWith(`${hex}.`) && ent.name.endsWith('.tmp')) {
        if (safeUnlinkRegularFileSync(join(bucketCheck.path, ent.name), bucketCheck.path)) {
          touchedBuckets.add(bucketCheck.path);
        }
      }
    }
  }

  for (const bucketPath of touchedBuckets) {
    tryRemoveEmptyBucketDirSync(bucketPath, rootCheck.path);
  }
  return deletedCount;
}

function scanDigestsInText(text, outSet) {
  if (!text) return;
  ATTACHMENT_ID_SCAN_RE.lastIndex = 0;
  let m;
  while ((m = ATTACHMENT_ID_SCAN_RE.exec(text)) !== null) {
    const hex = m[1].toLowerCase();
    if (HEX_64_RE.test(hex)) outSet.add(hex);
  }
  ATTACHMENT_PATH_SCAN_RE.lastIndex = 0;
  while ((m = ATTACHMENT_PATH_SCAN_RE.exec(text)) !== null) {
    const hex = m[1].toLowerCase();
    if (HEX_64_RE.test(hex)) outSet.add(hex);
  }
}

function collectAllSurvivingAttachmentDigestsSync({
  dshHome,
  ctx = null,
  protectedDigests = new Set(),
  decodeZstdFn = null,
} = {}) {
  const surviving = new Set();
  for (const rawHex of protectedDigests) {
    const hex = normalizeSha256Ref(rawHex);
    if (hex) surviving.add(hex);
  }

  // 1. Live in-memory DSH sessions (`ctx.get('sessions')`).
  try {
    const liveSessions = ctx?.get?.('sessions');
    const liveList = typeof liveSessions?.list === 'function' ? liveSessions.list() : null;
    if (Array.isArray(liveList)) {
      for (const entry of liveList) {
        try {
          const serialized = JSON.stringify(entry);
          if (serialized) scanDigestsInText(serialized, surviving);
        } catch {
          // Ignore non-serializable live handles.
        }
      }
    }
  } catch (err) {
    ignoreCleanupError(err);
  }

  // 2. Surviving JSONL / `.zstd` transcripts under `<dshHome>/sessions/`.
  const sessionsCheck = verifySafeDirChainSync(dshHome, 'sessions');
  if (!sessionsCheck.ok) {
    return { storeReadable: false, surviving };
  }
  let dirWalkOk = true;
  const walkTranscripts = (dirPath, depth) => {
    if (depth > 4) return;
    let entries;
    try {
      entries = readdirSync(dirPath, { withFileTypes: true });
    } catch {
      dirWalkOk = false;
      return;
    }
    for (const ent of entries) {
      if (ent.isSymbolicLink() || ent.name === '.segments') continue;
      const full = join(dirPath, ent.name);
      if (ent.isDirectory()) {
        walkTranscripts(full, depth + 1);
      } else if (ent.isFile() && ent.name.includes('.jsonl')) {
        try {
          const raw = readRegularFileBoundedSync(full, MAX_TRANSCRIPT_SCAN_BYTES, { rejectEmpty: true });
          if (!raw) continue;
          const text = ent.name.endsWith('.zstd')
            ? (typeof decodeZstdFn === 'function' ? decodeZstdFn(raw) : '')
            : raw.toString('utf8');
          if (text) scanDigestsInText(text, surviving);
        } catch (err) {
          ignoreCleanupError(err);
        }
      }
    }
  };
  if (sessionsCheck.exists) {
    walkTranscripts(sessionsCheck.path, 0);
  }

  // 3. Surviving SQLite segment store (`<dshHome>/sessions/.segments/sessions.sqlite`).
  const sqliteRes = collectSurvivingSqliteAttachmentDigestsSync({ dshHome });
  for (const hex of sqliteRes.digests) surviving.add(hex);

  return {
    storeReadable: dirWalkOk && sqliteRes.readable,
    surviving,
  };
}

/**
 * Safely sweeps historical orphaned derived images in `<dshHome>/cache/attachments/request-images/`
 * and stale mappings in `<dshHome>/llm-deepseek/files-v3.json` on boot:
 * - Preserves every variant proven to belong to a surviving persistent session (direct hash match,
 *   `files-v3.json` mapping, or runtime `variantToAttachment` mapping).
 * - Preserves freshly modified files within `graceMs` whenever any active session is running.
 * - Bails out conservatively if `<dshHome>/sessions` or `sessions.sqlite` cannot be cleanly read.
 * - Never follows symlinks and removes emptied 2-char hex bucket subdirectories.
 */
export function sweepOrphanedRequestImagesSync({
  dshHome,
  ctx = null,
  protectedAttachmentDigests = new Set(),
  hasActiveSessions = false,
  runtimeVariantToAttachment = null,
  decodeZstdFn = null,
  graceMs = DEFAULT_ACTIVE_CACHE_GRACE_MS,
} = {}) {
  const rootCheck = verifySafeDirChainSync(dshHome, 'cache', 'attachments', 'request-images');
  const uploadIdx = readDeepSeekUploadIndexSync(dshHome);

  const hasReqImagesDir = rootCheck.ok && rootCheck.exists;
  let buckets = [];
  if (hasReqImagesDir) {
    try {
      buckets = readdirSync(rootCheck.path, { withFileTypes: true });
    } catch {
      buckets = [];
    }
  }
  const hasUploadRecords = Boolean(uploadIdx.exists && uploadIdx.parsed?.records?.length > 0);
  if (buckets.length === 0 && !hasUploadRecords) {
    return { deletedFiles: 0, scrubbedIndexRecords: 0 };
  }

  const { storeReadable, surviving } = collectAllSurvivingAttachmentDigestsSync({
    dshHome,
    ctx,
    protectedDigests: protectedAttachmentDigests,
    decodeZstdFn,
  });
  if (!storeReadable) {
    return { deletedFiles: 0, scrubbedIndexRecords: 0 };
  }

  const now = Date.now();
  let deletedFiles = 0;
  const removedVariantHashes = new Set();

  if (hasReqImagesDir) {
    for (const bucket of buckets) {
      if (bucket.isSymbolicLink() || !bucket.isDirectory() || !HEX_2_RE.test(bucket.name)) continue;
      const bucketPath = join(rootCheck.path, bucket.name);
      if (!isStrictlyWithinRoot(bucketPath, rootCheck.path)) continue;

      let files = [];
      try {
        files = readdirSync(bucketPath, { withFileTypes: true });
      } catch {
        continue;
      }

      for (const file of files) {
        if (file.isSymbolicLink() || !file.isFile()) continue;
        const full = join(bucketPath, file.name);
        const st = lstatSync(full, { throwIfNoEntry: false });
        if (!st || st.isSymbolicLink() || !st.isFile()) continue;

        // Clean orphaned `.tmp` files outside active-session grace window.
        if (file.name.endsWith('.tmp')) {
          if (!hasActiveSessions || now - st.mtimeMs >= graceMs) {
            if (safeUnlinkRegularFileSync(full, bucketPath)) deletedFiles += 1;
          }
          continue;
        }

        if (!HEX_64_RE.test(file.name)) continue;
        const hash = file.name.toLowerCase();

        // 1. Direct match against a surviving attachment digest -> preserve.
        if (surviving.has(hash)) continue;

        // 2. Mapped variant -> preserve iff its source attachment is still referenced by a survivor.
        const mappedAtt = runtimeVariantToAttachment?.get?.(hash) ?? uploadIdx.variantToAttachment.get(hash);
        if (mappedAtt) {
          if (surviving.has(mappedAtt)) continue;
          if (safeUnlinkRegularFileSync(full, bucketPath)) {
            deletedFiles += 1;
            removedVariantHashes.add(hash);
          }
          continue;
        }

        // 3. Unmapped derived cache file (purely regenerable from `attachments/v1/objects`):
        //    protect during active-session grace window, otherwise sweep cleanly.
        if (hasActiveSessions && now - st.mtimeMs < graceMs) continue;
        if (safeUnlinkRegularFileSync(full, bucketPath)) {
          deletedFiles += 1;
          removedVariantHashes.add(hash);
        }
      }

      tryRemoveEmptyBucketDirSync(bucketPath, rootCheck.path);
    }
  }

  // Scrub orphaned upload-index records whose source attachment no longer exists in any surviving session.
  let scrubbedIndexRecords = 0;
  if (hasUploadRecords) {
    const orphanAttachmentDigests = new Set();
    for (const rec of uploadIdx.parsed.records) {
      if (!rec || typeof rec !== 'object') continue;
      const attHex = normalizeSha256Ref(rec.attachmentId);
      if (!attHex || surviving.has(attHex)) continue;
      const createdAt = Number(rec.createdAt || 0);
      if (hasActiveSessions && createdAt > 0 && now - createdAt < graceMs) continue;
      orphanAttachmentDigests.add(attHex);
    }
    if (orphanAttachmentDigests.size > 0 || removedVariantHashes.size > 0) {
      scrubbedIndexRecords = scrubDeepSeekUploadIndexSync(dshHome, {
        removeAttachmentDigests: orphanAttachmentDigests,
        removeVariantDigests: removedVariantHashes,
      });
    }
  }

  return { deletedFiles, scrubbedIndexRecords };
}
