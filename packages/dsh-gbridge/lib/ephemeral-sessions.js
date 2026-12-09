import { createHash, randomUUID } from 'node:crypto';
import {
  existsSync,
  lstatSync,
  mkdirSync,
  readdirSync,
  readFileSync,
  realpathSync,
  renameSync,
  rmdirSync,
  rmSync,
  statSync,
  unlinkSync,
  writeFileSync,
} from 'node:fs';
import { lstat, readdir, readFile, rm, rmdir, stat } from 'node:fs/promises';
import { homedir, tmpdir } from 'node:os';
import { basename, dirname, join, resolve, sep } from 'node:path';
import { decodeConcatenatedZstd } from './session-image-repair.js';
import { ignoreCleanupError, logSuppressed } from './diagnostics.js';

const DEFAULT_ORPHAN_TTL_MS = 5 * 60 * 1000;
const MAX_PURGED_IDS = 512;
const MAX_DELETED_PERSISTENT_IDS = 4096;
const HEX_64_RE = /^[a-f0-9]{64}$/i;
const ATTACHMENT_ID_SCAN_RE = /"(?:attachmentId|sha256)"\s*:\s*"([a-f0-9]{64})"/gi;
const ATTACHMENT_PATH_SCAN_RE = /attachments\/v1\/(?:objects|file-objects|files|blobs)\/[a-f0-9]{2}\/([a-f0-9]{64})/gi;
const SUBAGENT_SID_SCAN_RE = /"(?:subagentSessionId|childSessionId)"\s*:\s*"([^"\\\s/]{4,160})"/g;
const HOT_RELOAD_STASH_KEY = Symbol.for('grassbag.gbridge.ephemeralRecords');
const HOT_RELOAD_EXIT_HOOK_KEY = Symbol.for('grassbag.gbridge.ephemeralStashExitHook');

function isNotFoundRpcError(err) {
  if (!err) return false;
  if (Number(err.status) === 404) return true;
  const combined = `${err.code ?? ''} ${err.message ?? ''}`;
  return /not[\s_-]*found|unknown[\s_-]*session|no[\s_-]*such[\s_-]*session/i.test(combined);
}

function isSafeSessionIdSegment(sid) {
  return (
    typeof sid === 'string' &&
    sid.length > 0 &&
    sid.length <= 200 &&
    sid !== '.' &&
    sid !== '..' &&
    !sid.includes('/') &&
    !sid.includes('\\') &&
    !sid.includes('\0')
  );
}

function safeRealpathLocal(p) {
  if (typeof p !== 'string' || !p.trim()) return '';
  const abs = resolve(p.trim());
  try {
    return realpathSync(abs);
  } catch {
    const parent = dirname(abs);
    if (parent !== abs) {
      try {
        return join(realpathSync(parent), basename(abs));
      } catch {
        return abs;
      }
    }
    return abs;
  }
}

function isOtherPidAlive(pid) {
  if (!Number.isInteger(pid) || pid <= 0) return false;
  if (pid === process.pid) return false;
  try {
    process.kill(pid, 0);
    return true;
  } catch (err) {
    return err?.code === 'EPERM';
  }
}

export function isEphemeralScratchPath(rawPath, canonicalRoot = '') {
  if (typeof rawPath !== 'string' || !rawPath.trim()) return false;
  const normalized = rawPath.replace(/\\/g, '/');
  if (/\/\.?grassbag-ephemeral\/ephem-[0-9a-f-]{8,}(?:\/|$)/i.test(normalized)) {
    return true;
  }
  if (!canonicalRoot) return false;
  const resolved = safeRealpathLocal(rawPath);
  if (!resolved) return false;
  return resolved === canonicalRoot || resolved.startsWith(`${canonicalRoot}${sep}`);
}

/**
 * Zero-persistence ephemeral session lifecycle manager:
 * - Allocates isolated `0o700` scratch workspaces (`<tmpdir>/grassbag-ephemeral/ephem-<uuid>`).
 * - Filters ephemeral sessions & scratch workspaces out of `/sessions`, `/bootstrap`, `/overview`,
 *   `/sessions/search`, and `/workspaces`.
 * - Tracks newly uploaded/inline attachment SHA-256 digests and harvests session-generated attachment
 *   blobs before shredding `<dshHome>/sessions/**`, `<dshHome>/attachments/v1/**`, and the scratch dir.
 * - Multi-process safe `.registry/<token>.json` markers (storing ONLY `{ pid, bootId, sessionId, workDir,
 *   token, dshHome, createdAtMs, createdDigests }` — zero prompts, titles, or conversation data)
 *   guarantee deterministic crash-recovery shredding on next boot or `process.exit`.
 */
export class EphemeralSessionManager {
  constructor({
    bootId,
    dshHome,
    ephemeralRootDir,
    orphanTtlMs,
    logger,
  } = {}) {
    this.bootId = bootId || randomUUID();
    this.dshHome = resolve(dshHome || process.env.DSH_HOME || join(homedir(), '.dsh'));
    this._explicitRootProvided = Boolean(ephemeralRootDir || process.env.GBRIDGE_EPHEMERAL_ROOT);
    const primaryRawRoot = ephemeralRootDir || process.env.GBRIDGE_EPHEMERAL_ROOT || join(tmpdir(), 'grassbag-ephemeral');
    this.fallbackEphemeralRootDir = resolve(join(this.dshHome, '.grassbag-ephemeral'));
    const chosenRoot = this._ensureWritableScratchRootSync(primaryRawRoot);
    this.ephemeralRootDir = chosenRoot.ephemeralRootDir;
    this.realEphemeralRootDir = chosenRoot.realEphemeralRootDir;
    this.registryDir = join(this.realEphemeralRootDir || this.ephemeralRootDir, '.registry');
    this.realFallbackRootDir = safeRealpathLocal(this.fallbackEphemeralRootDir) || this.fallbackEphemeralRootDir;
    this.orphanTtlMs = Number.isFinite(Number(orphanTtlMs)) && Number(orphanTtlMs) >= 0
      ? Number(orphanTtlMs)
      : DEFAULT_ORPHAN_TTL_MS;
    this.logger = logger ?? null;

    this.records = new Map(); // sessionId -> EphemeralRecord
    this.purgedSessionIds = new Set(); // bounded Set<string> for current Node lifetime
    this.deletedPersistentSessionIds = new Set(); // bounded Set<string> of permanently deleted normal sessions
    this.pendingDeferredUnarchiveIds = new Set(); // sessionIds still live in ctx.sessions at delete time
    this.inFlightPurges = new Map(); // sessionId -> Promise<PurgeSummary>
    this.inFlightPersistentPurges = new Map(); // sessionId -> Promise<PersistentPurgeSummary>
    this.cleanupHooks = []; // Array<(targetSids: Set<string>, opts: object) => Promise<void>>
    this._runtimeDeps = null;
    this._disposed = false;

    this._deletedStateFile = join(this.fallbackEphemeralRootDir, 'deleted-sessions.json');
    this._loadPersistedDeletedStateSync();
    this._adoptHotReloadStashedRecordsSync();

    this._exitHandler = () => {
      this._shredAllActiveSync();
    };
    process.once('exit', this._exitHandler);
  }

  attachRuntimeDeps(deps) {
    this._runtimeDeps = deps ?? null;
    this._reconcileDeferredUnarchivesAsync();
  }

  _loadPersistedDeletedStateSync() {
    try {
      if (!existsSync(this._deletedStateFile)) return;
      const raw = JSON.parse(readFileSync(this._deletedStateFile, 'utf8'));
      if (Array.isArray(raw?.deletedIds)) {
        for (const id of raw.deletedIds) {
          if (isSafeSessionIdSegment(String(id))) {
            this._rememberDeletedPersistent(String(id), { persist: false });
          }
        }
      }
      if (Array.isArray(raw?.deferredUnarchiveIds)) {
        for (const id of raw.deferredUnarchiveIds) {
          if (isSafeSessionIdSegment(String(id))) {
            this.pendingDeferredUnarchiveIds.add(String(id));
          }
        }
      }
    } catch (err) {
      ignoreCleanupError(err);
    }
  }

  _persistDeletedStateSync() {
    try {
      mkdirSync(dirname(this._deletedStateFile), { recursive: true, mode: 0o700 });
      const tmp = `${this._deletedStateFile}.tmp.${process.pid}.${Math.random().toString(16).slice(2)}`;
      const payload = JSON.stringify({
        v: 1,
        deletedIds: Array.from(this.deletedPersistentSessionIds),
        deferredUnarchiveIds: Array.from(this.pendingDeferredUnarchiveIds),
      });
      writeFileSync(tmp, payload, { mode: 0o600 });
      renameSync(tmp, this._deletedStateFile);
    } catch (err) {
      logSuppressed(this.logger, 'ephemeral', err, { level: 'debug', detail: 'persistDeletedStateSync failed' });
    }
  }

  _reconcileDeferredUnarchivesAsync() {
    if (this.pendingDeferredUnarchiveIds.size === 0) return;
    const { ctx, gateway } = this._runtimeDeps ?? {};
    if (!gateway) return;
    const liveRegistry = ctx?.get?.('sessions');
    const readyToUnarchive = [];
    for (const sid of this.pendingDeferredUnarchiveIds) {
      const stillLive = Boolean(liveRegistry?.get?.(sid));
      if (!stillLive) readyToUnarchive.push(sid);
    }
    if (readyToUnarchive.length === 0) return;
    Promise.resolve().then(async () => {
      let changed = false;
      for (const sid of readyToUnarchive) {
        if (this._disposed) break;
        if (ctx?.get?.('sessions')?.get?.(sid)) continue;
        if (gateway?.has?.('workspace/unarchiveSession')) {
          await gateway.call('workspace/unarchiveSession', { sessionId: sid }).catch(ignoreCleanupError);
        }
        if (gateway?.has?.('workspace/unpinSession')) {
          await gateway.call('workspace/unpinSession', { sessionId: sid }).catch(ignoreCleanupError);
        }
        this.pendingDeferredUnarchiveIds.delete(sid);
        changed = true;
      }
      if (changed) this._persistDeletedStateSync();
    }).catch(ignoreCleanupError);
  }

  _adoptHotReloadStashedRecordsSync() {
    const stashByHome = globalThis[HOT_RELOAD_STASH_KEY];
    if (!(stashByHome instanceof Map)) return;
    const stashed = stashByHome.get(this.dshHome);
    if (!Array.isArray(stashed) || stashed.length === 0) return;
    stashByHome.delete(this.dshHome);
    for (const item of stashed) {
      if (!item?.sessionId || !item?.workDir || !existsSync(item.workDir)) continue;
      const rec = {
        sessionId: String(item.sessionId),
        workDir: item.workDir,
        token: item.token || basename(item.workDir),
        createdAtMs: item.createdAtMs || Date.now(),
        createdDigests: new Set(item.createdDigests ?? []),
        childSessionIds: new Set(item.childSessionIds ?? []),
        hasSubscribers: false,
        isTurnActive: Boolean(item.isTurnActive),
        orphanTimer: null,
      };
      this.records.set(rec.sessionId, rec);
      this._writeRegistryMarkerSync(rec);
      this._syncOrphanTimer(rec);
    }
  }

  addSessionCleanupHook(fn) {
    if (typeof fn === 'function') {
      this.cleanupHooks.push(fn);
    }
  }

  _rememberPurged(sessionId) {
    if (!sessionId) return;
    const sid = String(sessionId);
    if (this.purgedSessionIds.has(sid)) this.purgedSessionIds.delete(sid);
    this.purgedSessionIds.add(sid);
    while (this.purgedSessionIds.size > MAX_PURGED_IDS) {
      const oldest = this.purgedSessionIds.values().next().value;
      if (oldest === undefined) break;
      this.purgedSessionIds.delete(oldest);
    }
  }

  _rememberDeletedPersistent(sessionId, { persist = true } = {}) {
    if (!sessionId) return;
    const sid = String(sessionId);
    if (this.deletedPersistentSessionIds.has(sid)) this.deletedPersistentSessionIds.delete(sid);
    this.deletedPersistentSessionIds.add(sid);
    while (this.deletedPersistentSessionIds.size > MAX_DELETED_PERSISTENT_IDS) {
      const oldest = this.deletedPersistentSessionIds.values().next().value;
      if (oldest === undefined) break;
      this.deletedPersistentSessionIds.delete(oldest);
    }
    if (persist) {
      this._persistDeletedStateSync();
    }
  }

  _ensureWritableScratchRootSync(preferredRawRoot) {
    const candidates = [
      resolve(preferredRawRoot),
      this.fallbackEphemeralRootDir,
      resolve(join(homedir(), '.cache', 'grassbag-ephemeral')),
    ];
    let lastErr = null;
    for (const cand of candidates) {
      try {
        mkdirSync(cand, { recursive: true, mode: 0o700 });
        const realCand = safeRealpathLocal(cand) || cand;
        mkdirSync(join(realCand, '.registry'), { recursive: true, mode: 0o700 });
        return { ephemeralRootDir: cand, realEphemeralRootDir: realCand };
      } catch (err) {
        lastErr = err;
      }
    }
    if (lastErr) {
      logSuppressed(this.logger, 'ephemeral', lastErr, { level: 'debug', detail: 'scratch root init failed' });
    }
    const fallback = resolve(preferredRawRoot);
    return {
      ephemeralRootDir: fallback,
      realEphemeralRootDir: safeRealpathLocal(fallback) || fallback,
    };
  }

  _isContainedScratchDir(dirPath) {
    if (typeof dirPath !== 'string' || !dirPath.trim()) return false;
    const realTarget = safeRealpathLocal(dirPath);
    if (!realTarget || !basename(realTarget).startsWith('ephem-')) return false;
    const parent = dirname(realTarget);
    const primaryRoot = this.realEphemeralRootDir || this.ephemeralRootDir;
    const fbRoot = this.realFallbackRootDir || this.fallbackEphemeralRootDir;
    return (
      (Boolean(primaryRoot) && parent === primaryRoot) ||
      (Boolean(fbRoot) && parent === fbRoot)
    );
  }

  _candidateRegistryDirs() {
    const dirs = [];
    const seen = new Set();
    const primary = this.registryDir;
    const fallbackRoot = this.realFallbackRootDir || this.fallbackEphemeralRootDir;
    const fallbackReg = fallbackRoot ? join(fallbackRoot, '.registry') : '';
    for (const d of [primary, fallbackReg]) {
      if (!d) continue;
      const key = safeRealpathLocal(d) || resolve(d);
      if (!seen.has(key)) {
        seen.add(key);
        dirs.push(d);
      }
    }
    return dirs;
  }

  _candidateScratchRoots() {
    const roots = [];
    const seen = new Set();
    const primary = this.realEphemeralRootDir || this.ephemeralRootDir;
    const fb = this.realFallbackRootDir || this.fallbackEphemeralRootDir;
    for (const r of [primary, fb]) {
      if (!r) continue;
      const key = safeRealpathLocal(r) || resolve(r);
      if (!seen.has(key)) {
        seen.add(key);
        roots.push(r);
      }
    }
    return roots;
  }

  _registryFilePath(token, regDir = this.registryDir) {
    return join(regDir, `${token}.json`);
  }

  _writeRegistryMarkerSync(meta) {
    if (!meta?.token) return;
    const payload = JSON.stringify({
      v: 1,
      pid: process.pid,
      bootId: this.bootId,
      sessionId: meta.sessionId ?? null,
      childSessionIds: Array.from(meta.childSessionIds ?? []),
      workDir: meta.workDir,
      token: meta.token,
      dshHome: this.dshHome,
      createdAtMs: meta.createdAtMs,
      createdDigests: Array.from(meta.createdDigests ?? []),
    });
    let lastErr = null;
    for (const regDir of this._candidateRegistryDirs()) {
      let tmp = '';
      try {
        mkdirSync(regDir, { recursive: true, mode: 0o700 });
        const target = this._registryFilePath(meta.token, regDir);
        tmp = `${target}.tmp.${process.pid}.${Math.random().toString(16).slice(2)}`;
        writeFileSync(tmp, payload, { mode: 0o600 });
        renameSync(tmp, target);
        return;
      } catch (err) {
        lastErr = err;
        if (tmp) {
          try { unlinkSync(tmp); } catch (cleanupErr) { ignoreCleanupError(cleanupErr); }
        }
      }
    }
    if (lastErr) {
      logSuppressed(this.logger, 'ephemeral', lastErr, { level: 'debug', detail: 'writeRegistryMarkerSync failed' });
    }
  }

  _removeRegistryMarkerSync(token) {
    if (!token) return;
    for (const regDir of this._candidateRegistryDirs()) {
      try {
        unlinkSync(this._registryFilePath(token, regDir));
      } catch (err) {
        ignoreCleanupError(err);
      }
      try {
        rmdirSync(regDir);
      } catch (err) {
        ignoreCleanupError(err);
      }
    }
  }

  /**
   * Synchronously sweep any orphaned ephemeral scratch workspaces, session logs, and tracked
   * attachments left behind by a previous crashed process or reloaded Cordis bootId.
   */
  sweepOrphanedOnBoot() {
    let sweptCount = 0;
    const liveTokens = new Set();
    for (const rec of this.records.values()) {
      if (rec.token) liveTokens.add(String(rec.token));
    }

    for (const regDir of this._candidateRegistryDirs()) {
      let markerNames = [];
      try {
        if (existsSync(regDir)) {
          markerNames = readdirSync(regDir).filter((n) => n.endsWith('.json'));
        }
      } catch {
        markerNames = [];
      }

      for (const name of markerNames) {
        const full = join(regDir, name);
        let meta = null;
        try {
          meta = JSON.parse(readFileSync(full, 'utf8'));
        } catch {
          try { unlinkSync(full); } catch (err) { ignoreCleanupError(err); }
          continue;
        }
        if (!meta || typeof meta !== 'object') {
          try { unlinkSync(full); } catch (err) { ignoreCleanupError(err); }
          continue;
        }
        const sameLiveBoot = meta.pid === process.pid && meta.bootId === this.bootId;
        if (sameLiveBoot || isOtherPidAlive(meta.pid) || (meta.token && liveTokens.has(String(meta.token)))) {
          if (meta.token) liveTokens.add(String(meta.token));
          continue;
        }
        this._shredEntrySync({
          dshHome: typeof meta.dshHome === 'string' && meta.dshHome ? meta.dshHome : this.dshHome,
          sessionIds: [
            ...(meta.sessionId ? [String(meta.sessionId)] : []),
            ...(Array.isArray(meta.childSessionIds) ? meta.childSessionIds.map(String) : []),
          ],
          workDir: meta.workDir,
          token: meta.token,
          createdAtMs: Number(meta.createdAtMs) || 0,
          createdDigests: Array.isArray(meta.createdDigests) ? meta.createdDigests : [],
        });
        this._removeRegistryMarkerSync(meta.token || name.replace(/\.json$/, ''));
        sweptCount += 1;
      }
    }

    // Also sweep any unmarked `ephem-*` directories in primary or fallback scratch roots without a live owner.
    for (const root of this._candidateScratchRoots()) {
      try {
        if (existsSync(root)) {
          for (const ent of readdirSync(root, { withFileTypes: true })) {
            if (!ent.isDirectory() || !ent.name.startsWith('ephem-')) continue;
            if (liveTokens.has(ent.name)) continue;
            this._shredEntrySync({
              dshHome: this.dshHome,
              sessionIds: [],
              workDir: join(root, ent.name),
              token: ent.name,
              createdAtMs: 0,
              createdDigests: [],
            });
            sweptCount += 1;
          }
        }
      } catch (err) {
        ignoreCleanupError(err);
      }
    }

    this._reconcileDeferredUnarchivesAsync();
    return sweptCount;
  }

  allocateScratchDir({ preferFallbackRoot = false } = {}) {
    const token = `ephem-${randomUUID()}`;
    const primaryRoot = this.realEphemeralRootDir || this.ephemeralRootDir;
    const rootsToTry = preferFallbackRoot
      ? [this.fallbackEphemeralRootDir, primaryRoot]
      : [primaryRoot, this.fallbackEphemeralRootDir];
    let rawDir = '';
    let lastErr = null;
    for (const candidateRoot of rootsToTry) {
      if (!candidateRoot) continue;
      try {
        mkdirSync(candidateRoot, { recursive: true, mode: 0o700 });
        const realRoot = safeRealpathLocal(candidateRoot) || candidateRoot;
        if (candidateRoot === this.fallbackEphemeralRootDir) {
          this.realFallbackRootDir = realRoot;
        }
        const candidateDir = join(realRoot, token);
        mkdirSync(candidateDir, { recursive: true, mode: 0o700 });
        rawDir = candidateDir;
        break;
      } catch (err) {
        lastErr = err;
      }
    }
    if (!rawDir) {
      throw lastErr || new Error('failed to allocate ephemeral scratch directory');
    }
    const workDir = safeRealpathLocal(rawDir) || rawDir;
    const createdAtMs = Date.now();
    this._writeRegistryMarkerSync({
      token,
      sessionId: null,
      childSessionIds: [],
      workDir,
      createdAtMs,
      createdDigests: [],
    });
    return { workDir, token, createdAtMs };
  }

  abortPendingAllocation(alloc) {
    if (!alloc) return;
    if (alloc.workDir && this._isContainedScratchDir(alloc.workDir)) {
      try {
        rmSync(alloc.workDir, { recursive: true, force: true });
      } catch (err) {
        ignoreCleanupError(err);
      }
    }
    if (alloc.token) {
      this._removeRegistryMarkerSync(alloc.token);
    }
  }

  registerSession(sessionId, alloc, deps = null) {
    if (!sessionId || !alloc?.workDir) return null;
    if (deps) this._runtimeDeps = deps;
    const sid = String(sessionId);
    const existing = this.records.get(sid);
    if (existing?.orphanTimer) clearTimeout(existing.orphanTimer);
    const record = {
      sessionId: sid,
      workDir: alloc.workDir,
      token: alloc.token || basename(alloc.workDir),
      createdAtMs: alloc.createdAtMs || Date.now(),
      createdDigests: new Set(),
      childSessionIds: new Set(),
      hasSubscribers: false,
      isTurnActive: false,
      orphanTimer: null,
    };
    this.records.set(sid, record);
    this._writeRegistryMarkerSync(record);
    this._syncOrphanTimer(record);
    return record;
  }

  isEphemeralWorkDir(cwd) {
    return (
      isEphemeralScratchPath(cwd, this.realEphemeralRootDir || this.ephemeralRootDir) ||
      isEphemeralScratchPath(cwd, this.realFallbackRootDir || this.fallbackEphemeralRootDir)
    );
  }

  /**
   * Resolves an active registered ephemeral session record by session ID, child subagent ID,
   * or contained scratch directory path so file previews, archives, and diffs work inside
   * Temporary Chat without exposing arbitrary `/tmp` directories.
   */
  resolveActiveSessionRecord(idOrPath) {
    if (typeof idOrPath !== 'string' || !idOrPath.trim()) return null;
    const trimmed = idOrPath.trim();
    const byId = this.records.get(trimmed);
    if (byId) {
      return { sessionId: byId.sessionId, workDir: byId.workDir, token: byId.token };
    }
    const maybePath = trimmed.startsWith('/') ? safeRealpathLocal(trimmed) : '';
    for (const rec of this.records.values()) {
      if (rec.childSessionIds.has(trimmed)) {
        return { sessionId: rec.sessionId, workDir: rec.workDir, token: rec.token };
      }
      if (maybePath && rec.workDir && (maybePath === rec.workDir || maybePath.startsWith(`${rec.workDir}${sep}`))) {
        return { sessionId: rec.sessionId, workDir: rec.workDir, token: rec.token };
      }
    }
    return null;
  }

  _findRecordForSessionOrCwd(sessionId, cwd = '') {
    const sid = sessionId ? String(sessionId) : '';
    if (sid && this.records.has(sid)) return this.records.get(sid);
    for (const rec of this.records.values()) {
      if (sid && rec.childSessionIds.has(sid)) return rec;
      if (typeof cwd === 'string' && cwd.trim()) {
        const realCwd = safeRealpathLocal(cwd);
        if (realCwd === rec.workDir || realCwd.startsWith(`${rec.workDir}${sep}`) || cwd.includes(rec.token)) {
          if (sid && sid !== rec.sessionId && !rec.childSessionIds.has(sid)) {
            rec.childSessionIds.add(sid);
            this._writeRegistryMarkerSync(rec);
          }
          return rec;
        }
      }
    }
    return null;
  }

  isEphemeralSession(sessionId, cwd = '') {
    const sid = sessionId ? String(sessionId) : '';
    if (sid && (this.records.has(sid) || this.purgedSessionIds.has(sid))) return true;
    if (this._findRecordForSessionOrCwd(sid, cwd)) return true;
    if (cwd && this.isEphemeralWorkDir(cwd)) return true;
    return false;
  }

  isDeletedSession(sessionId) {
    const sid = sessionId ? String(sessionId) : '';
    return Boolean(sid && this.deletedPersistentSessionIds.has(sid));
  }

  isHiddenOrDeletedSession(sessionId, cwd = '') {
    return this.isEphemeralSession(sessionId, cwd) || this.isDeletedSession(sessionId);
  }

  filterRawSessions(rawSessions) {
    if (!Array.isArray(rawSessions) || rawSessions.length === 0) return [];
    return rawSessions.filter((s) => {
      if (!s || typeof s !== 'object') return false;
      const sid = s.sessionId ?? s.id ?? '';
      const cwd = s.cwd ?? s.projections?.values?.workingDirectory ?? s.projections?.workingDirectory ?? s.workingDirectory ?? '';
      return !this.isHiddenOrDeletedSession(sid, cwd);
    });
  }

  filterSessionIdList(ids) {
    if (!Array.isArray(ids) || ids.length === 0) return [];
    return ids.filter((id) => !this.isHiddenOrDeletedSession(id));
  }

  _attachmentExistsSync(hex) {
    const attRoot = join(this.dshHome, 'attachments', 'v1');
    const prefix = hex.slice(0, 2);
    const candidates = [
      join(attRoot, 'objects', prefix, hex),
      join(attRoot, 'file-objects', prefix, hex),
      join(attRoot, 'files', prefix, hex),
      join(attRoot, 'blobs', prefix, hex),
    ];
    for (const p of candidates) {
      try {
        lstatSync(p);
        return true;
      } catch {
        // Not present.
      }
    }
    return false;
  }

  trackAttachmentBuffer(sessionId, buf) {
    if (!sessionId || !Buffer.isBuffer(buf) || buf.length === 0) return null;
    const rec = this._findRecordForSessionOrCwd(sessionId);
    if (!rec) return null;
    const hex = createHash('sha256').update(buf).digest('hex').toLowerCase();
    if (!this._attachmentExistsSync(hex)) {
      if (!rec.createdDigests.has(hex)) {
        rec.createdDigests.add(hex);
        this._writeRegistryMarkerSync(rec);
      }
    }
    return hex;
  }

  trackAttachmentBase64(sessionId, base64Data) {
    if (!sessionId || typeof base64Data !== 'string' || base64Data.length === 0) return null;
    const rec = this._findRecordForSessionOrCwd(sessionId);
    if (!rec) return null;
    let buf;
    try {
      buf = Buffer.from(base64Data.trim(), 'base64');
    } catch {
      return null;
    }
    if (!buf || buf.length === 0) return null;
    return this.trackAttachmentBuffer(rec.sessionId, buf);
  }

  noteSubscriberChange(sessionId, { hasSubscribers, isTurnActive } = {}) {
    if (this._disposed || !sessionId) return;
    const rec = this._findRecordForSessionOrCwd(sessionId);
    if (!rec) return;
    if (typeof hasSubscribers === 'boolean') rec.hasSubscribers = hasSubscribers;
    if (typeof isTurnActive === 'boolean') rec.isTurnActive = isTurnActive;
    this._syncOrphanTimer(rec);
  }

  _syncOrphanTimer(rec) {
    if (!rec) return;
    if (rec.orphanTimer) {
      clearTimeout(rec.orphanTimer);
      rec.orphanTimer = null;
    }
    if (this._disposed || this.orphanTtlMs <= 0) return;
    if (rec.hasSubscribers || rec.isTurnActive) return;
    rec.orphanTimer = setTimeout(() => {
      rec.orphanTimer = null;
      if (this._disposed || !this.records.has(rec.sessionId)) return;
      if (rec.hasSubscribers || rec.isTurnActive) return;
      this.purgeSession(rec.sessionId, this._runtimeDeps ?? {}).catch((err) => {
        logSuppressed(this.logger, 'ephemeral', err, { detail: `orphan purge failed for ${rec.sessionId}` });
      });
    }, this.orphanTtlMs);
    rec.orphanTimer.unref?.();
  }

  async _harvestTranscriptDigestsFromDir(dirPath, createdAtMs, outSet) {
    const harvested = new Set();
    await this._scanTranscriptTree(dirPath, { digestsOut: harvested });
    for (const hex of harvested) {
      if (!HEX_64_RE.test(hex) || outSet.has(hex)) continue;
      if (!createdAtMs || await this._wasAttachmentCreatedSince(hex, createdAtMs)) {
        outSet.add(hex);
      }
    }
  }

  async _wasAttachmentCreatedSince(hex, createdAtMs) {
    if (!createdAtMs || createdAtMs <= 0) return false;
    const attRoot = join(this.dshHome, 'attachments', 'v1');
    const prefix = hex.slice(0, 2);
    const candidates = [
      join(attRoot, 'objects', prefix, hex),
      join(attRoot, 'file-objects', prefix, hex),
    ];
    for (const p of candidates) {
      try {
        const st = await stat(p);
        if (st.mtimeMs >= createdAtMs - 2000 || st.birthtimeMs >= createdAtMs - 2000) {
          return true;
        }
      } catch {
        // Ignore missing candidate.
      }
    }
    return false;
  }

  async _purgeAttachmentDigests(digests) {
    const attRoot = join(this.dshHome, 'attachments', 'v1');
    let deletedCount = 0;
    for (const rawHex of digests) {
      const hex = String(rawHex || '').toLowerCase();
      if (!HEX_64_RE.test(hex)) continue;
      const prefix = hex.slice(0, 2);
      let touched = false;
      for (const sub of ['objects', 'file-objects', 'blobs']) {
        const target = join(attRoot, sub, prefix, hex);
        try {
          lstatSync(target);
          touched = true;
        } catch {
          // Not present in this bucket.
        }
        await rm(target, { force: true }).catch(ignoreCleanupError);
        await rmdir(join(attRoot, sub, prefix)).catch(ignoreCleanupError);
      }
      const filesDir = join(attRoot, 'files', prefix, hex);
      try {
        lstatSync(filesDir);
        touched = true;
      } catch {
        // Not present.
      }
      await rm(filesDir, { recursive: true, force: true }).catch(ignoreCleanupError);
      await rmdir(join(attRoot, 'files', prefix)).catch(ignoreCleanupError);
      if (touched) deletedCount += 1;
    }
    return deletedCount;
  }

  async replaceSessionOnFork(oldSessionId, newSessionId, opts = {}) {
    if (!oldSessionId || !newSessionId) return false;
    const oldSid = String(oldSessionId);
    const newSid = String(newSessionId);
    if (oldSid === newSid) return true;
    const rec = this._findRecordForSessionOrCwd(oldSid);
    if (!rec) return false;
    if (rec.orphanTimer) {
      clearTimeout(rec.orphanTimer);
      rec.orphanTimer = null;
    }

    const { ctx, gateway, hub, normalizer, peer, drainPendingUserQueue } = {
      ...(this._runtimeDeps ?? {}),
      ...opts,
    };

    const nextChildIds = new Set(rec.childSessionIds);
    nextChildIds.delete(newSid);
    nextChildIds.delete(oldSid);

    const nextRec = {
      sessionId: newSid,
      workDir: rec.workDir,
      token: rec.token,
      createdAtMs: rec.createdAtMs,
      createdDigests: new Set(rec.createdDigests),
      childSessionIds: nextChildIds,
      hasSubscribers: false,
      isTurnActive: false,
      orphanTimer: null,
    };

    this.records.delete(rec.sessionId);
    this.records.delete(oldSid);
    this.records.set(newSid, nextRec);
    this._rememberPurged(oldSid);

    // Harvest any attachment digests referenced by `oldSid` before deleting ONLY `oldSid`'s
    // session directory (preserving `newSid`, the shared scratch `workDir`, and attachment blobs).
    const sessionsRoot = join(this.dshHome, 'sessions');
    let slugEntries = [];
    try {
      slugEntries = await readdir(sessionsRoot, { withFileTypes: true });
    } catch {
      slugEntries = [];
    }
    if (typeof drainPendingUserQueue === 'function') {
      await drainPendingUserQueue(ctx, gateway, oldSid, peer).catch(ignoreCleanupError);
    }
    if (gateway?.has?.('session/cancel')) {
      await gateway.call('session/cancel', { sessionId: oldSid }, { peer }).catch(ignoreCleanupError);
    }
    if (gateway?.has?.('session/delete')) {
      await gateway.call('session/delete', { sessionId: oldSid }, { peer }).catch(ignoreCleanupError);
    } else if (gateway?.has?.('workspace/archiveSession')) {
      await gateway.call('workspace/archiveSession', {
        sessionId: oldSid,
        stopActivity: true,
      }, { peer }).catch(ignoreCleanupError);
      if (gateway?.has?.('workspace/unarchiveSession')) {
        await gateway.call('workspace/unarchiveSession', { sessionId: oldSid }, { peer }).catch(ignoreCleanupError);
      }
      if (gateway?.has?.('workspace/unpinSession')) {
        await gateway.call('workspace/unpinSession', { sessionId: oldSid }, { peer }).catch(ignoreCleanupError);
      }
    }
    if (typeof ctx?.parallel === 'function') {
      await Promise.resolve(ctx.parallel('workspace/session-stop', { sessionId: oldSid })).catch(ignoreCleanupError);
    }
    await Promise.resolve(ctx?.get?.('sessionProjectionCache')?.table?.delete?.(oldSid)).catch(ignoreCleanupError);
    if (isSafeSessionIdSegment(oldSid)) {
      await rm(join(this.dshHome, 'storages', 'session_projcache', 'sessions', `${oldSid}.json`), { force: true }).catch(ignoreCleanupError);
    }
    hub?.purgeSession?.(oldSid);
    normalizer?.purgeSession?.(oldSid);

    const reg = typeof ctx?.get === 'function' ? ctx.get('workspaceRegistry') : ctx?.workspaceRegistry;
    if (reg && typeof reg.list === 'function') {
      try {
        for (const ws of reg.list()) {
          if (ws && typeof ws.detachSession === 'function') {
            await Promise.resolve(ws.detachSession(oldSid)).catch(ignoreCleanupError);
            await Promise.resolve(ws.detachSession(newSid)).catch(ignoreCleanupError);
          }
        }
      } catch (err) {
        ignoreCleanupError(err);
      }
    }

    if (isSafeSessionIdSegment(oldSid)) {
      for (const slugEnt of slugEntries) {
        if (!slugEnt.isDirectory()) continue;
        const candidateSessionDir = join(sessionsRoot, slugEnt.name, oldSid);
        let exists = false;
        try {
          lstatSync(candidateSessionDir);
          exists = true;
        } catch {
          exists = false;
        }
        if (!exists) continue;
        await this._harvestTranscriptDigestsFromDir(candidateSessionDir, nextRec.createdAtMs, nextRec.createdDigests);
        await rm(candidateSessionDir, { recursive: true, force: true }).catch(ignoreCleanupError);
      }
    }

    this._writeRegistryMarkerSync(nextRec);
    this._syncOrphanTimer(nextRec);
    return true;
  }

  async purgeSession(sessionId, opts = {}) {
    if (!sessionId) {
      return { purged: false, sessionIds: [], deletedSessionDirs: 0, deletedWorkDir: false, deletedAttachments: 0 };
    }
    const sid = String(sessionId);
    const existingPromise = this.inFlightPurges.get(sid);
    if (existingPromise) return existingPromise;

    const task = this._executePurgeSession(sid, { ...(this._runtimeDeps ?? {}), ...opts }).finally(() => {
      this.inFlightPurges.delete(sid);
    });
    this.inFlightPurges.set(sid, task);
    return task;
  }

  async _executePurgeSession(sid, { ctx, gateway, hub, normalizer, peer, drainPendingUserQueue } = {}) {
    const rec = this._findRecordForSessionOrCwd(sid);
    if (rec?.orphanTimer) {
      clearTimeout(rec.orphanTimer);
      rec.orphanTimer = null;
    }

    const targetSids = new Set([sid]);
    if (rec) {
      targetSids.add(rec.sessionId);
      for (const childId of rec.childSessionIds) targetSids.add(childId);
    }

    let discoveredWorkDir = rec?.workDir ?? '';
    let discoveredToken = rec?.token ?? (discoveredWorkDir ? basename(discoveredWorkDir) : '');
    const createdAtMs = rec?.createdAtMs ?? 0;

    if (gateway?.has?.('session/list')) {
      const raw = await gateway.call('session/list', {}, { peer }).catch(() => null);
      const list = Array.isArray(raw)
        ? raw
        : (Array.isArray(raw?.items) ? raw.items : (Array.isArray(raw?.sessions) ? raw.sessions : []));
      for (const item of list) {
        const itemSid = String(item?.sessionId ?? item?.id ?? '');
        const itemCwd = String(
          item?.cwd ??
          item?.projections?.values?.workingDirectory ??
          item?.projections?.workingDirectory ??
          item?.workingDirectory ??
          '',
        );
        if (!itemSid) continue;
        if (itemSid === sid && !discoveredWorkDir && itemCwd && this._isContainedScratchDir(itemCwd)) {
          discoveredWorkDir = safeRealpathLocal(itemCwd);
          discoveredToken = basename(discoveredWorkDir);
        }
        if (discoveredWorkDir && itemCwd) {
          const realCwd = safeRealpathLocal(itemCwd);
          if (
            realCwd === discoveredWorkDir ||
            realCwd.startsWith(`${discoveredWorkDir}${sep}`) ||
            (discoveredToken && itemCwd.includes(discoveredToken))
          ) {
            targetSids.add(itemSid);
          }
        }
      }
    }

    for (const targetSid of targetSids) {
      this._rememberPurged(targetSid);
    }

    // Run domain cleanup hooks (e.g. closing session PTY terminals & killing background jobs).
    for (const hook of this.cleanupHooks) {
      try {
        await hook(targetSids, { peer });
      } catch (err) {
        logSuppressed(this.logger, 'ephemeral', err, { level: 'debug', detail: 'cleanupHook failed' });
      }
    }

    // Stop active agent loop, drain queue, and remove/unload session actor in DSH.
    for (const targetSid of targetSids) {
      if (typeof drainPendingUserQueue === 'function') {
        await drainPendingUserQueue(ctx, gateway, targetSid, peer).catch(ignoreCleanupError);
      }
      if (gateway?.has?.('session/cancel')) {
        await gateway.call('session/cancel', { sessionId: targetSid }, { peer }).catch(ignoreCleanupError);
      }
      if (gateway?.has?.('session/delete')) {
        await gateway.call('session/delete', { sessionId: targetSid }, { peer }).catch(ignoreCleanupError);
      } else if (gateway?.has?.('workspace/archiveSession')) {
        await gateway.call('workspace/archiveSession', {
          sessionId: targetSid,
          stopActivity: true,
        }, { peer }).catch(ignoreCleanupError);
        // Immediately remove `targetSid` from persistent `archivedSessionIds` / `pinnedSessionIds`
        // so not even the bare session UUID remains stored in `workspaceRegistry`!
        if (gateway?.has?.('workspace/unarchiveSession')) {
          await gateway.call('workspace/unarchiveSession', { sessionId: targetSid }, { peer }).catch(ignoreCleanupError);
        }
        if (gateway?.has?.('workspace/unpinSession')) {
          await gateway.call('workspace/unpinSession', { sessionId: targetSid }, { peer }).catch(ignoreCleanupError);
        }
      }
      if (typeof ctx?.parallel === 'function') {
        await Promise.resolve(ctx.parallel('workspace/session-stop', { sessionId: targetSid })).catch(ignoreCleanupError);
      }
      await Promise.resolve(ctx?.get?.('sessionProjectionCache')?.table?.delete?.(targetSid)).catch(ignoreCleanupError);
      if (isSafeSessionIdSegment(targetSid)) {
        await rm(join(this.dshHome, 'storages', 'session_projcache', 'sessions', `${targetSid}.json`), { force: true }).catch(ignoreCleanupError);
      }
      hub?.purgeSession?.(targetSid);
      normalizer?.purgeSession?.(targetSid);
    }

    // Scrub direct in-process `workspaceRegistry` references if present (unconditional detachSession
    // because DSH `ws.sessionIds` is a filtered getter that hides archived session IDs).
    const reg = typeof ctx?.get === 'function' ? ctx.get('workspaceRegistry') : ctx?.workspaceRegistry;
    if (reg && typeof reg.list === 'function') {
      try {
        for (const ws of reg.list()) {
          if (ws && typeof ws.detachSession === 'function') {
            for (const targetSid of targetSids) {
              await Promise.resolve(ws.detachSession(targetSid)).catch(ignoreCleanupError);
            }
          }
        }
      } catch (err) {
        ignoreCleanupError(err);
      }
    }

    const digestsToPurge = new Set(rec ? rec.createdDigests : []);

    // Physically shred `<dshHome>/sessions/**` directories for all target sessions & scratch slug.
    let deletedSessionDirs = 0;
    const sessionsRoot = join(this.dshHome, 'sessions');
    let slugEntries = [];
    try {
      slugEntries = await readdir(sessionsRoot, { withFileTypes: true });
    } catch {
      slugEntries = [];
    }
    for (const slugEnt of slugEntries) {
      if (!slugEnt.isDirectory()) continue;
      const slugDir = join(sessionsRoot, slugEnt.name);
      if (discoveredToken && slugEnt.name.includes(discoveredToken)) {
        await this._harvestTranscriptDigestsFromDir(slugDir, createdAtMs, digestsToPurge);
        await rm(slugDir, { recursive: true, force: true }).catch(ignoreCleanupError);
        deletedSessionDirs += 1;
        continue;
      }
      for (const targetSid of targetSids) {
        const candidateSessionDir = join(slugDir, targetSid);
        let exists = false;
        try {
          lstatSync(candidateSessionDir);
          exists = true;
        } catch {
          exists = false;
        }
        if (!exists) continue;
        await this._harvestTranscriptDigestsFromDir(candidateSessionDir, createdAtMs, digestsToPurge);
        await rm(candidateSessionDir, { recursive: true, force: true }).catch(ignoreCleanupError);
        deletedSessionDirs += 1;
      }
      await rmdir(slugDir).catch(ignoreCleanupError);
    }

    let deletedAttachments = 0;
    if (digestsToPurge.size > 0) {
      const exclusiveDigests = await this._filterUnreferencedAttachmentDigests(digestsToPurge, targetSids, ctx);
      if (exclusiveDigests.size > 0) {
        deletedAttachments = await this._purgeAttachmentDigests(exclusiveDigests);
      }
    }

    let deletedWorkDir = false;
    if (discoveredWorkDir && this._isContainedScratchDir(discoveredWorkDir)) {
      await rm(discoveredWorkDir, { recursive: true, force: true }).catch(ignoreCleanupError);
      deletedWorkDir = true;
    }

    if (rec) {
      this.records.delete(rec.sessionId);
      this._removeRegistryMarkerSync(rec.token);
    }
    this.records.delete(sid);

    return {
      purged: true,
      sessionIds: Array.from(targetSids),
      deletedSessionDirs,
      deletedWorkDir,
      deletedAttachments,
    };
  }

  async _decodeTranscriptFileText(filePath) {
    const raw = await readFile(filePath);
    if (!raw || raw.length === 0) return '';
    return filePath.endsWith('.zstd') ? decodeConcatenatedZstd(raw) : raw.toString('utf8');
  }

  async _scanTranscriptTree(targetPath, { digestsOut = null, childSidsOut = null, depth = 0 } = {}) {
    if (depth > 4) return;
    let lst;
    try {
      lst = await lstat(targetPath);
    } catch {
      return;
    }
    if (lst.isSymbolicLink()) return;
    if (lst.isFile()) {
      const name = basename(targetPath);
      if (!name.includes('.jsonl')) return;
      try {
        const text = await this._decodeTranscriptFileText(targetPath);
        if (!text) return;
        if (digestsOut) {
          ATTACHMENT_ID_SCAN_RE.lastIndex = 0;
          let m;
          while ((m = ATTACHMENT_ID_SCAN_RE.exec(text)) !== null) {
            const hex = m[1].toLowerCase();
            if (HEX_64_RE.test(hex)) digestsOut.add(hex);
          }
          ATTACHMENT_PATH_SCAN_RE.lastIndex = 0;
          while ((m = ATTACHMENT_PATH_SCAN_RE.exec(text)) !== null) {
            const hex = m[1].toLowerCase();
            if (HEX_64_RE.test(hex)) digestsOut.add(hex);
          }
        }
        if (childSidsOut && (text.includes('subagentSessionId') || text.includes('childSessionId'))) {
          SUBAGENT_SID_SCAN_RE.lastIndex = 0;
          let sm;
          while ((sm = SUBAGENT_SID_SCAN_RE.exec(text)) !== null) {
            const childId = sm[1].trim();
            if (isSafeSessionIdSegment(childId)) childSidsOut.add(childId);
          }
        }
      } catch (err) {
        ignoreCleanupError(err);
      }
      return;
    }
    if (!lst.isDirectory()) return;
    let entries;
    try {
      entries = await readdir(targetPath, { withFileTypes: true });
    } catch {
      return;
    }
    for (const ent of entries) {
      if (ent.isSymbolicLink()) continue;
      const full = join(targetPath, ent.name);
      if (ent.isDirectory() || (ent.isFile() && ent.name.includes('.jsonl'))) {
        await this._scanTranscriptTree(full, { digestsOut, childSidsOut, depth: depth + 1 });
      }
    }
  }

  async _filterUnreferencedAttachmentDigests(candidateDigests, excludedSids, ctx = null) {
    const remaining = new Set();
    for (const hex of candidateDigests) {
      const norm = String(hex || '').toLowerCase();
      if (HEX_64_RE.test(norm)) remaining.add(norm);
    }
    for (const rec of this.records.values()) {
      if (excludedSids?.has?.(rec.sessionId)) continue;
      for (const activeHex of rec.createdDigests) {
        remaining.delete(String(activeHex).toLowerCase());
      }
    }
    if (remaining.size === 0) return remaining;

    // Also inspect live in-memory DSH sessions (`ctx.get('sessions')`) if mounted.
    try {
      const effectiveCtx = ctx ?? this._runtimeDeps?.ctx;
      const liveSessions = effectiveCtx?.get?.('sessions');
      const liveList = typeof liveSessions?.list === 'function' ? liveSessions.list() : null;
      if (Array.isArray(liveList)) {
        for (const entry of liveList) {
          if (remaining.size === 0) break;
          const lSid = String(entry?.sessionId ?? entry?.id ?? '');
          if (lSid && excludedSids?.has?.(lSid)) continue;
          let serialized = '';
          try {
            serialized = JSON.stringify(entry).toLowerCase();
          } catch {
            serialized = '';
          }
          if (!serialized) continue;
          for (const cand of [...remaining]) {
            if (serialized.includes(cand)) remaining.delete(cand);
          }
        }
      }
    } catch (err) {
      ignoreCleanupError(err);
    }
    if (remaining.size === 0) return remaining;

    const sessionsRoot = join(this.dshHome, 'sessions');
    const walkSurviving = async (dirPath, depth) => {
      if (remaining.size === 0 || depth > 4) return;
      let entries;
      try {
        entries = await readdir(dirPath, { withFileTypes: true });
      } catch {
        return;
      }
      for (const ent of entries) {
        if (remaining.size === 0) return;
        if (ent.isSymbolicLink()) continue;
        if (excludedSids.has(ent.name)) continue;
        const stem = ent.name.replace(/\.jsonl(?:\.zstd)?$|\.meta\.json$|\.json$/i, '');
        if (excludedSids.has(stem)) continue;
        const full = join(dirPath, ent.name);
        if (ent.isDirectory()) {
          await walkSurviving(full, depth + 1);
        } else if (ent.isFile() && ent.name.includes('.jsonl')) {
          try {
            const lowerText = (await this._decodeTranscriptFileText(full)).toLowerCase();
            if (!lowerText) continue;
            for (const cand of [...remaining]) {
              if (lowerText.includes(cand)) {
                remaining.delete(cand);
              }
            }
          } catch (err) {
            ignoreCleanupError(err);
          }
        }
      }
    };
    await walkSurviving(sessionsRoot, 0);
    return remaining;
  }

  /**
   * Permanently deletes a normal persistent session (and its spawned child subagent sessions),
   * detaching it from `workspaceRegistry` (`archivedSessionIds`, `pinnedSessionIds`, `sessionIds`),
   * closing session PTY terminals & background jobs, physically deleting `<dshHome>/sessions/**`
   * transcript directories/files, and garbage-collecting attachments in `<dshHome>/attachments/v1/**`
   * that are no longer referenced by any surviving session — while NEVER touching the user's project `cwd`.
   */
  async purgePersistentSession(sessionId, opts = {}) {
    const sid = sessionId ? String(sessionId).trim() : '';
    if (!isSafeSessionIdSegment(sid)) {
      return {
        purged: false,
        sessionIds: [],
        deletedSessionDirs: 0,
        deletedSessionFiles: 0,
        deletedAttachments: 0,
        archived: false,
        result: null,
      };
    }
    const existing = this.inFlightPersistentPurges.get(sid);
    if (existing) return existing;

    const task = this._executePurgePersistentSession(sid, { ...(this._runtimeDeps ?? {}), ...opts }).finally(() => {
      this.inFlightPersistentPurges.delete(sid);
    });
    this.inFlightPersistentPurges.set(sid, task);
    return task;
  }

  async _executePurgePersistentSession(sid, { ctx, gateway, hub, normalizer, peer, drainPendingUserQueue } = {}) {
    const targetSids = new Set([sid]);
    const candidateDigests = new Set();
    const sessionsRoot = join(this.dshHome, 'sessions');

    // 1. Pre-scan `<dshHome>/sessions/**` for `sid` to discover child subagent session IDs & attachment digests
    //    before stopping/deleting the live session actor.
    const matchSessionEntriesInDir = async (dirPath) => {
      let entries = [];
      try {
        entries = await readdir(dirPath, { withFileTypes: true });
      } catch {
        return [];
      }
      return entries;
    };

    let foundAnyTrace = Boolean(ctx?.get?.('sessions')?.get?.(sid));
    if (!foundAnyTrace && existsSync(join(this.dshHome, 'storages', 'session_projcache', 'sessions', `${sid}.json`))) {
      foundAnyTrace = true;
    }

    const slugEntriesInitial = await matchSessionEntriesInDir(sessionsRoot);
    const childSidsDiscovered = new Set();
    for (const ent of slugEntriesInitial) {
      if (ent.isSymbolicLink()) continue;
      const full = join(sessionsRoot, ent.name);
      if (ent.isDirectory()) {
        if (ent.name === sid) {
          foundAnyTrace = true;
          await this._scanTranscriptTree(full, { digestsOut: candidateDigests, childSidsOut: childSidsDiscovered });
          continue;
        }
        const subEntries = await matchSessionEntriesInDir(full);
        for (const sub of subEntries) {
          if (sub.isSymbolicLink()) continue;
          const stem = sub.name.replace(/\.jsonl(?:\.zstd)?$|\.meta\.json$|\.json$/i, '');
          if (sub.name === sid || stem === sid || sub.name.startsWith(`${sid}-subagent-`)) {
            foundAnyTrace = true;
            if (sub.name.startsWith(`${sid}-subagent-`) && isSafeSessionIdSegment(stem)) {
              childSidsDiscovered.add(stem);
            }
            await this._scanTranscriptTree(join(full, sub.name), {
              digestsOut: candidateDigests,
              childSidsOut: childSidsDiscovered,
            });
          }
        }
      } else if (ent.isFile()) {
        const stem = ent.name.replace(/\.jsonl(?:\.zstd)?$|\.meta\.json$|\.json$/i, '');
        if (stem === sid) {
          foundAnyTrace = true;
          await this._scanTranscriptTree(full, { digestsOut: candidateDigests, childSidsOut: childSidsDiscovered });
        }
      }
    }
    for (const cSid of childSidsDiscovered) {
      if (isSafeSessionIdSegment(cSid)) targetSids.add(cSid);
    }

    if (gateway?.has?.('session/list')) {
      const raw = await gateway.call('session/list', {}, { peer }).catch(() => null);
      const list = Array.isArray(raw)
        ? raw
        : (Array.isArray(raw?.items) ? raw.items : (Array.isArray(raw?.sessions) ? raw.sessions : []));
      for (const item of list) {
        const itemSid = String(item?.sessionId ?? item?.id ?? '').trim();
        if (itemSid === sid) foundAnyTrace = true;
        const parentSid = String(
          item?.parentSessionId ??
          item?.projections?.values?.parentSessionId ??
          item?.projections?.parentSessionId ??
          '',
        ).trim();
        if (!isSafeSessionIdSegment(itemSid)) continue;
        if (parentSid === sid || itemSid.startsWith(`${sid}-subagent-`)) {
          foundAnyTrace = true;
          targetSids.add(itemSid);
        }
      }
    }

    // 2. Stop active PTY terminals & background jobs owned by targetSids.
    for (const hook of this.cleanupHooks) {
      try {
        await hook(targetSids, { peer });
      } catch (err) {
        logSuppressed(this.logger, 'session-purge', err, { level: 'debug', detail: 'cleanupHook failed' });
      }
    }

    // 3. Drain pending queues, cancel active agent turn, and unload/delete in DSH.
    //    NOTE: Do NOT swallow non-404 upstream RPC errors (e.g. 500 session locked) on primary `sid`!
    //    If primary `sid` returns 404 from `workspace/archiveSession` or `session/delete` ONLY because it
    //    exists solely as raw files on disk without a workspaceRegistry entry, continue disk & cache cleanup.
    let upstreamResult = null;
    let usedArchiveFallback = false;
    let deferredStateChanged = false;
    const orderedTargets = [sid, ...[...targetSids].filter((id) => id !== sid)];
    for (const targetSid of orderedTargets) {
      const isPrimary = targetSid === sid;
      if (typeof drainPendingUserQueue === 'function') {
        await drainPendingUserQueue(ctx, gateway, targetSid, peer).catch(ignoreCleanupError);
      }
      if (gateway?.has?.('session/cancel')) {
        await gateway.call('session/cancel', { sessionId: targetSid }, { peer }).catch(ignoreCleanupError);
      }
      if (gateway?.has?.('session/delete')) {
        if (isPrimary) {
          try {
            upstreamResult = await gateway.call('session/delete', { sessionId: targetSid }, { peer });
          } catch (err) {
            if (!(isNotFoundRpcError(err) && foundAnyTrace)) throw err;
          }
        } else {
          await gateway.call('session/delete', { sessionId: targetSid }, { peer }).catch(ignoreCleanupError);
        }
        if (gateway?.has?.('workspace/unarchiveSession')) {
          await gateway.call('workspace/unarchiveSession', { sessionId: targetSid }, { peer }).catch(ignoreCleanupError);
        }
        if (gateway?.has?.('workspace/unpinSession')) {
          await gateway.call('workspace/unpinSession', { sessionId: targetSid }, { peer }).catch(ignoreCleanupError);
        }
      } else if (gateway?.has?.('workspace/archiveSession')) {
        if (isPrimary) {
          try {
            upstreamResult = await gateway.call('workspace/archiveSession', {
              sessionId: targetSid,
              stopActivity: true,
            }, { peer });
            usedArchiveFallback = true;
          } catch (err) {
            if (!(isNotFoundRpcError(err) && foundAnyTrace)) throw err;
          }
        } else {
          await gateway.call('workspace/archiveSession', {
            sessionId: targetSid,
            stopActivity: true,
          }, { peer }).catch(ignoreCleanupError);
        }
        // Check whether `targetSid` is still alive in DSH's in-memory `SessionRegistry` (`ctx.get('sessions')`).
        // If it IS still in RAM, keep `ArchivedSessionGate` armed until next restart so DSH Desktop UI also hides
        // it and blocks stale triggers; if it is NOT in RAM, unarchive immediately so zero UUID remains in `workspaces.json`.
        const stillLiveInMemory = Boolean(ctx?.get?.('sessions')?.get?.(targetSid));
        if (stillLiveInMemory) {
          this.pendingDeferredUnarchiveIds.add(targetSid);
          deferredStateChanged = true;
        } else if (gateway?.has?.('workspace/unarchiveSession')) {
          await gateway.call('workspace/unarchiveSession', { sessionId: targetSid }, { peer }).catch(ignoreCleanupError);
        }
        if (gateway?.has?.('workspace/unpinSession')) {
          await gateway.call('workspace/unpinSession', { sessionId: targetSid }, { peer }).catch(ignoreCleanupError);
        }
      }
      // Guarantee `workspace/session-stop` runs even when `targetSid` was ALREADY archived before deletion!
      if (typeof ctx?.parallel === 'function') {
        await Promise.resolve(ctx.parallel('workspace/session-stop', { sessionId: targetSid })).catch(ignoreCleanupError);
      }
      await Promise.resolve(ctx?.get?.('sessionProjectionCache')?.table?.delete?.(targetSid)).catch(ignoreCleanupError);
      if (isSafeSessionIdSegment(targetSid)) {
        await rm(join(this.dshHome, 'storages', 'session_projcache', 'sessions', `${targetSid}.json`), { force: true }).catch(ignoreCleanupError);
      }
      this._rememberDeletedPersistent(targetSid, { persist: false });
      deferredStateChanged = true;
      hub?.purgeSession?.(targetSid);
      normalizer?.purgeSession?.(targetSid);
    }
    if (deferredStateChanged) {
      this._persistDeletedStateSync();
    }

    // 4. Detach from in-process `workspaceRegistry` if mounted (unconditional detachSession call because
    //    `ws.sessionIds` is a filtered getter hiding archived sessions from `ws.record.sessionIds`).
    const reg = typeof ctx?.get === 'function' ? ctx.get('workspaceRegistry') : ctx?.workspaceRegistry;
    if (reg && typeof reg.list === 'function') {
      try {
        for (const ws of reg.list()) {
          if (ws && typeof ws.detachSession === 'function') {
            for (const targetSid of targetSids) {
              await Promise.resolve(ws.detachSession(targetSid)).catch(ignoreCleanupError);
            }
          }
        }
      } catch (err) {
        ignoreCleanupError(err);
      }
    }

    // 5. Physically delete `<dshHome>/sessions/**` directories & flat transcript/meta files for `targetSids`.
    let deletedSessionDirs = 0;
    let deletedSessionFiles = 0;
    const slugEntries = await matchSessionEntriesInDir(sessionsRoot);
    for (const slugEnt of slugEntries) {
      const slugPath = join(sessionsRoot, slugEnt.name);
      if (slugEnt.isDirectory()) {
        if (targetSids.has(slugEnt.name)) {
          await this._scanTranscriptTree(slugPath, { digestsOut: candidateDigests });
          await rm(slugPath, { recursive: true, force: true }).catch(ignoreCleanupError);
          deletedSessionDirs += 1;
          continue;
        }
        const innerEntries = await matchSessionEntriesInDir(slugPath);
        let removedInsideSlug = false;
        for (const inner of innerEntries) {
          const innerPath = join(slugPath, inner.name);
          const stem = inner.name.replace(/\.jsonl(?:\.zstd)?$|\.meta\.json$|\.json$/i, '');
          if (!targetSids.has(inner.name) && !targetSids.has(stem)) continue;
          await this._scanTranscriptTree(innerPath, { digestsOut: candidateDigests });
          if (inner.isDirectory()) {
            await rm(innerPath, { recursive: true, force: true }).catch(ignoreCleanupError);
            deletedSessionDirs += 1;
            removedInsideSlug = true;
          } else {
            await rm(innerPath, { force: true }).catch(ignoreCleanupError);
            deletedSessionFiles += 1;
            removedInsideSlug = true;
          }
        }
        if (removedInsideSlug) {
          await rmdir(slugPath).catch(ignoreCleanupError);
        }
      } else if (slugEnt.isFile()) {
        const stem = slugEnt.name.replace(/\.jsonl(?:\.zstd)?$|\.meta\.json$|\.json$/i, '');
        if (targetSids.has(slugEnt.name) || targetSids.has(stem)) {
          await this._scanTranscriptTree(slugPath, { digestsOut: candidateDigests });
          await rm(slugPath, { force: true }).catch(ignoreCleanupError);
          deletedSessionFiles += 1;
        }
      }
    }

    // 6. Garbage-collect `<dshHome>/attachments/v1/**` blobs & symlinks referenced ONLY by deleted sessions.
    let deletedAttachments = 0;
    if (candidateDigests.size > 0) {
      const exclusiveDigests = await this._filterUnreferencedAttachmentDigests(candidateDigests, targetSids, ctx);
      if (exclusiveDigests.size > 0) {
        deletedAttachments = await this._purgeAttachmentDigests(exclusiveDigests);
      }
    }

    return {
      purged: true,
      sessionIds: Array.from(targetSids),
      deletedSessionDirs,
      deletedSessionFiles,
      deletedAttachments,
      archived: usedArchiveFallback,
      result: upstreamResult,
    };
  }

  _filterUnreferencedAttachmentDigestsSync(candidateDigests, excludedSidsSet, home) {
    const remaining = new Set();
    for (const rawHex of candidateDigests) {
      const hex = String(rawHex || '').toLowerCase();
      if (HEX_64_RE.test(hex)) remaining.add(hex);
    }
    for (const rec of this.records.values()) {
      if (excludedSidsSet.has(rec.sessionId)) continue;
      for (const activeHex of rec.createdDigests) {
        remaining.delete(String(activeHex).toLowerCase());
      }
    }
    if (remaining.size === 0) return remaining;

    const sessionsRoot = join(home, 'sessions');
    const walkSync = (dirPath, depth) => {
      if (remaining.size === 0 || depth > 4) return;
      let entries;
      try {
        entries = readdirSync(dirPath, { withFileTypes: true });
      } catch {
        return;
      }
      for (const ent of entries) {
        if (remaining.size === 0) return;
        if (ent.isSymbolicLink()) continue;
        if (excludedSidsSet.has(ent.name)) continue;
        const stem = ent.name.replace(/\.jsonl(?:\.zstd)?$|\.meta\.json$|\.json$/i, '');
        if (excludedSidsSet.has(stem)) continue;
        const full = join(dirPath, ent.name);
        if (ent.isDirectory()) {
          walkSync(full, depth + 1);
        } else if (ent.isFile() && ent.name.includes('.jsonl')) {
          try {
            const raw = readFileSync(full);
            if (!raw || raw.length === 0) continue;
            const lowerText = (ent.name.endsWith('.zstd') ? decodeConcatenatedZstd(raw) : raw.toString('utf8')).toLowerCase();
            if (!lowerText) continue;
            for (const cand of [...remaining]) {
              if (lowerText.includes(cand)) remaining.delete(cand);
            }
          } catch (err) {
            ignoreCleanupError(err);
          }
        }
      }
    };
    if (existsSync(sessionsRoot)) {
      walkSync(sessionsRoot, 0);
    }
    return remaining;
  }

  _shredEntrySync({ dshHome, sessionIds = [], workDir = '', token = '', createdDigests = [] }) {
    const home = dshHome || this.dshHome;
    const sessionsRoot = join(home, 'sessions');
    const targetSidSet = new Set(sessionIds.filter(Boolean).map(String));
    for (const sid of targetSidSet) {
      if (isSafeSessionIdSegment(sid)) {
        try {
          rmSync(join(home, 'storages', 'session_projcache', 'sessions', `${sid}.json`), { force: true });
        } catch (err) {
          ignoreCleanupError(err);
        }
      }
    }
    try {
      if (existsSync(sessionsRoot)) {
        for (const ent of readdirSync(sessionsRoot, { withFileTypes: true })) {
          if (!ent.isDirectory()) continue;
          const slugDir = join(sessionsRoot, ent.name);
          if (token && ent.name.includes(token)) {
            try { rmSync(slugDir, { recursive: true, force: true }); } catch (err) { ignoreCleanupError(err); }
            continue;
          }
          for (const sid of targetSidSet) {
            const candidate = join(slugDir, sid);
            if (existsSync(candidate)) {
              try { rmSync(candidate, { recursive: true, force: true }); } catch (err) { ignoreCleanupError(err); }
            }
          }
          try { rmdirSync(slugDir); } catch (err) { ignoreCleanupError(err); }
        }
      }
    } catch (err) {
      ignoreCleanupError(err);
    }

    const exclusiveDigests = this._filterUnreferencedAttachmentDigestsSync(createdDigests, targetSidSet, home);
    const attRoot = join(home, 'attachments', 'v1');
    for (const hex of exclusiveDigests) {
      const prefix = hex.slice(0, 2);
      for (const sub of ['objects', 'file-objects', 'blobs']) {
        try { rmSync(join(attRoot, sub, prefix, hex), { force: true }); } catch (err) { ignoreCleanupError(err); }
        try { rmdirSync(join(attRoot, sub, prefix)); } catch (err) { ignoreCleanupError(err); }
      }
      try { rmSync(join(attRoot, 'files', prefix, hex), { recursive: true, force: true }); } catch (err) { ignoreCleanupError(err); }
      try { rmdirSync(join(attRoot, 'files', prefix)); } catch (err) { ignoreCleanupError(err); }
    }

    if (workDir && this._isContainedScratchDir(workDir)) {
      try { rmSync(workDir, { recursive: true, force: true }); } catch (err) { ignoreCleanupError(err); }
    }
  }

  _shredAllActiveSync() {
    for (const rec of [...this.records.values()]) {
      if (rec.orphanTimer) {
        clearTimeout(rec.orphanTimer);
        rec.orphanTimer = null;
      }
      this._shredEntrySync({
        dshHome: this.dshHome,
        sessionIds: [rec.sessionId, ...rec.childSessionIds],
        workDir: rec.workDir,
        token: rec.token,
        createdDigests: [...rec.createdDigests],
      });
      this._removeRegistryMarkerSync(rec.token);
      this.records.delete(rec.sessionId);
    }
  }

  dispose({ preserveActive = false } = {}) {
    if (this._disposed) return;
    this._disposed = true;
    process.removeListener('exit', this._exitHandler);
    if (preserveActive && this.records.size > 0) {
      const stashByHome = (globalThis[HOT_RELOAD_STASH_KEY] ??= new Map());
      const stashed = [];
      for (const rec of this.records.values()) {
        if (rec.orphanTimer) {
          clearTimeout(rec.orphanTimer);
          rec.orphanTimer = null;
        }
        stashed.push({
          dshHome: this.dshHome,
          sessionId: rec.sessionId,
          workDir: rec.workDir,
          token: rec.token,
          createdAtMs: rec.createdAtMs,
          createdDigests: [...rec.createdDigests],
          childSessionIds: [...rec.childSessionIds],
          isTurnActive: rec.isTurnActive,
        });
      }
      stashByHome.set(this.dshHome, stashed);
      this.records.clear();
      if (!globalThis[HOT_RELOAD_EXIT_HOOK_KEY]) {
        globalThis[HOT_RELOAD_EXIT_HOOK_KEY] = true;
        process.once('exit', () => {
          const map = globalThis[HOT_RELOAD_STASH_KEY];
          if (!(map instanceof Map)) return;
          for (const [, items] of map.entries()) {
            if (!Array.isArray(items)) continue;
            for (const item of items) {
              this._shredEntrySync({
                dshHome: item.dshHome,
                sessionIds: [item.sessionId, ...(item.childSessionIds ?? [])],
                workDir: item.workDir,
                token: item.token,
                createdDigests: item.createdDigests ?? [],
              });
              this._removeRegistryMarkerSync(item.token);
            }
          }
          map.clear();
        });
      }
      return;
    }
    this._shredAllActiveSync();
  }
}
